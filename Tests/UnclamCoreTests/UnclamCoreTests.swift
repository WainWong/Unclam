import Foundation
import Testing
@testable import UnclamCore

/// Deterministic mock backend simulating CoreGraphics + SkyLight display states and transient errors.
final class MockDisplayBackend: LowLevelDisplayBackend, @unchecked Sendable {
    var descriptorsByID: [UInt32: DisplayDescriptor]
    var onlineIDs: [UInt32]
    var skyLightIDs: [UInt32]
    var clamshellClosed = false
    var requiresOffBeforeOnForWedgedDisplay = false
    var ignoreEnableMutations = false
    var onSetDisplayEnabled: ((Bool) -> Void)?
    var onWait: (() -> Void)?
    var queuedResults: [Result<Void, DisplayOperationError>] = []
    private(set) var calls: [(id: UInt32, enabled: Bool)] = []
    private(set) var waitCalls: [TimeInterval] = []

    init(
        descriptors: [DisplayDescriptor],
        onlineIDs: [UInt32]? = nil,
        skyLightIDs: [UInt32]? = nil
    ) {
        self.descriptorsByID = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.id, $0) })
        self.onlineIDs = onlineIDs ?? descriptors.filter(\.isOnline).map(\.id)
        self.skyLightIDs = skyLightIDs ?? descriptors.map(\.id)
    }

    func listOnlineDisplayIDs() throws -> [UInt32] {
        onlineIDs
    }

    func listAllSkyLightDisplayIDs() throws -> [UInt32] {
        skyLightIDs
    }

    func isClamshellClosed() -> Bool {
        clamshellClosed
    }

    func describeDisplay(id: UInt32) -> DisplayDescriptor {
        if let existing = descriptorsByID[id] {
            return existing
        }
        return DisplayDescriptor(
            id: id,
            isBuiltIn: false,
            isOnline: false,
            isActive: false,
            isAsleep: false,
            vendorID: DisplayDescriptor.invalidSentinel,
            modelID: DisplayDescriptor.invalidSentinel
        )
    }

    func setDisplayEnabled(id: UInt32, enabled: Bool) -> Result<Void, DisplayOperationError> {
        calls.append((id: id, enabled: enabled))
        defer { onSetDisplayEnabled?(enabled) }
        if !queuedResults.isEmpty {
            let next = queuedResults.removeFirst()
            if case .failure = next {
                return next
            }
        }
        if ignoreEnableMutations {
            return .success(())
        }
        if let old = descriptorsByID[id] {
            if enabled && requiresOffBeforeOnForWedgedDisplay && old.isOnline && !old.isActive {
                // Simulate WindowServer treating `enabled: true` as a no-op until cycled `false -> true`.
                return .success(())
            }
            let updated = DisplayDescriptor(
                id: old.id,
                isBuiltIn: old.isBuiltIn,
                isOnline: enabled,
                isActive: enabled,
                isAsleep: false,
                isInMirrorSet: old.isInMirrorSet,
                mirrorsDisplayID: old.mirrorsDisplayID,
                isVirtualDevice: old.isVirtualDevice,
                vendorID: old.vendorID,
                modelID: old.modelID,
                width: old.width,
                height: old.height
            )
            descriptorsByID[id] = updated
            if enabled {
                if !onlineIDs.contains(id) { onlineIDs.append(id) }
                if !skyLightIDs.contains(id) { skyLightIDs.append(id) }
            } else {
                onlineIDs.removeAll { $0 == id }
            }
        }
        return .success(())
    }

    func wait(seconds: TimeInterval) {
        waitCalls.append(seconds)
        onWait?()
    }
}

private func makeIsolatedPreferences() -> PreferencesStore {
    let suiteName = "com.unclam.tests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defaults.removePersistentDomain(forName: suiteName)
    return PreferencesStore(defaults: defaults)
}

@Suite("UnclamCore Phase A Invariants")
struct UnclamCoreTests {
    @Test("Filters out 'unkn' headless placeholder, zero-vendor ghost slots, and invalid IDs")
    func filtersHeadlessPlaceholders() {
        let unknDummy = DisplayDescriptor(
            id: 53,
            isBuiltIn: false,
            isOnline: true,
            isActive: true,
            isAsleep: false,
            vendorID: DisplayDescriptor.unknownVendorID,
            modelID: 0x717
        )
        let ghostSlot = DisplayDescriptor(
            id: 3,
            isBuiltIn: false,
            isOnline: false,
            isActive: false,
            isAsleep: false,
            vendorID: 0,
            modelID: 0
        )
        let topology = DisplayTopology(displays: [unknDummy, ghostSlot], cachedBuiltInID: 1)
        #expect(!topology.hasOnlineExternalDisplay)
        #expect(topology.onlineExternalDisplays.isEmpty)
        #expect(!topology.canSafelyDisconnectBuiltIn)
    }

