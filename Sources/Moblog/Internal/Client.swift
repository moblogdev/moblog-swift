import Foundation

/// The SDK without the phone. A log call puts the event in `pending`; the writer's queue filters it, encodes it and
/// appends it to the `queue`; the `sender` sends the queue's files.
final class Client: @unchecked Sendable {
    static let maxPending = 1_000
    private static let sessionWait = 200 // milliseconds
    private static let dropped = "moblog.dropped"

    private struct Pending {
        let time: Int64
        /// The clock that is by: ``IngestClock/phone()``.
        let phone: Int64
        let level: Moblog.Level
        let message: String
        let session: Session
        let number: Int
        let user: String?
        /// Nil as the app starts: it isn't known until the writer has asked.
        let network: Network?
        let onScreen: Bool
        let shared: Value.Map
        let attributes: Value.Map
        /// Where a captured error was, made into a text by the writer.
        let stack: [UInt]
        let kind: Kind
        let era: Int
    }

    private enum Kind {
        case logged

        /// `session started`: once for a session, whichever run writes it.
        case started

        /// How many events were dropped. It has nothing of the app's, and beforeSend doesn't see it.
        case dropped(Int)
    }

    private let level: Moblog.Level
    private let beforeSend: (@Sendable (Moblog.Event) throws -> Moblog.Event?)?
    private let maskNames: Bool
    private let trackSessions: Bool
    private let byDefault: Bool

    private let time: any Time
    private let background: any Background
    private let say: @Sendable (String) -> Void
    private let clock: IngestClock
    private let home: Home
    private let queue: Queue
    private let sender: Sender
    private let resource: @Sendable (_ installId: String) -> Resource
    private let pid: Int32
    private let startedAt: Int64

    /// True also until the saved answer is read: what is logged as the app starts waits in memory for it. It changes
    /// under lock.
    private let on = Locked(true)

    /// Left once the last run's session is read, and the answer.
    private let ready = DispatchGroup()

    // The callers', under lock.
    private let lock = NSLock()
    private var pending: [Pending] = []
    private var draining = false
    private var limits: Limits
    private var droppedCount = 0
    private var reporting = false
    private let sessions: Sessions
    private var user: String?
    private var shared: Value.Map = [:]
    private var network: Network?

    /// When the app last left the screen, by the steady clock.
    private var leftAt: Int64

    /// The last ``setEnabled(_:)`` of this run: it goes before the saved one.
    private var asked: Bool?

    /// How many times the answer was a no: what was logged before the last one isn't kept.
    private var era = 0

    // The writer's.
    private var cleared = 0
    private var names = SensitiveNames()
    private let runs: Runs

    /// The app as this run has it.
    private lazy var app = resource("")

    init(
        _ options: Moblog.Options, folder: URL, time: any Time, background: any Background, transport: any Transport,
        disk: @escaping Disk = { try RealFile($0) }, pid: Int32 = ProcessInfo.processInfo.processIdentifier, say: @escaping @Sendable (String) -> Void,
        resource: @escaping @Sendable (_ installId: String) -> Resource
    ) {
        level = options.level
        beforeSend = options.beforeSend
        maskNames = options.maskSensitiveNames
        trackSessions = options.trackSessions
        byDefault = options.enabled
        self.resource = resource
        self.pid = pid
        startedAt = time.wall()
        self.time = time
        self.background = background
        self.say = say
        let home = Home(folder)
        self.home = home
        clock = IngestClock(time)
        queue = Queue(home.queue, maxBytes: min(max(options.maxQueueBytes, 1_000_000), 50_000_000), clock: clock, disk: disk) { resource(home.installId()) }
        sender = Sender(queue, clock, time, background, transport, on: on, say: say)
        sessions = Sessions(time, lock, home)
        runs = Runs(home)
        limits = Limits(time)
        leftAt = time.steady() - Sender.left
        ready.enter()
        background.write { [self] in begin() }
    }

    private func begin() {
        home.open()
        let saved = home.chosen(byDefault: byDefault)
        let keep = lock.withLock {
            on.value = asked ?? saved
            return on.value
        }
        if keep { sessions.restore() }
        ready.leave()
        guard on.value else { return forget() }
        runs.load()
        note()
        queue.load()
        if queue.waiting { sender.send(in: 0) }
    }

    func log(_ level: Moblog.Level, _ message: () -> String, _ attributes: () -> [String: Any?]) {
        guard level >= self.level, on.value, level >= .error || !sender.overQuota else { return }
        let message = message()
        let copy = Value.copy(attributes())
        lock.withLock { admit(level, message, copy) }
    }

    func captureError(_ error: any Error, _ stack: [UInt], _ attributes: [String: Any?]) {
        guard .error >= level, on.value else { return }
        let info = ErrorInfo(error)
        var about: Value.Map = ["error.type": .text(info.type)]
        about["error.code"] = info.code.map { .integer(Int64($0)) }
        about.merge(Value.copy(attributes)) { _, app in app }
        lock.withLock {
            if limits.admitsCaptured("\(info.type): \(info.message)") { admit(.error, info.message, about, stack) } else { drop() }
        }
    }

