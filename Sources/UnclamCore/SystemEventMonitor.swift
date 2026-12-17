import AppKit
import CoreGraphics
import Foundation
import IOKit

/// High-level system hardware and power lifecycle events consumed by `DisplayCoordinator`.
public enum SystemEvent: Equatable, Sendable {
    case displayTopologyChanged
    case screensDidSleep
    case screensDidWake
    case systemWillSleep
    case systemDidWake
    case sessionLocked
    case sessionBecameActive
    case sessionUnlocked
    case clamshellStateChanged
}

@MainActor
public protocol SystemEventMonitoring: AnyObject {
    var isSessionUnlocked: Bool { get }
    func start(handler: @escaping @MainActor (SystemEvent) -> Void)
    func stop()
}

/// Production monitor bridging CoreGraphics display reconfiguration callbacks,
/// `NSWorkspace` sleep/wake/session notifications, `DistributedNotificationCenter` screen lock and unlock,
/// and kernel `IOKit` (`IODisplayWrangler` & `IOPMrootDomain`) signals onto `@MainActor`.
@MainActor
public final class MacSystemEventMonitor: NSObject, SystemEventMonitoring {
    private static let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")
    private static let screenUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")
    /// `iokit_common_msg(0x210)` (`kIOMessageDeviceWillPowerOff`)
    private static let ioMessageDeviceWillPowerOff: UInt32 = 0xE000_0210
    /// `iokit_common_msg(0x230)` (`kIOMessageDeviceHasPoweredOn`)
    private static let ioMessageDeviceHasPoweredOn: UInt32 = 0xE000_0230

    private var eventHandler: (@MainActor (SystemEvent) -> Void)?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isDisplayCallbackRegistered = false
    private var screenParametersObserver: NSObjectProtocol?
    private var screenLocked = false
    private var ioNotificationPort: IONotificationPortRef?
    private var displayWranglerNotification: io_object_t = IO_OBJECT_NULL
    private var rootDomainNotification: io_object_t = IO_OBJECT_NULL
    private var lastKnownClamshellClosed: Bool?

    public override init() {
        super.init()
    }

