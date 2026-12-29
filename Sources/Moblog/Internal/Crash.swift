import Foundation

/// A crash as MetricKit reports it, at a later launch: `MXDiagnosticPayload.jsonRepresentation()`. Everything in it may be
/// missing: iOS 16 has less.
struct Crash {
    /// Of the process that crashed: iOS 17 and later.
    var pid: Int32?
    var bundle: String?
    var version: String?
    var build: String?
    var os: String?
    var message: String
    var attributes: Value.Map

    /// The crashes of a payload, the oldest first.
    static func read(_ payload: Data) -> [Crash] {
        let payload = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
        return (payload?["crashDiagnostics"] as? [[String: Any]] ?? []).map(Crash.init)
    }

    private init(_ json: [String: Any]) {
        let about = json["diagnosticMetaData"] as? [String: Any] ?? [:]
        func number(_ name: String) -> Int? { (about[name] as? NSNumber).flatMap { Int(exactly: $0) } }
        pid = number("pid").flatMap { Int32(exactly: $0) }
        bundle = about["bundleIdentifier"] as? String
        version = about["appVersion"] as? String
        build = about["appBuildVersion"] as? String
        // "iPhone OS 27.2.1 (24B156)"
        os = (about["osVersion"] as? String)?.split(separator: " ").first { $0.first?.isNumber == true }.map(String.init)

        let frames = Self.frames(json["callStackTree"] as? [String: Any] ?? [:])
        let type = number("exceptionType").map { Self.types[$0] ?? "exception \($0)" }
        let signal = number("signal").map { Self.signals[$0] ?? "signal \($0)" }
        let reason = about["terminationReason"] as? String
        if reason?.range(of: "0x8badf00d", options: .caseInsensitive) != nil {
            message = "closed by iOS for not responding"
        } else {
            message = [type ?? "a crash", signal.map { "(\($0))" }, frames.first?.image.map { "in \($0.name)" }].compactMap { $0 }.joined(separator: " ")
        }
        attributes = ["error.type": .text(type ?? signal ?? "crash")]
        attributes["error.code"] = number("exceptionCode").map { .integer(Int64($0)) }
        attributes["error.reason"] = reason.map { .text($0) }
        attributes["error.memory"] = (about["virtualMemoryRegionInfo"] as? String).map { .text($0) }
        if !frames.isEmpty { attributes["error.stack"] = .text(Stack.text(frames: frames)) }
    }

    /// Of the thread that crashed: each frame holds the one that called it.
    private static func frames(_ tree: [String: Any]) -> [(address: UInt, image: Stack.Image?)] {
        let stacks = tree["callStacks"] as? [[String: Any]] ?? []
        let stack = stacks.first { $0["threadAttributed"] as? Bool == true } ?? stacks.first
        var frames: [(address: UInt, image: Stack.Image?)] = []
        var next = (stack?["callStackRootFrames"] as? [[String: Any]])?.first
        while let frame = next {
            next = (frame["subFrames"] as? [[String: Any]])?.first
            guard let address = (frame["address"] as? NSNumber).flatMap({ UInt(exactly: $0) }) else { continue }
            let offset = (frame["offsetIntoBinaryTextSegment"] as? NSNumber).flatMap { UInt(exactly: $0) }
            guard let offset, offset <= address, let name = frame["binaryName"] as? String, let uuid = frame["binaryUUID"] as? String else {
                frames.append((address, nil))
                continue
            }
            // The report has the phone's kind of processor, not the image's. The UUID says which file it is.
            frames.append((address, Stack.Image(name: name, load: address - offset, uuid: uuid.replacingOccurrences(of: "-", with: "").lowercased(), arch: "arm64")))
        }
        return frames
    }

    private static let types = [
        1: "EXC_BAD_ACCESS", 2: "EXC_BAD_INSTRUCTION", 3: "EXC_ARITHMETIC", 5: "EXC_SOFTWARE", 6: "EXC_BREAKPOINT",
        10: "EXC_CRASH", 11: "EXC_RESOURCE", 12: "EXC_GUARD",
    ]

    private static let signals = [
        4: "SIGILL", 5: "SIGTRAP", 6: "SIGABRT", 8: "SIGFPE", 9: "SIGKILL", 10: "SIGBUS", 11: "SIGSEGV", 12: "SIGSYS", 13: "SIGPIPE",
    ]
}

/// The app's last runs, to know which one a crash was in: its report comes to a later one. On the writer's queue.
final class Runs {
    static let max = 10

