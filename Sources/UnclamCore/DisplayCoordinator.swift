import Foundation

/// Timing thresholds governing wake handshake grace periods, disconnect stabilization, and rescue retries.
public struct CoordinatorTimingConfig: Equatable, Sendable {
    /// Delay to confirm an external display stays steadily online before disconnecting built-in screen.
    public var externalStabilizeDelay: TimeInterval
    /// Total post-wake observation window for slow-handshaking USB-C / DP external monitors.
    public var wakeObservationWindow: TimeInterval
    /// Grace window on full system wake (`systemDidWake`) before assuming external cable was unplugged during sleep.
    public var wakeOfflineRescueDelay: TimeInterval
    /// Shorter grace window on display-only wake (`screensDidWake`) so unplugged wake lights up under 1s.
    public var screenWakeOfflineRescueDelay: TimeInterval
    /// Periodic re-check interval used strictly inside `wakeObservationWindow`.
    public var wakePollInterval: TimeInterval
    /// Backoff interval between automatic asynchronous built-in restore retries.
    public var restoreRetryInterval: TimeInterval
    /// Maximum automatic asynchronous restore retries per wake/unlock recovery cycle.
    public var maxRestoreRetryCount: Int
    /// In-transaction hardware attempts per coordinator restore tick (kept small so `@MainActor` stays responsive).
    public var coordinatorRestoreMaxAttempts: Int

    public init(
        externalStabilizeDelay: TimeInterval = 0.8,
        wakeObservationWindow: TimeInterval = 5.0,
        wakeOfflineRescueDelay: TimeInterval = 1.8,
        screenWakeOfflineRescueDelay: TimeInterval = 0.8,
        wakePollInterval: TimeInterval = 1.0,
        restoreRetryInterval: TimeInterval = 1.0,
        maxRestoreRetryCount: Int = 8,
        coordinatorRestoreMaxAttempts: Int = 2
    ) {
        self.externalStabilizeDelay = externalStabilizeDelay
        self.wakeObservationWindow = wakeObservationWindow
        self.wakeOfflineRescueDelay = wakeOfflineRescueDelay
        self.screenWakeOfflineRescueDelay = screenWakeOfflineRescueDelay
        self.wakePollInterval = wakePollInterval
        self.restoreRetryInterval = restoreRetryInterval
        self.maxRestoreRetryCount = maxRestoreRetryCount
        self.coordinatorRestoreMaxAttempts = coordinatorRestoreMaxAttempts
    }
}

/// Language-agnostic transition phase reported while display hardware stabilizes or wakes.
public enum TransitionReason: Equatable, Sendable {
    case waitingForExternalWake
    case waitingForExternalSignal
    case stabilizingBeforeDisconnect
}

/// High-level operational state exposed to the MenuBar UI.
public enum CoordinatorStatus: Equatable, Sendable {
    case activeSingleExternal(externalCount: Int)
    case standbyNoExternal
    case transitioning(TransitionReason)
    case awaitingConfirmation
    case pausedDualScreen(externalCount: Int)
    case error(String)
}

/// Immutable state snapshot published whenever `DisplayCoordinator` updates.
public struct CoordinatorSnapshot: Equatable, Sendable {
    public let isModeEnabled: Bool
    public let status: CoordinatorStatus
    public let topology: DisplayTopology

    public init(isModeEnabled: Bool, status: CoordinatorStatus, topology: DisplayTopology) {
        self.isModeEnabled = isModeEnabled
        self.status = status
        self.topology = topology
    }
}

/// Single-owner `@MainActor` state machine coordinating display events, wake debouncing, and anti-lockout guards.
@MainActor
public final class DisplayCoordinator {
    /// Presents a one-time 15-second confirmation prompt after the first disconnect; passes `true` to keep, `false` to rollback.
    public typealias FirstDisconnectConfirmPresenter = @MainActor (@escaping @MainActor (Bool) -> Void) -> Void

    private let hardware: DisplayHardwareControlling
    private let preferences: PreferencesStore
    private let eventMonitor: SystemEventMonitoring
    private let scheduler: TimerScheduling
    private let timing: CoordinatorTimingConfig
    private let firstDisconnectConfirmPresenter: FirstDisconnectConfirmPresenter?

    public var onSnapshotChange: (@MainActor (CoordinatorSnapshot) -> Void)?
    public private(set) var snapshot: CoordinatorSnapshot

    private var isStarted = false
    private var isTerminating = false
    private var areScreensAsleep = false
    private var isSystemSleeping = false
    private var isTransitioning = false
    private var needsPostTransitionReconcile = false

