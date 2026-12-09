import Foundation

/// Abstraction over low-level macOS display enumeration and soft-disconnect operations.
public protocol DisplayHardwareControlling: Sendable {
    /// Captures the current display topology, combining standard CoreGraphics online displays
    /// and SkyLight's full display list (which includes soft-disconnected panels).
    func captureTopology(cachedBuiltInID: UInt32?) -> DisplayTopology

    /// Soft-disconnects the built-in display within the current login session (`.forSession`).
    /// Must throw `.unsafeNoExternalDisplay` if no physical external display is currently online.
    /// - Returns: The display ID that was disconnected (or was already offline while safe).
    @discardableResult
    func disconnectBuiltIn(cachedBuiltInID: UInt32?) throws -> UInt32

    /// Re-enables the built-in display within the current login session (`.forSession`),
    /// retrying across transient WindowServer re-enumeration windows if needed.
    /// - Returns: The display ID that was restored.
    @discardableResult
    func restoreBuiltIn(cachedBuiltInID: UInt32?, maxAttempts: Int) throws -> UInt32
}
