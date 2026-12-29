import Foundation

/// Sends the queue's files on the sender's queue, one at a time, the oldest first (docs/sdk-mobile.md › Sending). `on`
/// is asked before each request: when it isn't, nothing may be sent any more.
final class Sender: @unchecked Sendable {
    static let turn: Int64 = 10_000
    static let soon: Int64 = 1_000

    /// What is logged this soon after the app was left goes ``soon``, as iOS stops the app then.
    static let left: Int64 = 5_000
    static let hour: Int64 = 3_600_000
    static let halfDay: Int64 = 12 * hour

    private let queue: Queue
    private let clock: IngestClock
    private let time: any Time
    private let background: any Background
    private let transport: any Transport
    private let say: @Sendable (String) -> Void
    private let on: Locked<Bool>

    // Under lock: when the next turn is, and until when none is.
    private let lock = NSLock()
    private var turnAt = Int64.max
    private var cancelTurn: () -> Void = {}
    private var retryAt = Int64.min

    /// Whether `retryAt` is for want of a network, and not what ingest asked for.
    private var offline = false

    /// The last wait after a failure, which the next one doubles.
    private var backoff: Int64 = 0

    /// Until when only errors are kept, by the steady clock: the organization is over its quota.
    private var quotaUntil = Int64.min

    // On the sender's queue only.
    private var warned: Set<Int> = []

    /// How many times this run asked for the time, before it began to send or after a long silence.
    private var asked = 0

    /// When ingest last answered, by the steady clock.
    private var heardAt: Int64 = 0

    init(_ queue: Queue, _ clock: IngestClock, _ time: any Time, _ background: any Background, _ transport: any Transport, on: Locked<Bool>, say: @escaping @Sendable (String) -> Void) {
        self.queue = queue
        self.clock = clock
        self.time = time
        self.background = background
        self.transport = transport
        self.on = on
        self.say = say
    }

    var overQuota: Bool { lock.withLock { time.steady() < quotaUntil } }

    /// Sends in `delay` at the latest, but not before ingest wants to hear from us. `afterSleep` when the phone may have
    /// slept: a timer stops then, and the steady clock doesn't, so one that is set would come late.
    func send(in delay: Int64, afterSleep: Bool = false) { lock.withLock { plan(delay, afterSleep) } }

    /// Under lock.
    private func plan(_ delay: Int64, _ afterSleep: Bool = false) {
        let now = time.steady()
        // A turn may be due, and its timer not.
        let at = max(turnAt <= now ? now : now + delay, retryAt)
        if at >= turnAt && turnAt > now && !afterSleep { return }
        cancelTurn()
        turnAt = at
        cancelTurn = background.send(after: at - now) { [self] in takeTurn() }
    }

    /// There is a network again: what only waited for one goes now.
    func online() {
        lock.withLock {
            if !offline { return }
            offline = false
            retryAt = Int64.min
            backoff = 0
            plan(0)
        }
    }

    /// Sends the files that wait, then what is in the open one.
    private func takeTurn() {
        let early = lock.withLock {
            turnAt = Int64.max
            // This turn may be from before the last answer, which said to wait.
            if time.steady() >= retryAt { return false }
            plan(0)
            return true
        }
        if early { return }
        var closed = false
        while on.value, !queue.isEmpty {
            if time.steady() - heardAt > Self.halfDay { asked = 0 } // the clocks have parted since, by how much isn't known
            if asked < 2 {
                if askTime() { continue }
                return send(in: 0)
            }
            guard let batch = queue.next() else {
                if closed { return }
                // Only now: while files wait for the network, the next events share one.
                closed = true
                queue.close()
                continue
            }
            if send(batch) {
                queue.done(batch)
            } else {
                queue.keep()
                return send(in: 0)
            }
        }
    }

