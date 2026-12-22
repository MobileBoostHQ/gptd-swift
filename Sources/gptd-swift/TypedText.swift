import Foundation

/// Keeps the text the SDK types into the app, which can be a password or a one-time code, out of
/// everything the SDK writes: the system log, test activities and errors.
enum TypedText {
    /// Stands in for a text of `count` characters.
    static func placeholder(count: Int) -> String {
        "<\(count) \(count == 1 ? "character" : "characters")>"
    }

    /// U+E000...U+E05D, the codepoints the WebDriver specification reserves for special keys.
    static let webDriverKeyCodepoints: ClosedRange<UInt32> = 0xE000...0xE05D

    static func isWebDriverKey(_ character: Character) -> Bool {
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else {
            return false
        }
        return webDriverKeyCodepoints.contains(scalar.value)
    }

    /// The texts a W3C actions payload types, without the special keys between them.
    static func texts(inCommandData data: [String: Any]?) -> [String] {
        guard let groups = data?["actions"] as? [[String: Any]] else { return [] }
        return groups.flatMap { group -> [String] in
            guard group["type"] as? String == "key",
                  let actions = group["actions"] as? [[String: Any]] else { return [] }
            return actions
                .filter { $0["type"] as? String == "keyDown" }
                .compactMap { $0["value"] as? String }
                .joined()
                .split(whereSeparator: isWebDriverKey)
                .map(String.init)
        }
    }

    /// Shorter texts are not looked for in messages: a single digit or letter says little, and
    /// replacing it would make the message unreadable.
    private static let minimumLengthToRemove = 3

    /// `message` with every typed text in it replaced by its placeholder. For messages the SDK
    /// did not write itself, such as the server's reason for failing a step, which may quote what
    /// was typed. Only whole words match, so typing "app" leaves "happened" alone.
    static func removing(_ typedTexts: Set<String>, from message: String) -> String {
        typedTexts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { $0.count >= minimumLengthToRemove }
            .sorted { $0.count > $1.count }
            .reduce(message) { result, text in
                let pattern = "(?<![\\p{L}\\p{N}])"
                    + NSRegularExpression.escapedPattern(for: text)
                    + "(?![\\p{L}\\p{N}])"
                return result.replacingOccurrences(of: pattern,
                                                   with: placeholder(count: text.count),
                                                   options: .regularExpression)
            }
    }
}
