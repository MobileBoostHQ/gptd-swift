import Foundation

/// What checking one message may cost. Every comparison is charged for its length, whether it
/// matches or not, so texts that only begin alike are paid for as well.
struct Budget {
    static let limit = 200_000
    /// The fixed part of deciding whether one stretch of the message is replaced.
    static let step = 20

    private var left = Budget.limit

    var isExceeded: Bool { left < 0 }

    /// Returns false once more was spent than allowed.
    mutating func spend(_ cost: Int) -> Bool {
        left -= min(cost, Self.limit + 1)
        left = max(left, -1)
        return !isExceeded
    }
}

/// A message as UTF-16 units with case evened out, and where in the message each of them is from.
struct Reading {
    typealias Unescape = (_ units: [UInt16], _ start: Int) -> (units: [UInt16], length: Int)?

    private let units: [UInt16]
    private let offsets: [Int]
    /// Where each run of three units is, so that only places that can match are compared.
    private let places: [UInt64: [Int]]

    /// The message as it is and, if it has any of the escapes, unescaped in one way at a time.
    static func all(of message: [UInt16]) -> [Reading] {
        [Reading(message) { _, _ in nil }].compactMap { $0 }
            + [json, percent, form, html].compactMap { unescape in
                Reading(message, onlyIfChanged: true, unescape: unescape)
            }
    }

    /// No escape is longer than this many times the UTF-8 bytes it stands for: "&#x000027;"
    static let longestEscape = 10

    private init?(_ message: [UInt16], onlyIfChanged: Bool = false, unescape: Unescape) {
        var units: [UInt16] = []
        var offsets: [Int] = []
        units.reserveCapacity(message.count)
        offsets.reserveCapacity(message.count + 1)
        var changed = false
        var index = 0
        while index < message.count {
            if let escape = unescape(message, index) {
                changed = true
                units += escape.units
                offsets += escape.units.map { _ in index }
                index += escape.length
            } else {
                units.append(message[index])
                offsets.append(index)
                index += 1
            }
        }
        if onlyIfChanged && !changed { return nil }
        offsets.append(message.count)

        self.units = Self.fold(units)
        self.offsets = offsets
        var places: [UInt64: [Int]] = [:]
        var last: UInt64 = 0
        for (index, unit) in self.units.enumerated() {
            last = (last << 16 | UInt64(unit)) & 0xFFFF_FFFF_FFFF
            if index >= 2 { places[last, default: []].append(index - 2) }
        }
        self.places = places
    }

    /// Where a text of three or more units is.
    func places(of text: [UInt16], budget: inout Budget) -> [Int] {
        guard text.count >= 3 else { return [] }
        let beginning = text[..<3].reduce(UInt64(0)) { $0 << 16 | UInt64($1) }
        var found: [Int] = []
        for start in places[beginning] ?? [] {
            guard budget.spend(1 + min(text.count, units.count - start) / 64) else { break }
            if contains(text, at: start) { found.append(start) }
        }
        return found
    }

    func contains(_ text: [UInt16], at start: Int) -> Bool {
        guard start + text.count <= units.count else { return false }
        guard !text.isEmpty else { return true }
        return units.withUnsafeBytes { units in
            text.withUnsafeBytes { text in
                // The count is in bytes here.
                memcmp(units.baseAddress! + 2 * start, text.baseAddress!, text.count) == 0
            }
        }
    }

    func source(of range: Range<Int>) -> Range<Int> {
        offsets[range.lowerBound]..<offsets[range.upperBound]
    }

    func scalar(before index: Int) -> Unicode.Scalar? {
        String(decoding: units[max(0, index - 2)..<index], as: UTF16.self).unicodeScalars.last
    }

    func scalar(at index: Int) -> Unicode.Scalar? {
        String(decoding: units[index..<min(index + 2, units.count)], as: UTF16.self).unicodeScalars.first
    }