    /// Measures the clock before the first batch of a run: a file's offset is chosen once, so it can't wait for that
    /// answer. Twice, as the first one opens the connection. That takes time on the way there alone, so the first
    /// answer's isn't used: a file that is closed or made before the second one would keep it. What answers for ingest
    /// may not say the time: then a batch only has when it was sent. False to try again later.
    private func askTime() -> Bool {
        let answer = ask(measures: asked > 0, { try transport.askTime() })
        if let answer, answer.status != 408, answer.status != 429, answer.status < 500 {
            asked += 1
            return true
        }
        asked = 0 // the connection is gone, or may be by the next try
        if let answer { later(retryAfter(answer)) }
        return false
    }

    /// Sends a file: true when it is done with, stored or refused for good; false to send it again.
    private func send(_ batch: Queue.Batch) -> Bool {
        guard let events = try? Data(contentsOf: batch.file) else {
            if !FileManager.default.fileExists(atPath: batch.file.path) { return true }
            // Such as when the app has too many files open. It mustn't hold up the others if it stays so.
            queue.leave(batch)
            later()
            return false
        }
        guard let body = gzip(sending(batch.offset) + events) else {
            later()
            return false
        }
        guard let answer = ask({ try transport.post(body) }) else { return false }
        quota(answer)
        switch answer.status {
        case 200...299:
            lock.withLock { backoff = 0 }
            return true
        case 401, 403:
            warn(answer.status, "events refused, kept for now (\(answer.status)): \(answer.body)")
            later(Self.hour)
            return false
        case 408, 429:
            later(retryAfter(answer))
            return false
        case 400...499:
            warn(answer.status, "events refused (\(answer.status)): \(answer.body)")
            return true
        default:
            later(retryAfter(answer))
            return false
        }
    }

    /// When the batch is sent, as the clock would show it now that its events were logged by: it may have been set since.
    /// Ingest checks one against the other, as closely as today's measurement allows: with the longer round trip of the
    /// two.
    private func sending(_ then: Offset?) -> [UInt8] {
        guard let then, let now = clock.offset(clock.phone()) else { return Encoder.sending(at: time.wall(), nil) }
        return Encoder.sending(at: clock.now() - then.millis, Offset(millis: then.millis, roundTrip: max(then.roundTrip, now.roundTrip)))
    }

    /// Makes a request, and measures the clock by it if it `measures`. Nil when there was no answer: `retryAt` is set
    /// then.
    private func ask(measures: Bool = true, _ request: () throws -> Answer) -> Answer? {
        let sent = time.steady()
        guard let answer = try? request() else {
            later()
            lock.withLock { offline = true }
            return nil
        }
        heardAt = time.steady()
        if measures { clock.measure(answer.header("Moblog-Time"), sent: sent, got: heardAt) }
        return answer
    }

    private func retryAfter(_ answer: Answer) -> Int64 {
        let seconds = Int64((answer.header("Retry-After") ?? "").trimmingCharacters(in: .whitespaces)) ?? 0
        return min(max(seconds, 0), 3_600) * 1_000
    }

    /// Waits `atLeast`, or longer each time, with a part of chance: phones mustn't all come back at once.
    private func later(_ atLeast: Int64 = 0) {
        lock.withLock {
            backoff = min(max(backoff * 2, 1_000), 300_000)
            let wait = max(atLeast + .random(in: 0...min(atLeast / 10, 30_000)), backoff / 2 + .random(in: 0...backoff / 2))
            retryAt = time.steady() + wait
            offline = false
        }
    }

    private func quota(_ answer: Answer) {
        guard answer.header("Moblog-Quota") == "exceeded" else {
            // Ingest says so with each batch that it takes. Another answer may be from before it looked.
            if (200...299).contains(answer.status) { lock.withLock { quotaUntil = Int64.min } }
            return
        }
        guard let reset = Self.date(answer.header("Moblog-Quota-Reset") ?? "") else { return }
        let new = lock.withLock {
            defer { quotaUntil = time.steady() + (reset - clock.now()) } // ingest's: the phone's may be wrong
            return quotaUntil == Int64.min
        }
        if new { say("the organization is over its quota: only errors are sent until it resets") }
    }

    private static func date(_ text: String) -> Int64? {
        let date = (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        return date.map { Int64($0.timeIntervalSince1970 * 1_000) }
    }

    private func warn(_ status: Int, _ what: String) {
        if warned.insert(status).inserted { say(what) }
    }
}
