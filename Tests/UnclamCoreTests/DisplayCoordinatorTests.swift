import Foundation
import Testing
@testable import UnclamCore

@MainActor
final class ManualTestScheduler: TimerScheduling {
    final class ScheduledEntry: CancellableTimer {
        let id = UUID()
        let fireDate: Date
        var isCancelled = false
        let action: @MainActor () -> Void

        init(fireDate: Date, action: @escaping @MainActor () -> Void) {
            self.fireDate = fireDate
            self.action = action
        }

        func cancel() {
            isCancelled = true
        }
    }

    var now: Date = Date(timeIntervalSince1970: 1_000_000)
    private var entries: [ScheduledEntry] = []

    @discardableResult
    func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> CancellableTimer {
        let entry = ScheduledEntry(fireDate: now.addingTimeInterval(max(0, delay)), action: action)
        entries.append(entry)
        return entry
    }

    func advance(by seconds: TimeInterval) {
        let target = now.addingTimeInterval(seconds)
        while true {
            entries.removeAll(where: \.isCancelled)
            guard let next = entries
                .filter({ !$0.isCancelled && $0.fireDate <= target })
                .min(by: { $0.fireDate < $1.fireDate }) else {
                break
            }
            now = next.fireDate
            next.isCancelled = true
            entries.removeAll { $0.id == next.id }
            next.action()
        }
        now = target
    }
}

@MainActor
final class MockEventMonitor: SystemEventMonitoring {
    private var handler: (@MainActor (SystemEvent) -> Void)?
    private(set) var isRunning = false

    func start(handler: @escaping @MainActor (SystemEvent) -> Void) {
        self.handler = handler
        self.isRunning = true
    }

    func stop() {
        self.handler = nil
        self.isRunning = false
    }

    func emit(_ event: SystemEvent) {
        handler?(event)
    }
}

private func makeIsolatedPrefs(confirmedFirst: Bool = true) -> PreferencesStore {
    let suite = "com.unclam.coordtests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let store = PreferencesStore(defaults: defaults)
    store.hasConfirmedFirstDisconnect = confirmedFirst
    store.lastKnownBuiltInDisplayID = 1
    return store
}

private func builtInDescriptor(online: Bool) -> DisplayDescriptor {
    DisplayDescriptor(
        id: 1,
        isBuiltIn: true,
        isOnline: online,
        isActive: online,
        isAsleep: false,
        vendorID: 0x610,
        modelID: 0xa061,
        width: 1920,
        height: 1200
    )
}

private func externalDescriptor(id: UInt32 = 2, online: Bool = true, asleep: Bool = false) -> DisplayDescriptor {
    DisplayDescriptor(
        id: id,
        isBuiltIn: false,
        isOnline: online,
        isActive: online,
        isAsleep: asleep,
        vendorID: 0x5e3,
        modelID: 0x2790,
        width: 1920,
        height: 1080
    )
}

private func unknPlaceholderDescriptor(id: UInt32 = 53) -> DisplayDescriptor {
    DisplayDescriptor(
        id: id,
        isBuiltIn: false,
        isOnline: true,
        isActive: true,
        isAsleep: false,
        isVirtualDevice: true,
        vendorID: DisplayDescriptor.unknownVendorID,
        modelID: 0x717
    )
}

private func edidCloningSleepVirtualDescriptor(id: UInt32 = 68) -> DisplayDescriptor {
    DisplayDescriptor(
        id: id,
        isBuiltIn: false,
        isOnline: true,
        isActive: true,
        isAsleep: false,
        isVirtualDevice: true,
        vendorID: 0x5e3,
        modelID: 0x2790,
        width: 1920,
        height: 1080
    )
}

