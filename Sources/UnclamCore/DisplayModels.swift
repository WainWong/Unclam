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
    public let isVirtualDevice: Bool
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
        isVirtualDevice: Bool = false,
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
        self.isVirtualDevice = isVirtualDevice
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

    /// True when the display is both connected (`isOnline`) and actively rendered in desktop topology
    /// (either directly `isActive` or lit as a secondary member of a hardware mirror set).
    /// Excludes half-wedged WindowServer states (`online=yes, active=no, mirror=no`) where the screen stays dark.
    public var isRenderedInDesktop: Bool {
        isOnline && (isActive || isInMirrorSet)
    }

    /// True when this display represents a real connected and actively rendered physical external monitor.
    /// Accepts `isActive || isInMirrorSet` so mirrored secondary external monitors (`isActive == false`)
    /// are recognized while inactive/dark non-mirrored external slots and WindowServer virtual devices
    /// (including EDID-cloning sleep stand-in `VirtualDisplay`s that copy an unplugged monitor's vendor/model)
    /// never suppress built-in rescue or trigger built-in disconnect.
    public var isRealExternalOnline: Bool {
        isRenderedInDesktop && !isBuiltIn && !isHeadlessPlaceholder && !isVirtualDevice
    }
}

/// Complete display topology evaluated at a point in time.
public struct DisplayTopology: Equatable, Sendable {
    public let displays: [DisplayDescriptor]
    public let cachedBuiltInID: UInt32?
    public let isClamshellClosed: Bool

    public init(
        displays: [DisplayDescriptor],
        cachedBuiltInID: UInt32? = nil,
        isClamshellClosed: Bool = false
    ) {
        self.displays = displays
        self.cachedBuiltInID = cachedBuiltInID
        self.isClamshellClosed = isClamshellClosed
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

    /// True only when the built-in display is connected AND actively rendered (or mirrored) on desktop.
    /// Returns `false` if soft-disconnected OR stuck in WindowServer's `online=yes, active=no` dark state.
    public var isBuiltInOnline: Bool {
        builtInDisplay?.isRenderedInDesktop ?? false
    }

    /// True whenever CoreGraphics still lists the built-in display as `isOnline == true`
    /// (even if `isActive == false`), meaning it has not yet been soft-disconnected from desktop bounds.
    public var hasOnlineBuiltInSlot: Bool {
        builtInDisplay?.isOnline ?? false
    }

    /// All online and actively rendered physical external displays (excluding built-in and `'unkn'` / ghost slots).
    public var onlineExternalDisplays: [DisplayDescriptor] {
        displays.filter(\.isRealExternalOnline)
    }

    /// True when at least one real external display is online and rendered.
    public var hasOnlineExternalDisplay: Bool {
        !onlineExternalDisplays.isEmpty
    }

    /// Sleeping displays can remain online, including secondary members of a mirror set.
    public var hasAwakeExternalDisplay: Bool {
        displays.contains { $0.isRealExternalOnline && !$0.isAsleep }
    }

    /// True when soft-disconnecting the built-in display is safe and needed
    /// (at least one real external display is rendered and awake, and the built-in slot is still online).
    public var canSafelyDisconnectBuiltIn: Bool {
        hasAwakeExternalDisplay && hasOnlineBuiltInSlot && effectiveBuiltInID != nil
    }
}

/// Errors thrown by display hardware configuration operations.
public enum DisplayOperationError: Error, Equatable, LocalizedError, Sendable {
    case skyLightUnavailable(String)
    case builtInDisplayNotFound
    case unsafeNoExternalDisplay
    case disconnectVerificationFailed
    case configurationFailed(step: String, code: Int32)
    case restoreVerificationFailed(id: UInt32)

    public var errorDescription: String? {
        switch self {
        case .skyLightUnavailable(let detail):
            return "SkyLight private framework symbol unavailable: \(detail)"
        case .builtInDisplayNotFound:
            return "Unable to locate built-in display ID from SkyLight or persisted cache."
        case .unsafeNoExternalDisplay:
            return "Refusing to disconnect built-in display because no physical external display is online and awake."
        case .disconnectVerificationFailed:
            return "Built-in display remained online after the disconnect request."
        case .configurationFailed(let step, let code):
            return "Display configuration failed at \(step) (CGError=\(code))."
        case .restoreVerificationFailed(let id):
            return "Built-in display (id=\(id)) remained inactive after configuration completed."
        }
    }
}