    @Test("Recognizes mirrored external display even when CoreGraphics marks isActive == false")
    func recognizesMirroredExternalDisplay() {
        let builtInMaster = DisplayDescriptor(
            id: 1,
            isBuiltIn: true,
            isOnline: true,
            isActive: true,
            isAsleep: false,
            isInMirrorSet: true,
            mirrorsDisplayID: 0,
            vendorID: 0x610,
            modelID: 0xa061
        )
        let mirroredExternal = DisplayDescriptor(
            id: 2,
            isBuiltIn: false,
            isOnline: true,
            isActive: false,
            isAsleep: false,
            isInMirrorSet: true,
            mirrorsDisplayID: 1,
            vendorID: 0x5e3,
            modelID: 0x2790
        )
        let topology = DisplayTopology(displays: [builtInMaster, mirroredExternal])
        #expect(topology.hasOnlineExternalDisplay)
        #expect(topology.onlineExternalDisplays.map(\.id) == [2])
        #expect(topology.canSafelyDisconnectBuiltIn)
    }

    @Test("A sleeping mirror cannot authorize disconnect, but a second awake external can", arguments: [true, false])
    func disconnectRequiresAwakeExternal(secondAsleep: Bool) throws {
        let builtIn = DisplayDescriptor(
            id: 1, isBuiltIn: true, isOnline: true, isActive: true, isAsleep: false,
            isInMirrorSet: true, vendorID: 0x610, modelID: 0xa061
        )
        let sleepingMirror = DisplayDescriptor(
            id: 2, isBuiltIn: false, isOnline: true, isActive: false, isAsleep: true,
            isInMirrorSet: true, mirrorsDisplayID: 1, vendorID: 0x5e3, modelID: 0x2790
        )
        let secondExternal = DisplayDescriptor(
            id: 3, isBuiltIn: false, isOnline: true, isActive: true, isAsleep: secondAsleep,
            vendorID: 0x5e3, modelID: 0x2790
        )
        let backend = MockDisplayBackend(descriptors: [builtIn, sleepingMirror, secondExternal])
        let adapter = SkyLightAdapter(backend: backend)
        let topology = adapter.captureTopology()
        #expect(topology.hasOnlineExternalDisplay)
        #expect(topology.onlineExternalDisplays.map(\.id) == [2, 3])
        #expect(topology.hasAwakeExternalDisplay == !secondAsleep)
        #expect(topology.canSafelyDisconnectBuiltIn == !secondAsleep)

        if secondAsleep {
            #expect(throws: DisplayOperationError.unsafeNoExternalDisplay) {
                try adapter.disconnectBuiltIn()
            }
            #expect(backend.calls.isEmpty)
        } else {
            let disconnectedID = try adapter.disconnectBuiltIn()
            #expect(disconnectedID == 1)
            #expect(backend.calls.map(\.enabled) == [false])
        }
    }

    @Test("Safety guard blocks disconnect when only 'unkn' placeholder or built-in exists")
    func blocksUnsafeDisconnect() {
        let builtIn = DisplayDescriptor(
            id: 1,
            isBuiltIn: true,
            isOnline: true,
            isActive: true,
            isAsleep: false,
            vendorID: 0x610,
            modelID: 0xa061
        )
        let unknDummy = DisplayDescriptor(
            id: 52,
            isBuiltIn: false,
            isOnline: true,
            isActive: true,
            isAsleep: false,
            vendorID: DisplayDescriptor.unknownVendorID,
            modelID: 0x717
        )
        let backend = MockDisplayBackend(descriptors: [builtIn, unknDummy])
        let adapter = SkyLightAdapter(backend: backend, preferences: makeIsolatedPreferences())

        #expect(throws: DisplayOperationError.unsafeNoExternalDisplay) {
            try adapter.disconnectBuiltIn()
        }
        #expect(backend.calls.isEmpty)
    }

    @Test("Disconnects built-in display and caches its ID when physical external monitor is online")
    func disconnectsWhenSafeAndCachesID() throws {
        let builtIn = DisplayDescriptor(
            id: 1,
            isBuiltIn: true,
            isOnline: true,
            isActive: false,
            isAsleep: false,
            vendorID: 0x610,
            modelID: 0xa061
        )
        let external = DisplayDescriptor(
            id: 2,
            isBuiltIn: false,
            isOnline: true,
            isActive: true,
            isAsleep: false,
            vendorID: 0x5e3,
            modelID: 0x2790
        )
        let prefs = makeIsolatedPreferences()
        let backend = MockDisplayBackend(descriptors: [builtIn, external])
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)

        let disconnectedID = try adapter.disconnectBuiltIn()
        #expect(disconnectedID == 1)
        #expect(prefs.lastKnownBuiltInDisplayID == 1)
        #expect(backend.calls.count == 1)
        #expect(backend.calls.first?.id == 1)
        #expect(backend.calls.first?.enabled == false)
        #expect(!adapter.captureTopology().isBuiltInOnline)
    }

    @Test("Restores built-in display via persisted cached ID even when hidden behind 'unkn' placeholder")
    func restoresUsingCachedIDBehindUnknPlaceholder() throws {
        let hiddenBuiltIn = DisplayDescriptor(
            id: 1,
            isBuiltIn: true,
            isOnline: false,
            isActive: false,
            isAsleep: false,
            vendorID: 0x610,
            modelID: 0xa061
        )
        let unknDummy = DisplayDescriptor(
            id: 53,
            isBuiltIn: false,
            isOnline: true,
            isActive: true,
            isAsleep: false,
            vendorID: DisplayDescriptor.unknownVendorID,
            modelID: 0x717
        )
        let prefs = makeIsolatedPreferences()
        prefs.lastKnownBuiltInDisplayID = 1

        // Simulate WindowServer listing ONLY [53] ('unkn') while built-in id=1 is hidden from SLSGetDisplayList
        let backend = MockDisplayBackend(
            descriptors: [hiddenBuiltIn, unknDummy],
            onlineIDs: [53],
            skyLightIDs: [53]
        )
        let adapter = SkyLightAdapter(backend: backend, preferences: prefs)

        let restoredID = try adapter.restoreBuiltIn()
        #expect(restoredID == 1)
        #expect(backend.calls.count == 1)
        #expect(backend.calls[0].id == 1)
        #expect(backend.calls[0].enabled == true)
        #expect(adapter.captureTopology().isBuiltInOnline)
    }

    @Test("Retries transient WindowServer timeout (CGError 1014) during restore until online")
    func retriesTransientRestoreError() throws {
        let offlineBuiltIn = DisplayDescriptor(
            id: 1,
            isBuiltIn: true,
            isOnline: false,
            isActive: false,
            isAsleep: false,
            vendorID: 0x610,
            modelID: 0xa061
        )
        let backend = MockDisplayBackend(
            descriptors: [offlineBuiltIn],
            onlineIDs: [],
            skyLightIDs: [1]
        )
        backend.queuedResults = [
            .failure(.configurationFailed(step: "CGCompleteDisplayConfiguration(.forSession)", code: 1014)),
            .success(())
        ]
        let adapter = SkyLightAdapter(backend: backend, preferences: makeIsolatedPreferences())

        let restoredID = try adapter.restoreBuiltIn(maxAttempts: 4)
        #expect(restoredID == 1)
        #expect(backend.calls.count == 2)
        #expect(adapter.captureTopology().isBuiltInOnline)
    }

    @Test("PreferencesStore provides safe defaults and persists updates cleanly")
    func preferencesPersistence() {
        let prefs = makeIsolatedPreferences()
        #expect(prefs.isSingleExternalModeEnabled == true)
        #expect(prefs.hasConfirmedFirstDisconnect == false)
        #expect(prefs.lastKnownBuiltInDisplayID == nil)

        prefs.isSingleExternalModeEnabled = false
        prefs.hasConfirmedFirstDisconnect = true
        prefs.lastKnownBuiltInDisplayID = 1

        #expect(prefs.isSingleExternalModeEnabled == false)
        #expect(prefs.hasConfirmedFirstDisconnect == true)
        #expect(prefs.lastKnownBuiltInDisplayID == 1)

        prefs.lastKnownBuiltInDisplayID = DisplayDescriptor.invalidSentinel
        #expect(prefs.lastKnownBuiltInDisplayID == nil)
    }

    @Test("Treats online-but-inactive non-mirrored panels as unlit while keeping online slot flag for disconnect")
    func onlineButInactiveNonMirroredSemantics() {
        let wedgedBuiltIn = DisplayDescriptor(
            id: 1,
            isBuiltIn: true,
            isOnline: true,
            isActive: false,
            isAsleep: false,
            isInMirrorSet: false,
            vendorID: 0x610,
            modelID: 0xa061
        )
        let wedgedExternal = DisplayDescriptor(
            id: 2,
            isBuiltIn: false,
            isOnline: true,
            isActive: false,
            isAsleep: false,
            isInMirrorSet: false,
            vendorID: 0x5e3,
            modelID: 0x2790
        )
        let topology = DisplayTopology(displays: [wedgedBuiltIn, wedgedExternal])
        #expect(!topology.isBuiltInOnline)
        #expect(topology.hasOnlineBuiltInSlot)
        #expect(!topology.hasOnlineExternalDisplay)
        #expect(!topology.canSafelyDisconnectBuiltIn)
    }

    @Test("Un-wedges online-but-inactive built-in panel by automatically cycling off then on")
    func unwedgesOnlineButInactiveBuiltInViaOffOnCycle() throws {
        let wedgedBuiltIn = DisplayDescriptor(
            id: 1,
            isBuiltIn: true,
            isOnline: true,
            isActive: false,
            isAsleep: false,
            vendorID: 0x610,
            modelID: 0xa061
        )
        let backend = MockDisplayBackend(
            descriptors: [wedgedBuiltIn],
            onlineIDs: [1],
            skyLightIDs: [1]
        )
        backend.requiresOffBeforeOnForWedgedDisplay = true
        let adapter = SkyLightAdapter(backend: backend, preferences: makeIsolatedPreferences())

        let restoredID = try adapter.restoreBuiltIn(maxAttempts: 2)
        #expect(restoredID == 1)
        // Attempt 1: enabled=true (no-op); Attempt 2: enabled=false then enabled=true -> active!
        #expect(backend.calls.count == 3)
        #expect(backend.calls[0].enabled == true)
        #expect(backend.calls[1].enabled == false)
        #expect(backend.calls[2].enabled == true)
        #expect(adapter.captureTopology().isBuiltInOnline)
    }

    @Test("Throws restoreVerificationFailed instead of false-positive success when panel stays offline")
    func rejectsSilentRestoreFailure() {
        let offlineBuiltIn = DisplayDescriptor(
            id: 1,
            isBuiltIn: true,
            isOnline: false,
            isActive: false,
            isAsleep: false,
            vendorID: 0x610,
            modelID: 0xa061
        )
        let backend = MockDisplayBackend(
            descriptors: [offlineBuiltIn],
            onlineIDs: [],
            skyLightIDs: [1]
        )
        backend.ignoreEnableMutations = true
        let adapter = SkyLightAdapter(backend: backend, preferences: makeIsolatedPreferences())

        #expect(throws: DisplayOperationError.restoreVerificationFailed(id: 1)) {
            try adapter.restoreBuiltIn(maxAttempts: 2)
        }
        #expect(!adapter.captureTopology().isBuiltInOnline)
    }

    @Test("Excludes EDID-cloning SkyLight virtual displays (kCGDisplayIsVirtualDevice) from real external monitors")
    func excludesEdidCloningVirtualDisplay() throws {
        let builtIn = DisplayDescriptor(
            id: 1,
            isBuiltIn: true,
            isOnline: true,
            isActive: true,
            isAsleep: false,
            vendorID: 0x610,
            modelID: 0xa061,
            width: 1512,
            height: 982
        )
        let sleepStandInVirtual = DisplayDescriptor(
            id: 68,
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
        let topology = DisplayTopology(displays: [builtIn, sleepStandInVirtual], cachedBuiltInID: 1)
        #expect(!topology.hasOnlineExternalDisplay)
        #expect(topology.onlineExternalDisplays.isEmpty)
        #expect(!topology.canSafelyDisconnectBuiltIn)

        let backend = MockDisplayBackend(descriptors: [builtIn, sleepStandInVirtual])
        let adapter = SkyLightAdapter(backend: backend, preferences: makeIsolatedPreferences())
        #expect(throws: DisplayOperationError.unsafeNoExternalDisplay) {
            try adapter.disconnectBuiltIn()
        }
    }
}
