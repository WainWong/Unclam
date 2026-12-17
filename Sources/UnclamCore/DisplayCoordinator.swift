import Foundation

/// Timing thresholds governing wake handshake grace periods, disconnect stabilization, and rescue retries.
public struct CoordinatorTimingConfig: Equatable, Sendable {
    /// Delay to confirm an external display stays steadily online before disconnecting built-in screen.
    public var externalStabilizeDelay: TimeInterval
    /// Total post-wake observation window for slow-handshaking USB-C / DP external monitors.
    public var wakeObservationWindow: TimeInterval
    /// Minimum stable display configuration after system wake and unlock.
    public var systemWakeStabilizeDelay: TimeInterval
    /// Grace window for an external monitor to reconnect after display-only sleep.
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
        systemWakeStabilizeDelay: TimeInterval = 1.8,
        screenWakeOfflineRescueDelay: TimeInterval = 0.8,
        wakePollInterval: TimeInterval = 1.0,
        restoreRetryInterval: TimeInterval = 1.0,
        maxRestoreRetryCount: Int = 8,
        coordinatorRestoreMaxAttempts: Int = 2
    ) {
        self.externalStabilizeDelay = externalStabilizeDelay
        self.wakeObservationWindow = wakeObservationWindow
        self.systemWakeStabilizeDelay = systemWakeStabilizeDelay
        self.screenWakeOfflineRescueDelay = screenWakeOfflineRescueDelay
        self.wakePollInterval = wakePollInterval
        self.restoreRetryInterval = restoreRetryInterval
        self.maxRestoreRetryCount = max(0, maxRestoreRetryCount)
        self.coordinatorRestoreMaxAttempts = coordinatorRestoreMaxAttempts
    }
}

/// Language-agnostic transition phase reported while display hardware stabilizes or wakes.
public enum TransitionReason: Equatable, Sendable {
    case waitingForBuiltInWake
    case waitingForUnlock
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
    public static let firstDisconnectConfirmationSeconds = 15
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
    private var isAsleep = false

    // System and screen wake notifications may be duplicated or arrive after Touch ID unlock.
    // Only the first one in a sleep cycle should bring the panel back.
    private enum SystemWakePhase { case idle, protectingBuiltIn, completed }
    private var systemWakePhase = SystemWakePhase.idle
    private var recoveringSystemWake: Bool { systemWakePhase == .protectingBuiltIn }

    private var isTransitioning = false
    private var pendingDisconnectTimer: CancellableTimer?
    private var disconnectVerificationTimer: CancellableTimer?
    private var displaySleepCheckTimer: CancellableTimer?
    private var wakeOfflineRescueTimer: CancellableTimer?
    private var wakePollTimer: CancellableTimer?
    private var restoreRetryTimer: CancellableTimer?
    private var restoreFailureCount = 0
    private var wakeWindowDeadline: Date?
    private var wakeOfflineRescueDeadline: Date?
    // A late topology notification can be the first evidence that our request took effect.
    private var requestedFirstDisconnect = false
    private var pendingConfirmation: (token: UUID, timeout: CancellableTimer)? {
        didSet { oldValue?.timeout.cancel() }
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
        let initialStatus: CoordinatorStatus
        if !enabled {
            initialStatus = .pausedDualScreen(externalCount: initialTopology.onlineExternalDisplays.count)
        } else if !initialTopology.hasAwakeExternalDisplay {
            initialStatus = initialTopology.hasOnlineExternalDisplay ? .transitioning(.waitingForExternalSignal) : .standbyNoExternal
        } else if initialTopology.hasOnlineBuiltInSlot {
            initialStatus = .transitioning(.stabilizingBeforeDisconnect)
        } else {
            initialStatus = .activeSingleExternal(externalCount: initialTopology.onlineExternalDisplays.count)
        }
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
        pendingConfirmation = nil
        requestedFirstDisconnect = false
        eventMonitor.stop()
        systemWakePhase = .idle
        isAsleep = false
        isStarted = false
    }

