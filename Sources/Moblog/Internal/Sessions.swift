import Foundation

/// A visit to the app. Its events are numbered in the order they were logged. Under the client's lock.
final class Session: @unchecked Sendable {
    /// Another one until the writer has read what the last run left: ``Sessions/restore()``.
    var id = newId()

    /// What this run numbers its events from. A run before this one had the numbers below it, not all of them used.
    var first = 0
    var next = 0

    /// Whether its `session started` is queued, and whether it is written, by this run or an earlier one.
    var begun = false
    var started = false

    /// The numbers below this one are set aside in the file.
    var reserved = 0
}

/// Which session the app is in (docs/sdk-mobile.md › Sessions). Under the client's lock, but for what is for the
/// writer's queue, which reads or writes the file and takes the lock itself.
final class Sessions: @unchecked Sendable {
    static let away: Int64 = 30 * 60_000
    static let day: Int64 = 24 * 3_600_000

    /// How many numbers are set aside at once.
    static let ahead = 1_000

    private let time: any Time
    private let lock: NSLock
    private let home: Home

    /// Whether the app is on screen.
    private(set) var onScreen = false

    /// This run's first, which may turn out to go on from the last run's.
    private var fresh: Session?
    private var current: Session
    private var crashed = false

    // By the steady clock.
    private var last: Int64
    private var startedAt: Int64

    init(_ time: any Time, _ lock: NSLock, _ home: Home) {
        self.time = time
        self.lock = lock
        self.home = home
        current = Session()
        fresh = current
        last = time.steady()
        startedAt = last
    }

    /// The session as something is logged in it: another one after the app was away for long.
    func touch() -> Session {
        let now = time.steady()
        if !onScreen && now - last >= Self.away || now - startedAt >= Self.day { renew() }
        last = now
        return current
    }

    func screen(_ shown: Bool) {
        _ = touch() // before it changes: a return after long is another session
        onScreen = shown
    }

    func renew() {
        current = Session()
        fresh = nil
        startedAt = time.steady()
        last = startedAt
    }

    /// Goes on with the last run's session when that one ended off screen, not long ago: phones close apps in the
    /// background all the time, and to the person it is one visit. One that ended on screen had crashed or was closed,
    /// and its session is over. On the writer's queue.
    func restore() {
        let saved = (home.session ?? "").split(separator: " ")
        guard saved.count == 6, UUID(uuidString: String(saved[0])) != nil, saved[4] == "off",
              let last = wholeNumber(saved[1]), let start = wholeNumber(saved[2]),
              let reserved = wholeNumber(saved[3]), (0..<Int64(Int32.max)).contains(reserved) else { return }
        let away = time.wall() - last
        let old = time.wall() - start
        guard (0..<Self.away).contains(away), (0..<Self.day).contains(old) else { return }
        lock.withLock {
            guard let session = fresh else { return }
            session.id = String(saved[0])
            session.first = Int(reserved)
            session.reserved = Int(reserved) + 1 // the last run's crash has the one before, and this one's gets this one
            session.started = saved[5] == "started"
            if self.last == startedAt { self.last = time.steady() - away } // nothing was logged yet: the app is still away
            startedAt = min(startedAt, time.steady() - old)
        }
        save()
    }

    /// Before an event with this number is written: a later run numbers its own from what is set aside here. The last
    /// one is a crash's, that a later run tells of. Returns whether more were set aside. On the writer's queue.
    func reserve(_ session: Session, _ seq: Int) -> Bool {
        let more = lock.withLock {
            if seq < session.reserved - 1 { return false }
            session.reserved = seq + Self.ahead
            return true
        }
        if more { save() }
        return more
    }

    /// Under lock. Where a crash would go: after what this run logged.
    var end: (session: String, seq: Int) { (current.id, max(current.reserved - 1, 0)) }

    /// The app crashed: the next run has another session. On the writer's queue.
    func over() {
        lock.withLock { crashed = true }
        home.session = nil
    }

    /// Writes down where the session is. On the writer's queue.
    func save() {
        let text: String? = lock.withLock {
            if crashed || current.reserved == 0 { return nil } // nothing was logged in it
            let start = time.wall() - time.steady() // of the steady clock, by the phone's
            return "\(current.id) \(start + last) \(start + startedAt) \(current.reserved) \(onScreen ? "on" : "off") \(current.started ? "started" : "quiet")"
        }
        if let text { home.session = text }
    }
}
