import Foundation

/// Timing thresholds governing wake handshake grace periods and disconnect stabilization.
public struct CoordinatorTimingConfig: Equatable, Sendable {
    /// Delay to confirm an external display stays steadily online before disconnecting built-in screen.
    public var externalStabilizeDelay: TimeInterval
    /// Total post-wake observation window for slow-handshaking USB-C / DP external monitors.
    public var wakeObservationWindow: TimeInterval
    /// Grace window on wake when built-in is still offline before assuming cable was unplugged during sleep.
    public var wakeOfflineRescueDelay: TimeInterval
    /// Periodic re-check interval used strictly inside `wakeObservationWindow`.
    public var wakePollInterval: TimeInterval

    public init(
        externalStabilizeDelay: TimeInterval = 0.8,
        wakeObservationWindow: TimeInterval = 5.0,
        wakeOfflineRescueDelay: TimeInterval = 2.5,
        wakePollInterval: TimeInterval = 1.0
    ) {
        self.externalStabilizeDelay = externalStabilizeDelay
        self.wakeObservationWindow = wakeObservationWindow
        self.wakeOfflineRescueDelay = wakeOfflineRescueDelay
        self.wakePollInterval = wakePollInterval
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
    private var isSystemAsleep = false
    private var isTransitioning = false
    private var needsPostTransitionReconcile = false

    private var pendingDisconnectTimer: CancellableTimer?
    private var wakeOfflineRescueTimer: CancellableTimer?
    private var wakePollTimer: CancellableTimer?
    private var wakeWindowDeadline: Date?
    private var wakeOfflineRescueDeadline: Date?
    private var pendingConfirmationToken: UUID?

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

        // Boot self-heal & initial state alignment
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
        preferences.isSingleExternalModeEnabled = enabled
        if !enabled {
            cancelAllTimers()
            pendingConfirmationToken = nil
        }
        reconcile()
    }

    /// Triggered by global emergency rescue shortcut (`⌃⌥⌘U`): pauses single-screen mode and immediately restores built-in panel.
    public func triggerEmergencyRestore() {
        guard !isTerminating else { return }
        cancelAllTimers()
        pendingConfirmationToken = nil
        preferences.isSingleExternalModeEnabled = false
        _ = performRestore()
        reconcile()
    }

    /// Re-reads persisted preferences and live display topology after an out-of-process state change (such as `Unclam --restore`).
    public func refreshFromExternalStateChange() {
        guard !isTerminating else { return }
        if !preferences.isSingleExternalModeEnabled {
            cancelAllTimers()
            pendingConfirmationToken = nil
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
        if !current.isBuiltInOnline {
            _ = try? hardware.restoreBuiltIn(
                cachedBuiltInID: preferences.lastKnownBuiltInDisplayID,
                maxAttempts: 6
            )
        }
    }

    public func handleSystemEvent(_ event: SystemEvent) {
        guard !isTerminating else { return }
        switch event {
        case .screensDidSleep, .systemWillSleep:
            isSystemAsleep = true
            // Do not trigger display transactions while asleep, avoiding spurious screen wake loops.
            cancelAllTimers()

        case .screensDidWake, .systemDidWake:
            isSystemAsleep = false
            beginWakeObservationWindow()
            reconcile()

        case .displayTopologyChanged:
            reconcile()
        }
    }

    private func beginWakeObservationWindow() {
        let now = scheduler.now
        wakeWindowDeadline = now.addingTimeInterval(timing.wakeObservationWindow)

        let topology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        if preferences.isSingleExternalModeEnabled && !topology.isBuiltInOnline && !topology.hasOnlineExternalDisplay {
            // Built-in stayed offline across sleep; allow slow USB-C/DP dock a brief grace period before rescuing built-in.
            wakeOfflineRescueDeadline = now.addingTimeInterval(timing.wakeOfflineRescueDelay)
            wakeOfflineRescueTimer?.cancel()
            wakeOfflineRescueTimer = scheduler.schedule(after: timing.wakeOfflineRescueDelay) { [weak self] in
                guard let self else { return }
                self.wakeOfflineRescueTimer = nil
                self.wakeOfflineRescueDeadline = nil
                self.reconcile()
            }
        }

        scheduleNextWakePollIfNeeded()
    }

    private func scheduleNextWakePollIfNeeded() {
        wakePollTimer?.cancel()
        wakePollTimer = nil
        guard !isSystemAsleep, let deadline = wakeWindowDeadline, scheduler.now < deadline else {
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
        guard !isSystemAsleep else { return }

        let topology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        let modeEnabled = preferences.isSingleExternalModeEnabled

        // 1. Master switch PAUSED -> ensure built-in display is online immediately.
        if !modeEnabled {
            pendingDisconnectTimer?.cancel()
            pendingDisconnectTimer = nil
            pendingConfirmationToken = nil

            var finalTopology = topology
            if !topology.isBuiltInOnline {
                if let err = performRestore() {
                    publish(isModeEnabled: false, status: .error(err.localizedDescription), topology: hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID))
                    return
                }
                finalTopology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
            }
            publish(
                isModeEnabled: false,
                status: .pausedDualScreen(externalCount: finalTopology.onlineExternalDisplays.count),
                topology: finalTopology
            )
            return
        }

        // 2. Master switch ON, but NO real physical external display is online.
        if !topology.hasOnlineExternalDisplay {
            pendingDisconnectTimer?.cancel()
            pendingDisconnectTimer = nil
            pendingConfirmationToken = nil

            if !topology.isBuiltInOnline {
                if let rescueDeadline = wakeOfflineRescueDeadline, scheduler.now < rescueDeadline {
                    publish(
                        isModeEnabled: true,
                        status: .transitioning(.waitingForExternalWake),
                        topology: topology
                    )
                    return
                }
                if let err = performRestore() {
                    publish(isModeEnabled: true, status: .error(err.localizedDescription), topology: hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID))
                    return
                }
                let restoredTopology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
                publish(isModeEnabled: true, status: .standbyNoExternal, topology: restoredTopology)
                return
            }

            publish(isModeEnabled: true, status: .standbyNoExternal, topology: topology)
            return
        }

        // 3. Master switch ON and >= 1 physical external display is online.
        wakeOfflineRescueTimer?.cancel()
        wakeOfflineRescueTimer = nil
        wakeOfflineRescueDeadline = nil

        let externalCount = topology.onlineExternalDisplays.count
        if !topology.isBuiltInOnline {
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
        guard !isTerminating, !isSystemAsleep, preferences.isSingleExternalModeEnabled else {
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
                    _ = self.performRestore()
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

    private func performRestore() -> Error? {
        isTransitioning = true
        defer { finishTransition() }
        do {
            _ = try hardware.restoreBuiltIn(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID, maxAttempts: 6)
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

    private func cancelAllTimers() {
        pendingDisconnectTimer?.cancel()
        pendingDisconnectTimer = nil
        wakeOfflineRescueTimer?.cancel()
        wakeOfflineRescueTimer = nil
        wakePollTimer?.cancel()
        wakePollTimer = nil
        wakeWindowDeadline = nil
        wakeOfflineRescueDeadline = nil
    }

    private func publish(isModeEnabled: Bool, status: CoordinatorStatus, topology: DisplayTopology) {
        let next = CoordinatorSnapshot(isModeEnabled: isModeEnabled, status: status, topology: topology)
        if snapshot != next {
            snapshot = next
            onSnapshotChange?(next)
        }
    }
}
