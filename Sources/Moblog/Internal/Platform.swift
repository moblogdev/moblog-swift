import Foundation

/// The phone's clocks.
protocol Time: Sendable {
    /// What the phone says the time is, in Unix milliseconds. It can be set.
    func wall() -> Int64

    /// Milliseconds that only go on, also while the phone sleeps.
    func steady() -> Int64
}

struct Clocks: Time {
    // Not systemUptime or mach_absolute_time: Apple asks for a reason, and they stop while the phone sleeps.
    private let start = ContinuousClock.now

    func wall() -> Int64 { Int64(Date().timeIntervalSince1970 * 1_000) }

    func steady() -> Int64 {
        let (seconds, attoseconds) = (ContinuousClock.now - start).components
        return seconds * 1_000 + attoseconds / 1_000_000_000_000_000
    }
}

/// The SDK's two queues: one for the disk, one for the network, which may wait long.
protocol Background: Sendable {
    /// Runs a task on the writer's queue, after what it was given before.
    func write(after millis: Int64, _ task: @escaping @Sendable () -> Void)

    /// Runs a task on the sender's queue. Returns how to take it back.
    func send(after millis: Int64, _ task: @escaping @Sendable () -> Void) -> () -> Void
}

extension Background {
    func write(_ task: @escaping @Sendable () -> Void) { write(after: 0, task) }
}

struct Queues: Background {
    private let writer = DispatchQueue(label: "dev.moblog.writer", qos: .utility, autoreleaseFrequency: .workItem)
    private let sender = DispatchQueue(label: "dev.moblog.sender", qos: .utility, autoreleaseFrequency: .workItem)

    func write(after millis: Int64, _ task: @escaping @Sendable () -> Void) { _ = run(on: writer, after: millis, task) }

    func send(after millis: Int64, _ task: @escaping @Sendable () -> Void) -> () -> Void { run(on: sender, after: millis, task) }

    private func run(on queue: DispatchQueue, after millis: Int64, _ task: @escaping @Sendable () -> Void) -> () -> Void {
        let work = DispatchWorkItem(block: task)
        if millis <= 0 {
            queue.async(execute: work)
        } else {
            queue.asyncAfter(deadline: .now() + .milliseconds(Int(millis)), execute: work)
        }
        return work.cancel
    }
}

/// A value that threads share.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    func with<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&stored) } }
}

/// Swift ends the app when a number doesn't fit, and what is read from a file or an answer can be anything. In
/// milliseconds this is the year 2255, which as nanoseconds still fits.
let mostMillis: Int64 = 9_000_000_000_000

/// A whole number in a file's name or in an answer, or nil when it isn't one that the SDK writes.
func wholeNumber(_ text: some StringProtocol) -> Int64? {
    Int64(text).flatMap { (-mostMillis...mostMillis).contains($0) ? $0 : nil }
}

func nanos(_ millis: Int64) -> Int64 { min(max(millis, -mostMillis), mostMillis) * 1_000_000 }

func hex(_ bytes: some Sequence<UInt8>) -> String {
    let digits = Array("0123456789abcdef".utf8)
    return String(decoding: bytes.flatMap { [digits[Int($0 >> 4)], digits[Int($0 & 15)]] }, as: UTF8.self)
}

/// A W3C trace or span ID in lower case, or nil when it isn't one (all zeros isn't).
func hexId(_ text: String, length: Int) -> String? {
    guard text.utf8.count == length else { return nil }
    let id = text.lowercased()
    return id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } && id.utf8.contains { $0 != 48 } ? id : nil
}

func newId() -> String { UUID().uuidString.lowercased() }