    struct Run: Codable, Equatable {
        var pid: Int32

        /// By the phone's clock.
        var start: Int64
        var version: String?
        var build: String?
        var os: String?
        var user: String?
        var onScreen = false
        var session: String

        /// The last number that this run set aside, and didn't use: a crash is after its events, and before those of a
        /// later run in the same session.
        var seq: Int

        /// Its crash is an event already.
        var crashed = false
    }

    private struct Kept: Codable, Equatable {
        /// When the SDK was last turned on, after a no: what came before it isn't told.
        var since: Int64?
        var runs: [Run] = []
    }

    private let home: Home
    private var kept = Kept()

    /// This run's place in the list, once it is in it.
    private var mine: Int?

    init(_ home: Home) { self.home = home }

    /// What the runs before this one left can't be read yet. The file isn't written over meanwhile.
    private var unread = false

    /// What the runs before this one left.
    func load() {
        mine = nil
        kept = read() ?? Kept()
        unread = home.runs == nil && home.hasRuns
    }

    private func read() -> Kept? {
        guard var kept = home.runs.flatMap({ try? JSONDecoder().decode(Kept.self, from: $0) }) else { return nil }
        kept.runs.removeAll { !(0..<Int(Int32.max)).contains($0.seq) || UUID(uuidString: $0.session) == nil }
        return kept
    }

    /// Before each use: once the file can be read, what it has goes before what this run noted.
    private func catchUp() {
        guard unread, home.runs != nil else { return }
        unread = false
        let earlier = read() ?? Kept()
        let now = kept
        kept = earlier
        change { kept in
            kept.since = now.since ?? earlier.since
            kept.runs = Array((earlier.runs + now.runs).suffix(Self.max))
        }
        if mine != nil { mine = kept.runs.count - 1 }
    }

    /// Writes down where this run is.
    func note(_ run: Run) {
        catchUp()
        change { kept in
            if let mine {
                var run = run
                run.crashed = kept.runs[mine].crashed
                kept.runs[mine] = run
            } else {
                kept.runs = Array(kept.runs.suffix(Self.max - 1)) + [run]
                mine = kept.runs.count - 1
            }
        }
    }

    func turnedOn(at time: Int64) {
        catchUp()
        change { $0.since = time }
    }

    /// This run's crash is written.
    func crashed() {
        catchUp()
        guard let mine else { return }
        change { $0.runs[mine].crashed = true }
    }

    /// The crashes of a report that are to be told, the oldest first, each with the run that it ended, if one is known.
    /// Not those that were told already, of another app, or from before the SDK was turned on. `from` is when the first
    /// one was, and `to` the last one.
    func take(_ crashes: [Crash], of app: String, from: Int64, to: Int64) -> [(crash: Crash, run: Run?, time: Int64)] {
        catchUp()
        var before = -1 // the run of the crash before
        return crashes.enumerated().compactMap { i, crash in
            if let bundle = crash.bundle, bundle != app { return nil }
            let first = i == 0
            let time = first ? from : to
            // A report's times are whole seconds, and may be of just before the run.
            let earlier = kept.runs.indices.filter { $0 != mine && kept.runs[$0].start <= time + 1_000 }
            let at: Int?
            if let pid = crash.pid {
                at = earlier.last { kept.runs[$0].pid == pid }
            } else {
                // Each ended a run of its own, so the last ones are of the crashes that follow.
                let same = earlier.filter { kept.runs[$0].version == crash.version && kept.runs[$0].build == crash.build }
                at = same.dropLast(first ? 0 : crashes.count - 1 - i).last { $0 > before }
            }
            guard let at else {
                if let since = kept.since, time < since { return nil }
                return (crash, nil, time)
            }
            before = at
            if kept.runs[at].crashed { return nil }
            change { $0.runs[at].crashed = true }
            // Of several crashes only the first one's time is known, and the last one's. Each was before the next run.
            let next = at + 1 < kept.runs.count ? kept.runs[at + 1].start : to
            return (crash, kept.runs[at], first ? from : Swift.min(to, next))
        }
    }

    /// Home deletes the file.
    func forget() {
        kept = Kept()
        mine = nil
        unread = false
    }

    private func change(_ body: (inout Kept) -> Void) {
        var new = kept
        body(&new)
        if new == kept { return }
        kept = new
        if !unread { home.runs = try? JSONEncoder().encode(new) }
    }
}
