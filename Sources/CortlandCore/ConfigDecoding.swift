import Foundation

// Reading config.toml key by key, as the Linux app does: a key of the wrong
// type is ignored on its own, so it's its default and the rest still loads.

/// A config.toml key that was ignored because of its type.
public struct IgnoredConfigKey: Sendable, Equatable {
    /// The sections it's in, then the key.
    public var path: [String]
    /// The type that goes there, such as "an integer".
    public var expected: String

    /// What the log says about it.
    public var message: String {
        let sections = path.dropLast().joined(separator: ".")
        let key = sections.isEmpty ? "[\(path.last ?? "")]" : "[\(sections)] \(path.last ?? "")"
        return "config: ignoring \(key): expected \(expected)"
    }
}

/// Collects the keys ignored while `body` decodes. A `KeyedDecodingContainer`
/// can't reach its decoder's `userInfo`, so the list is a task local.
public final class IgnoredConfigKeys: @unchecked Sendable {
    // Only touched from inside `collect`, which is synchronous.
    fileprivate var keys: [IgnoredConfigKey] = []
    @TaskLocal fileprivate static var current: IgnoredConfigKeys?

    private init() {}

    public static func collect<T>(_ body: () throws -> T) rethrows -> (value: T, ignored: [IgnoredConfigKey]) {
        let list = IgnoredConfigKeys()
        let value = try $current.withValue(list) { try body() }
        return (value, list.keys)
    }
}

public extension KeyedDecodingContainer {
    /// A decimal, or a whole number where one goes: TOML tells 1 from 1.0.
    func decodeDecimal(forKey key: Key) throws -> Double {
        if let whole = try? decode(Int.self, forKey: key) { return Double(whole) }
        return try decode(Double.self, forKey: key)
    }

    // Each of these is nil when the key is missing or of the wrong type.

    func configValue(_ type: String.Type, forKey key: Key) -> String? {
        lenient(key, expected: "a string") { try decode(type, forKey: key) }
    }

    func configValue(_ type: Bool.Type, forKey key: Key) -> Bool? {
        lenient(key, expected: "true or false") { try decode(type, forKey: key) }
    }

    /// A decimal is read without its fraction.
    func configValue(_ type: Int.Type, forKey key: Key) -> Int? {
        lenient(key, expected: "an integer") {
            if let whole = try? decode(type, forKey: key) { return whole }
            return Int(exactly: try decode(Double.self, forKey: key).rounded(.towardZero))
        }
    }

    func configValue(_ type: Double.Type, forKey key: Key) -> Double? {
        lenient(key, expected: "a number") { try decodeDecimal(forKey: key) }
    }

    /// The strings in the array, without anything else in it.
    func configValue(_ type: [String].Type, forKey key: Key) -> [String]? {
        lenient(key, expected: "an array of strings") {
            try decode([StringItem].self, forKey: key).compactMap(\.text)
        }
    }

    /// A section, or another value that decodes itself.
    func configSection<T: Decodable>(_ type: T.Type, forKey key: Key, expected: String = "a table") -> T? {
        lenient(key, expected: expected) { try decode(type, forKey: key) }
    }

    private func lenient<T>(_ key: Key, expected: String, _ read: () throws -> T?) -> T? {
        guard contains(key) else { return nil }
        if let value = try? read() { return value }
        IgnoredConfigKeys.current?.keys.append(
            IgnoredConfigKey(path: (codingPath + [key]).map(\.stringValue), expected: expected))
        return nil
    }
}

private struct StringItem: Decodable {
    let text: String?

    init(from decoder: Decoder) throws {
        text = try? decoder.singleValueContainer().decode(String.self)
    }
}
