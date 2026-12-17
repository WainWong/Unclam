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
    var isSessionUnlocked = false

    func start(handler: @escaping @MainActor (SystemEvent) -> Void) {
        self.handler = handler
        self.isRunning = true
    }

    func stop() {
        self.handler = nil
        self.isRunning = false
    }

    func emit(_ event: SystemEvent) {
        if event == .sessionLocked { isSessionUnlocked = false }
        if event == .sessionUnlocked { isSessionUnlocked = true }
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

private func builtInDescriptor(online: Bool, asleep: Bool = false) -> DisplayDescriptor {
    DisplayDescriptor(
        id: 1,
        isBuiltIn: true,
        isOnline: online,
        isActive: online,
        isAsleep: asleep,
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

@MainActor
private final class DisplayFixture {
    let backend: MockDisplayBackend
    let prefs: PreferencesStore
    let monitor = MockEventMonitor()
    let scheduler = ManualTestScheduler()
    var replies: [@MainActor (Bool) -> Void] = []
    let timing: CoordinatorTimingConfig
    lazy var coordinator = DisplayCoordinator(
        hardware: SkyLightAdapter(backend: backend, preferences: prefs),
        preferences: prefs,
        eventMonitor: monitor,
        scheduler: scheduler,
        timing: timing,
        firstDisconnectConfirmPresenter: { [weak self] reply in self?.replies.append(reply) }
    )

    init(builtInOnline: Bool = true, confirmed: Bool = true, timing: CoordinatorTimingConfig = .init()) {
        backend = MockDisplayBackend(descriptors: [builtInDescriptor(online: builtInOnline), externalDescriptor()])
        prefs = makeIsolatedPrefs(confirmedFirst: confirmed)
        self.timing = timing
    }
}

@Suite("DisplayCoordinator Phase B State Machine")
@MainActor
struct DisplayCoordinatorTests {
    @Test("Unplugging during the disconnect transaction restores immediately even without a later callback",
          arguments: [true, false])
    func unplugDuringDisconnect(reportsSuccess: Bool) {
        let fixture = DisplayFixture(confirmed: false)
        let backend = fixture.backend
        if !reportsSuccess {
            backend.queuedResults = [.failure(.configurationFailed(step: "complete", code: 1014))]
        }
        backend.onSetDisplayEnabled = { [weak backend] enabled in
            guard !enabled else { return }
            backend?.descriptorsByID[1] = builtInDescriptor(online: false)
            backend?.descriptorsByID[2] = externalDescriptor(online: false)
            backend?.onlineIDs = []
        }
        fixture.coordinator.start()
        fixture.scheduler.advance(by: 0.81)

        #expect(backend.calls.map(\.enabled) == [false, true])
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
        #expect(fixture.coordinator.snapshot.status == .standbyNoExternal)
        #expect(fixture.replies.isEmpty)
    }

    @Test("A successful API return with no display change cannot consume first confirmation")
    func ignoredDisconnectDoesNotClaimSuccess() {
        let fixture = DisplayFixture(confirmed: false)
        fixture.backend.ignoreEnableMutations = true
        fixture.coordinator.start()
        fixture.scheduler.advance(by: 3)
        #expect(fixture.replies.isEmpty)
        #expect(fixture.backend.calls.map(\.enabled) == [false])
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
        guard case .error = fixture.coordinator.snapshot.status else {
            Issue.record("Expected an unverified disconnect to report an error")
            return
        }
    }

    @Test("Delayed WindowServer changes still require confirmation, even after verification times out",
          arguments: [0.15, 0.5])
    func delayedDisconnectNeedsConfirmation(delay: TimeInterval) {
        let fixture = DisplayFixture(confirmed: false)
        fixture.backend.ignoreEnableMutations = true
        fixture.coordinator.start()
        fixture.scheduler.advance(by: 0.8 + delay)
        #expect(fixture.replies.isEmpty)
        fixture.backend.ignoreEnableMutations = false
        fixture.backend.descriptorsByID[1] = builtInDescriptor(online: false)
        fixture.backend.onlineIDs = [2]
        fixture.monitor.emit(.displayTopologyChanged)
        fixture.scheduler.advance(by: 0.3)
        #expect(fixture.replies.count == 1)
        #expect(fixture.coordinator.snapshot.status == .awaitingConfirmation)
        fixture.scheduler.advance(by: 15)
        #expect(!fixture.prefs.isSingleExternalModeEnabled)
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
    }

    @Test("A user pausing during delayed verification cancels the disconnect and pending prompt")
    func pauseDuringVerification() {
        let fixture = DisplayFixture(confirmed: false)
        fixture.backend.ignoreEnableMutations = true
        fixture.coordinator.start()
        fixture.scheduler.advance(by: 0.81)
        fixture.coordinator.setSingleExternalModeEnabled(false)
        fixture.backend.ignoreEnableMutations = false
        fixture.backend.descriptorsByID[1] = builtInDescriptor(online: false)
        fixture.monitor.emit(.displayTopologyChanged)
        fixture.scheduler.advance(by: 2)
        #expect(fixture.replies.isEmpty)
        #expect(fixture.coordinator.snapshot.status == .pausedDualScreen(externalCount: 1))
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
    }

    @Test("An online but sleeping external must wake during grace or the built-in is rescued",
          arguments: [true, false])
    func sleepingExternalOnWake(recovers: Bool) {
        let fixture = DisplayFixture(builtInOnline: false)
        fixture.coordinator.start()
        fixture.monitor.emit(.screensDidSleep)
        fixture.backend.descriptorsByID[2] = externalDescriptor(asleep: true)
        fixture.monitor.emit(.displayTopologyChanged)
        fixture.scheduler.advance(by: 3)
        fixture.monitor.emit(.screensDidWake)
        #expect(fixture.coordinator.snapshot.status == .transitioning(.waitingForExternalWake))
        fixture.scheduler.advance(by: 0.7)
        #expect(fixture.backend.calls.isEmpty)
        if recovers {
            fixture.backend.descriptorsByID[2] = externalDescriptor()
        }
        fixture.scheduler.advance(by: 0.2)
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline == !recovers)
        #expect(fixture.backend.calls.count == (recovers ? 0 : 1))
        if recovers {
            #expect(fixture.coordinator.snapshot.status == .activeSingleExternal(externalCount: 1))
        } else {
            #expect(fixture.coordinator.snapshot.status == .transitioning(.waitingForExternalSignal))
        }
    }

    @Test("Re-entrant topology events during a failed restore cannot bypass backoff or the retry limit")
    func restoreCallbacksRespectRetryLimit() {
        let timing = CoordinatorTimingConfig(maxRestoreRetryCount: 2, coordinatorRestoreMaxAttempts: 1)
        let fixture = DisplayFixture(builtInOnline: false, timing: timing)
        let backend = fixture.backend
        backend.descriptorsByID[2] = externalDescriptor(online: false)
        backend.ignoreEnableMutations = true
        backend.onWait = { [weak backend, weak monitor = fixture.monitor] in
            // Bound the callback even if the coordinator regresses to unbounded recursion.
            if let backend, backend.calls.count < 8 {
                monitor?.emit(.displayTopologyChanged)
            }
        }
        fixture.coordinator.start()
        fixture.scheduler.advance(by: 0.99)
        #expect(backend.calls.count == 1)
        fixture.scheduler.advance(by: 1)
        #expect(backend.calls.count == 2)
        fixture.scheduler.advance(by: 10)
        // Some callbacks arrive later on the main queue, after the final retry returns.
        fixture.monitor.emit(.displayTopologyChanged)
        fixture.monitor.emit(.displayTopologyChanged)
        #expect(backend.calls.count == 3)
        backend.ignoreEnableMutations = false
        fixture.monitor.emit(.sessionUnlocked)
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
    }

    @Test("A sleeping display reported before the system sleep notification does not wake the panel",
          arguments: [true, false])
    func displaySleepEventOrder(systemSleeps: Bool) {
        let fixture = DisplayFixture(builtInOnline: false)
        fixture.coordinator.start()
        fixture.backend.descriptorsByID[2] = externalDescriptor(asleep: true)
        fixture.monitor.emit(.displayTopologyChanged)
        fixture.scheduler.advance(by: 0.1)
        #expect(fixture.backend.calls.isEmpty)
        if systemSleeps {
            fixture.monitor.emit(.screensDidSleep)
        }
        fixture.scheduler.advance(by: 1)
        #expect(fixture.backend.calls.count == (systemSleeps ? 0 : 1))
    }

    @Test("If the panel returns during confirmation, pause and ignore a late Keep")
    func panelReturnsDuringConfirmation() throws {
        let fixture = DisplayFixture(confirmed: false)
        fixture.coordinator.start()
        fixture.scheduler.advance(by: 0.81)
        let reply = try #require(fixture.replies.first)
        fixture.backend.descriptorsByID[1] = builtInDescriptor(online: true)
        fixture.monitor.emit(.displayTopologyChanged)
        fixture.backend.descriptorsByID[1] = builtInDescriptor(online: false)
        fixture.monitor.emit(.displayTopologyChanged)
        reply(true)
        fixture.scheduler.advance(by: 16)
        #expect(!fixture.prefs.hasConfirmedFirstDisconnect)
        #expect(!fixture.prefs.isSingleExternalModeEnabled)
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
    }

    @Test("First confirmation timeout during sleep cannot wake a display")
    func confirmationDuringSleep() throws {
        let fixture = DisplayFixture(confirmed: false)
        fixture.coordinator.start()
        fixture.scheduler.advance(by: 0.81)
        let reply = try #require(fixture.replies.first)
        fixture.monitor.emit(.systemWillSleep)
        reply(false)
        fixture.scheduler.advance(by: 16)
        #expect(fixture.backend.calls.map(\.enabled) == [false])
        fixture.monitor.emit(.systemDidWake)
        #expect(fixture.backend.calls.map(\.enabled) == [false, true])
        #expect(!fixture.prefs.isSingleExternalModeEnabled)
    }

    @Test("An interrupted confirmation cannot silently become permanent on wake")
    func interruptedConfirmationOnWake() throws {
        let fixture = DisplayFixture(confirmed: false)
        fixture.coordinator.start()
        fixture.scheduler.advance(by: 0.81)
        let reply = try #require(fixture.replies.first)
        fixture.monitor.emit(.screensDidSleep)
        fixture.backend.descriptorsByID[2] = externalDescriptor(asleep: true)
        fixture.monitor.emit(.screensDidWake)
        fixture.backend.descriptorsByID[2] = externalDescriptor()
        fixture.monitor.emit(.displayTopologyChanged)
        reply(true)
        fixture.scheduler.advance(by: 16)
        #expect(!fixture.prefs.hasConfirmedFirstDisconnect)
        #expect(!fixture.prefs.isSingleExternalModeEnabled)
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
    }

    @Test("Keep must recheck the current topology if a monitor disappears without a callback")
    func keepAfterUnplug() throws {
        let fixture = DisplayFixture(confirmed: false)
        fixture.coordinator.start()
        fixture.scheduler.advance(by: 0.81)
        let reply = try #require(fixture.replies.first)
        fixture.backend.descriptorsByID[2] = externalDescriptor(online: false)
        reply(true)
        #expect(!fixture.prefs.hasConfirmedFirstDisconnect)
        #expect(!fixture.prefs.isSingleExternalModeEnabled)
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
    }

    @Test("The 15-second safety rollback still runs if the presenter never replies")
    func firstConfirmationWithoutReply() throws {
        let fixture = DisplayFixture(confirmed: false)
        fixture.coordinator.start()
        fixture.scheduler.advance(by: 15.79)
        let reply = try #require(fixture.replies.first)
        #expect(fixture.coordinator.snapshot.status == .awaitingConfirmation)
        fixture.scheduler.advance(by: 0.02)
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
        #expect(!fixture.prefs.isSingleExternalModeEnabled)
        reply(true)
        #expect(!fixture.prefs.hasConfirmedFirstDisconnect)
    }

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

    @Test("An external that looks awake at system wake cannot keep the built-in off through unlock",
          arguments: [SystemEvent.systemDidWake, .screensDidWake, .sessionUnlocked])
    func systemWakeWithApparentlyHealthyExternal(firstEvent: SystemEvent) {
        let fixture = DisplayFixture(builtInOnline: false)
        fixture.coordinator.start()
        fixture.monitor.emit(.sessionLocked)
        fixture.monitor.emit(.screensDidSleep)
        fixture.monitor.emit(.systemWillSleep)
        fixture.backend.descriptorsByID[2] = edidCloningSleepVirtualDescriptor(id: 2)
        fixture.monitor.emit(.displayTopologyChanged)
        fixture.backend.descriptorsByID[2] = externalDescriptor()
        fixture.monitor.emit(.displayTopologyChanged)
        #expect(fixture.backend.calls.isEmpty)

        fixture.monitor.emit(firstEvent)
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
        fixture.monitor.emit(.systemDidWake)
        fixture.monitor.emit(.screensDidWake)
        if firstEvent != .sessionUnlocked {
            fixture.monitor.emit(.sessionBecameActive)
            fixture.scheduler.advance(by: 30)
            #expect(fixture.coordinator.snapshot.status == .transitioning(.waitingForUnlock))
            #expect(fixture.backend.calls.map(\.enabled) == [true])
            fixture.monitor.emit(.sessionUnlocked)
        }
        fixture.scheduler.advance(by: 1.7)
        #expect(fixture.backend.calls.map(\.enabled) == [true])
        fixture.scheduler.advance(by: 0.2)
        #expect(fixture.backend.calls.map(\.enabled) == [true, false])
        #expect(fixture.coordinator.snapshot.status == .activeSingleExternal(externalCount: 1))
        #expect(fixture.backend.calls.allSatisfy { $0.id == 1 })
    }

    @Test("An online but sleeping internal panel must wake before the stabilization timer starts")
    func systemWakeWithSleepingBuiltIn() {
        let fixture = DisplayFixture(builtInOnline: false)
        fixture.coordinator.start()
        fixture.monitor.emit(.systemWillSleep)
        fixture.backend.descriptorsByID[1] = builtInDescriptor(online: true, asleep: true)
        fixture.monitor.emit(.systemDidWake)
        fixture.monitor.emit(.sessionUnlocked)
        fixture.scheduler.advance(by: 3)
        #expect(fixture.coordinator.snapshot.status == .transitioning(.waitingForBuiltInWake))
        fixture.backend.descriptorsByID[1] = builtInDescriptor(online: true)
        fixture.monitor.emit(.displayTopologyChanged)
        fixture.scheduler.advance(by: 1.7)
        #expect(fixture.backend.calls.isEmpty)
        fixture.scheduler.advance(by: 0.2)
        #expect(fixture.backend.calls.map(\.enabled) == [false])
    }

    @Test("A late unlock restarts the wait, and a silent relock blocks the final switch")
    func systemWakeVerifiesSessionAtDisconnect() {
        let fixture = DisplayFixture(builtInOnline: false)
        fixture.monitor.isSessionUnlocked = true
        fixture.coordinator.start()
        fixture.monitor.emit(.systemWillSleep)
        fixture.monitor.emit(.systemDidWake)
        fixture.scheduler.advance(by: 1.5)
        fixture.monitor.emit(.sessionUnlocked)
        fixture.scheduler.advance(by: 1.7)
        #expect(fixture.backend.calls.map(\.enabled) == [true])
        fixture.monitor.isSessionUnlocked = false
        fixture.scheduler.advance(by: 0.2)
        #expect(fixture.backend.calls.map(\.enabled) == [true])
        #expect(fixture.coordinator.snapshot.status == .transitioning(.waitingForUnlock))
        fixture.monitor.emit(.sessionUnlocked)
        fixture.scheduler.advance(by: 1.9)
        #expect(fixture.backend.calls.map(\.enabled) == [true, false])
    }

    @Test("A wake with no lock prompt still gets a full stabilization interval, even if willSleep was missed")
    func systemWakeWithoutLockPrompt() {
        let fixture = DisplayFixture()
        fixture.monitor.isSessionUnlocked = true
        fixture.coordinator.start()
        fixture.monitor.emit(.screensDidSleep)
        fixture.monitor.emit(.screensDidWake)
        fixture.scheduler.advance(by: 0.5)
        fixture.monitor.emit(.systemDidWake)
        fixture.scheduler.advance(by: 1.7)
        #expect(fixture.backend.calls.isEmpty)
        fixture.scheduler.advance(by: 0.2)
        #expect(fixture.backend.calls.map(\.enabled) == [false])
        fixture.scheduler.advance(by: 10)
        fixture.monitor.emit(.systemDidWake)
        fixture.scheduler.advance(by: 3)
        #expect(fixture.backend.calls.map(\.enabled) == [false])
    }

    @Test("A relock or replaced monitor restarts stabilization, even without a display callback",
          arguments: [true, false])
    func systemWakeRestartsStabilization(hasCallback: Bool) {
        let fixture = DisplayFixture(builtInOnline: false)
        fixture.coordinator.start()
        fixture.monitor.emit(.systemWillSleep)
        fixture.monitor.emit(.systemDidWake)
        fixture.monitor.emit(.sessionUnlocked)
        fixture.scheduler.advance(by: 1.6)
        fixture.monitor.emit(.sessionLocked)
        fixture.scheduler.advance(by: 2)
        #expect(fixture.backend.calls.map(\.enabled) == [true])
        fixture.monitor.emit(.sessionUnlocked)
        fixture.scheduler.advance(by: 1.6)
        fixture.backend.descriptorsByID[3] = externalDescriptor(id: 3)
        fixture.backend.skyLightIDs = [1, 3]
        fixture.backend.onlineIDs = [1, 3]
        if hasCallback { fixture.monitor.emit(.displayTopologyChanged) }
        fixture.scheduler.advance(by: 1.7)
        #expect(fixture.backend.calls.map(\.enabled) == [true])
        fixture.scheduler.advance(by: 0.4)
        #expect(fixture.backend.calls.map(\.enabled) == [true, false])
    }

    @Test("Recovery ignores a virtual stand-in and catches an external returning silently after a long lock")
    func systemWakeAfterLongLock() {
        let fixture = DisplayFixture(builtInOnline: false)
        fixture.coordinator.start()
        fixture.monitor.emit(.systemWillSleep)
        fixture.backend.descriptorsByID[2] = edidCloningSleepVirtualDescriptor(id: 2)
        fixture.monitor.emit(.systemDidWake)
        fixture.scheduler.advance(by: 30)
        fixture.monitor.emit(.sessionUnlocked)
        fixture.scheduler.advance(by: 2)
        #expect(fixture.backend.calls.map(\.enabled) == [true])
        fixture.backend.descriptorsByID[2] = externalDescriptor()
        fixture.scheduler.advance(by: 2.7)
        #expect(fixture.backend.calls.map(\.enabled) == [true])
        fixture.scheduler.advance(by: 0.2)
        #expect(fixture.backend.calls.map(\.enabled) == [true, false])
    }

    @Test("System wake respects the closed lid and emergency restore cancels a queued switch")
    func systemWakeClosedLidAndEmergencyRestore() {
        let fixture = DisplayFixture(builtInOnline: false)
        fixture.coordinator.start()
        fixture.monitor.emit(.systemWillSleep)
        fixture.backend.clamshellClosed = true
        fixture.monitor.emit(.systemDidWake)
        fixture.monitor.emit(.sessionUnlocked)
        fixture.scheduler.advance(by: 5)
        #expect(fixture.backend.calls.isEmpty)
        fixture.backend.clamshellClosed = false
        fixture.monitor.emit(.clamshellStateChanged)
        fixture.scheduler.advance(by: 1)
        #expect(fixture.backend.calls.map(\.enabled) == [true])
        fixture.coordinator.triggerEmergencyRestore()
        fixture.monitor.emit(.sessionUnlocked)
        fixture.monitor.emit(.displayTopologyChanged)
        fixture.scheduler.advance(by: 10)
        #expect(fixture.backend.calls.map(\.enabled) == [true])
        #expect(fixture.coordinator.snapshot.status == .pausedDualScreen(externalCount: 1))
    }

    @Test("Locked restore failures retry on unlock even when the external still looks healthy")
    func systemWakeFailedRestore() {
        let fixture = DisplayFixture(builtInOnline: false)
        fixture.coordinator.start()
        fixture.monitor.emit(.systemWillSleep)
        fixture.backend.ignoreEnableMutations = true
        fixture.monitor.emit(.systemDidWake)
        #expect(fixture.backend.calls.map(\.enabled) == [true, true])
        fixture.backend.ignoreEnableMutations = false
        fixture.monitor.emit(.sessionUnlocked)
        #expect(fixture.coordinator.snapshot.topology.isBuiltInOnline)
        fixture.scheduler.advance(by: 1)
        fixture.monitor.emit(.systemWillSleep)
        fixture.scheduler.advance(by: 10)
        #expect(fixture.backend.calls.map(\.enabled) == [true, true, true])
    }

    @Test("Rescues the built-in immediately on system wake if the cable was unplugged during sleep")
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
        #expect(backend.calls.map(\.enabled) == [true])
        #expect(coordinator.snapshot.topology.isBuiltInOnline)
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

        // Display-only wake still has a brief grace period for an external monitor.
        monitor.emit(.screensDidSleep)
        backend.descriptorsByID[2] = externalDescriptor(online: false)
        backend.onlineIDs = []
        monitor.emit(.screensDidWake)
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
