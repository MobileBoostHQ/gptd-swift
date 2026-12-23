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
/// - A number ("1234", "12/05") is not replaced inside a longer one: "51234567" shown as
///   "5<4 characters>67" would say which digits were typed. The price is that a number stays
///   visible where other digits directly precede or follow it.
/// - One or two characters are never replaced on their own.
///
/// Pieces typed one after another also match when they appear joined, so a code typed one digit
/// per command is found, and each line of a text also matches alone. Matching ignores case. The
/// message is searched as it is and in each way `Reading.all` can unescape it.
///
/// The cost per message is limited: only the latest `maxPieces` pieces are kept, and a message that
/// takes more than `Budget.limit` to check is replaced as a whole.
final class SessionRedactor {
    private let apiKey: String
    private let lock = NSLock()
    /// Every text as it was typed.
    private var typed: [String] = []
    /// The same with backspaces applied. Both are kept, because clearing a field with a row of
    /// backspaces would otherwise forget what was typed into the field before it.
    private var edited: [String] = []
    private var warnedAboutTyping = false

    /// How many typed pieces are remembered, the latest ones.
    static let maxPieces = 1000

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
        typed.removeFirst(max(0, typed.count - Self.maxPieces))
        edited.removeFirst(max(0, edited.count - Self.maxPieces))
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        typed = []
        edited = []
        warnedAboutTyping = false
    }

    /// True once per session, for the warning that XCTest may record typed text.
    func shouldWarnAboutTyping() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        defer { warnedAboutTyping = true }
        return !warnedAboutTyping
    }

    /// No quote of what is searched for is longer than this, however it is escaped.
    var longestQuote: Int {
        lock.lock()
        defer { lock.unlock() }
        return Reading.longestEscape * [typed.joined(), edited.joined(), apiKey].map(\.utf8.count).max()!
    }

    func redact(_ message: String) -> String {
        lock.lock()
        var sequences = typed == edited ? [typed] : [typed, edited]
        lock.unlock()

        // The lines and columns of a text can be quoted separately.
        sequences += sequences
            .filter { $0.contains { $0.contains(where: Self.isBreak) } }
            .map { $0.flatMap { $0.split(whereSeparator: Self.isBreak).map(String.init) } }
        // A text typed with a space around it is usually quoted without.
        sequences += Set(sequences.joined())
            .map { ($0, $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { $0.0 != $0.1 }
            .map { [$0.1] }

        let units = Array(message.utf16)
        let texts = sequences.flatMap(Self.spellings)
        let key = Reading.fold(Array(apiKey.utf16))
        var budget = Budget()
        var found: [Match] = []
        for reading in Reading.all(of: units) {
            if apiKey.count >= Self.minimumKeyLength {
                found += reading.places(of: key, budget: &budget)
                    .map { Match(range: reading.source(of: $0..<$0 + key.count), replacement: "<API key>") }
            }
            for text in texts {
                found += Self.matches(of: text.pieces, folded: text.folded, in: reading, budget: &budget)
            }
        }
        // What was not compared may be a typed text.
        guard !budget.isExceeded else {
            return "<\(message.count) characters, not shown because they repeat typed text too often>"
        }
        return Self.replace(found, in: units)
    }

    // MARK: - Matching

    private struct Match {
        let range: Range<Int>
        let replacement: String
    }

    private static let minimumKeyLength = 6
    /// Shorter texts are never replaced on their own.
    private static let minimumLength = 3
    private static let quotes: Set<Unicode.Scalar> = ["'", "\"", "`", "“", "”", "‘", "’", "«", "»",
                                                      "「", "」", "『", "』", "《", "》"]

    private static func isBreak(_ character: Character) -> Bool {
        character.isNewline || character == "\t"
    }

    /// The pieces ready to be compared, also with accents as one or as separate characters.
    private static func spellings(of pieces: [String]) -> [(pieces: [String], folded: [[UInt16]])] {
        var spellings = [pieces]
        if !pieces.allSatisfy({ $0.utf8.allSatisfy { $0 < 0x80 } }) {
            spellings.append(pieces.map(\.precomposedStringWithCanonicalMapping))
            spellings.append(pieces.map(\.decomposedStringWithCanonicalMapping))
        }
        return spellings.map { ($0, $0.map { Reading.fold(Array($0.utf16)) }) }
    }

    /// Finds each piece, together with the next ones if it is too short to be replaced alone, then
    /// follows the pieces typed after it for as long as they continue the message, and keeps the
    /// longest stretch that should be replaced.
    private static func matches(of pieces: [String],
                                folded: [[UInt16]],
                                in reading: Reading,
                                budget: inout Budget) -> [Match] {
        var found: [Match] = []
        for first in pieces.indices {
            var shortest = pieces[first]
            var foldedShortest = folded[first]
            var following = first + 1
            while following < pieces.endIndex, shortest.count < minimumLength {
                shortest += pieces[following]
                foldedShortest += folded[following]
                following += 1
            }
            guard shortest.count >= minimumLength else { break }

            for start in reading.places(of: foldedShortest, budget: &budget) {
                var joined = shortest
                var end = start + foldedShortest.count
                var next = following
                var longest: Match?
                while budget.spend(Budget.step + end - start) {
                    if shouldReplace(joined, at: start..<end, in: reading) {
                        longest = Match(range: reading.source(of: start..<end),
                                        replacement: TypedText.placeholder(count: joined.count))
                    }
                    guard next < pieces.endIndex, reading.contains(folded[next], at: end) else { break }
                    end += folded[next].count
                    joined += pieces[next]
                    next += 1
                }
                if let longest { found.append(longest) }
            }
            if budget.isExceeded { break }
        }
        return found
    }

    private static func shouldReplace(_ text: String, at range: Range<Int>, in reading: Reading) -> Bool {
        let before = reading.scalar(before: range.lowerBound)
        let after = reading.scalar(at: range.upperBound)
        if isOrdinary(text) {
            return before.map(quotes.contains) == true && after.map(quotes.contains) == true
        }
        let isShort = text.count == minimumLength
        guard isShort || isNumber(text) else { return true }
        func continues(_ scalar: Unicode.Scalar?) -> Bool {
            scalar.map(Character.init).map { $0.isNumber || (isShort && $0.isLetter) } ?? false
        }
        return !continues(before) && !continues(after)
    }

    private static func isNumber(_ text: String) -> Bool {
        text.contains(where: \.isNumber) && text.allSatisfy { $0.isNumber || " -.,:/()+".contains($0) }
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

    private static func replace(_ found: [Match], in message: [UInt16]) -> String {
        var result: [UInt16] = []
        var position = 0
        // At the same start the longer one wins; whatever overlaps it is covered by it.
        let ordered = found.sorted {
            ($0.range.lowerBound, $1.range.upperBound) < ($1.range.lowerBound, $0.range.upperBound)
        }
        for match in ordered where match.range.upperBound > position {
            if match.range.lowerBound >= position {
                result += message[position..<match.range.lowerBound] + Array(match.replacement.utf16)
            }
            position = match.range.upperBound
        }
        return String(decoding: result + message[position...], as: UTF16.self)
    }
}
