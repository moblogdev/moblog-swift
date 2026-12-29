/// Writes protobuf (proto/moblog/ingest/v1): what the SDK sends, and no more of the format than that.
struct Proto {
    enum Kind: Int { case varint = 0, fixed64 = 1, bytes = 2, fixed32 = 5 }

    private(set) var bytes: [UInt8] = []

    /// A text; an empty one isn't written, which means the same.
    mutating func string(_ field: Int, _ value: String?) {
        if let value, !value.isEmpty { text(field, value) }
    }

    /// A text, an empty one too: in an AnyValue, where a missing one is no value.
    mutating func text(_ field: Int, _ value: String) {
        tag(field, .bytes)
        varint(UInt64(value.utf8.count))
        bytes.append(contentsOf: value.utf8)
    }

    mutating func integer(_ field: Int, _ value: Int64) {
        tag(field, .varint)
        varint(UInt64(bitPattern: value))
    }

    /// A sint64: small also when negative.
    mutating func signed(_ field: Int, _ value: Int64) { integer(field, (value << 1) ^ (value >> 63)) }

    mutating func fixed64(_ field: Int, _ value: UInt64) {
        tag(field, .fixed64)
        withUnsafeBytes(of: value.littleEndian) { bytes.append(contentsOf: $0) }
    }

    /// A message, whose fields `write` writes. Its length goes before it, once it is known.
    mutating func message(_ field: Int, _ write: (inout Proto) -> Void) {
        tag(field, .bytes)
        let start = bytes.count
        write(&self)
        var length = Proto()
        length.varint(UInt64(bytes.count - start))
        bytes.insert(contentsOf: length.bytes, at: start)
    }

    private mutating func tag(_ field: Int, _ kind: Kind) { varint(UInt64(field << 3 | kind.rawValue)) }

    private mutating func varint(_ value: UInt64) {
        var rest = value
        while rest > 0x7f {
            bytes.append(UInt8(truncatingIfNeeded: rest) | 0x80)
            rest >>= 7
        }
        bytes.append(UInt8(rest))
    }
}