    /// An uncaught exception, of which the process ends after this. It waits for the disk, a second at most.
    func crash(_ type: String, _ message: String, _ stack: [UInt]) {
        // The thread that crashes may have the lock.
        guard on.value, lock.lock(before: Date(timeIntervalSinceNow: 1)) else { return }
        if on.value { add(session(), .fatal, message, ["error.type": .text(type)], .logged, stack) }
        lock.unlock()
        let written = DispatchSemaphore(value: 0)
        background.write { [self] in
            drain()
            sessions.over()
            runs.crashed()
            written.signal()
        }
        _ = written.wait(timeout: .now() + .seconds(1))
    }

    /// What MetricKit tells of the crashes of earlier runs (``Crash``). A crash is a `fatal` event of the session it was
    /// in, after what was logged there, with the version of the app that crashed.
    func crashes(_ report: Data, from: Int64, to: Int64) {
        background.write { [self] in
            guard on.value else { return }
            for (crash, run, time) in runs.take(Crash.read(report), of: app.appId, from: from, to: to) { tell(crash, run, time) }
            if queue.waiting { sender.send(in: 0) }
        }
    }

    /// Without a run, it crashed before it was written down: right after the SDK started.
    private func tell(_ crash: Crash, _ run: Runs.Run?, _ time: Int64) {
        let session = run?.session ?? newId()
        let seq = run?.seq ?? 0
        let event = Moblog.Event(level: .fatal, message: crash.message, attributes: [:], userId: run?.user, time: Date(timeIntervalSince1970: Double(time) / 1_000), sessionId: session)
        guard let (event, attributes) = filter(event, crash.attributes) else { return }
        var of = resource(home.installId())
        of.appVersion = crash.version ?? run?.version ?? of.appVersion
        of.appBuild = crash.build ?? run?.build ?? of.appBuild
        of.osVersion = crash.os ?? run?.os ?? of.osVersion
        let bytes = Encoder.event(Record(
            id: Encoder.eventId(time, seq), time: time, level: event.level, message: event.message, session: session, seq: seq,
            user: event.userId, network: nil, onScreen: run?.onScreen, attributes: attributes
        ))
        if !queue.put(bytes, time: time, of) { lock.withLock { drop() } }
    }

    func setUser(_ id: String?) {
        lock.withLock { user = id }
        background.write { [self] in note() } // for a crash before the next event
    }

    func setAttributes(_ attributes: [String: Any?]) {
        let copy = Value.copy(attributes)
        lock.withLock { for key in attributes.keys { shared[key] = copy[key] } }
    }

    /// The session's ID, or nil while nothing is kept. Right after the start it waits for the disk, a moment: the last
    /// run's session may go on, and the saved answer may be a no.
    func sessionId() -> String? {
        guard ready.wait(timeout: .now() + .milliseconds(Self.sessionWait)) == .success else { return nil }
        return lock.withLock { on.value ? session().id : nil }
    }

    /// The app came on screen, or left it. `sent` is called once what was queued went, or can't go now, with what the
    /// app logs as it is left.
    func screen(_ shown: Bool, sent: @escaping @Sendable () -> Void = {}) {
        lock.withLock {
            sessions.screen(shown)
            if !shown { leftAt = time.steady() }
            if shown && on.value { _ = session() }
        }
        background.write { [self] in
            // After the turn that is asked for here, and the one for what is logged in the next moments: they are on the
            // same queue.
            defer { _ = background.send(after: Sender.soon + 500, sent) }
            guard on.value else { return }
            sessions.save()
            note()
            if !shown { queue.close() }
            if !queue.isEmpty { sender.send(in: 0, afterSleep: true) }
        }
    }

    /// What the phone is connected by now.
    func network(_ now: Network) { lock.withLock { network = now } }

    /// There is a network that wasn't there before, or that the app couldn't use.
    func online() { sender.online() }

    /// Sends what is queued, unless ingest asked to wait.
    func flush() { background.write { [self] in sender.send(in: 0) } }

    func setEnabled(_ enabled: Bool) {
        lock.withLock {
            asked = enabled
            on.value = enabled
            if !enabled {
                empty()
                sessions.renew()
                era += 1
            }
            let until = era
            background.write { [self] in
                let was = home.chosen(byDefault: byDefault)
                let saved = home.choose(enabled)
                if !enabled { clear(until) }
                if enabled && !was { runs.turnedOn(at: time.wall()) }
                note()
                // The queue may have been what filled the disk.
                if !saved && !home.choose(enabled) { say("couldn't save setEnabled(\(enabled)): call it again at the next launch") }
            }
            if enabled && sessions.onScreen { _ = session() }
        }
    }

    /// Under lock.
    private func empty() {
        pending.removeAll()
        droppedCount = 0
    }

    /// Does what a no asks for, once, and before anything logged after it is written.
    private func clear(_ era: Int) {
        if cleared >= era { return }
        cleared = era
        forget()
    }

    private func forget() {
        lock.withLock {
            if on.value { return } // a yes came since
            empty()
            sessions.renew()
        }
        queue.clear()
        runs.forget()
        home.forget()
    }

