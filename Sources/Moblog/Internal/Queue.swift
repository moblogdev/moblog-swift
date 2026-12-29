import Foundation

/// A file that is appended to. The tests have a disk that gets full.
protocol Appender {
    func write(_ bytes: [UInt8]) throws

    /// Cuts the file back to its first `size` bytes.
    func truncate(_ size: Int) throws
}

/// Makes an empty file, to append to.
typealias Disk = @Sendable (URL) throws -> any Appender

struct RealFile: Appender {
    private let file: FileHandle // closed when nothing holds it

    init(_ url: URL) throws {
        guard Home.make(file: url) else { throw CocoaError(.fileWriteUnknown) }
        file = try FileHandle(forWritingTo: url)
    }

    func write(_ bytes: [UInt8]) throws { try file.write(contentsOf: bytes) }

    func truncate(_ size: Int) throws { try file.truncate(atOffset: UInt64(size)) }
}

/// The events that aren't sent yet, on disk (docs/sdk-mobile.md › The queue on disk). A file is a batch as ingest reads
/// it, but for when it is sent: its ID and resource, then its events, appended one by one. The open file is
/// `<number>.open`; closed, it is `<number>_<time of its last event>.batch`, never changes, and waits its turn. How far
/// the clock was off that its events were logged by is in the name too, once it is known, and never changes after:
/// `_<milliseconds>_<round trip>`.
final class Queue: @unchecked Sendable {
    static let maxEvents = 500
    static let maxFile = 256 * 1_024
    static let maxAge: Int64 = 7 * 24 * 3_600_000 // Free's retention: ingest drops older events

    /// A closed file. `phone` is the clock of its events (``IngestClock/phone()``), nil when an earlier run logged them.
    struct Batch {
        let file: URL
        let number: Int64
        let last: Int64
        let size: Int
        let offset: Offset?
        var phone: Int64?
    }

    private struct Open {
        let file: URL
        let number: Int64
        let out: any Appender
        let offset: Offset?
        let phone: Int64
        var size = 0
        var events = 0
        var last: Int64 = 0
    }

    private let folder: URL
    private let maxBytes: Int
    private let resource: @Sendable () -> Resource
    private let clock: IngestClock
    private let disk: Disk

    /// The writer appends while the sender takes files away. It is taken again by what already has it.
    private let lock = NSRecursiveLock()
    private var closed: [Batch] = []
    private var open: Open?
    private var number: Int64 = 0

    /// The number of the file that is being sent.
    private var sending: Int64?

    /// What the files take, the open one too.
    private var bytes = 0

    init(_ folder: URL, maxBytes: Int, clock: IngestClock, disk: @escaping Disk, resource: @escaping @Sendable () -> Resource) {
        self.folder = folder
        self.maxBytes = maxBytes
        self.clock = clock
        self.disk = disk
        self.resource = resource
    }

