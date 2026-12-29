import Foundation

/// A serial queue for one recorder's Core Audio graph work, with a time limit
/// on every call made from outside it (#8). Upstream found that teardown can
/// wedge when a Bluetooth device disappears mid-call; waiting forever would
/// freeze the menu bar, and the watchdog with it.
final class ControlQueue: @unchecked Sendable {
    /// Long enough for an engine or tap to start on a slow device, short
    /// enough that a wedged one costs a few seconds, not the session.
    static let timeout: TimeInterval = 5

    let queue: DispatchQueue
    private let key = DispatchSpecificKey<Bool>()

    init(label: String) {
        queue = DispatchQueue(label: label)
        queue.setSpecific(key: key, value: true)
    }

    struct TimedOut: Error, CustomStringConvertible {
        var description: String { "Core Audio didn't respond within \(Int(ControlQueue.timeout)) s" }
    }

    /// Run `work` on the queue and wait for it, at most `timeout`. Throws
    /// `TimedOut` if it didn't finish in time, and whatever `work` throws.
    /// Called from the queue itself, runs inline.
    func run<T>(_ work: @escaping () throws -> T) throws -> T {
        if DispatchQueue.getSpecific(key: key) == true { return try work() }
        let box = ControlResultBox<T>()
        let done = DispatchSemaphore(value: 0)
        let task = UncheckedSendable(work)
        queue.async {
            box.result = Result { try task.value() }
            done.signal()
        }
        guard done.wait(timeout: .now() + Self.timeout) == .success, let result = box.result else {
            throw TimedOut()
        }
        return try result.get()
    }
}

/// Written once on a control queue, read after its semaphore.
final class ControlResultBox<T>: @unchecked Sendable {
    var result: Result<T, Error>?
}

/// A value only ever used on one serial queue at a time.
struct UncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// A reference readable from any thread: the recorder's current segment,
/// which the watchdog reads every second without queuing behind Core Audio.
final class Locked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T

    init(_ value: T) { stored = value }

    var value: T {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
