import Foundation

/// Handle for cancelling a scheduled delayed task.
public protocol CancellableTimer: AnyObject {
    func cancel()
}

/// Time & delayed execution abstraction on `@MainActor` so debounce and wake windows
/// behave deterministically in both production and unit tests.
@MainActor
public protocol TimerScheduling: AnyObject {
    var now: Date { get }
    @discardableResult
    func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> CancellableTimer
}

private final class DispatchWorkItemTimer: CancellableTimer {
    private var workItem: DispatchWorkItem?

    init(workItem: DispatchWorkItem) {
        self.workItem = workItem
    }

    func cancel() {
        workItem?.cancel()
        workItem = nil
    }
}

/// Production `@MainActor` scheduler backed by `DispatchQueue.main`.
@MainActor
public final class MainQueueTimerScheduler: TimerScheduling {
    public init() {}

    public var now: Date {
        Date()
    }

    @discardableResult
    public func schedule(after delay: TimeInterval, action: @escaping @MainActor () -> Void) -> CancellableTimer {
        let clamped = max(0, delay)
        let item = DispatchWorkItem {
            MainActor.assumeIsolated {
                action()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + clamped, execute: item)
        return DispatchWorkItemTimer(workItem: item)
    }
}
