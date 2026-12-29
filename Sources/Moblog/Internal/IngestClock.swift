import Foundation

/// What to add to a phone's time to get ingest's, and the round trip it was measured over: it is off by half at most.
struct Offset: Equatable {
    let millis: Int64
    let roundTrip: Int64
}

/// Ingest's clock, measured against the phone's steady one. Nobody sets that one, and it goes on while the phone
/// sleeps, so a measurement holds whatever the phone's own clock is set to after.
final class IngestClock: @unchecked Sendable {
    /// How much two clocks may part, in milliseconds each millisecond.
    private static let drift = 15e-6

    /// Ingest takes no clock measured over a longer round trip (maxClockRTT).
    private static let longest: Int64 = 5_000

    /// The phone's clock was set when it moved this much against the steady one.
    static let set: Int64 = 100

    private struct Measure {
        let ahead: Int64
        let roundTrip: Int64
        let at: Int64

        func roundTrip(now: Int64) -> Int64 { roundTrip + Int64((Double(now - at) * 2 * IngestClock.drift).rounded(.up)) }
    }

    private let time: any Time
    private let best = Locked<Measure?>(nil)

    init(_ time: any Time) { self.time = time }

    /// Takes the times of an answer's Moblog-Time, when ingest received the request and when it answered, and when the
    /// phone sent it and had the answer, by its steady clock.
    func measure(_ header: String?, sent: Int64, got: Int64) {
        let times = (header ?? "").split(separator: ",").map { Double($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
        guard times.count == 2, times[0] > 0, times[1] >= times[0], times[1] < Double(mostMillis) else { return }
        let new = Measure(
            ahead: Int64(((times[0] - Double(sent) + (times[1] - Double(got))) / 2).rounded()),
            roundTrip: Int64(max(Double(got - sent) - (times[1] - times[0]), 0).rounded(.up)),
            at: got
        )
        best.with { best in
            // The tighter one stays, unless they can't both be right.
            if let old = best, new.roundTrip > old.roundTrip(now: got),
               abs(new.ahead - old.ahead) <= (new.roundTrip + old.roundTrip(now: got)) / 2 + 2 { return }
            best = new
        }
    }

    /// The phone's clock against its steady one: another number once it is set.
    func phone() -> Int64 { time.wall() - time.steady() }

    /// Of the phone's clock as it was when ``phone()`` was this number. Nil until it is measured well enough.
    func offset(_ phone: Int64) -> Offset? {
        guard let best = best.value else { return nil }
        let roundTrip = best.roundTrip(now: time.steady())
        return roundTrip <= Self.longest ? Offset(millis: best.ahead - phone, roundTrip: roundTrip) : nil
    }

    /// The time by ingest's clock, or the phone's until it is measured.
    func now() -> Int64 { best.value.map { time.steady() + $0.ahead } ?? time.wall() }
}
