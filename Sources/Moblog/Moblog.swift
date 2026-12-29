import Foundation
import os

/// Sends an app's logs and errors to moblog.
///
/// ```swift
/// Moblog.start(key: "mob_ingest_...") { $0.environment = "production" } // in the App's init
/// Moblog.info("checkout opened", ["cart.items": 3])
/// ```
///
/// A call only queues: it never waits for the disk or the network. Before ``start(key:configure:)`` it does nothing.
/// Any thread can call it.
public enum Moblog {
    private static let running = Locked<Client?>(nil)
    private static let logger = Logger(subsystem: "dev.moblog", category: "moblog")

    /// Starts the SDK: once, in the App's init or application(_:didFinishLaunchingWithOptions:). `key` is an ingest
    /// key: it can only send events.
    public static func start(key: String, configure: (inout Options) -> Void = { _ in }) {
        var options = Options()
        configure(&options)
        running.with { client in
            if client != nil { return warn("already started: the second start is ignored") }
            // A secret key in an app would be public.
            if !key.hasPrefix("mob_ingest_") { return warn("use an ingest key (mob_ingest_...): nothing is sent") }
            client = AppleApp.client(key: key, options: options, say: warn)
            if client == nil { warn("\(options.endpoint) isn't a URL: nothing is sent") }
        }
    }

    /// Queues an event. The message and the attributes aren't made when the event's level isn't sent.
    public static func log(_ level: Level, _ message: @autoclosure () -> String, _ attributes: @autoclosure () -> [String: Any?] = [:]) {
        running.value?.log(level, message, attributes)
    }

    public static func trace(_ message: @autoclosure () -> String, _ attributes: @autoclosure () -> [String: Any?] = [:]) {
        running.value?.log(.trace, message, attributes)
    }

    public static func debug(_ message: @autoclosure () -> String, _ attributes: @autoclosure () -> [String: Any?] = [:]) {
        running.value?.log(.debug, message, attributes)
    }

    public static func info(_ message: @autoclosure () -> String, _ attributes: @autoclosure () -> [String: Any?] = [:]) {
        running.value?.log(.info, message, attributes)
    }

    public static func warn(_ message: @autoclosure () -> String, _ attributes: @autoclosure () -> [String: Any?] = [:]) {
        running.value?.log(.warn, message, attributes)
    }

    public static func error(_ message: @autoclosure () -> String, _ attributes: @autoclosure () -> [String: Any?] = [:]) {
        running.value?.log(.error, message, attributes)
    }

    /// Queues an `error` event with the error's type, and the stack of where this is called: a Swift error doesn't know
    /// where it was thrown.
    @inline(never) // so that the first frame is always this function's, and can be left out
    public static func captureError(_ error: any Error, _ attributes: [String: Any?] = [:]) {
        running.value?.captureError(error, Thread.callStackReturnAddresses.dropFirst().map(\.uintValue), attributes)
    }

    /// The signed-in user's ID, for the next events: an ID of yours, never an email. Nil when they sign out.
    public static func setUser(_ id: String?) {
        running.value?.setUser(id)
    }

    /// Attributes that every next event has, added to those set before. A nil value takes one off.
    public static func setAttributes(_ attributes: [String: Any?]) {
        running.value?.setAttributes(attributes)
    }

    /// The current session's ID, to log with it elsewhere: a server, an agent. Nil before ``start(key:configure:)``,
    /// and while the SDK is off. Right after the start it can wait for the disk, 200 ms at most, and is nil if that
    /// wasn't enough.
    public static var sessionId: String? {
        running.value?.sessionId()
    }

    /// The W3C trace context for a request to your own API: send its ``Trace/headers``, and log its ``Trace/traceId``
    /// on the events about the request (`trace_id`), so that moblog shows both sides of it together. A new trace, or a
    /// new span in `traceId`'s: a request that is tried again keeps its trace.
    public static func newTrace(_ traceId: String? = nil) -> Trace {
        Trace(traceId, session: sessionId)
    }

    /// Sends what is queued, in the background.
    public static func flush() {
        running.value?.flush()
    }

    /// False stops the SDK and deletes what it keeps on the phone; true starts it again. The last answer is kept for
    /// the next launches. For an app that asks people for their consent.
    public static func setEnabled(_ enabled: Bool) {
        running.value?.setEnabled(enabled)
    }

    private static func warn(_ text: String) {
        logger.warning("\(text, privacy: .public)")
    }
}