    private var pendingDisconnectTimer: CancellableTimer?
    private var wakeOfflineRescueTimer: CancellableTimer?
    private var wakePollTimer: CancellableTimer?
    private var restoreRetryTimer: CancellableTimer?
    private var restoreRetryCount = 0
    private var wakeWindowDeadline: Date?
    private var wakeOfflineRescueDeadline: Date?
    private var pendingConfirmationToken: UUID?

    private var isAsleep: Bool {
        areScreensAsleep || isSystemSleeping
    }

    public init(
        hardware: DisplayHardwareControlling,
        preferences: PreferencesStore,
        eventMonitor: SystemEventMonitoring,
        scheduler: TimerScheduling? = nil,
        timing: CoordinatorTimingConfig = CoordinatorTimingConfig(),
        firstDisconnectConfirmPresenter: FirstDisconnectConfirmPresenter? = nil
    ) {
        self.hardware = hardware
        self.preferences = preferences
        self.eventMonitor = eventMonitor
        self.scheduler = scheduler ?? MainQueueTimerScheduler()
        self.timing = timing
        self.firstDisconnectConfirmPresenter = firstDisconnectConfirmPresenter

        let initialTopology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        let enabled = preferences.isSingleExternalModeEnabled
        let initialStatus: CoordinatorStatus = enabled
            ? (initialTopology.hasOnlineExternalDisplay
                ? .activeSingleExternal(externalCount: initialTopology.onlineExternalDisplays.count)
                : .standbyNoExternal)
            : .pausedDualScreen(externalCount: initialTopology.onlineExternalDisplays.count)
        self.snapshot = CoordinatorSnapshot(isModeEnabled: enabled, status: initialStatus, topology: initialTopology)
    }

    /// Starts listening to hardware/power events and runs boot self-heal + initial reconciliation.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        isTerminating = false

        eventMonitor.start { [weak self] event in
            self?.handleSystemEvent(event)
        }