    /// A Mac can wake without a password prompt or an unlock notification. Check the
    /// console as well, since activating a session alone does not dismiss its lock screen.
    public var isSessionUnlocked: Bool {
        guard !screenLocked, let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true
            && session[kCGSessionLoginDoneKey as String] as? Bool == true
            && session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    public func start(handler: @escaping @MainActor (SystemEvent) -> Void) {
        stop()
        self.eventHandler = handler
        self.lastKnownClamshellClosed = SystemSkyLightBackend.querySystemClamshellClosed()

        registerDisplayCallback()
        registerWorkspaceNotifications()
        for name in [Self.screenLockedNotification, Self.screenUnlockedNotification] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(handleScreenLockChange(_:)), name: name,
                object: nil, suspensionBehavior: .deliverImmediately
            )
        }
        registerIOKitNotifications()
    }

    public func stop() {
        unregisterIOKitNotifications()
        DistributedNotificationCenter.default().removeObserver(self)
        screenLocked = false
        unregisterDisplayCallback()

        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        lastKnownClamshellClosed = nil
        eventHandler = nil
    }

    private func emit(_ event: SystemEvent, source: String) {
        UnclamLogger.events.notice("Event \(String(describing: event), privacy: .public) via \(source, privacy: .public)")
        eventHandler?(event)
    }

    private func registerWorkspaceNotifications() {
        let center = NSWorkspace.shared.notificationCenter
        let mappings: [(Notification.Name, SystemEvent, String)] = [
            (NSWorkspace.screensDidSleepNotification, .screensDidSleep, "NSWorkspace.screensDidSleep"),
            (NSWorkspace.screensDidWakeNotification, .screensDidWake, "NSWorkspace.screensDidWake"),
            (NSWorkspace.willSleepNotification, .systemWillSleep, "NSWorkspace.willSleep"),
            (NSWorkspace.didWakeNotification, .systemDidWake, "NSWorkspace.didWake"),
            (NSWorkspace.sessionDidBecomeActiveNotification, .sessionBecameActive, "NSWorkspace.sessionDidBecomeActive")
        ]

        for (name, event, label) in mappings {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.emit(event, source: label)
                }
            }
            workspaceObservers.append(token)
        }
    }

    @objc nonisolated private func handleScreenLockChange(_ notification: Notification) {
        let name = notification.name
        let deliver: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.eventHandler != nil else { return }
            self.screenLocked = name == Self.screenLockedNotification
            self.emit(self.screenLocked ? .sessionLocked : .sessionUnlocked, source: name.rawValue)
        }
        if Thread.isMainThread {
            MainActor.assumeIsolated { deliver() }
        } else {
            DispatchQueue.main.async(execute: deliver)
        }
    }

    private func registerDisplayCallback() {
        guard !isDisplayCallbackRegistered else { return }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let err = CGDisplayRegisterReconfigurationCallback(Self.reconfigurationTrampoline, userInfo)
        if err == .success {
            isDisplayCallbackRegistered = true
            return
        }

        UnclamLogger.events.error("Display callback registration failed (CGError=\(err.rawValue)), using AppKit notifications")
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.emit(.displayTopologyChanged, source: "NSApplication.didChangeScreenParameters")
            }
        }
    }

    private func unregisterDisplayCallback() {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
        guard isDisplayCallbackRegistered else { return }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRemoveReconfigurationCallback(Self.reconfigurationTrampoline, userInfo)
        isDisplayCallbackRegistered = false
    }

    private func registerIOKitNotifications() {
        guard ioNotificationPort == nil else { return }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            UnclamLogger.events.error("IONotificationPortCreate returned nil")
            return
        }
        IONotificationPortSetDispatchQueue(port, DispatchQueue.main)
        self.ioNotificationPort = port

        let refCon = Unmanaged.passUnretained(self).toOpaque()

        // 1. Kernel display power state (`Display is turned off` / `Display is turned on`)
        let wrangler = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IODisplayWrangler"))
        if wrangler != IO_OBJECT_NULL {
            var notif: io_object_t = IO_OBJECT_NULL
            let kr = IOServiceAddInterestNotification(
                port,
                wrangler,
                kIOGeneralInterest,
                Self.displayWranglerTrampoline,
                refCon,
                &notif
            )
            IOObjectRelease(wrangler)
            if kr == KERN_SUCCESS {
                self.displayWranglerNotification = notif
            } else {
                UnclamLogger.events.error("IODisplayWrangler interest registration failed (kr=\(kr))")
            }
        }

        // 2. Physical lid clamshell sensor (`AppleClamshellState` on `IOPMrootDomain`)
        let rootDomain = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        if rootDomain != IO_OBJECT_NULL {
            var notif: io_object_t = IO_OBJECT_NULL
            let kr = IOServiceAddInterestNotification(
                port,
                rootDomain,
                kIOGeneralInterest,
                Self.rootDomainTrampoline,
                refCon,
                &notif
            )
            IOObjectRelease(rootDomain)
            if kr == KERN_SUCCESS {
                self.rootDomainNotification = notif
            } else {
                UnclamLogger.events.error("IOPMrootDomain interest registration failed (kr=\(kr))")
            }
        }
    }

    private func unregisterIOKitNotifications() {
        if displayWranglerNotification != IO_OBJECT_NULL {
            IOObjectRelease(displayWranglerNotification)
            displayWranglerNotification = IO_OBJECT_NULL
        }
        if rootDomainNotification != IO_OBJECT_NULL {
            IOObjectRelease(rootDomainNotification)
            rootDomainNotification = IO_OBJECT_NULL
        }
        if let port = ioNotificationPort {
            IONotificationPortDestroy(port)
            ioNotificationPort = nil
        }
    }

    private func handleClamshellCheckFromIOKit() {
        guard ioNotificationPort != nil else { return }
        let currentClosed = SystemSkyLightBackend.querySystemClamshellClosed()
        if lastKnownClamshellClosed != currentClosed {
            lastKnownClamshellClosed = currentClosed
            emit(.clamshellStateChanged, source: "IOPMrootDomain(clamshellClosed=\(currentClosed))")
        }
    }

    private static let displayWranglerTrampoline: IOServiceInterestCallback = { refCon, _, messageType, _ in
        guard let refCon else { return }
        let monitorAddr = Int(bitPattern: refCon)
        MainActor.assumeIsolated {
            guard let ptr = UnsafeMutableRawPointer(bitPattern: monitorAddr) else { return }
            let monitor = Unmanaged<MacSystemEventMonitor>.fromOpaque(ptr).takeUnretainedValue()
            guard monitor.ioNotificationPort != nil else { return }
            switch messageType {
            case MacSystemEventMonitor.ioMessageDeviceWillPowerOff:
                monitor.emit(.screensDidSleep, source: "IODisplayWrangler.WillPowerOff")
            case MacSystemEventMonitor.ioMessageDeviceHasPoweredOn:
                monitor.emit(.screensDidWake, source: "IODisplayWrangler.HasPoweredOn")
            default:
                break
            }
        }
    }

    private static let rootDomainTrampoline: IOServiceInterestCallback = { refCon, _, _, _ in
        guard let refCon else { return }
        let monitorAddr = Int(bitPattern: refCon)
        MainActor.assumeIsolated {
            guard let ptr = UnsafeMutableRawPointer(bitPattern: monitorAddr) else { return }
            let monitor = Unmanaged<MacSystemEventMonitor>.fromOpaque(ptr).takeUnretainedValue()
            monitor.handleClamshellCheckFromIOKit()
        }
    }

    private static let reconfigurationTrampoline: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        // Ignore pre-transaction `beginConfigurationFlag`; react once WindowServer commits the topology change.
        guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
        // The monitor can be stopped and released before the queued block runs.
        let monitor = Unmanaged<MacSystemEventMonitor>.fromOpaque(userInfo).takeUnretainedValue()
        DispatchQueue.main.async { [weak monitor] in
            guard let monitor, monitor.isDisplayCallbackRegistered else { return }
            monitor.emit(.displayTopologyChanged, source: "CGDisplayReconfigurationCallback")
        }
    }
}
