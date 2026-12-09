import CoreFoundation
import CoreGraphics
import Darwin
import Foundation

/// Low-level display backendabstraction so `SkyLightAdapter` safety & retry invariants
/// can also be deterministically unit-tested without mutating real hardware.
public protocol LowLevelDisplayBackend: Sendable {
    func listOnlineDisplayIDs() throws -> [UInt32]
    func listAllSkyLightDisplayIDs() throws -> [UInt32]
    func describeDisplay(id: UInt32) -> DisplayDescriptor
    func setDisplayEnabled(id: UInt32, enabled: Bool) -> Result<Void, DisplayOperationError>
    func wait(seconds: TimeInterval)
}

/// Real macOS CoreGraphics + SkyLight.framework backend.
public final class SystemSkyLightBackend: LowLevelDisplayBackend, @unchecked Sendable {
    private typealias SLSConfigureDisplayEnabledFn = @convention(c) (
        CGDisplayConfigRef?,
        CGDirectDisplayID,
        Bool
    ) -> CGError

    private typealias SLSGetDisplayListFn = @convention(c) (
        UInt32,
        UnsafeMutablePointer<CGDirectDisplayID>?,
        UnsafeMutablePointer<UInt32>?
    ) -> CGError

    private static let maxDisplays: UInt32 = 32
    private let configureEnabledFn: SLSConfigureDisplayEnabledFn
    private let getDisplayListFn: SLSGetDisplayListFn

    public init() throws {
        let frameworkPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        guard let handle = dlopen(frameworkPath, RTLD_NOW) else {
            let reason = dlerror().map { String(cString: $0) } ?? "dlopen returned nil"
            throw DisplayOperationError.skyLightUnavailable(reason)
        }
        guard let configSym = dlsym(handle, "SLSConfigureDisplayEnabled") else {
            throw DisplayOperationError.skyLightUnavailable("SLSConfigureDisplayEnabled")
        }
        guard let listSym = dlsym(handle, "SLSGetDisplayList") else {
            throw DisplayOperationError.skyLightUnavailable("SLSGetDisplayList")
        }
        self.configureEnabledFn = unsafeBitCast(configSym, to: SLSConfigureDisplayEnabledFn.self)
        self.getDisplayListFn = unsafeBitCast(listSym, to: SLSGetDisplayListFn.self)
    }

    public func listOnlineDisplayIDs() throws -> [UInt32] {
        var buffer = [CGDirectDisplayID](repeating: 0, count: Int(Self.maxDisplays))
        var count: UInt32 = 0
        let err = CGGetOnlineDisplayList(Self.maxDisplays, &buffer, &count)
        guard err == .success else {
            throw DisplayOperationError.configurationFailed(step: "CGGetOnlineDisplayList", code: err.rawValue)
        }
        return Array(buffer.prefix(Int(count)))
    }

    public func listAllSkyLightDisplayIDs() throws -> [UInt32] {
        var buffer = [CGDirectDisplayID](repeating: 0, count: Int(Self.maxDisplays))
        var count: UInt32 = 0
        let err = getDisplayListFn(Self.maxDisplays, &buffer, &count)
        guard err == .success else {
            throw DisplayOperationError.configurationFailed(step: "SLSGetDisplayList", code: err.rawValue)
        }
        return Array(buffer.prefix(Int(count)))
    }

    public func describeDisplay(id: UInt32) -> DisplayDescriptor {
        let bounds = CGDisplayBounds(id)
        // Strict `== 1` comparison prevents invalid-ID sentinel (`-1` / `0xFFFFFFFF`) from evaluating true.
        return DisplayDescriptor(
            id: id,
            isBuiltIn: CGDisplayIsBuiltin(id) == 1,
            isOnline: CGDisplayIsOnline(id) == 1,
            isActive: CGDisplayIsActive(id) == 1,
            isAsleep: CGDisplayIsAsleep(id) == 1,
            isInMirrorSet: CGDisplayIsInMirrorSet(id) == 1,
            mirrorsDisplayID: CGDisplayMirrorsDisplay(id),
            vendorID: CGDisplayVendorNumber(id),
            modelID: CGDisplayModelNumber(id),
            width: Int(bounds.size.width),
            height: Int(bounds.size.height)
        )
    }