    /// Toggles the single master switch (`ON` = single external monitor mode, `OFF` = paused dual-screen mode).
    public func setSingleExternalModeEnabled(_ enabled: Bool) {
        guard !isTerminating else { return }
        clearSleepBlockingForUserAction(reason: "setSingleExternalModeEnabled(\(enabled))")
        preferences.isSingleExternalModeEnabled = enabled
        if !enabled {
            cancelAllTimers()
            pendingConfirmation = nil
        }
        reconcile()
    }

    /// Triggered by global emergency rescue shortcut (`⌃⌥⌘U`) or menu action: pauses single-screen mode and restores built-in panel.
    public func triggerEmergencyRestore() {
        guard !isTerminating else { return }
        clearSleepBlockingForUserAction(reason: "triggerEmergencyRestore")
        cancelAllTimers()
        pendingConfirmation = nil
        preferences.isSingleExternalModeEnabled = false
        guard !isTransitioning else { return }
        _ = performRestore(maxAttempts: 6)
        reconcile()
    }

    /// Re-reads persisted preferences and live display topology after an out-of-process state change (such as `Unclam --restore`).
    public func refreshFromExternalStateChange() {
        guard !isTerminating else { return }
        clearSleepBlockingForUserAction(reason: "refreshFromExternalStateChange")
        if !preferences.isSingleExternalModeEnabled {
            cancelAllTimers()
            pendingConfirmation = nil
        }
        reconcile()
    }

    /// Invoked when the user actively opens the menu bar dropdown so stale sleep flags or wedged panels self-heal immediately.
    public func reconcileOnUserInteraction() {
        guard !isTerminating, !isTransitioning else { return }
        if isAsleep || restoreFailureCount > timing.maxRestoreRetryCount {
            clearSleepBlockingForUserAction(reason: "menuWillOpen")
        }
        reconcile()
    }

