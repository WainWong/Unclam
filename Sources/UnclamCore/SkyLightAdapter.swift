import CoreFoundation
import CoreGraphics
import Darwin
import Foundation
import IOKit

/// Low-level display backend abstraction so `SkyLightAdapter` safety & retry invariants
/// can also be deterministically unit-tested without mutating real hardware.
public protocol LowLevelDisplayBackend: Sendable {
    func listOnlineDisplayIDs() throws -> [UInt32]
    func listAllSkyLightDisplayIDs() throws -> [UInt32]
    func describeDisplay(id: UInt32) -> DisplayDescriptor
    func setDisplayEnabled(id: UInt32, enabled: Bool) -> Result<Void, DisplayOperationError>
    func isClamshellClosed() -> Bool
    func wait(seconds: TimeInterval)
}

public extension LowLevelDisplayBackend {
    func isClamshellClosed() -> Bool {
        false
    }
}

/// Real macOS CoreGraphics + SkyLight.framework + IOKit backend.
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

    private typealias SLSCopyDisplayInfoDictionaryFn = @convention(c) (
        CGDirectDisplayID
    ) -> Unmanaged<CFDictionary>?

    private static let maxDisplays: UInt32 = 32
    private static let virtualDeviceInfoKey = "kCGDisplayIsVirtualDevice"
    private let configureEnabledFn: SLSConfigureDisplayEnabledFn
    private let getDisplayListFn: SLSGetDisplayListFn
    private let copyDisplayInfoFn: SLSCopyDisplayInfoDictionaryFn?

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

        if let infoSym = dlsym(handle, "SLSCopyDisplayInfoDictionary") {
            self.copyDisplayInfoFn = unsafeBitCast(infoSym, to: SLSCopyDisplayInfoDictionaryFn.self)
        } else if let cdHandle = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_NOW),
                  let cdInfoSym = dlsym(cdHandle, "CoreDisplay_DisplayCreateInfoDictionary")
        {
            self.copyDisplayInfoFn = unsafeBitCast(cdInfoSym, to: SLSCopyDisplayInfoDictionaryFn.self)
        } else {
            self.copyDisplayInfoFn = nil
        }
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
        let isOnline = CGDisplayIsOnline(id) == 1
        let isBuiltIn = CGDisplayIsBuiltin(id) == 1
        let isVirtual = (isOnline && !isBuiltIn) ? queryIsVirtualDevice(id: id) : false
        // Strict `== 1` comparison prevents invalid-ID sentinel (`-1` / `0xFFFFFFFF`) from evaluating true.
        return DisplayDescriptor(
            id: id,
            isBuiltIn: isBuiltIn,
            isOnline: isOnline,
            isActive: CGDisplayIsActive(id) == 1,
            isAsleep: CGDisplayIsAsleep(id) == 1,
            isInMirrorSet: CGDisplayIsInMirrorSet(id) == 1,
            mirrorsDisplayID: CGDisplayMirrorsDisplay(id),
            isVirtualDevice: isVirtual,
            vendorID: CGDisplayVendorNumber(id),
            modelID: CGDisplayModelNumber(id),
            width: Int(bounds.size.width),
            height: Int(bounds.size.height)
        )
    }

    private func queryIsVirtualDevice(id: UInt32) -> Bool {
        guard let copyDisplayInfoFn,
              let cfDict = copyDisplayInfoFn(id)?.takeRetainedValue() as? [String: Any],
              let number = cfDict[Self.virtualDeviceInfoKey] as? NSNumber
        else {
            return false
        }
        return number.boolValue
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

    public func isClamshellClosed() -> Bool {
        Self.querySystemClamshellClosed()
    }

    /// Queries physical MacBook lid sensor (`AppleClamshellState`) from `IOPMrootDomain`.
    /// Defaults to `false` (open lid) if unavailable so recovery never falsely suppresses rescue.
    public static func querySystemClamshellClosed() -> Bool {
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard rootDomain != IO_OBJECT_NULL else { return false }
        defer { IOObjectRelease(rootDomain) }

        guard let prop = IORegistryEntryCreateCFProperty(
            rootDomain,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return false
        }
        return (prop as? Bool) ?? false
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
        return DisplayTopology(
            displays: descriptors,
            cachedBuiltInID: resolvedCache,
            isClamshellClosed: backend.isClamshellClosed()
        )
    }

    @discardableResult
    public func disconnectBuiltIn(cachedBuiltInID: UInt32? = nil) throws -> UInt32 {
        let topology = captureTopology(cachedBuiltInID: cachedBuiltInID)

        // Ironclad safety invariant: never soft-disconnect built-in display unless >= 1 real external display is rendered.
        guard topology.hasOnlineExternalDisplay else {
            UnclamLogger.hardware.error("Blocked built-in disconnect: no rendered physical external display")
            throw DisplayOperationError.unsafeNoExternalDisplay
        }

        guard let targetID = topology.effectiveBuiltInID else {
            UnclamLogger.hardware.error("Blocked built-in disconnect: built-in display ID not found")
            throw DisplayOperationError.builtInDisplayNotFound
        }

        preferences?.lastKnownBuiltInDisplayID = targetID

        // Idempotent success only when completely removed from online display list (no ghost bounds).
        if !topology.hasOnlineBuiltInSlot {
            return targetID
        }

        switch backend.setDisplayEnabled(id: targetID, enabled: false) {
        case .success:
            UnclamLogger.hardware.notice("Soft-disconnected built-in display (id=\(targetID, privacy: .public))")
            return targetID
        case .failure(let error):
            UnclamLogger.hardware.error(
                "Failed to disconnect built-in display (id=\(targetID, privacy: .public)): \(error.localizedDescription, privacy: .public)"
            )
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

            // When WindowServer wedges the built-in panel in `online=yes, active=no, mirror=no` after a
            // sleep/hotplug race, a plain `enabled: true` can be treated as a no-op. On attempt >= 2,
            // cycle `enabled: false` -> `enabled: true` to force WindowServer to rebuild the active pipe.
            if attempt >= 2, topology.hasOnlineBuiltInSlot, !topology.isBuiltInOnline {
                UnclamLogger.hardware.notice(
                    "Built-in display \(targetID, privacy: .public) wedged online-but-inactive; cycling off->on (attempt \(attempt, privacy: .public)/\(attempts, privacy: .public))"
                )
                _ = backend.setDisplayEnabled(id: targetID, enabled: false)
                backend.wait(seconds: 0.15)
            }

            switch backend.setDisplayEnabled(id: targetID, enabled: true) {
            case .success:
                backend.wait(seconds: 0.25)
                let postCheck = captureTopology(cachedBuiltInID: targetID)
                if postCheck.isBuiltInOnline {
                    UnclamLogger.hardware.notice(
                        "Restored built-in display (id=\(targetID, privacy: .public)) on attempt \(attempt, privacy: .public)/\(attempts, privacy: .public)"
                    )
                    return postCheck.builtInDisplay?.id ?? targetID
                }
                lastError = .restoreVerificationFailed(id: targetID)
                UnclamLogger.hardware.error(
                    "setDisplayEnabled(\(targetID, privacy: .public), true) succeeded but panel stayed inactive (attempt \(attempt, privacy: .public)/\(attempts, privacy: .public))"
                )
            case .failure(let err):
                lastError = err
                UnclamLogger.hardware.error(
                    "setDisplayEnabled(\(targetID, privacy: .public), true) failed on attempt \(attempt, privacy: .public)/\(attempts, privacy: .public): \(err.localizedDescription, privacy: .public)"
                )
            }

            if attempt < attempts {
                backend.wait(seconds: 0.45)
            }
        }

        throw lastError
    }
}
