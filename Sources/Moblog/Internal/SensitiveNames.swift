/// Masks the values of attributes whose name says they are secret, before they are on the disk: what the server does too
/// (go/internal/pii/names.go), whose rules these are. `sdks/testdata/sensitive-names.json` has the cases that both must
/// pass. Secrets inside a text are left to the server. On the writer's queue.
struct SensitiveNames {
    static let mask = "[redacted:sensitive_key]"

    /// How much of a value is sensitive. `texts`, not numbers and booleans: "tokens" names credentials, and counts.
    private enum Level: Int, Comparable {
        case open, texts, all

        static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    /// What a name says of its own value, and of what a map there holds.
    private struct Says {
        var own: Level
        var inner: Level
    }

    /// Names too short to match as endings.
    private static let names: Set = ["pin", "pwd", "cvv", "cvc", "ssn", "cpf", "otp"]

    /// Endings catch variations: accesstoken, clientsecret, userpassword…
    private static let endings = [
        "password", "passwords", "passwordhash", "passwordconfirm", "passwordconfirmation", "passwd", "passphrase", "passcode",
        "secret", "secrets", "token", "credential", "credentials",
        "apikey", "apikeys", "privatekey", "secretkey", "accesskey", "signingkey", "encryptionkey",
        "authorization", "cookie", "cookies", "creditcard", "cardnumber", "securitycode",
    ]

    /// What a map under a sensitive name says about the value without giving it: "token.expires_at".
    private static let descriptions: Set = [
        "type", "tokentype", "kind", "scheme", "method", "provider", "issuer", "version",
        "count", "total", "length", "size", "limit", "remaining", "attempts", "attempt",
        "status", "state", "result", "valid", "expired", "enabled", "required",
        "present", "verified", "consent", "strength",
        "exp", "expiry", "expires", "expiresin", "expiresat", "expiration", "ttl", "maxage",
        "iat", "issuedat", "createdat", "updatedat", "duration", "durationms", "age",
    ]

    private static let pairNames: Set = ["name", "key", "k", "header", "field"]
    private static let pairValues: Set = ["value", "val", "v", "values"]

    /// A longer text isn't taken for a name.
    private static let maxName = 256

    /// The names of an app's attributes are few, and the same on each event.
    private var seen: [String: [String]] = [:]

    mutating func mask(_ attributes: Value.Map) -> Value.Map { map(attributes, .open) }

    private mutating func map(_ from: Value.Map, _ around: Level) -> Value.Map {
        let pairs = Self.pairs(from)
        var to = from
        for (key, value) in from {
            var says = Self.classify(segments(key), around)
            for (prefix, level) in pairs where Self.isValue(key, prefix) {
                says = Says(own: max(says.own, level), inner: max(says.inner, level))
            }
            to[key] = self.value(value, says)
        }
        return to
    }

    private mutating func value(_ value: Value, _ says: Says) -> Value {
        switch value {
        case .null: return value
        case .map(let map): return .map(self.map(map, says.inner))
        case .list(let list):
            if says.own != .open { return .text(Self.mask) }
            var to: [Value] = []
            for value in list { to.append(self.value(value, says)) }
            return .list(to)
        case .text: return says.own != .open ? .text(Self.mask) : value
        case .flag, .integer, .number: return says.own == .all ? .text(Self.mask) : value
        }
    }

    /// The sensitive names that a value beside them has, as in {"name": "Authorization", "value": "…"}.
    private static func pairs(_ from: Value.Map) -> [(prefix: Substring, level: Level)] {
        from.compactMap { key, value in
            guard case .text(let name) = value, name.utf8.count <= maxName else { return nil }
            let dot = key.lastIndex(of: ".").map(key.index(after:)) ?? key.startIndex
            guard pairNames.contains(normal(key[dot...])) else { return nil }
            let level = classify(split(normal(name)), .open).own
            return level == .open ? nil : (key[..<dot], level)
        }
    }

    private static func isValue(_ key: String, _ prefix: Substring) -> Bool {
        key.hasPrefix(prefix) && pairValues.contains(normal(key.dropFirst(prefix.count).prefix { $0 != "." }))
    }

    /// What the segments of a name make sensitive, inside something of the level `around`.
    private static func classify(_ segments: [String], _ around: Level) -> Says {
        var says = Says(own: .open, inner: around)
        for segment in segments {
            let now = self.says(segment)
            says.own = descriptions.contains(segment) ? now.own : max(now.own, says.inner)
            says.inner = max(says.inner, now.inner)
        }
        return says
    }

    private static func says(_ segment: String) -> Says {
        // Often a map about signing in ("auth.user_id"), whose own names say what is secret.
        if segment == "auth" { return Says(own: .all, inner: .open) }
        if names.contains(segment) { return Says(own: .all, inner: .all) }
        if segment.hasSuffix("tokens") { return Says(own: .texts, inner: .texts) }
        return endings.contains(where: segment.hasSuffix) ? Says(own: .all, inner: .all) : Says(own: .open, inner: .open)
    }

    private mutating func segments(_ key: String) -> [String] {
        if let known = seen[key] { return known }
        let new = Self.split(Self.normal(key))
        if seen.count < 1_000 { seen[key] = new }
        return new
    }

    private static func split(_ name: String) -> [String] {
        name.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    }

    /// In lower case and without separators; a form's "user[password]" is "user.password".
    private static func normal(_ name: some StringProtocol) -> String {
        var to: [UInt8] = []
        for c in name.utf8 {
            switch c {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"): to.append(c + 32)
            case UInt8(ascii: "_"), UInt8(ascii: "-"), UInt8(ascii: " "), UInt8(ascii: "]"), UInt8(ascii: ")"), UInt8(ascii: "\""), UInt8(ascii: "'"): break
            case UInt8(ascii: "["), UInt8(ascii: "("): to.append(UInt8(ascii: "."))
            default: to.append(c)
            }
        }
        return String(decoding: to, as: UTF8.self)
    }
}
