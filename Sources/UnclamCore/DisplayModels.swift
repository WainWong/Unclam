import Foundation

/// Immutable snapshot of a single display reported by CoreGraphics / SkyLight.
public struct DisplayDescriptor: Equatable, Sendable {
    /// macOS IOKit `kDisplayVendorIDUnknown` ('unkn') assigned to headless fallback virtual displays.
    public static let unknownVendorID: UInt32 = 0x756e_6b6e
    /// Sentinel value returned by CoreGraphics queries when a display ID is no longer valid.
    public static let invalidSentinel: UInt32 = 0xFFFF_FFFF

    public let id: UInt32
    public let isBuiltIn: Bool
    public let isOnline: Bool
    public let isActive: Bool
    public let isAsleep: Bool
    public let isInMirrorSet: Bool
    public let mirrorsDisplayID: UInt32
    public let vendorID: UInt32
    public let modelID: UInt32
    public let width: Int
    public let height: Int

    public init(
        id: UInt32,
        isBuiltIn: Bool,
        isOnline: Bool,
        isActive: Bool,
        isAsleep: Bool,
        isInMirrorSet: Bool = false,
        mirrorsDisplayID: UInt32 = 0,
        vendorID: UInt32,
        modelID: UInt32,
        width: Int = 0,
        height: Int = 0
    ) {
        self.id = id
        self.isBuiltIn = isBuiltIn
        self.isOnline = isOnline
        self.isActive = isActive
        self.isAsleep = isAsleep
        self.isInMirrorSet = isInMirrorSet
        self.mirrorsDisplayID = mirrorsDisplayID
        self.vendorID = vendorID
        self.modelID = modelID
        self.width = width
        self.height = height
    }

    /// True for WindowServer offline ghost slots (`vendor == 0`), invalid IDs (`0xFFFFFFFF`),
    /// or macOS headless placeholder virtual displays (`vendor == 'unkn'`).
    public var isHeadlessPlaceholder: Bool {
        vendorID == 0 || vendorID == Self.invalidSentinel || vendorID == Self.unknownVendorID
    }

    /// True when this display represents a real connected external monitor.
    /// Intentionally checks `isOnline` rather than `isActive` because mirrored secondary displays
    /// report `isActive == false` while online and lit.
    public var isRealExternalOnline: Bool {
        isOnline && !isBuiltIn && !isHeadlessPlaceholder
    }
}

/// Complete display topology evaluated at a point in time.
public struct DisplayTopology: Equatable, Sendable {
    public let displays: [DisplayDescriptor]
    public let cachedBuiltInID: UInt32?

    public init(displays: [DisplayDescriptor], cachedBuiltInID: UInt32? = nil) {
        self.displays = displays
        self.cachedBuiltInID = cachedBuiltInID
    }

    /// Built-in display currently present in CoreGraphics or SkyLight lists (even when `isOnline == false`).
    public var builtInDisplay: DisplayDescriptor? {
        displays.first(where: \.isBuiltIn)
    }

    /// Target built-in display ID to use for configuration transactions.
    /// Falls back to `cachedBuiltInID` when WindowServer temporarily hides the built-in panel
    /// behind an `'unkn'` headless placeholder display.
    public var effectiveBuiltInID: UInt32? {
        builtInDisplay?.id ?? cachedBuiltInID
    }

    /// True only when the built-in display is currently present and online in desktop topology.
    public var isBuiltInOnline: Bool {
        builtInDisplay?.isOnline ?? false
    }

    /// All online physical external displays (excluding built-in and `'unkn'` / ghost slots).
    public var onlineExternalDisplays: [DisplayDescriptor] {
        displays.filter(\.isRealExternalOnline)
    }

    /// True when at least one real external display is online.
    public var hasOnlineExternalDisplay: Bool {
        !onlineExternalDisplays.isEmpty
    }

    /// True when disconnecting the built-in display is safe (at least one real external display is online).
    public var canSafelyDisconnectBuiltIn: Bool {
        hasOnlineExternalDisplay && isBuiltInOnline && effectiveBuiltInID != nil
    }
}

/// Errors thrown by display hardware configuration operations.
public enum DisplayOperationError: Error, Equatable, LocalizedError, Sendable {
    case skyLightUnavailable(String)
    case builtInDisplayNotFound
    case unsafeNoExternalDisplay
    case configurationFailed(step: String, code: Int32)

    public var errorDescription: String? {
        switch self {
        case .skyLightUnavailable(let detail):
            return "SkyLight private framework symbol unavailable: \(detail)"
        case .builtInDisplayNotFound:
            return "Unable to locate built-in display ID from SkyLight or persisted cache."
        case .unsafeNoExternalDisplay:
            return "Refusing to disconnect built-in display because no physical external display is online."
        case .configurationFailed(let step, let code):
            return "Display configuration failed at \(step) (CGError=\(code))."
        }
    }
}
