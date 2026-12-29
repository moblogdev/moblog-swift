import Foundation

extension Moblog {
    /// An event before it is kept, for ``Options/beforeSend``: change it and return it, or return nil to drop it.
    public struct Event {
        public var level: Level
        public var message: String
        /// Texts, numbers, booleans, and dictionaries and arrays of them. Anything else becomes its text.
        public var attributes: [String: Any]
        public var userId: String?
        /// When it was logged, by the phone's clock.
        public let time: Date
        public let sessionId: String
    }
}
