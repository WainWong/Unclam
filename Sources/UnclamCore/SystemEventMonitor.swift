import AppKit
import CoreGraphics
import Foundation

/// High-level system hardware and power lifecycle events consumed by `DisplayCoordinator`.
public enum SystemEvent: Equatable, Sendable {
    case displayTopologyChanged
    case screensDidSleep
    case screensDidWake
    case systemWillSleep
    case systemDidWake
}

@MainActor
public protocol SystemEventMonitoring: AnyObject {
    func start(handler: @escaping @MainActor (SystemEvent) -> Void)
    func stop()
}

/// Production monitor bridging CoreGraphics display reconfiguration callbacks and
/// `NSWorkspace` screen/system sleep-wake notifications onto `@MainActor`.
@MainActor
public final class MacSystemEventMonitor: SystemEventMonitoring {
    private var eventHandler: (@MainActor (SystemEvent) -> Void)?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var isCallbackRegistered = false

    public init() {}

    public func start(handler: @escaping @MainActor (SystemEvent) -> Void) {
        stop()
        self.eventHandler = handler

        registerDisplayCallback()
        registerWorkspaceNotifications()
    }

    public func stop() {
        unregisterDisplayCallback()
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        eventHandler = nil
    }

    private func emit(_ event: SystemEvent) {
        eventHandler?(event)
    }

    private func registerWorkspaceNotifications() {
        let center = NSWorkspace.shared.notificationCenter
        let mappings: [(Notification.Name, SystemEvent)] = [
            (NSWorkspace.screensDidSleepNotification, .screensDidSleep),
            (NSWorkspace.screensDidWakeNotification, .screensDidWake),
            (NSWorkspace.willSleepNotification, .systemWillSleep),
            (NSWorkspace.didWakeNotification, .systemDidWake)
        ]

        for (name, event) in mappings {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.emit(event)
                }
            }
            workspaceObservers.append(token)
        }
    }

    private func registerDisplayCallback() {
        guard !isCallbackRegistered else { return }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        let err = CGDisplayRegisterReconfigurationCallback(Self.reconfigurationTrampoline, userInfo)
        if err == .success {
            isCallbackRegistered = true
        }
    }

    private func unregisterDisplayCallback() {
        guard isCallbackRegistered else { return }
        let userInfo = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRemoveReconfigurationCallback(Self.reconfigurationTrampoline, userInfo)
        isCallbackRegistered = false
    }

    private static let reconfigurationTrampoline: CGDisplayReconfigurationCallBack = { _, flags, userInfo in
        // Ignore pre-transaction `beginConfigurationFlag`; react once WindowServer commits the topology change.
        guard !flags.contains(.beginConfigurationFlag), let userInfo else { return }
        let monitorAddr = Int(bitPattern: userInfo)
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard let ptr = UnsafeMutableRawPointer(bitPattern: monitorAddr) else { return }
                let monitor = Unmanaged<MacSystemEventMonitor>.fromOpaque(ptr).takeUnretainedValue()
                guard monitor.isCallbackRegistered else { return }
                monitor.emit(.displayTopologyChanged)
            }
        }
    }
}
