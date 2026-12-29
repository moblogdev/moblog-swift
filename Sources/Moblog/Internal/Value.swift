import CoreFoundation
import Foundation

/// The value of an attribute, copied from the app's, which may change its own after.
enum Value: Equatable, Sendable {
    case null
    case text(String)
    case flag(Bool)
    case integer(Int64)
    case number(Double)
    case list([Value])
    case map(Map)

    typealias Map = [String: Value]

    /// Ingest keeps 5 levels apart; what is deeper it writes as JSON.
    private static let maxDepth = 10

    /// Of one event, with those inside maps and lists. Ingest keeps 100 attributes.
    private static let maxValues = 1_000

    /// Copies an app's attributes, without those that are nil.
    static func copy(_ attributes: [String: Any?]) -> Map {
        if attributes.isEmpty { return [:] }
        var left = maxValues
        return map(attributes.lazy.map { ($0.key, $0.value as Any) }, attributes.count, 1, &left)
    }

    private static func map(_ from: some Sequence<(String, Any)>, _ count: Int, _ depth: Int, _ left: inout Int) -> Map {
        var to = Map(minimumCapacity: min(count, left))
        // When they don't all fit, the same ones do each time, though a dictionary has no order.
        let some = count <= left ? AnySequence(from) : AnySequence(from.sorted { $0.0 < $1.0 })
        for (key, value) in some {
            if left <= 0 { break }
            let copied = copy(value, depth, &left)
            if copied != .null { to[key] = copied }
        }
        return to
    }

    private static func copy(_ value: Any, _ depth: Int, _ left: inout Int) -> Value {
        left -= 1
        switch value {
        case let value as String: return .text(value)
        case let value as any Wrapping:
            guard let wrapped = value.wrapped else { return .null }
            left += 1
            return copy(wrapped, depth, &left)
        default: break
        }
        // Cocoa's number, and not one of Swift's that could be made into it: 1 would be a Bool too.
        if type(of: value) is AnyClass, let value = value as? NSNumber { return number(value) }
        switch value {
        case let value as Bool: return .flag(value)
        case let value as Int: return .integer(Int64(value))
        case let value as Double: return .number(value)
        case let value as Float: return .number(Double("\(value)") ?? Double(value)) // 0.1, and not 0.10000000149011612
        case let value as any BinaryInteger: return Int64(exactly: value).map(Value.integer) ?? .number(Double(value))
        case let value as any BinaryFloatingPoint: return .number(Double(value))
        case let value as Decimal: return .number(NSDecimalNumber(decimal: value).doubleValue)
        case let value as [AnyHashable: Any]:
            return depth < maxDepth ? .map(map(value.lazy.map { ("\($0.key)", $0.value) }, value.count, depth + 1, &left)) : deeper
        case let value as [Any]: return depth < maxDepth ? .list(list(value, depth + 1, &left)) : deeper
        case let value as Set<AnyHashable>: return depth < maxDepth ? .list(list(value.map(\.base), depth + 1, &left)) : deeper
        default: return .text(String(describing: value))
        }
    }

    private static func list(_ from: [Any], _ depth: Int, _ left: inout Int) -> [Value] {
        var to: [Value] = []
        for value in from {
            if left <= 0 { break }
            to.append(copy(value, depth, &left))
        }
        return to
    }

    private static func number(_ value: NSNumber) -> Value {
        if CFGetTypeID(value) == CFBooleanGetTypeID() { return .flag(value.boolValue) }
        if value is NSDecimalNumber || CFNumberIsFloatType(value) { return .number(value.doubleValue) }
        let large = value.int64Value < 0 && value.doubleValue > 0 // a UInt64
        return large ? .number(value.doubleValue) : .integer(value.int64Value)
    }

    /// Also where a dictionary that holds itself ends.
    private static let deeper = Value.text("…")

    /// As the app gets it in `beforeSend`.
    var any: Any {
        switch self {
        case .null: return NSNull()
        case .text(let value): return value
        case .flag(let value): return value
        case .integer(let value): return Int(value)
        case .number(let value): return value
        case .list(let values): return values.map(\.any)
        case .map(let values): return values.mapValues(\.any)
        }
    }
}

/// What can hold nothing, also inside an `Any`.
private protocol Wrapping {
    var wrapped: Any? { get }
}

extension Optional: Wrapping {
    fileprivate var wrapped: Any? { map { $0 as Any } }
}

extension NSNull: Wrapping {
    fileprivate var wrapped: Any? { nil }
}

extension String {
    /// The text's first `max` characters, as JavaScript and Java count them, never half of one that takes two.
    func cut(_ max: Int) -> String { utf8.count > max ? cut(utf16, max) : self }

    /// The start of the text that takes at most `max` bytes in UTF-8.
    func cut(bytes max: Int) -> String { cut(utf8, max) }

    private func cut<View: BidirectionalCollection>(_ view: View, _ max: Int) -> String where View.Index == Index {
        guard var end = view.index(startIndex, offsetBy: max, limitedBy: endIndex) else { return self }
        while end.samePosition(in: unicodeScalars) == nil { end = view.index(before: end) }
        return String(self[..<end])
    }
}
