import Foundation
import zlib

/// What ingest answered.
struct Answer: Sendable {
    var status: Int
    var header: @Sendable (String) -> String? = { _ in nil }
    var body = ""
}

/// Talks to ingest. Throws when there was no answer.
protocol Transport: Sendable {
    /// Sends a gzipped batch.
    func post(_ body: Data) throws -> Answer

    /// Asks what time it is.
    func askTime() throws -> Answer
}

/// The system's own HTTP client. It waits for the answer: the sender's queue has nothing else to do.
final class Http: NSObject, Transport, URLSessionTaskDelegate, @unchecked Sendable {
    private let ingest: URL
    private let clock: URL
    private let key: String
    private let userAgent: String

    /// Made on the sender's queue: it takes a while.
    private lazy var session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.httpMaximumConnectionsPerHost = 1
        return URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }()

    /// Nil when the endpoint isn't a URL.
    init?(_ endpoint: String, key: String, userAgent: String) {
        var base = endpoint
        while base.hasSuffix("/") { base.removeLast() }
        guard let ingest = URL(string: "\(base)/v1/ingest"), let clock = URL(string: "\(base)/v1/time"),
              ["http", "https"].contains(ingest.scheme), ingest.host?.isEmpty == false else { return nil }
        self.ingest = ingest
        self.clock = clock
        self.key = key
        self.userAgent = userAgent
    }

    func askTime() throws -> Answer { try answer(URLRequest(url: clock)) }

    func post(_ body: Data) throws -> Answer {
        var request = URLRequest(url: ingest)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
        request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
        return try answer(request)
    }

    private func answer(_ request: URLRequest) throws -> Answer {
        var request = request
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let got = Locked<Result<Answer, any Error>>(.failure(URLError(.unknown)))
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, error in
            // The status counts also when its body is cut.
            got.value = if let response = response as? HTTPURLResponse {
                .success(Answer(status: response.statusCode, header: { response.value(forHTTPHeaderField: $0) }, body: String(decoding: (data ?? Data()).prefix(300), as: UTF8.self)))
            } else {
                .failure(error ?? URLError(.badServerResponse))
            }
            done.signal()
        }.resume()
        done.wait()
        return try got.value.get()
    }

    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // the key is for ingest only
    }
}

/// Nil when there is no memory for it.
func gzip(_ plain: [UInt8]) -> Data? {
    var stream = z_stream()
    // 16 more than the window's size: with gzip's header and checksum.
    guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, MAX_WBITS + 16, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
    defer { deflateEnd(&stream) }
    var plain = plain
    var out = Data(count: Int(deflateBound(&stream, uLong(plain.count))))
    let ended = plain.withUnsafeMutableBufferPointer { from in
        out.withUnsafeMutableBytes { (to: UnsafeMutableRawBufferPointer) in
            stream.next_in = from.baseAddress
            stream.avail_in = uInt(from.count)
            stream.next_out = to.bindMemory(to: UInt8.self).baseAddress
            stream.avail_out = uInt(to.count)
            return deflate(&stream, Z_FINISH) == Z_STREAM_END
        }
    }
    return ended ? out.prefix(Int(stream.total_out)) : nil
}