    /// Evens out case one unit at a time, so that positions stay the same.
    static func fold(_ units: [UInt16]) -> [UInt16] {
        units.map { unit in
            if unit < 0x80 { return (0x41...0x5A).contains(unit) ? unit + 0x20 : unit }
            guard let scalar = Unicode.Scalar(unit) else { return unit }
            let upper = scalar.properties.uppercaseMapping.unicodeScalars
            guard upper.count == 1 else { return unit }
            let lower = upper.first!.properties.lowercaseMapping.utf16
            return lower.count == 1 ? lower.first! : unit
        }
    }

    // MARK: - Escapes

    /// "\n", "\"", "\/", "\u003c"
    private static func json(_ units: [UInt16], _ start: Int) -> (units: [UInt16], length: Int)? {
        guard units[start] == ascii("\\"), start + 1 < units.count,
              let kind = Unicode.Scalar(units[start + 1]) else { return nil }
        switch kind {
        case "\"", "\\", "/", "'": return ([units[start + 1]], 2)
        case "n": return ([ascii("\n")], 2)
        case "r": return ([ascii("\r")], 2)
        case "t": return ([ascii("\t")], 2)
        case "u", "U":
            guard let value = number(units, start + 2..<start + 6, radix: 16) else { return nil }
            return ([UInt16(value)], 6)
        default: return nil
        }
    }

    /// "%40", and "%C3%BC" for one character of several bytes.
    private static func percent(_ units: [UInt16], _ start: Int) -> (units: [UInt16], length: Int)? {
        func byte(_ index: Int) -> UInt8? {
            guard start + 3 * index < units.count, units[start + 3 * index] == ascii("%") else { return nil }
            return number(units, start + 3 * index + 1..<start + 3 * index + 3, radix: 16).map(UInt8.init)
        }
        guard let first = byte(0) else { return nil }
        let count = first < 0x80 ? 1 : first < 0xE0 ? 2 : first < 0xF0 ? 3 : 4
        let bytes = (0..<count).compactMap(byte)
        guard bytes.count == count, let text = String(bytes: bytes, encoding: .utf8) else { return nil }
        return (Array(text.utf16), 3 * count)
    }

    /// The same with "+" for a space, as in a submitted form.
    private static func form(_ units: [UInt16], _ start: Int) -> (units: [UInt16], length: Int)? {
        units[start] == ascii("+") ? ([ascii(" ")], 1) : percent(units, start)
    }

    private static let entities: [String: Unicode.Scalar] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'"]

    /// "&amp;", "&#39;", "&#x27;"
    private static func html(_ units: [UInt16], _ start: Int) -> (units: [UInt16], length: Int)? {
        guard units[start] == ascii("&"),
              let end = units[start..<min(start + longestEscape, units.count)].firstIndex(of: ascii(";")) else { return nil }
        var scalar: Unicode.Scalar?
        if units[start + 1] == ascii("#") {
            let isHexadecimal = units[start + 2] | 0x20 == ascii("x")
            scalar = number(units, start + (isHexadecimal ? 3 : 2)..<end, radix: isHexadecimal ? 16 : 10)
                .flatMap(Unicode.Scalar.init)
        } else {
            scalar = entities[String(decoding: units[start + 1..<end], as: UTF16.self).lowercased()]
        }
        return scalar.map { (Array(String($0).utf16), end + 1 - start) }
    }

    private static func ascii(_ scalar: Unicode.Scalar) -> UInt16 { UInt16(scalar.value) }

    private static func number(_ units: [UInt16], _ range: Range<Int>, radix: Int) -> UInt32? {
        guard !range.isEmpty, range.upperBound <= units.count else { return nil }
        var value: UInt32 = 0
        for unit in units[range] {
            guard let digit = Unicode.Scalar(unit).flatMap({ Character($0).hexDigitValue }), digit < radix, unit < 0x80
            else { return nil }
            value = value * UInt32(radix) + UInt32(digit)
        }
        return value
    }
}