    /// Must be invoked synchronously on clean app exit (`Quit` / logout) so built-in display is guaranteed online.
    public func handleAppWillTerminate() {
        isTerminating = true
        cancelAllTimers()
        pendingConfirmation = nil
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
            if !isAsleep {
                UnclamLogger.coordinator.notice("Screens entered sleep; suppressing display transactions")
            }
            isAsleep = true
            if systemWakePhase == .completed { systemWakePhase = .idle }
            cancelAllTimers()

        case .systemWillSleep:
            UnclamLogger.coordinator.notice("System entering sleep; suppressing display transactions")
            isAsleep = true
            prepareSystemWake()

        case .screensDidWake, .systemDidWake:
            let wasAsleep = isAsleep
            if event == .systemDidWake, systemWakePhase == .idle {
                // A screen wake may have already scheduled a normal disconnect.
                prepareSystemWake()
            }
            isAsleep = false
            if wasAsleep {
                restoreFailureCount = 0
            }
            if !recoveringSystemWake {
                beginScreenWakeGrace(preserveExistingRescueDeadline: !wasAsleep)
            }
            observeWake()
            reconcile()

        case .sessionLocked:
            if recoveringSystemWake {
                cancelPendingDisconnect()
            }

        case .sessionUnlocked:
            UnclamLogger.coordinator.notice("Session unlocked, checking displays immediately")
            isAsleep = false
            if recoveringSystemWake {
                // The console can appear active before the unlock notification. Count the
                // full interval from unlock and catch silent reconnections after a long lock.
                cancelPendingDisconnect()
                observeWake()
            }
            restoreFailureCount = 0
            cancelRestoreRetry()
            wakeOfflineRescueTimer?.cancel()
            wakeOfflineRescueTimer = nil
            wakeOfflineRescueDeadline = nil
            reconcile()

        case .displayTopologyChanged:
            reconcile(fromDisplayChange: true)

        case .clamshellStateChanged, .sessionBecameActive:
            reconcile()
        }
    }

    private func prepareSystemWake() {
        cancelAllTimers()
        // A confirmation for a previous configuration must never authorize a new one.
        if pendingConfirmation != nil {
            pendingConfirmation = nil
            preferences.isSingleExternalModeEnabled = false
        }
        systemWakePhase = preferences.isSingleExternalModeEnabled ? .protectingBuiltIn : .completed
    }

    private func clearSleepBlockingForUserAction(reason: String) {
        if isAsleep {
            UnclamLogger.coordinator.notice("Clearing sleep flag due to user action: \(reason, privacy: .public)")
        }
        isAsleep = false
        restoreFailureCount = 0
        cancelRestoreRetry()
    }

    private func observeWake() {
        wakeWindowDeadline = scheduler.now.addingTimeInterval(timing.wakeObservationWindow)
        scheduleNextWakePollIfNeeded()
    }

    private func beginScreenWakeGrace(preserveExistingRescueDeadline: Bool) {
        guard preferences.isSingleExternalModeEnabled, timing.screenWakeOfflineRescueDelay > 0 else { return }
        let topology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        guard !topology.isBuiltInOnline, !topology.hasAwakeExternalDisplay, !topology.isClamshellClosed else { return }
        if preserveExistingRescueDeadline, let deadline = wakeOfflineRescueDeadline, scheduler.now < deadline {
            return
        }
        wakeOfflineRescueDeadline = scheduler.now.addingTimeInterval(timing.screenWakeOfflineRescueDelay)
        wakeOfflineRescueTimer?.cancel()
        wakeOfflineRescueTimer = scheduler.schedule(after: timing.screenWakeOfflineRescueDelay) { [weak self] in
            guard let self else { return }
            self.wakeOfflineRescueTimer = nil
            self.wakeOfflineRescueDeadline = nil
            self.reconcile()
        }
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

    private func shouldRestore(_ topology: DisplayTopology, modeEnabled: Bool) -> Bool {
        guard !topology.isBuiltInOnline else { return false }
        if modeEnabled {
            return !topology.isClamshellClosed && (recoveringSystemWake || !topology.hasAwakeExternalDisplay)
        }
        return !(topology.isClamshellClosed && topology.hasOnlineExternalDisplay)
    }

    private func reconcile(fromDisplayChange: Bool = false) {
        // The backend pumps the run loop while waiting for WindowServer. Each transaction
        // samples fresh state on return, so nested notifications must not launch another one.
        guard !isTerminating, !isAsleep, !isTransitioning else { return }

        var topology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        // CoreGraphics may report sleep just before the workspace does. Allow time for
        // the sleep event to cancel recovery, but never delay an actual unplug or unlock.
        if fromDisplayChange, !recoveringSystemWake, snapshot.topology.hasAwakeExternalDisplay,
           topology.hasOnlineExternalDisplay, !topology.hasAwakeExternalDisplay,
           !topology.isBuiltInOnline, preferences.isSingleExternalModeEnabled {
            if displaySleepCheckTimer == nil {
                displaySleepCheckTimer = scheduler.schedule(after: timing.screenWakeOfflineRescueDelay) { [weak self] in
                    self?.reconcile()
                }
            }
            return
        }
        displaySleepCheckTimer?.cancel()
        displaySleepCheckTimer = nil

        if pendingConfirmation != nil && (topology.hasOnlineBuiltInSlot || !topology.hasAwakeExternalDisplay) {
            // The original configuration is gone. Do not dismiss the prompt and silently try again.
            preferences.isSingleExternalModeEnabled = false
        }
        var modeEnabled = preferences.isSingleExternalModeEnabled
        if !modeEnabled || !topology.hasAwakeExternalDisplay {
            cancelPendingDisconnect()
            pendingConfirmation = nil
        }

        if recoveringSystemWake, topology != snapshot.topology {
            cancelPendingDisconnect()
        }

        if shouldRestore(topology, modeEnabled: modeEnabled) {
            if modeEnabled, !recoveringSystemWake, let deadline = wakeOfflineRescueDeadline, scheduler.now < deadline {
                publish(isModeEnabled: true, status: .transitioning(.waitingForExternalWake), topology: topology)
                return
            }
            guard restoreRetryTimer == nil else { return }
            if restoreFailureCount > timing.maxRestoreRetryCount {
                // Ignore queued callbacks for the same failed configuration. A new topology,
                // wake, unlock or explicit user action can start a fresh recovery cycle.
                guard topology != snapshot.topology || modeEnabled != snapshot.isModeEnabled else { return }
                restoreFailureCount = 0
            }

            let error = performRestore(maxAttempts: timing.coordinatorRestoreMaxAttempts)
            guard !isTerminating, !isAsleep else { return }
            topology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
            modeEnabled = preferences.isSingleExternalModeEnabled
            if shouldRestore(topology, modeEnabled: modeEnabled) {
                let failure = error ?? DisplayOperationError.restoreVerificationFailed(
                    id: topology.effectiveBuiltInID ?? SkyLightAdapter.emergencyFallbackBuiltInID
                )
                scheduleRestoreRetryIfNeeded()
                publish(isModeEnabled: modeEnabled, status: .error(failure.localizedDescription), topology: topology)
                return
            }
        }

        cancelRestoreRetry()
        restoreFailureCount = 0
        let externalCount = topology.onlineExternalDisplays.count
        guard modeEnabled else {
            if recoveringSystemWake { systemWakePhase = .completed }
            requestedFirstDisconnect = false
            publish(isModeEnabled: false, status: .pausedDualScreen(externalCount: externalCount), topology: topology)
            return
        }
        guard topology.hasAwakeExternalDisplay else {
            let status: CoordinatorStatus = topology.hasOnlineExternalDisplay
                ? .transitioning(.waitingForExternalSignal) : .standbyNoExternal
            publish(isModeEnabled: true, status: status, topology: topology)
            return
        }

        wakeOfflineRescueTimer?.cancel()
        wakeOfflineRescueTimer = nil
        wakeOfflineRescueDeadline = nil
        if !topology.hasOnlineBuiltInSlot {
            cancelPendingDisconnect()
            publishExternalOnly(topology)
            return
        }

        if recoveringSystemWake {
            // WindowServer can list the internal panel as active before it powers on.
            guard !topology.isClamshellClosed, topology.builtInDisplay?.isAsleep == false else {
                cancelPendingDisconnect()
                publish(isModeEnabled: true, status: .transitioning(.waitingForBuiltInWake), topology: topology)
                return
            }
            guard eventMonitor.isSessionUnlocked else {
                cancelPendingDisconnect()
                publish(isModeEnabled: true, status: .transitioning(.waitingForUnlock), topology: topology)
                return
            }
        }
        guard disconnectVerificationTimer == nil else { return }
        if pendingDisconnectTimer == nil {
            let delay = recoveringSystemWake
                ? max(timing.systemWakeStabilizeDelay, timing.externalStabilizeDelay)
                : timing.externalStabilizeDelay
            pendingDisconnectTimer = scheduler.schedule(after: delay) { [weak self] in
                guard let self else { return }
                self.pendingDisconnectTimer = nil
                self.executeScheduledDisconnect()
            }
        }
        publish(isModeEnabled: true, status: .transitioning(.stabilizingBeforeDisconnect), topology: topology)
    }

    private func cancelPendingDisconnect() {
        pendingDisconnectTimer?.cancel()
        pendingDisconnectTimer = nil
        disconnectVerificationTimer?.cancel()
        disconnectVerificationTimer = nil
    }

    private func executeScheduledDisconnect() {
        guard !isTerminating, !isAsleep, !isTransitioning, preferences.isSingleExternalModeEnabled else {
            reconcile()
            return
        }
        let current = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        // A monitor can swap IDs or modes without another callback, or the session can relock.
        guard current.canSafelyDisconnectBuiltIn,
              !recoveringSystemWake || (current == snapshot.topology && eventMonitor.isSessionUnlocked) else {
            reconcile()
            return
        }
        if recoveringSystemWake {
            systemWakePhase = .completed
            UnclamLogger.coordinator.notice("Displays stable after system wake and unlock, requesting external-only mode")
        }
        requestedFirstDisconnect = !preferences.hasConfirmedFirstDisconnect
        let error = performDisconnect()
        verifyDisconnect(error: error, allowDelay: true)
    }

    private func verifyDisconnect(error: Error?, allowDelay: Bool) {
        guard !isTerminating, !isAsleep else { return }
        let topology = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
        // Unplugging during the transaction can leave both displays offline, even on an API error.
        guard preferences.isSingleExternalModeEnabled, topology.hasAwakeExternalDisplay else {
            reconcile()
            return
        }

        if topology.hasOnlineBuiltInSlot {
            if error == nil && allowDelay {
                // WindowServer may acknowledge the change before publishing the new topology.
                disconnectVerificationTimer = scheduler.schedule(after: 0.25) { [weak self] in
                    guard let self else { return }
                    self.disconnectVerificationTimer = nil
                    self.verifyDisconnect(error: nil, allowDelay: false)
                }
            } else {
                let failure = error ?? DisplayOperationError.disconnectVerificationFailed
                publish(isModeEnabled: true, status: .error(failure.localizedDescription), topology: topology)
            }
            return
        }

        publishExternalOnly(topology)
    }

    private func publishExternalOnly(_ topology: DisplayTopology) {
        if pendingConfirmation != nil {
            publish(isModeEnabled: true, status: .awaitingConfirmation, topology: topology)
            return
        }
        guard requestedFirstDisconnect, !preferences.hasConfirmedFirstDisconnect,
              let presenter = firstDisconnectConfirmPresenter else {
            publish(
                isModeEnabled: true,
                status: .activeSingleExternal(externalCount: topology.onlineExternalDisplays.count),
                topology: topology
            )
            return
        }

        // The UI also counts down, but a lost or dismissed panel must not disable rollback.
        let token = UUID()
        let timeout = scheduler.schedule(after: TimeInterval(Self.firstDisconnectConfirmationSeconds)) { [weak self] in
            self?.resolveConfirmation(token: token, confirmed: false)
        }
        pendingConfirmation = (token, timeout)
        publish(isModeEnabled: true, status: .awaitingConfirmation, topology: topology)
        presenter { [weak self] confirmed in
            self?.resolveConfirmation(token: token, confirmed: confirmed)
        }
    }

    private func resolveConfirmation(token: UUID, confirmed: Bool) {
        guard pendingConfirmation?.token == token else { return }
        pendingConfirmation = nil
        requestedFirstDisconnect = false
        if confirmed, !isAsleep, preferences.isSingleExternalModeEnabled {
            let current = hardware.captureTopology(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
            if current.hasAwakeExternalDisplay && !current.hasOnlineBuiltInSlot {
                preferences.hasConfirmedFirstDisconnect = true
                reconcile()
                return
            }
        }
        preferences.isSingleExternalModeEnabled = false
        reconcile()
    }

    private func performDisconnect() -> Error? {
        isTransitioning = true
        defer { isTransitioning = false }
        do {
            _ = try hardware.disconnectBuiltIn(cachedBuiltInID: preferences.lastKnownBuiltInDisplayID)
            return nil
        } catch {
            return error
        }
    }

    private func performRestore(maxAttempts: Int) -> Error? {
        isTransitioning = true
        defer { isTransitioning = false }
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

    private func scheduleRestoreRetryIfNeeded() {
        guard !isTerminating, !isAsleep else { return }
        guard restoreRetryTimer == nil else { return }
        restoreFailureCount += 1
        guard restoreFailureCount <= timing.maxRestoreRetryCount else {
            UnclamLogger.coordinator.error(
                "Exhausted \(self.timing.maxRestoreRetryCount, privacy: .public) automatic built-in restore retries"
            )
            return
        }
        let attempt = restoreFailureCount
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
        cancelPendingDisconnect()
        displaySleepCheckTimer?.cancel()
        displaySleepCheckTimer = nil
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