    /// Writes down where this run is, for a crash that a later one tells of. On the writer's queue.
    private func note() {
        guard on.value else { return }
        let (end, user, onScreen) = lock.withLock { (sessions.end, self.user, sessions.onScreen) }
        runs.note(Runs.Run(
            pid: pid, start: startedAt, version: app.appVersion, build: app.appBuild, os: app.osVersion,
            user: user, onScreen: onScreen, session: end.session, seq: end.seq
        ))
    }

    /// Under lock. The session, which begins with an event of its own once the app is on screen.
    private func session() -> Session {
        let session = sessions.touch()
        if trackSessions && sessions.onScreen && !session.begun && !session.started {
            session.begun = true
            if !sender.overQuota { add(session, .info, "session started", [:], .started) }
        }
        return session
    }

    /// Under lock.
    private func admit(_ level: Moblog.Level, _ message: String, _ attributes: Value.Map, _ stack: [UInt] = []) {
        guard on.value else { return } // a no may have come since the caller looked
        if limits.admits(level) && pending.count < Self.maxPending { add(session(), level, message, attributes, .logged, stack) } else { drop() }
    }

    /// Under lock.
    private func add(_ session: Session, _ level: Moblog.Level, _ message: String, _ attributes: Value.Map, _ kind: Kind, _ stack: [UInt] = []) {
        pending.append(Pending(
            time: time.wall(), phone: clock.phone(), level: level, message: message, session: session, number: session.next, user: user,
            network: network, onScreen: sessions.onScreen, shared: shared, attributes: attributes, stack: stack, kind: kind, era: era
        ))
        session.next += 1
        if draining { return }
        draining = true
        background.write { [self] in drain() }
    }

    /// Under lock. Counts events that aren't kept, and says how many there were as the minute ends.
    private func drop(_ count: Int = 1) {
        droppedCount += count
        if reporting { return }
        reporting = true
        background.write(after: limits.end() - time.steady()) { [self] in
            lock.withLock {
                reporting = false
                let n = droppedCount
                droppedCount = 0
                if on.value && n > 0 {
                    let text = n.formatted(.number.locale(Locale(identifier: "en_US")))
                    add(session(), .warn, "moblog: dropped \(text) events", [Self.dropped: .integer(Int64(n))], .dropped(n))
                }
            }
        }
    }

    // On the writer's queue.

    private func drain() {
        var next: Int64?
        while true {
            let events = lock.withLock {
                if pending.isEmpty { draining = false }
                defer { pending = [] }
                return pending
            }
            guard let last = events.last else { break }
            for event in events where on.value {
                if let delay = write(event) { next = min(next ?? delay, delay) }
            }
            // On screen, the time doesn't matter: a run that ends there ends its session.
            if on.value && !last.onScreen { sessions.save() }
        }
        if let next { sender.send(in: next) }
    }

    /// Returns in how long to send, or nil when the event isn't kept.
    private func write(_ p: Pending) -> Int64? {
        clear(p.era)
        let (session, seq, network, leftAt) = lock.withLock { (p.session.id, p.session.first + p.number, p.network ?? self.network, self.leftAt) }
        var event = Moblog.Event(level: p.level, message: p.message, attributes: [:], userId: p.user, time: Date(timeIntervalSince1970: Double(p.time) / 1_000), sessionId: session)
        var attributes = p.attributes
        var lost = 1
        switch p.kind {
        case .dropped(let count): lost = count // the event is none of the app's: its number is what counts
        case .started:
            let first = lock.withLock {
                defer { p.session.started = true }
                return !p.session.started
            }
            if !first { return nil } // the last run said so
            fallthrough
        case .logged:
            attributes.merge(p.shared) { own, _ in own }
            if !p.stack.isEmpty && attributes["error.stack"] == nil { attributes["error.stack"] = .text(Stack.text(p.stack)) }
            guard let kept = filter(event, attributes) else { return nil }
            (event, attributes) = kept
        }
        if sessions.reserve(p.session, seq) { note() }
        let bytes = Encoder.event(Record(
            id: Encoder.eventId(p.time, seq), time: p.time, level: event.level, message: event.message, session: session, seq: seq,
            user: event.userId, network: network, onScreen: p.onScreen, attributes: attributes
        ))
        guard queue.append(bytes, time: p.time, phone: p.phone) else {
            lock.withLock { drop(lost) }
            return nil
        }
        if queue.waiting { return 0 }
        return event.level >= .error || time.steady() - leftAt < Sender.left ? Sender.soon : Sender.turn
    }

    /// The event as it may leave the app, or nil when the app doesn't want it sent.
    private func filter(_ event: Moblog.Event, _ attributes: Value.Map) -> (Moblog.Event, Value.Map)? {
        let attributes = masked(attributes)
        guard let beforeSend else { return (event, attributes) }
        var event = event
        event.attributes = attributes.mapValues(\.any)
        guard let changed = try? beforeSend(event) else { return nil }
        return (changed, masked(Value.copy(changed.attributes))) // also what the app put in it
    }

    private func masked(_ attributes: Value.Map) -> Value.Map { maskNames ? names.mask(attributes) : attributes }
}
