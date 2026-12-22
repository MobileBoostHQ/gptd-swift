import Foundation

/// What a W3C actions payload types into the app.
enum TypedText {
    enum Event: Equatable {
        case text(String)
        case delete
    }

    /// Stands in for a text of `count` characters.
    static func placeholder(count: Int) -> String {
        "<\(count) \(count == 1 ? "character" : "characters")>"
    }

    static func isWebDriverKey(_ character: Character) -> Bool {
        // U+E000...U+E05D covers the key codepoints reserved by the WebDriver specification.
        guard character.unicodeScalars.count == 1, let scalar = character.unicodeScalars.first else {
            return false
        }
        return (0xE000...0xE05D).contains(scalar.value)
    }

    /// The typed texts in order, cut at special keys, with a `delete` for every backspace.
    static func events(inCommandData data: [String: Any]?) -> [Event] {
        guard let groups = data?["actions"] as? [[String: Any]] else { return [] }
        var events: [Event] = []
        for group in groups where group["type"] as? String == "key" {
            var text = ""
            func endText() {
                if !text.isEmpty { events.append(.text(text)) }
                text = ""
            }
            for action in group["actions"] as? [[String: Any]] ?? [] where action["type"] as? String == "keyDown" {
                for character in action["value"] as? String ?? "" {
                    if isWebDriverKey(character) {
                        endText()
                        if character == "\u{E003}" { events.append(.delete) }
                    } else {
                        text.append(character)
                    }
                }
            }
            endText()
        }
        return events
    }
}

/// Removes what a session typed, and the API key, from text the SDK did not write itself: the
/// server's reason for failing a step, a refused request, a command repeated in a log line.
///
/// This is best effort. A text cannot be told from an ordinary word by looking at it, so the rule
/// weighs a leak against a message nobody can read:
///
/// - Text with a digit, a symbol, inner capitals or three or more words is replaced wherever it
///   appears, from 4 characters up. With 3 characters it has to stand on its own.
/// - One or two ordinary words ("password") are replaced only inside quotes. Otherwise typing
///   "password" would turn "Could not find the password field" into nonsense. The price is that a
///   password that is a plain word stays visible in a message that does not quote it.
/// - Scripts written without spaces have no word boundaries: from 4 characters up they are
///   replaced anywhere, shorter only inside quotes.
/// - One or two characters are never replaced on their own.
///
/// Pieces typed one after another also match when they appear joined, so a code typed one digit
/// per command is found. Matching ignores case and covers JSON, URL and HTML escaping.
final class SessionRedactor {
    private let apiKey: String
    private let lock = NSLock()
    /// Every text as it was typed.
    private var typed: [String] = []
    /// The same with backspaces applied. Both are kept, because clearing a field with a row of
    /// backspaces would otherwise forget what was typed into the field before it.
    private var edited: [String] = []

    init(apiKey: String = "") {
        self.apiKey = apiKey
    }

    func record(_ events: [TypedText.Event]) {
        lock.lock()
        defer { lock.unlock() }
        for event in events {
            switch event {
            case .text(let text):
                typed.append(text)
                edited.append(text)
            case .delete:
                guard let last = edited.popLast() else { continue }
                if last.count > 1 { edited.append(String(last.dropLast())) }
            }
        }
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        typed = []
        edited = []
    }