@Suite("DisplayCoordinator Phase B State Machine")
@MainActor
struct DisplayCoordinatorTests {
    @Test("Boot self-heal immediately restores offline built-in screen when no external display is connected")
    func bootSelfHealRestoresBuiltIn() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: false), unknPlaceholderDescriptor()],
            onlineIDs: [53],
            skyLightIDs: [53]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()

        #expect(backend.calls.count == 1)
        #expect(backend.calls[0].id == 1 && backend.calls[0].enabled == true)
        #expect(coordinator.snapshot.status == .standbyNoExternal)
        #expect(coordinator.snapshot.topology.isBuiltInOnline)
    }

    @Test("Stabilize debounce cancels disconnect on transient dock flicker and disconnects once stable for 0.8s")
    func stabilizeDebounceAndBounceCancellation() {
        let backend = MockDisplayBackend(descriptors: [builtInDescriptor(online: true), externalDescriptor(online: true)])
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()
        #expect(backend.calls.isEmpty) // Waiting 0.8s debounce

        // Simulate USB-C dock dropping signal at t = +0.4s before stabilizing
        scheduler.advance(by: 0.4)
        backend.descriptorsByID[2] = externalDescriptor(online: false)
        backend.onlineIDs = [1]
        monitor.emit(.displayTopologyChanged)

        scheduler.advance(by: 1.0)
        #expect(backend.calls.isEmpty)
        #expect(coordinator.snapshot.status == .standbyNoExternal)

        // Now external monitor reconnects and stays stable for 0.8s
        backend.descriptorsByID[2] = externalDescriptor(online: true)
        backend.onlineIDs = [1, 2]
        monitor.emit(.displayTopologyChanged)

        scheduler.advance(by: 0.79)
        #expect(backend.calls.isEmpty)
        scheduler.advance(by: 0.02)
        #expect(backend.calls.count == 1)
        #expect(backend.calls[0].id == 1 && backend.calls[0].enabled == false)
        #expect(coordinator.snapshot.status == .activeSingleExternal(externalCount: 1))
    }

    @Test("Zero-delay immediate restore when external monitor powers off into 'unkn' placeholder while awake")
    func immediateRestoreOnExternalPowerOff() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: false), externalDescriptor(online: true)],
            onlineIDs: [2],
            skyLightIDs: [1, 2]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()
        #expect(coordinator.snapshot.status == .activeSingleExternal(externalCount: 1))

        // External monitor turns off -> WindowServer replaces id=2 with 'unkn' id=53 and hides id=1
        backend.descriptorsByID[2] = externalDescriptor(online: false)
        backend.descriptorsByID[53] = unknPlaceholderDescriptor(id: 53)
        backend.onlineIDs = [53]
        backend.skyLightIDs = [53]
        monitor.emit(.displayTopologyChanged)

        // Restored synchronously at t = +0.0s without advancing scheduler!
        #expect(backend.calls.count == 1)
        #expect(backend.calls[0].id == 1 && backend.calls[0].enabled == true)
        #expect(coordinator.snapshot.status == .standbyNoExternal)
        #expect(coordinator.snapshot.topology.isBuiltInOnline)
    }

    @Test("Suppresses transitions during sleep and re-disconnects after slow external monitor handshakes on wake")
    func sleepSuppressionAndSlowWakeReconnect() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: false), externalDescriptor(online: true)],
            onlineIDs: [2],
            skyLightIDs: [1, 2]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()

        // Screens go to sleep, and DP monitor drops HPD 1s later while asleep -> MUST NOT wake Mac!
        monitor.emit(.screensDidSleep)
        backend.descriptorsByID[2] = externalDescriptor(online: false)
        backend.onlineIDs = []
        monitor.emit(.displayTopologyChanged)
        scheduler.advance(by: 10.0)
        #expect(backend.calls.isEmpty)

        // Mac wakes up: macOS turns built-in back ON immediately, external monitor still handshaking
        backend.descriptorsByID[1] = builtInDescriptor(online: true)
        backend.onlineIDs = [1]
        monitor.emit(.screensDidWake)
        #expect(backend.calls.isEmpty)

        // External monitor finishes DP handshake 1.8s after wake (caught via wake poll or callback)
        scheduler.advance(by: 1.8)
        backend.descriptorsByID[2] = externalDescriptor(online: true)
        backend.onlineIDs = [1, 2]
        // Even without an explicit CG callback, wake poll at +2.0s detects external monitor and schedules 0.8s disconnect
        scheduler.advance(by: 1.1)

        #expect(backend.calls.count == 1)
        #expect(backend.calls[0].id == 1 && backend.calls[0].enabled == false)
        #expect(coordinator.snapshot.status == .activeSingleExternal(externalCount: 1))
    }

    @Test("Rescues built-in display after 1.8s grace if external cable was unplugged while Mac was asleep")
    func wakeRescueWhenUnpluggedDuringSleep() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: false), externalDescriptor(online: true)],
            onlineIDs: [2],
            skyLightIDs: [1, 2]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()
        #expect(coordinator.snapshot.status == .activeSingleExternal(externalCount: 1))

        // Mac goes to sleep, then user unplugs external cable while asleep
        monitor.emit(.systemWillSleep)
        backend.descriptorsByID[2] = externalDescriptor(online: false)
        backend.onlineIDs = []

        // Wake up with built-in STILL offline and 0 external monitors connected
        monitor.emit(.systemDidWake)
        // Within first 1.5s grace, waits quietly for slow dock
        scheduler.advance(by: 1.5)
        #expect(backend.calls.isEmpty)

        // At 1.8s grace expiration, rescues built-in display automatically
        scheduler.advance(by: 0.4)
        #expect(backend.calls.count == 1)
        #expect(backend.calls[0].id == 1 && backend.calls[0].enabled == true)
        #expect(coordinator.snapshot.status == .standbyNoExternal)
    }

    @Test("Emergency restore pauses master switch and keeps built-in display online")
    func emergencyRestorePausesAndRestores() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: false), externalDescriptor(online: true)],
            onlineIDs: [2],
            skyLightIDs: [1, 2]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()

        coordinator.triggerEmergencyRestore()
        #expect(!prefs.isSingleExternalModeEnabled)
        #expect(coordinator.snapshot.status == .pausedDualScreen(externalCount: 1))
        #expect(coordinator.snapshot.topology.isBuiltInOnline)

        // Subsequent events must NOT re-disconnect while paused
        monitor.emit(.displayTopologyChanged)
        scheduler.advance(by: 5.0)
        #expect(coordinator.snapshot.topology.isBuiltInOnline)
    }

    @Test("First-disconnect 15s confirmation rolls back on timeout and persists once confirmed")
    func firstDisconnectConfirmationRollbackAndConfirm() {
        let backend = MockDisplayBackend(descriptors: [builtInDescriptor(online: true), externalDescriptor(online: true)])
        let prefs = makeIsolatedPrefs(confirmedFirst: false)
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        var capturedReply: (@MainActor (Bool) -> Void)?
        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler,
            firstDisconnectConfirmPresenter: { reply in
                capturedReply = reply
            }
        )
        coordinator.start()
        scheduler.advance(by: 0.85)
        #expect(coordinator.snapshot.status == .awaitingConfirmation)
        #expect(!coordinator.snapshot.topology.isBuiltInOnline)

        // Simulate 15s timeout expiring (confirmed == false) -> must rollback built-in AND pause mode
        capturedReply?(false)
        #expect(!prefs.isSingleExternalModeEnabled)
        #expect(!prefs.hasConfirmedFirstDisconnect)
        #expect(coordinator.snapshot.topology.isBuiltInOnline)
        #expect(coordinator.snapshot.status == .pausedDualScreen(externalCount: 1))

        // User re-enables mode and clicks Keep (confirmed == true)
        capturedReply = nil
        coordinator.setSingleExternalModeEnabled(true)
        scheduler.advance(by: 0.85)
        #expect(coordinator.snapshot.status == .awaitingConfirmation)
        capturedReply?(true)
        #expect(prefs.hasConfirmedFirstDisconnect)
        #expect(coordinator.snapshot.status == .activeSingleExternal(externalCount: 1))
    }

    @Test("App termination synchronously restores built-in display before exit")
    func appWillTerminateRestoresBuiltIn() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: false), externalDescriptor(online: true)],
            onlineIDs: [2],
            skyLightIDs: [1, 2]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()
        coordinator.handleAppWillTerminate()

        #expect(backend.calls.count == 1)
        #expect(backend.calls[0].id == 1 && backend.calls[0].enabled == true)
        #expect(!monitor.isRunning)
    }

    @Test("Publishes typed TransitionReason states without hardcoded localized strings")
    func typedTransitionReasons() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: true), externalDescriptor(online: true, asleep: true)],
            onlineIDs: [1, 2],
            skyLightIDs: [1, 2]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()
        #expect(coordinator.snapshot.status == .transitioning(.waitingForExternalSignal))

        backend.descriptorsByID[2] = externalDescriptor(online: true, asleep: false)
        monitor.emit(.displayTopologyChanged)
        #expect(coordinator.snapshot.status == .transitioning(.stabilizingBeforeDisconnect))

        scheduler.advance(by: 0.85)
        #expect(coordinator.snapshot.status == .activeSingleExternal(externalCount: 1))

        // Sleep + unplug + wake triggers waitingForExternalWake during 2.5s grace window
        monitor.emit(.systemWillSleep)
        backend.descriptorsByID[2] = externalDescriptor(online: false)
        backend.onlineIDs = []
        monitor.emit(.systemDidWake)
        #expect(coordinator.snapshot.status == .transitioning(.waitingForExternalWake))
    }

    @Test("External state refresh syncs paused preference and cancels pending stabilize timer")
    func externalStateRefreshCancelsPendingDisconnect() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: true), externalDescriptor(online: true)],
            onlineIDs: [1, 2],
            skyLightIDs: [1, 2]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()
        #expect(coordinator.snapshot.status == .transitioning(.stabilizingBeforeDisconnect))

        // Simulate `Unclam --restore` flipping persisted switch while built-in is already online
        prefs.isSingleExternalModeEnabled = false
        coordinator.refreshFromExternalStateChange()

        #expect(!coordinator.snapshot.isModeEnabled)
        #expect(coordinator.snapshot.status == .pausedDualScreen(externalCount: 1))

        // Previously scheduled stabilize timer must stay cancelled
        scheduler.advance(by: 2.0)
        #expect(backend.calls.isEmpty)
        #expect(coordinator.snapshot.topology.isBuiltInOnline)
    }

    @Test("Regression #1: Lock-screen display sleep + unplug with no topology callback retries across lock and rescues immediately on unlock")
    func lockScreenUnplugWithoutReconfigRetriesAndRescuesOnUnlock() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: false), externalDescriptor(online: true)],
            onlineIDs: [2],
            skyLightIDs: [1, 2]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()
        #expect(coordinator.snapshot.status == .activeSingleExternal(externalCount: 1))

        // 1. Lock screen puts displays to sleep and switches WindowServer to 'unkn' virtual display 56
        monitor.emit(.screensDidSleep)
        backend.descriptorsByID[2] = externalDescriptor(online: false)
        backend.descriptorsByID[56] = unknPlaceholderDescriptor(id: 56)
        backend.onlineIDs = [56]
        backend.skyLightIDs = [56]
        monitor.emit(.displayTopologyChanged)
        #expect(backend.calls.isEmpty)

        // 2. User unplugs cables while asleep, then presses Touch ID -> screensDidWake fires WITHOUT displayTopologyChanged,
        // and WindowServer ignores config changes while lock screen shield is active
        backend.ignoreEnableMutations = true
        monitor.emit(.screensDidWake)
        // Duplicate wake signal from second source must NOT push rescue deadline further out
        scheduler.advance(by: 0.2)
        monitor.emit(.screensDidWake)

        scheduler.advance(by: 0.55)
        #expect(backend.calls.isEmpty) // At +0.75s, still inside 0.8s screen-wake grace

        // At +0.85s, first rescue attempt runs (2 attempts) and fails verification -> enters error + schedules retry
        scheduler.advance(by: 0.1)
        #expect(backend.calls.count == 2)
        if case .error = coordinator.snapshot.status {
            // Expected transient error while locked
        } else {
            Issue.record("Expected .error status while lock screen blocks restore, got \(coordinator.snapshot.status)")
        }

        // 3. Touch ID unlocks session 0.3s later -> immediately retries at 0ms delay and lights built-in screen!
        scheduler.advance(by: 0.3)
        backend.ignoreEnableMutations = false
        monitor.emit(.sessionUnlocked)

        #expect(coordinator.snapshot.topology.isBuiltInOnline)
        #expect(coordinator.snapshot.status == .standbyNoExternal)
    }

    @Test("Regression #2: Paused dual-screen mode un-wedges online-but-inactive built-in panel on open lid while respecting closed clamshell")
    func pausedModeUnwedgesOnlineInactiveBuiltInAndRespectsClamshell() {
        let wedgedBuiltIn = DisplayDescriptor(
            id: 1,
            isBuiltIn: true,
            isOnline: true,
            isActive: false,
            isAsleep: false,
            vendorID: 0x610,
            modelID: 0xa061,
            width: 1512,
            height: 982
        )
        let backend = MockDisplayBackend(
            descriptors: [wedgedBuiltIn, externalDescriptor(online: true)],
            onlineIDs: [1, 2],
            skyLightIDs: [1, 2]
        )
        backend.requiresOffBeforeOnForWedgedDisplay = true
        let prefs = makeIsolatedPrefs()
        prefs.isSingleExternalModeEnabled = false

        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        // Case A: Physical lid is genuinely closed -> must NOT force-enable closed internal screen
        backend.clamshellClosed = true
        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()
        #expect(backend.calls.isEmpty)
        #expect(!coordinator.snapshot.topology.isBuiltInOnline)
        #expect(coordinator.snapshot.status == .pausedDualScreen(externalCount: 1))

        // Case B: User opens lid (or wakes with open lid) -> immediately un-wedges via off->on cycle!
        backend.clamshellClosed = false
        monitor.emit(.clamshellStateChanged)

        #expect(coordinator.snapshot.topology.isBuiltInOnline)
        #expect(coordinator.snapshot.status == .pausedDualScreen(externalCount: 1))
        #expect(backend.calls.map(\.enabled) == [true, false, true])
    }

    @Test("Manual toggle and user interaction clear stale sleep state instead of deadlocking")
    func userActionClearsStaleSleepFlag() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: false), externalDescriptor(online: true)],
            onlineIDs: [2],
            skyLightIDs: [1, 2]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()

        // Simulate screensDidSleep with missed wake notification
        monitor.emit(.screensDidSleep)

        // User manually pauses single-external mode from menu bar -> must NOT be blocked by stale sleep flag!
        coordinator.setSingleExternalModeEnabled(false)
        #expect(coordinator.snapshot.topology.isBuiltInOnline)
        #expect(coordinator.snapshot.status == .pausedDualScreen(externalCount: 1))
    }

    @Test("Regression #3: Display sleep swaps in EDID-cloning VirtualDisplay + external power off rescues built-in on Touch ID unlock or 0.8s wake")
    func edidCloningSleepVirtualDisplayPowerOffRescuesBuiltIn() {
        let backend = MockDisplayBackend(
            descriptors: [builtInDescriptor(online: false), externalDescriptor(online: true)],
            onlineIDs: [2],
            skyLightIDs: [1, 2]
        )
        let prefs = makeIsolatedPrefs()
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)
        let monitor = MockEventMonitor()
        let scheduler = ManualTestScheduler()

        let coordinator = DisplayCoordinator(
            hardware: adapter,
            preferences: prefs,
            eventMonitor: monitor,
            scheduler: scheduler
        )
        coordinator.start()
        #expect(coordinator.snapshot.status == .activeSingleExternal(externalCount: 1))

        // 1. User locks screen -> displays sleep; WindowServer swaps physical id=2 for VirtualDisplay id=68
        //    carrying id=2's real vendor (0x5e3) and model (0x2790) with kCGDisplayIsVirtualDevice = 1.
        monitor.emit(.screensDidSleep)
        backend.descriptorsByID[2] = externalDescriptor(online: false)
        backend.descriptorsByID[68] = edidCloningSleepVirtualDescriptor(id: 68)
        backend.onlineIDs = [68]
        backend.skyLightIDs = [68]
        monitor.emit(.displayTopologyChanged)
        scheduler.advance(by: 4.3)
        #expect(backend.calls.isEmpty) // Must not wake displays during sleep

        // 2. User powers off external monitor while asleep, then touches Touch ID:
        //    WindowServer wakes with VirtualDisplay 68 STILL active and emits NO displayTopologyChanged.
        monitor.emit(.screensDidWake)
        #expect(coordinator.snapshot.status == .transitioning(.waitingForExternalWake))
        #expect(backend.calls.isEmpty)

        // 3a. Touch ID matches 0.38s later -> sessionUnlocked clears grace timer and restores built-in id=1 immediately!
        scheduler.advance(by: 0.38)
        monitor.emit(.sessionUnlocked)
        #expect(backend.calls.count == 1)
        #expect(backend.calls[0].id == 1 && backend.calls[0].enabled == true)
        #expect(coordinator.snapshot.topology.isBuiltInOnline)
        #expect(coordinator.snapshot.status == .standbyNoExternal)

        // 3b. Verify lock-screen-only wake (e.g. keypress without Touch ID unlock) also rescues after 0.8s grace:
        backend.descriptorsByID[1] = builtInDescriptor(online: false)
        backend.onlineIDs = [68]
        backend.skyLightIDs = [68]
        monitor.emit(.screensDidSleep)
        monitor.emit(.screensDidWake)
        #expect(backend.calls.count == 1)
        scheduler.advance(by: 0.85)
        #expect(backend.calls.count == 2)
        #expect(backend.calls[1].id == 1 && backend.calls[1].enabled == true)
        #expect(coordinator.snapshot.topology.isBuiltInOnline)
        #expect(coordinator.snapshot.status == .standbyNoExternal)
    }
}
