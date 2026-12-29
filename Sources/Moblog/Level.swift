extension Moblog {
    /// How severe an event is, the least first.
    public enum Level: Int, Sendable, Comparable, CaseIterable {
        case trace = 1, debug, info, warn, error

        /// A crash: release health counts a session with one as crashed.
        case fatal

        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }
}
