/// How many events a minute are kept, so that a loop in the app can't spend the quota. Errors are counted apart, so that
/// a flood of either kind doesn't hide the other. A crash always passes. Under the client's lock.
struct Limits {
    static let minute: Int64 = 60_000
    static let maxEvents = 1_000
    static let maxErrors = 300
    static let maxCaptured = 30
    static let same: Int64 = 5_000

    private let time: any Time
    private var start: Int64
    private var events = 0
    private var errors = 0
    private var captured = 0
    private var lastCaptured: [String: Int64] = [:]

    init(_ time: any Time) {
        self.time = time
        start = time.steady()
    }

    /// When this minute ends, by the steady clock.
    mutating func end() -> Int64 {
        let now = time.steady()
        if now - start >= Self.minute {
            start = now
            events = 0
            errors = 0
            captured = 0
        }
        return start + Self.minute
    }

    mutating func admits(_ level: Moblog.Level) -> Bool {
        _ = end()
        switch level {
        case .fatal: return true
        case .error:
            errors += 1
            return errors <= Self.maxErrors
        default:
            events += 1
            return events <= Self.maxEvents
        }
    }

    /// A captured error: the same one once in 5 seconds, and 30 a minute.
    mutating func admitsCaptured(_ what: String) -> Bool {
        _ = end()
        let now = time.steady()
        if captured >= Self.maxCaptured { return false }
        if let last = lastCaptured[what], now - last < Self.same { return false }
        captured += 1
        if lastCaptured.count >= 100 { lastCaptured.removeAll() }
        lastCaptured[what] = now
        return true
    }
}