    func redact(_ message: String) -> String {
        lock.lock()
        var sequences = typed == edited ? [typed] : [typed, edited]
        lock.unlock()

        // A text typed with a space around it is usually quoted without.
        sequences += Set(sequences.joined())
            .map { ($0, $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { $0.0 != $0.1 }
            .map { [$0.1] }

        var found: [(range: Range<String.Index>, replacement: String)] = []
        if apiKey.count >= Self.minimumKeyLength {
            for encode in Self.encodings {
                found += Self.ranges(of: encode(apiKey), in: message).map { ($0, "<API key>") }
            }
        }
        for sequence in sequences {
            for (index, encode) in Self.encodings.enumerated() {
                let encoded = sequence.map(encode)
                // Index 0 leaves the text as it is; the others only matter where they change it.
                if index > 0 && encoded == sequence { continue }
                found += Self.matches(of: sequence, encoded: encoded, in: message)
            }
        }
        return Self.replace(found, in: message)
    }

    // MARK: - Matching

    private static let minimumKeyLength = 6
    private static let quotes: Set<Character> = ["'", "\"", "`", "“", "”", "‘", "’", "«", "»",
                                                 "「", "」", "『", "』", "《", "》"]

    private static func ranges(of text: String, in message: String) -> [Range<String.Index>] {
        guard !text.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var start = message.startIndex
        while start < message.endIndex,
              let range = message.range(of: text, options: .caseInsensitive, range: start..<message.endIndex) {
            ranges.append(range)
            start = message.index(after: range.lowerBound)
        }
        return ranges
    }

    /// Finds each piece, then follows the pieces typed after it for as long as they continue the
    /// message, and keeps the longest stretch that should be replaced.
    private static func matches(of pieces: [String],
                                encoded: [String],
                                in message: String) -> [(Range<String.Index>, String)] {
        var found: [(Range<String.Index>, String)] = []
        for first in pieces.indices {
            for start in ranges(of: encoded[first], in: message) {
                var joined = ""
                var end = start.lowerBound
                var longest: (Range<String.Index>, String)?
                for next in first..<pieces.endIndex {
                    guard let range = message.range(of: encoded[next],
                                                    options: [.caseInsensitive, .anchored],
                                                    range: end..<message.endIndex) else { break }
                    end = range.upperBound
                    joined += pieces[next]
                    if shouldReplace(joined, at: start.lowerBound..<end, in: message) {
                        longest = (start.lowerBound..<end, TypedText.placeholder(count: joined.count))
                    }
                }
                if let longest { found.append(longest) }
            }
        }
        return found
    }

    private static func shouldReplace(_ text: String, at range: Range<String.Index>, in message: String) -> Bool {
        guard text.count >= 3 else { return false }
        let before = message[..<range.lowerBound].last
        let after = message[range.upperBound...]
        if isOrdinary(text) {
            // The closing quote may be escaped: \"password\"
            let closing = after.first == "\\" ? after.dropFirst().first : after.first
            return before.map(quotes.contains) == true && closing.map(quotes.contains) == true
        }
        guard text.count == 3 else { return true }
        func continuesWord(_ character: Character?) -> Bool {
            character.map { $0.isLetter || $0.isNumber } ?? false
        }
        return !continuesWord(before) && !continuesWord(after.first)
    }

    private static func isOrdinary(_ text: String) -> Bool {
        if text.unicodeScalars.contains(where: isWrittenWithoutSpaces) { return text.count < 4 }
        let words = text.split(separator: " ")
        return words.count <= 2 && words.allSatisfy { word in
            word.allSatisfy(\.isLetter)
                && (word.dropFirst().allSatisfy { !$0.isUppercase } || word.allSatisfy { !$0.isLowercase })
        }
    }

    /// Thai, Lao, Myanmar, Khmer, Japanese kana and Chinese characters.
    private static func isWrittenWithoutSpaces(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3040...0x30FF,
             0x3400...0x4DBF, 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x3FFFF:
            return true
        default:
            return false
        }
    }

    private static func replace(_ found: [(range: Range<String.Index>, replacement: String)],
                                in message: String) -> String {
        var result = ""
        var position = message.startIndex
        // At the same start the longer one wins; whatever overlaps it is covered by it.
        let ordered = found.sorted {
            ($0.range.lowerBound, $1.range.upperBound) < ($1.range.lowerBound, $0.range.upperBound)
        }
        for match in ordered where match.range.upperBound > position {
            if match.range.lowerBound >= position {
                result += message[position..<match.range.lowerBound] + match.replacement
            }
            position = match.range.upperBound
        }
        return result + message[position...]
    }

    // MARK: - Escaping

    /// Each works character by character, so encoded pieces can be joined like the pieces.
    private static let encodings: [(String) -> String] = [
        { $0 },
        { json($0, asciiOnly: false) },
        { json($0, asciiOnly: true) },
        { percent($0, allowed: unreserved) },
        { percent($0, allowed: .urlQueryAllowed) },
        { percent($0, allowed: unreserved).replacingOccurrences(of: "%20", with: "+") },
        { html($0, apostrophe: "&#39;") },
        { html($0, apostrophe: "&#x27;") }
    ]

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func percent(_ text: String, allowed: CharacterSet) -> String {
        text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    private static func html(_ text: String, apostrophe: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: apostrophe)
    }

    private static func json(_ text: String, asciiOnly: Bool) -> String {
        text.unicodeScalars.map { scalar -> String in
            switch scalar {
            case "\"": return "\\\""
            case "\\": return "\\\\"
            case "\n": return "\\n"
            case "\t": return "\\t"
            case _ where asciiOnly && !scalar.isASCII:
                return String(scalar).utf16.map { String(format: "\\u%04x", $0) }.joined()
            default: return String(scalar)
            }
        }.joined()
    }
}