        UnclamLogger.coordinator.notice(
            "DisplayCoordinator started (modeEnabled=\(self.preferences.isSingleExternalModeEnabled, privacy: .public))"
        )
        reconcile()
    }

    /// Stops event monitoring without mutating display state (used in teardown/tests).
    public func stop() {
        cancelAllTimers()
        pendingConfirmationToken = nil
        eventMonitor.stop()
        isStarted = false
    }

    /// Toggles the single master switch (`ON` = single external monitor mode, `OFF` = paused dual-screen mode).
    public func setSingleExternalModeEnabled(_ enabled: Bool) {
        guard !isTerminating else { return }
        clearSleepBlockingForUserAction(reason: "setSingleExternalModeEnabled(\(enabled))")
        preferences.isSingleExternalModeEnabled = enabled
        if !enabled {
            cancelAllTimers()
            pendingConfirmationToken = nil
        }
        reconcile()
    }

    /// Triggered by global emergency rescue shortcut (`⌃⌥⌘U`) or menu action: pauses single-screen mode and restores built-in panel.
    public func triggerEmergencyRestore() {
        guard !isTerminating else { return }
        clearSleepBlockingForUserAction(reason: "triggerEmergencyRestore")
        cancelAllTimers()
        pendingConfirmationToken = nil
        preferences.isSingleExternalModeEnabled = false
        _ = performRestore(maxAttempts: 6)
        reconcile()
    }

    /// Re-reads persisted preferences and live display topology after an out-of-process state change (such as `Unclam --restore`).
    public func refreshFromExternalStateChange() {
        guard !isTerminating else { return }
        clearSleepBlockingForUserAction(reason: "refreshFromExternalStateChange")
        if !preferences.isSingleExternalModeEnabled {
            cancelAllTimers()
            pendingConfirmationToken = nil
        }
        reconcile()
    }

    /// Invoked when the user actively opens the menu bar dropdown so stale sleep flags or wedged panels self-heal immediately.
    public func reconcileOnUserInteraction() {
        guard !isTerminating, !isTransitioning else { return }
        if isAsleep {
            clearSleepBlockingForUserAction(reason: "menuWillOpen")
        }
        reconcile()
    }

    /// Must be invoked synchronously on clean app exit (`Quit` / logout) so built-in display is guaranteed online.
    public func handleAppWillTerminate() {
        isTerminating = true
        cancelAllTimers()
        pendingConfirmationToken = nil
        eventMonitor.stop()

        let current = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        if !current.isBuiltInOnline && !current.isClamshellClosed {
            _ = try? hardware.restoreBuiltIn(
                cachedBuiltInID: preferences.lastKnownBuiltInDisplayID,
                maxAttempts: 6
            )
        }
    }

    public func handleSystemEvent(_ event: SystemEvent) {
        guard !isTerminating else { return }
        switch event {
        case .screensDidSleep:
            if !areScreensAsleep {
                UnclamLogger.coordinator.notice("Screens entered sleep; suppressing display transactions")
            }
            areScreensAsleep = true
            cancelAllTimers()

        case .systemWillSleep:
            UnclamLogger.coordinator.notice("System entering sleep; suppressing display transactions")
            isSystemSleeping = true
            areScreensAsleep = true
            cancelAllTimers()

        case .screensDidWake:
            let wasAsleep = isAsleep
            let wasSystemSleeping = isSystemSleeping
            areScreensAsleep = false
            isSystemSleeping = false
            if wasAsleep {
                restoreRetryCount = 0
                UnclamLogger.coordinator.notice("Screens woke (fromSystemSleep=\(wasSystemSleeping, privacy: .public))")
            }
            let rescueDelay = wasSystemSleeping ? timing.wakeOfflineRescueDelay : timing.screenWakeOfflineRescueDelay
            beginWakeObservationWindow(
                rescueDelay: rescueDelay,
                preserveExistingRescueDeadline: !wasAsleep
            )
            reconcile()

        case .systemDidWake:
            let wasAsleep = isAsleep
            areScreensAsleep = false
            isSystemSleeping = false
            if wasAsleep {
                restoreRetryCount = 0
                UnclamLogger.coordinator.notice("System woke from sleep")
            }
            beginWakeObservationWindow(
                rescueDelay: timing.wakeOfflineRescueDelay,
                preserveExistingRescueDeadline: !wasAsleep
            )
            reconcile()

        case .sessionUnlocked:
            UnclamLogger.coordinator.notice("Session unlocked/activated; clearing wake delays for immediate reconciliation")
            areScreensAsleep = false
            isSystemSleeping = false
            restoreRetryCount = 0
            cancelRestoreRetry()
            wakeOfflineRescueTimer?.cancel()
            wakeOfflineRescueTimer = nil
            wakeOfflineRescueDeadline = nil
            reconcile()

        case .displayTopologyChanged, .clamshellStateChanged:
            reconcile()
        }
    }

    private func clearSleepBlockingForUserAction(reason: String) {
        if isAsleep {
            UnclamLogger.coordinator.notice("Clearing sleep flag due to user action: \(reason, privacy: .public)")
        }
        areScreensAsleep = false
        isSystemSleeping = false
        restoreRetryCount = 0
        cancelRestoreRetry()
    }

    private func beginWakeObservationWindow(
        rescueDelay: TimeInterval,
        preserveExistingRescueDeadline: Bool
    ) {
        let now = scheduler.now
        wakeWindowDeadline = now.addingTimeInterval(timing.wakeObservationWindow)

        let topology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        if preferences.isSingleExternalModeEnabled
            && !topology.isBuiltInOnline
            && !topology.hasOnlineExternalDisplay
            && !topology.isClamshellClosed
        {
            let hasActiveDeadline = preserveExistingRescueDeadline
                && (wakeOfflineRescueDeadline.map { now < $0 } ?? false)
            if !hasActiveDeadline {
                let clampedDelay = max(0, rescueDelay)
                if clampedDelay == 0 {
                    wakeOfflineRescueTimer?.cancel()
                    wakeOfflineRescueTimer = nil
                    wakeOfflineRescueDeadline = nil
                } else {
                    wakeOfflineRescueDeadline = now.addingTimeInterval(clampedDelay)
                    wakeOfflineRescueTimer?.cancel()
                    wakeOfflineRescueTimer = scheduler.schedule(after: clampedDelay) { [weak self] in
                        guard let self else { return }
                        self.wakeOfflineRescueTimer = nil
                        self.wakeOfflineRescueDeadline = nil
                        self.reconcile()
                    }
                }
            }
        }

        scheduleNextWakePollIfNeeded()
    }

    private func scheduleNextWakePollIfNeeded() {
        wakePollTimer?.cancel()
        wakePollTimer = nil
        guard !isAsleep, let deadline = wakeWindowDeadline, scheduler.now < deadline else {
            wakeWindowDeadline = nil
            return
        }
        wakePollTimer = scheduler.schedule(after: timing.wakePollInterval) { [weak self] in
            guard let self else { return }
            self.wakePollTimer = nil
            self.reconcile()
            self.scheduleNextWakePollIfNeeded()
        }
    }

    private func reconcile() {
        guard !isTerminating else { return }
        if isTransitioning {
            needsPostTransitionReconcile = true
            return
        }
        guard !isAsleep else { return }

        let topology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        let modeEnabled = preferences.isSingleExternalModeEnabled

        // 1. Master switch PAUSED -> ensure built-in display is online & rendered (unless physically closed in clamshell with external screen).
        if !modeEnabled {
            pendingDisconnectTimer?.cancel()
            pendingDisconnectTimer = nil
            pendingConfirmationToken = nil

            let shouldKeepClamshellOff = topology.isClamshellClosed && topology.hasOnlineExternalDisplay
            var finalTopology = topology
            if !topology.isBuiltInOnline && !shouldKeepClamshellOff {
                if restoreRetryTimer != nil {
                    return
                }
                if let err = performRestore(maxAttempts: timing.coordinatorRestoreMaxAttempts) {
                    let latest = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
                    publish(isModeEnabled: false, status: .error(err.localizedDescription), topology: latest)
                    scheduleRestoreRetryIfNeeded()
                    return
                }
                cancelRestoreRetry()
                restoreRetryCount = 0
                finalTopology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
            } else {
                cancelRestoreRetry()
                restoreRetryCount = 0
            }

            publish(
                isModeEnabled: false,
                status: .pausedDualScreen(externalCount: finalTopology.onlineExternalDisplays.count),
                topology: finalTopology
            )
            return
        }

        // 2. Master switch ON, but NO rendered physical external display is online.
        if !topology.hasOnlineExternalDisplay {
            pendingDisconnectTimer?.cancel()
            pendingDisconnectTimer = nil
            pendingConfirmationToken = nil

            if !topology.isBuiltInOnline && !topology.isClamshellClosed {
                if let rescueDeadline = wakeOfflineRescueDeadline, scheduler.now < rescueDeadline {
                    publish(
                        isModeEnabled: true,
                        status: .transitioning(.waitingForExternalWake),
                        topology: topology
                    )
                    return
                }
                if restoreRetryTimer != nil {
                    return
                }
                if let err = performRestore(maxAttempts: timing.coordinatorRestoreMaxAttempts) {
                    let latest = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
                    publish(isModeEnabled: true, status: .error(err.localizedDescription), topology: latest)
                    scheduleRestoreRetryIfNeeded()
                    return
                }
                cancelRestoreRetry()
                restoreRetryCount = 0
                let restoredTopology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
                publish(isModeEnabled: true, status: .standbyNoExternal, topology: restoredTopology)
                return
            }

            cancelRestoreRetry()
            restoreRetryCount = 0
            publish(isModeEnabled: true, status: .standbyNoExternal, topology: topology)
            return
        }

        // 3. Master switch ON and >= 1 rendered physical external display is online.
        wakeOfflineRescueTimer?.cancel()
        wakeOfflineRescueTimer = nil
        wakeOfflineRescueDeadline = nil
        cancelRestoreRetry()
        restoreRetryCount = 0

        let externalCount = topology.onlineExternalDisplays.count
        if !topology.hasOnlineBuiltInSlot {
            pendingDisconnectTimer?.cancel()
            pendingDisconnectTimer = nil
            let status: CoordinatorStatus = (pendingConfirmationToken != nil)
                ? .awaitingConfirmation
                : .activeSingleExternal(externalCount: externalCount)
            publish(isModeEnabled: true, status: status, topology: topology)
            return
        }

        // Wait until at least one external display is awake before starting stabilize timer.
        let hasAwakeExternal = topology.onlineExternalDisplays.contains(where: { !$0.isAsleep })
        guard hasAwakeExternal else {
            pendingDisconnectTimer?.cancel()
            pendingDisconnectTimer = nil
            publish(isModeEnabled: true, status: .transitioning(.waitingForExternalSignal), topology: topology)
            return
        }

        if pendingDisconnectTimer == nil {
            publish(isModeEnabled: true, status: .transitioning(.stabilizingBeforeDisconnect), topology: topology)
            pendingDisconnectTimer = scheduler.schedule(after: timing.externalStabilizeDelay) { [weak self] in
                guard let self else { return }
                self.pendingDisconnectTimer = nil
                self.executeScheduledDisconnect()
            }
        }
    }

    private func executeScheduledDisconnect() {
        guard !isTerminating, !isAsleep, preferences.isSingleExternalModeEnabled else {
            reconcile()
            return
        }
        let check = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        guard check.canSafelyDisconnectBuiltIn, check.onlineExternalDisplays.contains(where: { !$0.isAsleep }) else {
            reconcile()
            return
        }

        if let err = performDisconnect() {
            let latest = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
            publish(isModeEnabled: true, status: .error(err.localizedDescription), topology: latest)
            return
        }

        let afterDisconnect = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        if !preferences.hasConfirmedFirstDisconnect, let presenter = firstDisconnectConfirmPresenter {
            let token = UUID()
            pendingConfirmationToken = token
            publish(isModeEnabled: true, status: .awaitingConfirmation, topology: afterDisconnect)
            presenter { [weak self] confirmed in
                guard let self, self.pendingConfirmationToken == token else { return }
                self.pendingConfirmationToken = nil
                if confirmed {
                    self.preferences.hasConfirmedFirstDisconnect = true
                    self.reconcile()
                } else {
                    self.preferences.isSingleExternalModeEnabled = false
                    _ = self.performRestore(maxAttempts: 6)
                    self.reconcile()
                }
            }
        } else {
            publish(
                isModeEnabled: true,
                status: .activeSingleExternal(externalCount: afterDisconnect.onlineExternalDisplays.count),
                topology: afterDisconnect
            )
        }
    }

    private func performDisconnect() -> Error? {
        isTransitioning = true
        defer { finishTransition() }
        do {
            _ = try hardware.disconnectBuiltIn(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
            return nil
        } catch {
            return error
        }
    }

    private func performRestore(maxAttempts: Int) -> Error? {
        isTransitioning = true
        defer { finishTransition() }
        do {
            _ = try hardware.restoreBuiltIn(
                cachedBuiltInID: preferences.lastKnownBuiltInDisplayID,
                maxAttempts: max(1, maxAttempts)
            )
            return nil
        } catch {
            return error
        }
    }

    private func finishTransition() {
        isTransitioning = false
        if needsPostTransitionReconcile {
            needsPostTransitionReconcile = false
            reconcile()
        }
    }

    private func scheduleRestoreRetryIfNeeded() {
        guard !isTerminating, !isAsleep else { return }
        guard restoreRetryTimer == nil else { return }
        guard restoreRetryCount < timing.maxRestoreRetryCount else {
            UnclamLogger.coordinator.error(
                "Exhausted \(self.timing.maxRestoreRetryCount, privacy: .public) automatic built-in restore retries"
            )
            return
        }
        restoreRetryCount += 1
        let attempt = restoreRetryCount
        UnclamLogger.coordinator.notice(
            "Scheduling built-in restore retry \(attempt, privacy: .public)/\(self.timing.maxRestoreRetryCount, privacy: .public) in \(self.timing.restoreRetryInterval, privacy: .public)s"
        )
        restoreRetryTimer = scheduler.schedule(after: timing.restoreRetryInterval) { [weak self] in
            guard let self else { return }
            self.restoreRetryTimer = nil
            self.reconcile()
        }
    }

    private func cancelRestoreRetry() {
        restoreRetryTimer?.cancel()
        restoreRetryTimer = nil
    }

    private func cancelAllTimers() {
        pendingDisconnectTimer?.cancel()
        pendingDisconnectTimer = nil
        wakeOfflineRescueTimer?.cancel()
        wakeOfflineRescueTimer = nil
        wakePollTimer?.cancel()
        wakePollTimer = nil
        cancelRestoreRetry()
        wakeWindowDeadline = nil
        wakeOfflineRescueDeadline = nil
    }

    private func publish(isModeEnabled: Bool, status: CoordinatorStatus, topology: DisplayTopology) {
        let next = CoordinatorSnapshot(isModeEnabled: isModeEnabled, status: status, topology: topology)
        if snapshot != next {
            snapshot = next
            let virtualCount = topology.displays.filter { $0.isOnline && $0.isVirtualDevice }.count
            UnclamLogger.coordinator.notice(
                "State -> modeEnabled=\(isModeEnabled, privacy: .public) status=\(String(describing: status), privacy: .public) builtInOnline=\(topology.isBuiltInOnline, privacy: .public) realExternals=\(topology.onlineExternalDisplays.count, privacy: .public) virtualOnline=\(virtualCount, privacy: .public)"
            )
            onSnapshotChange?(next)
        }
    }
}