    public func setDisplayEnabled(id: UInt32, enabled: Bool) -> Result<Void, DisplayOperationError> {
        var configRef: CGDisplayConfigRef?
        let beginErr = CGBeginDisplayConfiguration(&configRef)
        guard beginErr == .success, let cfg = configRef else {
            return .failure(.configurationFailed(step: "CGBeginDisplayConfiguration", code: beginErr.rawValue))
        }

        let slsErr = configureEnabledFn(cfg, id, enabled)
        guard slsErr == .success else {
            CGCancelDisplayConfiguration(cfg)
            return .failure(.configurationFailed(step: "SLSConfigureDisplayEnabled", code: slsErr.rawValue))
        }

        // Critical safety choice: `.forSession` keeps soft-disconnect strictly inside the active login session
        // and never mutates persistent WindowServer display plists on disk.
        let completeErr = CGCompleteDisplayConfiguration(cfg, .forSession)
        guard completeErr == .success else {
            return .failure(.configurationFailed(step: "CGCompleteDisplayConfiguration(.forSession)", code: completeErr.rawValue))
        }
        return .success(())
    }

    public func wait(seconds: TimeInterval) {
        // Pump CFRunLoop rather than raw Thread.sleep so CoreGraphics processes WindowServer Mach notifications.
        CFRunLoopRunInMode(.defaultMode, seconds, false)
    }
}

/// Production display controller enforcing anti-lockout invariants and retry recovery.
public final class SkyLightAdapter: DisplayHardwareControlling, Sendable {
    /// Default Apple Silicon built-in display ID used only as a last-resort emergency restore candidate.
    public static let emergencyFallbackBuiltInID: UInt32 = 1

    private let backend: LowLevelDisplayBackend
    private let preferences: PreferencesStore?

    public init(backend: LowLevelDisplayBackend, preferences: PreferencesStore? = nil) {
        self.backend = backend
        self.preferences = preferences
    }

    public convenience init(preferences: PreferencesStore? = nil) throws {
        let systemBackend = try SystemSkyLightBackend()
        self.init(backend: systemBackend, preferences: preferences)
    }

    public func captureTopology(cachedBuiltInID: UInt32? = nil) -> DisplayTopology {
        let onlineIDs = (try? backend.listOnlineDisplayIDs()) ?? []
        let skyLightIDs = (try? backend.listAllSkyLightDisplayIDs()) ?? []
        let uniqueIDs = Array(Set(onlineIDs + skyLightIDs)).sorted()
        let descriptors = uniqueIDs.map { backend.describeDisplay(id: $0) }

        if let detectedBuiltIn = descriptors.first(where: \.isBuiltIn) {
            preferences?.lastKnownBuiltInDisplayID = detectedBuiltIn.id
        }

        let resolvedCache = cachedBuiltInID ?? preferences?.lastKnownBuiltInDisplayID
        return DisplayTopology(displays: descriptors, cachedBuiltInID: resolvedCache)
    }

    @discardableResult
    public func disconnectBuiltIn(cachedBuiltInID: UInt32? = nil) throws -> UInt32 {
        let topology = captureTopology(cachedBuiltInID: cachedBuiltInID)

        // Ironclad safety invariant: never soft-disconnect built-in display unless >= 1 real external display is online.
        guard topology.hasOnlineExternalDisplay else {
            throw DisplayOperationError.unsafeNoExternalDisplay
        }

        guard let targetID = topology.effectiveBuiltInID else {
            throw DisplayOperationError.builtInDisplayNotFound
        }

        preferences?.lastKnownBuiltInDisplayID = targetID

        // Idempotent success if already soft-disconnected while external monitor is online.
        if !topology.isBuiltInOnline {
            return targetID
        }

        switch backend.setDisplayEnabled(id: targetID, enabled: false) {
        case .success:
            return targetID
        case .failure(let error):
            throw error
        }
    }

    @discardableResult
    public func restoreBuiltIn(cachedBuiltInID: UInt32? = nil, maxAttempts: Int = 6) throws -> UInt32 {
        let attempts = max(1, maxAttempts)
        var lastError: DisplayOperationError = .builtInDisplayNotFound

        for attempt in 1...attempts {
            let topology = captureTopology(cachedBuiltInID: cachedBuiltInID)
            if topology.isBuiltInOnline, let onlineID = topology.builtInDisplay?.id {
                return onlineID
            }

            let targetID = topology.effectiveBuiltInID ?? Self.emergencyFallbackBuiltInID
            switch backend.setDisplayEnabled(id: targetID, enabled: true) {
            case .success:
                backend.wait(seconds: 0.25)
                let postCheck = captureTopology(cachedBuiltInID: targetID)
                if postCheck.isBuiltInOnline {
                    return postCheck.builtInDisplay?.id ?? targetID
                }
                // Even if WindowServer takes an extra tick to update online flag, return on final attempt if call succeeded.
                if attempt == attempts {
                    return targetID
                }
            case .failure(let err):
                lastError = err
            }

            if attempt < attempts {
                backend.wait(seconds: 0.6)
            }
        }

        throw lastError
    }
}
