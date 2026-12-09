import Foundation

/// Lightweight persistent preferences backed by `UserDefaults`
/// (`~/Library/Preferences/com.unclam.app.plist` in standard app execution).
public final class PreferencesStore: @unchecked Sendable {
    public static let defaultSuiteName = "com.unclam.app"
    /// Cross-process distributed notification posted when CLI commands (e.g. `--restore`) mutate persisted state.
    public static let externalStateDidChangeNotification = Notification.Name("com.unclam.app.stateDidChange")

    private enum Keys {
        static let singleExternalModeEnabled = "isSingleExternalModeEnabled"
        static let confirmedFirstDisconnect = "hasConfirmedFirstDisconnect"
        static let lastKnownBuiltInDisplayID = "lastKnownBuiltInDisplayID"
    }

    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults? = nil) {
        if let defaults {
            self.defaults = defaults
        } else if Bundle.main.bundleIdentifier == Self.defaultSuiteName {
            self.defaults = .standard
        } else {
            self.defaults = UserDefaults(suiteName: Self.defaultSuiteName) ?? .standard
        }
    }

    /// Master switch: when true, built-in display stays soft-disconnected whenever an external monitor is online.
    /// Defaults to `true`.
    public var isSingleExternalModeEnabled: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            if defaults.object(forKey: Keys.singleExternalModeEnabled) == nil {
                return true
            }
            return defaults.bool(forKey: Keys.singleExternalModeEnabled)
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            defaults.set(newValue, forKey: Keys.singleExternalModeEnabled)
        }
    }

    /// Whether the user has passed the one-time 15-second first-disconnect safety confirmation dialog.
    public var hasConfirmedFirstDisconnect: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return defaults.bool(forKey: Keys.confirmedFirstDisconnect)
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            defaults.set(newValue, forKey: Keys.confirmedFirstDisconnect)
        }
    }

    /// Persisted built-in display ID so recovery works even when WindowServer hides offline panels behind `'unkn'`.
    public var lastKnownBuiltInDisplayID: UInt32? {
        get {
            lock.lock()
            defer { lock.unlock() }
            guard let number = defaults.object(forKey: Keys.lastKnownBuiltInDisplayID) as? NSNumber else {
                return nil
            }
            let value = number.uint32Value
            return value > 0 && value != DisplayDescriptor.invalidSentinel ? value : nil
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            if let newValue, newValue > 0, newValue != DisplayDescriptor.invalidSentinel {
                defaults.set(NSNumber(value: newValue), forKey: Keys.lastKnownBuiltInDisplayID)
            } else {
                defaults.removeObject(forKey: Keys.lastKnownBuiltInDisplayID)
            }
        }
    }
}
