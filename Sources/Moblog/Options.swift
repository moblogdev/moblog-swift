extension Moblog {
    /// What ``Moblog/start(key:configure:)`` can be told.
    public struct Options {
        /// Such as "production": free text.
        public var environment: String?

        /// The ingest URL.
        public var endpoint = "https://ingest.moblog.dev"

        /// The least severe level sent.
        public var level = Level.info

        /// Changes an event, or drops it by returning nil, before it is written to the phone's disk. It runs on the
        /// SDK's own queue. One that throws drops the event, so that nothing goes out unfiltered.
        public var beforeSend: (@Sendable (Event) throws -> Event?)?

        /// False: nothing is kept or sent until ``Moblog/setEnabled(_:)``, whose last answer counts over this one.
        public var enabled = true

        /// Whether a crash is logged, as a `fatal` event with its stack: when the app is opened again, as iOS tells it
        /// only then. Other crash reporters in the app work either way.
        public var captureCrashes = true

        /// Whether each session begins with an event, `session started`. Without it, one where nothing else was logged
        /// isn't seen, and the share of sessions without a crash looks smaller than it is.
        public var trackSessions = true

        /// The values of attributes with a name like `password` or `access_token` are masked on the phone, before they
        /// are written to its disk. False is for a project that does something else with them on the server: keeps
        /// them, or hashes them to tell them apart.
        public var maskSensitiveNames = true

        /// The most that unsent events take on the phone's disk, from 1 MB to 50 MB. When full, the oldest go.
        public var maxQueueBytes = 10_000_000
    }
}