    /// Finds what earlier runs left: before the first ``append(_:time:phone:)``. A file that was open as its run ended is
    /// cut after its last whole event, and closed. What isn't ours is deleted.
    func load() {
        lock.withLock {
            Home.make(folder)
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
                let file = folder.appendingPathComponent(name)
                guard let found = Self.parse(name) else {
                    remove(file)
                    continue
                }
                number = max(number, found.number) // also of one that can't be read now
                if let last = found.last {
                    let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                    closed.append(Batch(file: file, number: found.number, last: last, size: size, offset: found.offset))
                } else if let batch = repair(file, found.number, found.offset) {
                    closed.append(batch)
                }
            }
            closed.sort { $0.number < $1.number }
            bytes = closed.reduce(0) { $0 + $1.size }
            trim()
        }
    }

    /// Appends an event, encoded by ``Encoder/event(_:)``, which was logged when the phone's clock was `phone`
    /// (``IngestClock/phone()``). Returns false when the disk didn't take it.
    func append(_ event: [UInt8], time: Int64, phone: Int64) -> Bool {
        lock.withLock {
            // A file's events have one clock. One without events isn't closed, but goes.
            if let open, abs(open.phone - phone) >= IngestClock.set {
                if open.events == 0 { abandon(open) } else { close() }
            }
            guard var to = try? open ?? create(phone) else { return false }
            do {
                try to.out.write(event)
            } catch {
                // Part of it may be there.
                if (try? to.out.truncate(to.size)) == nil { abandon(to) }
                return false
            }
            to.size += event.count
            to.events += 1
            to.last = max(time, 0)
            open = to
            bytes += event.count
            if to.events >= Self.maxEvents || to.size >= Self.maxFile { close() }
            trim()
            return true
        }
    }

    /// A file with only this event, of another version of the app than this run's, it may be. Its clock isn't known: the
    /// file is sent with today's offset. Returns false when the disk didn't take it.
    func put(_ event: [UInt8], time: Int64, _ resource: Resource) -> Bool {
        lock.withLock {
            number += 1
            let file = folder.appendingPathComponent("\(number).open")
            let bytes = Encoder.header(newId(), resource) + event
            Home.make(folder)
            guard let out = try? disk(file), (try? out.write(bytes)) != nil else {
                remove(file)
                return false
            }
            let to = folder.appendingPathComponent(Self.name(number, max(time, 0), nil))
            guard rename(file, to) else { return true } // the next launch finds it
            closed.append(Batch(file: to, number: number, last: max(time, 0), size: bytes.count, offset: nil))
            self.bytes += bytes.count
            trim()
            return true
        }
    }

    /// Whether a closed file waits for its turn: not the one that is being sent.
    var waiting: Bool { lock.withLock { closed.contains { $0.number != sending } } }

    var isEmpty: Bool { lock.withLock { closed.isEmpty && (open?.events ?? 0) == 0 } }

    /// Closes the open file, if it has events: it can be sent then.
    func close() {
        lock.withLock {
            guard let from = open, from.events > 0 else { return }
            open = nil
            let offset = from.offset ?? clock.offset(from.phone)
            let to = folder.appendingPathComponent(Self.name(from.number, from.last, offset))
            // Not renamed, it is found again at the next start, as if the app had been killed.
            if rename(from.file, to) {
                closed.append(Batch(file: to, number: from.number, last: from.last, size: from.size, offset: offset, phone: from.phone))
            } else {
                bytes -= from.size
            }
        }
    }

    /// The oldest closed file, to send: ``done(_:)`` or ``keep()`` comes next. Those too old for ingest are deleted.
    func next() -> Batch? {
        lock.withLock {
            while !closed.isEmpty {
                settle()
                let first = closed[0]
                if first.last + (first.offset?.millis ?? 0) >= clock.now() - Self.maxAge {
                    sending = first.number
                    return first
                }
                delete(first)
            }
            return nil
        }
    }

    /// Chooses the offset of the first file's events, before it is first sent: ingest finds a batch that is sent again by
    /// its events' times. One that an earlier run left, and never measured, gets today's.
    private func settle() {
        let first = closed[0]
        guard first.offset == nil, let offset = clock.offset(first.phone ?? clock.phone()) else { return }
        let to = folder.appendingPathComponent(Self.name(first.number, first.last, offset))
        closed[0] = Batch(file: rename(first.file, to) ? to : first.file, number: first.number, last: first.last, size: first.size, offset: offset)
    }

    /// The batch was stored, or never will be.
    func done(_ batch: Batch) {
        lock.withLock {
            sending = nil
            if closed.contains(where: { $0.number == batch.number }) { delete(batch) } else { remove(batch.file) }
        }
    }

    /// The batch goes again later.
    func keep() {
        lock.withLock {
            sending = nil
            trim()
        }
    }

    /// Leaves a file that can't be read to the next launch, which finds it again. ``keep()`` comes next.
    func leave(_ batch: Batch) {
        lock.withLock {
            guard let i = closed.firstIndex(where: { $0.number == batch.number }) else { return }
            closed.remove(at: i)
            bytes -= batch.size
        }
    }

    /// Deletes everything.
    func clear() {
        lock.withLock {
            open = nil
            closed = []
            bytes = 0
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] { remove(folder.appendingPathComponent(name)) }
        }
    }

    private func create(_ phone: Int64) throws -> Open {
        number += 1
        let offset = clock.offset(phone)
        let file = folder.appendingPathComponent("\(number)\(Self.suffix(offset)).open")
        Home.make(folder)
        let start = Encoder.header(newId(), resource())
        do {
            var to = Open(file: file, number: number, out: try disk(file), offset: offset, phone: phone)
            try to.out.write(start)
            to.size = start.count
            bytes += to.size
            open = to
            return to
        } catch {
            remove(file)
            throw error
        }
    }

    /// The disk failed in the middle of an event, and the file can't be cut: it is read, and cut, as after a crash.
    private func abandon(_ from: Open) {
        open = nil
        bytes -= from.size
        if let batch = repair(from.file, from.number, from.offset) {
            closed.append(batch)
            bytes += batch.size
        }
    }

    private func trim() {
        while bytes > maxBytes, let oldest = closed.first(where: { $0.number != sending }) { delete(oldest) }
    }

    private func delete(_ batch: Batch) {
        closed.removeAll { $0.number == batch.number }
        remove(batch.file)
        bytes -= batch.size
    }

    /// Closes a file that its run left open, or deletes it when it has no whole event. One that can't be read, cut or
    /// renamed now stays for a later launch: this one may be from before the phone's first unlock.
    private func repair(_ file: URL, _ number: Int64, _ offset: Offset?) -> Batch? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        guard let whole = Whole.read([UInt8](data)) else {
            remove(file)
            return nil
        }
        guard let handle = try? FileHandle(forWritingTo: file), (try? handle.truncate(atOffset: UInt64(whole.size))) != nil else { return nil }
        let to = folder.appendingPathComponent(Self.name(number, whole.last, offset))
        return rename(file, to) ? Batch(file: to, number: number, last: whole.last, size: whole.size, offset: offset) : nil
    }

    private func remove(_ file: URL) { try? FileManager.default.removeItem(at: file) }

    private func rename(_ from: URL, _ to: URL) -> Bool { Foundation.rename(from.path, to.path) == 0 }

    private static func name(_ number: Int64, _ last: Int64, _ offset: Offset?) -> String { "\(number)_\(last)\(suffix(offset)).batch" }

    private static func suffix(_ offset: Offset?) -> String { offset.map { "_\($0.millis)_\($0.roundTrip)" } ?? "" }

    /// What a file's name says. `last` is nil for one that is open.
    private static func parse(_ name: String) -> (number: Int64, last: Int64?, offset: Offset?)? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        let texts = parts[0].split(separator: "_", omittingEmptySubsequences: false)
        let numbers = texts.compactMap { wholeNumber($0) }
        guard parts.count == 2, numbers.count == texts.count, numbers[0] > 0 else { return nil }
        switch (parts[1], numbers.count) {
        case ("open", 1): return (numbers[0], nil, nil)
        case ("open", 3): return (numbers[0], nil, Offset(millis: numbers[1], roundTrip: numbers[2]))
        case ("batch", 2): return (numbers[0], numbers[1], nil)
        case ("batch", 4): return (numbers[0], numbers[1], Offset(millis: numbers[2], roundTrip: numbers[3]))
        default: return nil
        }
    }
}

