import Foundation

/// What the events of a file have in common (proto Resource).
struct Resource {
    var appId: String
    var appVersion: String?
    var appBuild: String?
    var environment: String?
    var platform = "ios"
    var installId: String
    var osVersion: String?
    var model: String?
    var manufacturer: String?
    var locale: String?
    var timezone: String?
    var sdkName: String
    var sdkVersion: String
}

/// What the phone is connected by (proto Network).
enum Network: Int64 { case wifi = 1, cellular, ethernet, offline, other }

/// An event as it is written.
struct Record {
    let id: String
    let time: Int64
    let level: Moblog.Level
    let message: String
    let session: String
    let seq: Int
    let user: String?
    let network: Network?
    let onScreen: Bool?
    let attributes: Value.Map
}

/// Encodes batches (proto/moblog/ingest/v1, Batch).
enum Encoder {
    static let batchId = 1
    static let resource = 3
    static let events = 4
    static let eventTime = 2
    private static let maxMessage = 8_000 // characters
    private static let maxValue = 8_000 // bytes: ingest cuts at 8 KiB
    private static let maxAttributes = 100

    /// An event's most, encoded. Ingest drops one over 64 KiB.
    private static let maxEvent = 60_000

    /// How a file starts: which batch it is, and what its events have in common.
    static func header(_ id: String, _ of: Resource) -> [UInt8] {
        var out = Proto()
        out.string(batchId, id)
        out.message(resource) {
            $0.message(1) {
                $0.string(1, of.appId)
                $0.string(2, of.appVersion)
                $0.string(3, of.appBuild)
                $0.string(4, of.environment)
            }
            $0.message(2) {
                $0.string(1, of.installId)
                $0.string(2, of.platform)
                $0.string(3, of.osVersion)
                $0.string(4, of.model)
                $0.string(5, of.manufacturer)
                $0.string(6, of.locale)
                $0.string(7, of.timezone)
            }
            $0.message(3) {
                $0.string(1, of.sdkName)
                $0.string(2, of.sdkVersion)
            }
        }
        return out.bytes
    }

    /// What goes before a file in the request: when it is sent, and how far that clock is off.
    static func sending(at millis: Int64, _ offset: Offset?) -> [UInt8] {
        var out = Proto()
        out.fixed64(2, UInt64(max(nanos(millis), 0)))
        if let offset {
            out.message(5) {
                $0.signed(1, nanos(offset.millis))
                $0.integer(2, nanos(offset.roundTrip))
            }
        }
        return out.bytes
    }

    /// The event as a file has it, one more of its batch's events.
    static func event(_ e: Record) -> [UInt8] {
        let bytes = event(e, e.attributes)
        return bytes.count <= maxEvent ? bytes : event(e, ["moblog.error": .text("the attributes were too large")])
    }

    private static func event(_ e: Record, _ attributes: Value.Map) -> [UInt8] {
        var out = Proto()
        out.message(events) { out in
            out.string(1, e.id)
            out.fixed64(eventTime, UInt64(max(nanos(e.time), 0)))
            out.integer(3, Int64(e.level.rawValue))
            out.string(4, e.message.cut(maxMessage))
            out.string(5, e.session)
            out.integer(6, Int64(e.seq))
            out.string(7, e.user)
            if let network = e.network { out.integer(8, network.rawValue) }
            if let onScreen = e.onScreen { out.integer(9, onScreen ? 1 : 2) }
            // The trace is a field of the event's own; what isn't an ID stays an attribute.
            var rest = attributes
            let trace = id(&rest, "trace_id", 32)
            let span = id(&rest, "span_id", 16)
            let some = rest.count <= maxAttributes ? Array(rest) : Array(rest.sorted { $0.key < $1.key }.prefix(maxAttributes))
            for (key, value) in some { entry(&out, 10, key, value) }
            out.string(11, trace)
            out.string(12, span)
        }
        return out.bytes
    }

    private static func id(_ attributes: inout Value.Map, _ name: String, _ length: Int) -> String? {
        guard case .text(let text)? = attributes[name], let id = hexId(text, length: length) else { return nil }
        attributes[name] = nil
        return id
    }

    private static func entry(_ out: inout Proto, _ field: Int, _ key: String, _ of: Value) {
        out.message(field) {
            $0.string(1, key)
            $0.message(2) { value(&$0, of) }
        }
    }

    private static func value(_ out: inout Proto, _ value: Value) {
        switch value {
        case .null: break
        case .text(let text): out.text(1, text.cut(bytes: maxValue))
        case .flag(let flag): out.integer(2, flag ? 1 : 0)
        case .integer(let integer): out.integer(3, integer)
        case .number(let number): out.fixed64(4, number.bitPattern)
        case .list(let list): out.message(5) { out in for v in list { out.message(1) { self.value(&$0, v) } } }
        case .map(let map): out.message(6) { out in for (k, v) in map { entry(&out, 1, k, v) } }
        }
    }

    /// A UUIDv7: the time, then the event's `seq`, so that those of a millisecond sort in their order, then chance.
    static func eventId(_ time: Int64, _ seq: Int) -> String {
        var id = (0..<16).map { _ in UInt8.random(in: 0...255) }
        for i in 0..<6 { id[i] = UInt8(truncatingIfNeeded: time >> (40 - 8 * i)) }
        id[6] = 0x70 | UInt8(truncatingIfNeeded: seq >> 8) & 0x0f
        id[7] = UInt8(truncatingIfNeeded: seq)
        id[8] = 0x80 | id[8] & 0x3f
        let text = hex(id)
        return [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { part in
            String(text.utf8.dropFirst(part.lowerBound).prefix(part.count))!
        }.joined(separator: "-")
    }
}
