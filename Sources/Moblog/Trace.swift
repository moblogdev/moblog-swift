import Foundation

extension Moblog {
    /// The W3C trace context of a request: ``Moblog/newTrace(_:)``.
    public struct Trace: Sendable {
        /// 32 hexadecimal characters: the attribute `trace_id` of the events about the request.
        public let traceId: String

        /// 16 hexadecimal characters: `span_id`.
        public let spanId: String

        /// For the request to your own API: `traceparent`, and `baggage` with the session, so that its events join the
        /// app's. Not for other hosts: they would see the session.
        public let headers: [String: String]

        init(_ traceId: String?, session: String?) {
            self.traceId = traceId.flatMap { hexId($0, length: 32) } ?? Self.random()
            spanId = String(Self.random().prefix(16))
            var headers = ["traceparent": "00-\(self.traceId)-\(spanId)-01"]
            headers["baggage"] = session.map { "session.id=\($0)" }
            self.headers = headers
        }

        /// 32 characters by chance. A random UUID has some that aren't: the version's and the variant's.
        private static func random() -> String {
            hex((0..<16).map { _ in UInt8.random(in: 0...255) })
        }
    }
}