/// What is whole in a file that was cut anywhere: how much of it, and when its last event was logged.
struct Whole {
    let size: Int
    let last: Int64

    /// Nil when there is no whole event.
    static func read(_ file: [UInt8]) -> Whole? {
        var fields = Fields(bytes: file[...])
        guard let id = fields.next(), id.number == Encoder.batchId, let resource = fields.next(), resource.number == Encoder.resource else { return nil }
        var whole: Whole?
        while let event = fields.next(), event.number == Encoder.events {
            var time: Int64?
            var inside = Fields(bytes: event.value)
            while let field = inside.next() {
                if field.number == Encoder.eventTime, field.value.count == 8 {
                    time = Int64(bitPattern: field.value.reversed().reduce(0) { $0 << 8 | UInt64($1) }) / 1_000_000
                }
            }
            guard let time, time >= 0, inside.bytes.isEmpty else { break }
            whole = Whole(size: event.value.endIndex, last: time)
        }
        return whole
    }

    /// Goes over the fields of a message.
    private struct Fields {
        /// What is left of it.
        var bytes: ArraySlice<UInt8>

        /// Nil at the end, and at what isn't a field: `bytes` still has that one then.
        mutating func next() -> (number: Int, value: ArraySlice<UInt8>)? {
            var rest = bytes
            guard let tag = Self.varint(&rest), let kind = Proto.Kind(rawValue: Int(tag & 7)), let number = Int(exactly: tag >> 3), number > 0 else { return nil }
            let length: Int
            switch kind {
            case .varint:
                var after = rest
                guard Self.varint(&after) != nil else { return nil }
                length = rest.count - after.count
            case .fixed64: length = 8
            case .fixed32: length = 4
            case .bytes:
                guard let said = Self.varint(&rest).flatMap({ Int(exactly: $0) }) else { return nil }
                length = said
            }
            guard length <= rest.count else { return nil }
            bytes = rest.dropFirst(length)
            return (number, rest.prefix(length))
        }

        private static func varint(_ from: inout ArraySlice<UInt8>) -> UInt64? {
            var value: UInt64 = 0
            for shift in stride(from: 0, to: 64, by: 7) {
                guard let byte = from.popFirst() else { return nil }
                value |= UInt64(byte & 0x7f) << UInt64(shift)
                if byte < 0x80 { return value }
            }
            return nil
        }
    }
}
