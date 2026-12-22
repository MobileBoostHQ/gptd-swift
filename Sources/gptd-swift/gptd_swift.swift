import Foundation
import XCTest
import UIKit
import os
import ObjCExceptionCatcher

/// Which SDK opened a session, reported as `metadata.language` on `POST /sessions/create`.
/// Matches the spelling the other clients use ("Python", "TypeScript", "Android-Kotlin"), and is
/// what reporting keys on to tell an iOS session apart from an Android one when the device
/// configuration does not say - which, on the native XCUITest path, it does not.
private let sdkLanguage = "Swift"

/// Which build of this package opened the session, reported as `metadata.version`. The dashboard
/// prints it next to the language, so it is the only way to tell which SDK a customer is running
/// when their sessions start behaving differently.
///
/// BUMP THIS IN THE RELEASE COMMIT, together with the tag. The other clients read their version
/// from package metadata at runtime (importlib.metadata, package.json, BuildConfig); a Swift
/// package has no runtime equivalent, so this constant is the only source, and a constant that
/// drifts from the tag reports a version nobody shipped.
private let sdkVersion = "1.14.0"

/// The SDK's own identity, merged over caller metadata so neither key can be misreported.
private let sdkIdentity = ["language": sdkLanguage, "version": sdkVersion]

// MARK: - Models for Appium/GPT Commands

struct GPTCommand: Decodable {
    let url: String?
    let method: String?
    let data: CommandData?
}

struct CommandData: Decodable {
    let actions: [CommandAction]?
}

struct CommandAction: Decodable {
    let type: String
    let duration: Int?
}

struct ExecuteResponse: Decodable {
    let commands: [AppiumCommand]
    let status: String
    let cache_hit: Bool
}

struct AppiumCommand: Decodable {
    let method: String
    let url: String
    let data: [String: Any]?
    
    enum CodingKeys: String, CodingKey {
        case method
        case url
        case data
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.method = try container.decode(String.self, forKey: .method)
        self.url = try container.decode(String.self, forKey: .url)
        
        if let rawData = try? container.decode([String: AnyDecodable].self, forKey: .data) {
            self.data = rawData.mapValues { $0.value }
        } else if let stringData = try? container.decode(String.self, forKey: .data) {
            self.data = ["value": stringData]
        } else {
            self.data = nil
        }
    }
}

struct AnyDecodable: Decodable {
    let value: Any

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        
        if let intVal = try? container.decode(Int.self) {
            value = intVal
        } else if let doubleVal = try? container.decode(Double.self) {
            value = doubleVal
        } else if let boolVal = try? container.decode(Bool.self) {
            value = boolVal
        } else if let stringVal = try? container.decode(String.self) {
            value = stringVal
        } else if let arrVal = try? container.decode([AnyDecodable].self) {
            value = arrVal.map { $0.value }
        } else if let dictVal = try? container.decode([String: AnyDecodable].self) {
            value = dictVal.mapValues { $0.value }
        } else {
            throw DecodingError.typeMismatch(
                AnyDecodable.self,
                .init(codingPath: decoder.codingPath,
                      debugDescription: "Value cannot be decoded"))
        }
    }
}

public enum GPTDriverError: Error {
    case executionFailed(String)
    /// A response the SDK could not read: a 2xx whose body was not the shape
    /// this call expected, or a reply that was not HTTP at all.
    case invalidResponse
    case missingSessionId
    case creationFailed(String)
    /// The API refused the request, carrying what the server actually said.
    /// The status code and its detail are the only things that tell a caller
    /// whether to wait for capacity, fix an API key or talk to support, so
    /// they travel with the error rather than being collapsed into
    /// `invalidResponse` - which is what once made a 429 from the parallel
    /// session cap read as an unexplained SDK failure in a CI log.
    case httpError(statusCode: Int, path: String, detail: String)
}

extension GPTDriverError: CustomStringConvertible {
    /// Spelled out here because this is what a test harness prints. Wrapping
    /// the error in a struct or another enum's associated value and
    /// interpolating that, which is the usual shape of a CI failure message,
    /// reaches `CustomStringConvertible` and nothing else.
    public var description: String {
        switch self {
        case .executionFailed(let message):
            return "GPT Driver execution failed: \(message)"
        case .invalidResponse:
            return "GPT Driver returned a response the SDK could not read"
        case .missingSessionId:
            return "GPT Driver has no active session"
        case .creationFailed(let message):
            return "GPT Driver session creation failed: \(message)"
        case .httpError(let statusCode, let path, let detail):
            return "GPT Driver API returned HTTP \(statusCode) for \(path): \(detail)"
        }
    }
}

extension GPTDriverError: LocalizedError {
    public var errorDescription: String? { description }
}

/// Caching mode for GPT Driver interactions
public enum CachingMode: String {
    case none = "NONE"
    case interactionRegion = "INTERACTION_REGION"
    case fullScreen = "FULL_SCREEN"
}

enum GPTLogLevel {
    case debug
    case info
    case notice
    case warning
    case error
    
    var osLogType: OSLogType {
        switch self {
        case .debug:
            return .debug
        case .info:
            return .info
        case .notice:
            return .default
        case .warning:
            return .error
        case .error:
            return .fault
        }
    }
}

// MARK: - Native Executor Types

struct WebDriverPayload: Codable {
    let actions: [WebDriverActionGroup]
}

struct WebDriverActionGroup: Codable {
    let type: String
    let id: String?
    let parameters: [String: String]?
    let actions: [WebDriverAction]
}

struct WebDriverAction: Codable {
    let type: String
    let duration: Int?
    let x: Double?
    let y: Double?
    let button: Int?
    let value: String?
    
    enum CodingKeys: String, CodingKey {
        case type, duration, x, y, button, value
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        duration = try container.decodeIfPresent(Int.self, forKey: .duration)
        
        if let xDouble = try? container.decodeIfPresent(Double.self, forKey: .x) {
            x = xDouble
        } else if let xString = try? container.decodeIfPresent(String.self, forKey: .x),
                  let convertedX = Double(xString) {
            x = convertedX
        } else {
            x = nil
        }
        
        if let yDouble = try? container.decodeIfPresent(Double.self, forKey: .y) {
            y = yDouble
        } else if let yString = try? container.decodeIfPresent(String.self, forKey: .y),
                  let convertedY = Double(yString) {
            y = convertedY
        } else {
            y = nil
        }
        
        button = try container.decodeIfPresent(Int.self, forKey: .button)
        value = try container.decodeIfPresent(String.self, forKey: .value)
    }
}

extension Collection {
    subscript(safe index: Index) -> Element? {
        return indices.contains(index) ? self[index] : nil
    }
}

/// `key=value` pairs for a log line. Only strings can quote something, so only they are redacted.
private func describeMetadata(_ metadata: [String: Any], redact: (String) -> String) -> String {
    metadata
        .map { key, value in
            if let text = value as? String { return "\(key)=\(redact(text))" }
            return "\(key)=\(value)"
        }
        .sorted()
        .joined(separator: ", ")
}

class NativeActionExecutor {
    /// Resolved on first use, because XCUIApplication cannot be created outside a UI test.
    private(set) lazy var app = makeApp()
    private let makeApp: () -> XCUIApplication
    private let logger: Logger
    private let sessionIdProvider: () -> String?
    private let charactersPerSecond: Int?
    /// Whether XCTest's internals are hooked while typing, see `hidesTypingFromXCTest(environment:)`.
    private let hidesTypingFromXCTest: Bool
    private let redactor: SessionRedactor
    /// Replaceable so tests can type and read activity names without an app to type into.
    private let typeText: ((String) -> Void)?
    private let recordActivity: (String) -> Void

    init(app: @autoclosure @escaping () -> XCUIApplication,
         logger: Logger,
         sessionIdProvider: @escaping () -> String?,
         charactersPerSecond: Int?,
         hidesTypingFromXCTest: Bool = NativeActionExecutor.hidesTypingFromXCTest(),
         redactor: SessionRedactor = SessionRedactor(),
         typeText: ((String) -> Void)? = nil,
         recordActivity: @escaping (String) -> Void = { name in
             XCTContext.runActivity(named: name) { _ in }
         }) {
        self.makeApp = app
        self.logger = logger
        self.sessionIdProvider = sessionIdProvider
        self.charactersPerSecond = charactersPerSecond
        self.hidesTypingFromXCTest = hidesTypingFromXCTest
        self.redactor = redactor
        self.typeText = typeText
        self.recordActivity = recordActivity
    }
    
    private func log(_ level: GPTLogLevel, _ message: String, metadata: [String: Any] = [:]) {
        let sessionId = sessionIdProvider() ?? "no-session"
        let metadataString = describeMetadata(metadata, redact: redactor.redact)
        if metadataString.isEmpty {
            logger.log(level: level.osLogType, "[gptd-session:\(sessionId)] \(message, privacy: .public)")
        } else {
            logger.log(level: level.osLogType, "[gptd-session:\(sessionId)] \(message, privacy: .public) | \(metadataString, privacy: .public)")
        }
    }
    
    func executeCommand(with data: [String: Any], cacheHit: Bool) async {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: data, options: []) else {
            log(.error, "NativeActionExecutor failed to convert command data to JSON")
            return
        }
        
        let decoder = JSONDecoder()
        guard let payload = try? decoder.decode(WebDriverPayload.self, from: jsonData) else {
            log(.error, "NativeActionExecutor failed to decode JSON payload")
            return
        }

        if await executeMultiPointerIfPossible(payload.actions, cacheHit: cacheHit) {
            do {
                try await Task.sleep(nanoseconds: 1_500_000_000)
            } catch {
                log(.warning, "Sleep after multi-pointer actions interrupted", metadata: ["error": error.localizedDescription])
            }
            return
        }

        for group in payload.actions {
            switch group.type {
            case "pointer":
                await executePointerActions(group.actions, cacheHit: cacheHit)
                do {
                    try await Task.sleep(nanoseconds: 1_500_000_000)
                } catch {
                    log(.warning, "Sleep after pointer actions interrupted", metadata: ["error": error.localizedDescription])
                }
            case "key":
                await executeKeyActions(group.actions, cacheHit: cacheHit)
            case "pause":
                await executePauseActions(group.actions, cacheHit: cacheHit)
            default:
                log(.error, "Unsupported action group type", metadata: ["groupType": group.type])
            }
        }
    }

    // MARK: - Multi-touch (pinch) support

    /// Runs the groups as one gesture if they are several pointer groups moving at once (a pinch,
    /// a two-finger rotate). Each finger follows the path its payload describes, so the agent can
    /// pinch about any point on screen, not just the centre of an element. Falls back to the
    /// element-centred pinch where the synthesizer is unavailable.
    private func executeMultiPointerIfPossible(_ groups: [WebDriverActionGroup], cacheHit: Bool) async -> Bool {
        guard let paths = PointerPath.concurrentPaths(from: groups) else { return false }

        if await performSynthesizedGesture(paths, cacheHit: cacheHit) {
            return true
        }

        return await performElementPinch(groups, cacheHit: cacheHit)
    }

    /// Returns false if the runtime cannot synthesize the event, so the caller can fall back.
    private func performSynthesizedGesture(_ paths: [PointerPath], cacheHit: Bool) async -> Bool {
        guard GPTDMultiTouchAvailable() else {
            log(.warning, "XCTest event synthesizer unavailable; falling back to an element pinch")
            return false
        }

        let declared = paths.map(\.duration).max() ?? PointerPath.defaultDuration
        let travel = max(declared, Self.minimumTravel)

        // The backend sends pixels; the synthesizer wants points.
        let scale = Double(await MainActor.run { UIScreen.main.scale })
        var points: [[NSValue]] = []
        var offsets: [[NSNumber]] = []
        for path in paths {
            let timed = path.timedWaypoints(over: travel)
            points.append(timed.map { NSValue(cgPoint: CGPoint(x: $0.point.x / scale, y: $0.point.y / scale)) })
            offsets.append(timed.map { NSNumber(value: $0.offset) })
        }

        let orientation = await MainActor.run { Self.interfaceOrientationValue() }
        let cacheLabel = cacheHit ? " [cached]" : ""
        let description = paths.enumerated()
            .map { "finger \($0.offset + 1): \($0.element.describe())" }
            .joined(separator: ", ")

        log(.info, "Multi-touch gesture\(cacheLabel)", metadata: [
            "pointers": paths.count,
            "travelSeconds": travel,
            "paths": description
        ])
        await MainActor.run {
            XCTContext.runActivity(named: "GPTDriver Multi-touch (\(paths.count) fingers)\(cacheLabel)") { _ in }
        }

        // Off the main thread: the call blocks until the runner acknowledges the gesture, and the
        // acknowledgement may arrive on the main thread.
        let startedAt = Date()
        let failure: NSError? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var error: NSError?
                let performed = GPTDPerformMultiTouch(points, offsets, orientation, travel + 5.0, &error)
                continuation.resume(returning: performed ? nil : (error ?? PointerPath.unknownFailure))
            }
        }
        log(.info, "Multi-touch gesture acknowledged", metadata: [
            "elapsedSeconds": Date().timeIntervalSince(startedAt)
        ])

        switch failure {
        case .none:
            return true
        case .some(let error):
            log(.warning, "Multi-touch gesture not synthesized; falling back to an element pinch",
                metadata: ["error": error.localizedDescription])
            return false
        }
    }

    /// Floor on gesture duration. Faster than this a pinch is a flick, and the app's inertia decides
    /// the outcome: on a map the same 4x pinch zoomed anywhere from 7x to 60x at 100ms, and exactly
    /// 4x every time from 300ms up.
    private static let minimumTravel: TimeInterval = 0.3

    /// UIDeviceOrientation and UIInterfaceOrientation disagree on which way landscape faces.
    @MainActor
    private static func interfaceOrientationValue() -> Int {
        switch XCUIDevice.shared.orientation {
        case .portraitUpsideDown: return UIInterfaceOrientation.portraitUpsideDown.rawValue
        case .landscapeLeft: return UIInterfaceOrientation.landscapeRight.rawValue
        case .landscapeRight: return UIInterfaceOrientation.landscapeLeft.rawValue
        default: return UIInterfaceOrientation.portrait.rawValue
        }
    }

    /// XCTest's public pinch: about the centre of the element under the gesture, by a scale
    /// inferred from the fingers' travel. Cannot honour where the payload put the fingers.
    /// Kept for runtimes without the synthesizer.
    private func performElementPinch(_ groups: [WebDriverActionGroup], cacheHit: Bool) async -> Bool {
        guard
            let pinch = PinchSpec.from(pointerGroupActions: groups.map(\.actions))
        else {
            return false
        }

        let cacheLabel = cacheHit ? " [cached]" : ""
        var handled = false
        await MainActor.run {
            XCTContext.runActivity(named: "GPTDriver Pinch (2-finger)\(cacheLabel)") { _ in }
            log(.info, "Pointer pinch (standard XCUI pinch) \(cacheLabel)")

            let startDist = hypot(pinch.start1.x - pinch.start2.x, pinch.start1.y - pinch.start2.y)
            let endDist = hypot(pinch.end1.x - pinch.end2.x, pinch.end1.y - pinch.end2.y)

            var scale: CGFloat
            if startDist > 0.001 {
                let raw = endDist / startDist
                let dampen = 0.35
                let damped = 1.0 + (raw - 1.0) * dampen
                scale = CGFloat(min(max(damped, 0.75), 1.6))
            } else {
                scale = endDist >= startDist ? 1.35 : 0.85
            }
            let velocity: CGFloat = (scale >= 1.0) ? 1.0 : -1.0
            log(.info, "Pinch params", metadata: [
                "startDist": startDist,
                "endDist": endDist,
                "scale": scale,
                "velocity": velocity
            ])

            let scaleFactor = UIScreen.main.scale
            let centerPx = CGPoint(
                x: (pinch.start1.x + pinch.start2.x) / 2.0,
                y: (pinch.start1.y + pinch.start2.y) / 2.0
            )
            let centerPt = CGPoint(x: centerPx.x / scaleFactor, y: centerPx.y / scaleFactor)

            let target = self.bestPinchTarget(near: centerPt)
            log(.info, "Pinch target", metadata: [
                "type": String(describing: target.elementType),
                "identifier": target.identifier,
                "label": target.label,
                "centerPt": "\(centerPt.x),\(centerPt.y)",
                "frame": NSCoder.string(for: target.frame)
            ])

            target.pinch(withScale: scale, velocity: velocity)
            handled = true
        }
        return handled
    }

    private func bestPinchTarget(near center: CGPoint) -> XCUIElement {
        let window = app.windows.firstMatch
        let candidates = app.descendants(matching: .any).allElementsBoundByIndex

        var best: XCUIElement?
        var bestArea: CGFloat = .greatestFiniteMagnitude

        for el in candidates {
            guard el.exists, el.isHittable else { continue }
            let f = el.frame
            guard f.contains(center) else { continue }

            let area = f.width * f.height
            if area > 0, area < bestArea {
                bestArea = area
                best = el
            }
        }

        if let best { return best }
        if window.exists { return window }
        return app
    }

    private func executePointerActions(_ actions: [WebDriverAction], cacheHit: Bool) async {
        let cacheLabel = cacheHit ? " [cached]" : ""
        await MainActor.run {
            if actions.count == 4,
               let first = actions.first,
               first.type == "pointerMove",
               let x = first.x,
               let y = first.y {
                
                var pressDuration: TimeInterval = 0.2
                if actions.count > 2 {
                    for action in actions {
                        if action.type == "pause", let duration = action.duration {
                            pressDuration = Double(duration) / 1000.0
                            break
                        }
                    }
                }
                
                let coordinate = self.coordinateFor(x: x, y: y)
                let scale = Double(UIScreen.main.scale)
                if let alertButton = self.systemAlertButton(at: CGPoint(x: x / scale, y: y / scale)) {
                    // An alert button fires on release whatever the hold, so a tap stands in for the press.
                    let buttonLabel = alertButton.label
                    log(.info, "Pointer press on a system alert button; tapping the button", metadata: [
                        "x": x,
                        "y": y,
                        "duration": pressDuration,
                        "button": buttonLabel,
                        "cacheHit": cacheHit
                    ])
                    XCTContext.runActivity(named: "GPTDriver Tap system alert button '\(buttonLabel)' at \(x), \(y)\(cacheLabel)") { _ in }
                    alertButton.tap()
                } else {
                    log(.info, "Pointer press", metadata: [
                        "x": x,
                        "y": y,
                        "duration": pressDuration,
                        "cacheHit": cacheHit
                    ])
                    XCTContext.runActivity(named: "GPTDriver Press for \(pressDuration)s at \(x), \(y)\(cacheLabel)") { _ in }
                    coordinate.press(forDuration: pressDuration)
                }

            } else if actions.count == 5,
                      let first = actions.first,
                      first.type == "pointerMove",
                      let xStart = first.x, let yStart = first.y,
                      let fourth = actions[safe: 3],
                      fourth.type == "pointerMove",
                      let xEnd = fourth.x, let yEnd = fourth.y {
                
                let startCoordinate = coordinateFor(x: xStart, y: yStart)
                let endCoordinate = coordinateFor(x: xEnd, y: yEnd)
                log(.info, "Pointer drag", metadata: [
                    "startX": xStart,
                    "startY": yStart,
                    "endX": xEnd,
                    "endY": yEnd,
                    "cacheHit": cacheHit
                ])
                XCTContext.runActivity(named: "GPTDriver Drag from \(xStart), \(yStart) to \(xEnd), \(yEnd)\(cacheLabel)") { _ in }
                startCoordinate.press(forDuration: 0.1, thenDragTo: endCoordinate)
            } else {
                log(.error, "Unrecognized pointer actions pattern", metadata: ["actionCount": actions.count])
            }
        }
    }
    
    /// Translates W3C WebDriver key codepoints into what `typeText` understands.
    ///
    /// WebDriver encodes special keys as Unicode Private Use Area codepoints. Typing one of those
    /// literally does not press the key, and on iOS it is actively harmful: that range overlaps
    /// Apple's legacy SoftBank emoji table, so a backspace (U+E003) renders as a kiss-mark emoji
    /// instead of deleting a character. Any WebDriver key we cannot translate is dropped rather
    /// than typed, so an unhandled key inserts nothing instead of a stray glyph.
    ///
    /// - Returns: the string to type, and a description of it for logs and test activities. The
    ///   description names the special keys but only counts the characters between them, because
    ///   the text can be a password or a one-time code and logs outlive the test.
    private func translateWebDriverKeys(_ raw: String) -> (text: String, description: String) {
        var text = ""
        var description = ""
        var uncounted = 0

        func describeCharacters() {
            guard uncounted > 0 else { return }
            description.append(TypedText.placeholder(count: uncounted))
            uncounted = 0
        }

        for character in raw {
            switch character {
            case "\u{E003}":
                text.append(XCUIKeyboardKey.delete.rawValue)
                describeCharacters()
                description.append("⌫")
            case "\u{E006}", "\u{E007}":
                text.append("\n")
                describeCharacters()
                description.append("⏎")
            default:
                if TypedText.isWebDriverKey(character), let scalar = character.unicodeScalars.first {
                    log(.warning, "Dropping unsupported WebDriver key", metadata: [
                        "codepoint": String(format: "U+%04X", scalar.value)
                    ])
                    continue
                }
                text.append(character)
                uncounted += 1
            }
        }
        describeCharacters()

        return (text, description)
    }

    /// The switch for the XCTest hooks. An environment variable rather than an option of the
    /// driver, because the hooks are process wide and a CI job can set it without a code change.
    static func hidesTypingFromXCTest(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        !["1", "true", "yes"].contains(environment["GPTDRIVER_DISABLE_TYPING_HOOKS"]?.lowercased() ?? "")
    }

    /// Types without XCTest recording the text in its own activity and in the system log, unless
    /// that is switched off, in which case XCTest is left untouched.
    @MainActor
    private func type(_ text: String) {
        let typeText = self.typeText ?? { self.app.typeText($0) }
        guard hidesTypingFromXCTest else {
            typeText(text)
            return
        }
        let hidden = GPTDTypeWithoutRecordingText(text) { typeText(text) }
        if !hidden && redactor.shouldWarnAboutTyping() {
            let warning = "This version of XCTest may record typed text in its own activities and logs"
            log(.warning, warning)
            // The system log does not reach the CI log of a physical device, activities do.
            recordActivity("GPTDriver Warning: \(warning)")
        }
    }

    private func executeKeyActions(_ actions: [WebDriverAction], cacheHit: Bool) async {
        let cacheLabel = cacheHit ? " [cached]" : ""

        if let first = actions.first,
           first.type == "keyDown",
           let value = first.value,
           value == "\u{e011}" {
            await MainActor.run {
                log(.info, "Invoking home button", metadata: ["cacheHit": cacheHit])
                XCTContext.runActivity(named: "GPTDriver Press Home Button\(cacheLabel)") { _ in }
                XCUIDevice.shared.press(.home)
            }
            return
        }

        var collectedText = ""
        for action in actions {
            if action.type == "keyDown", let char = action.value {
                collectedText.append(char)
            }
        }
        let (text, textDescription) = translateWebDriverKeys(collectedText)

        guard !text.isEmpty else {
            log(.warning, "Key actions contained no typeable keys", metadata: ["cacheHit": cacheHit])
            return
        }

        guard let charactersPerSecond = charactersPerSecond, charactersPerSecond > 0 else {
            await MainActor.run {
                log(.info, "Typing text", metadata: [
                    "text": textDescription,
                    "cacheHit": cacheHit,
                    "characterCount": text.count
                ])
                self.recordActivity("GPTDriver Typing Text: \(textDescription)\(cacheLabel)")
                self.type(text)
            }
            return
        }

        let delayNanoseconds = UInt64(1_000_000_000 / charactersPerSecond)
        await MainActor.run {
            log(.info, "Typing text", metadata: [
                "text": textDescription,
                "cacheHit": cacheHit,
                "charactersPerSecond": charactersPerSecond,
                "characterCount": text.count
            ])
            self.recordActivity("GPTDriver Typing Text: \(textDescription)\(cacheLabel)")
        }

        let lastIndex = text.count - 1
        for (index, character) in text.enumerated() {
            await MainActor.run {
                self.type(String(character))
            }
            if index < lastIndex {
                do {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    log(.warning, "Typing delay interrupted", metadata: ["error": error.localizedDescription])
                }
            }
        }
    }
    
    private func executePauseActions(_ actions: [WebDriverAction], cacheHit: Bool) async {
        let cacheLabel = cacheHit ? " [cached]" : ""
        for action in actions {
            if action.type == "pause", let duration = action.duration {
                let nanoseconds = UInt64(duration) * 1_000_000
                do {
                    log(.info, "Pausing", metadata: ["durationMs": duration, "cacheHit": cacheHit])
                    XCTContext.runActivity(named: "GPTDriver Wait for \(duration)ms\(cacheLabel)") { _ in }
                    try await Task.sleep(nanoseconds: nanoseconds)
                } catch {
                    log(.error, "Pause interrupted", metadata: ["error": error.localizedDescription])
                }
            }
        }
    }

    
    private func coordinateFor(x: Double, y: Double) -> XCUICoordinate {
        let scale = UIScreen.main.scale
        let pointX = x / Double(scale)
        let pointY = y / Double(scale)
        
        let base = app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0))
        return base.withOffset(CGVector(dx: pointX, dy: pointY))
    }

    // MARK: - System alerts

    /// Hosts the system permission alerts (notifications, location, tracking).
    private static let springboardBundleIdentifier = "com.apple.springboard"

    /// The button of a system alert under `point`, or nil if no system alert is up or the point
    /// misses its buttons, in which case the caller taps the coordinate as before.
    ///
    /// Before XCTest presses a coordinate of the app under test it checks for interrupting
    /// elements. While a springboard alert is up, its default interruption handler dismisses the
    /// alert with a button of its own choosing ('Allow' on the notifications prompt, 'Don't Allow'
    /// on the location one), and the press then still reaches the app underneath: 'Allow' opened
    /// 'Scan to ride' (MB-923). Tapping the button through springboard's own element is not an
    /// interruption, so only the button the agent aimed at is tapped. In-app alerts
    /// (UIAlertController) live in the app's own tree, so a coordinate tap already lands on them,
    /// and they are not queried here: that would cost a snapshot of the whole app on every tap.
    ///
    /// `point` is in the interface-oriented points `XCUIElement.frame` uses. That is not the space
    /// of `XCUICoordinate.screenPoint`, which stays in portrait device orientation, so in landscape
    /// the two differ. `exists` takes one snapshot and does not wait, so a tap with no alert up
    /// pays a single query of springboard's small tree.
    @MainActor
    private func systemAlertButton(at point: CGPoint) -> XCUIElement? {
        let springboard = XCUIApplication(bundleIdentifier: Self.springboardBundleIdentifier)
        let alerts = springboard.alerts
        guard alerts.firstMatch.exists else { return nil }

        for alert in alerts.allElementsBoundByIndex where alert.exists && alert.frame.contains(point) {
            for button in alert.buttons.allElementsBoundByIndex where button.exists && button.frame.contains(point) {
                return button
            }
        }
        return nil
    }
}

// MARK: - Pinch parsing + XCTest multi-touch synthesis

/// One finger's path through a gesture, in the backend's pixel coordinates.
private struct PointerPath {
    /// Used when the payload declares no duration.
    static let defaultDuration: TimeInterval = 1.0

    static let unknownFailure = NSError(
        domain: "io.mobileboost.gptdriver.multitouch",
        code: 0,
        userInfo: [NSLocalizedDescriptionKey: "The gesture was not performed and reported no reason"]
    )

    let waypoints: [CGPoint]
    let duration: TimeInterval

    /// The groups as fingers of one gesture, or nil if they should run one at a time instead:
    /// at least two groups, all pointer groups, each moving through at least two points.
    static func concurrentPaths(from groups: [WebDriverActionGroup]) -> [PointerPath]? {
        guard groups.count >= 2, groups.allSatisfy({ $0.type == "pointer" }) else { return nil }

        var paths: [PointerPath] = []
        for group in groups {
            guard let path = PointerPath(actions: group.actions) else { return nil }
            paths.append(path)
        }
        return paths
    }

    init?(actions: [WebDriverAction]) {
        let moves = actions.filter { $0.type == "pointerMove" }
        let points: [CGPoint] = moves.compactMap { action in
            guard let x = action.x, let y = action.y else { return nil }
            return CGPoint(x: x, y: y)
        }
        guard points.count >= 2 else { return nil }

        // The initial pointerMove only positions the finger and carries no duration.
        let declaredMilliseconds = moves.reduce(0) { $0 + ($1.duration ?? 0) }

        self.waypoints = points
        self.duration = declaredMilliseconds > 0
            ? TimeInterval(declaredMilliseconds) / 1000.0
            : PointerPath.defaultDuration
    }

    /// Events closer than this make the synthesizer replay the whole path as one jump
    /// (Xcode 26.2: 30ms works, 15ms collapses). Tighter waypoints are thinned.
    static let minimumWaypointSpacing: TimeInterval = 0.04

    /// The waypoints with the time each is reached, in seconds from the start of the gesture.
    ///
    /// Time is spread by distance, so the finger moves at constant speed and fingers on routes of
    /// different lengths arrive together. Only the waypoints are handed over; the synthesizer
    /// interpolates between them itself. Pre-sampling the path at 10ms intervals makes it replay
    /// everything in a single frame, which turns a pinch into a flick.
    func timedWaypoints(over travel: TimeInterval) -> [(point: CGPoint, offset: TimeInterval)] {
        let lengths: [CGFloat] = zip(waypoints, waypoints.dropFirst()).map { from, to in
            hypot(to.x - from.x, to.y - from.y)
        }
        let total = lengths.reduce(0, +)

        var timed: [(point: CGPoint, offset: TimeInterval)] = [(waypoints[0], 0)]
        var travelled: CGFloat = 0
        for (index, length) in lengths.enumerated() {
            travelled += length
            // A finger holding still has no distance to spread time along.
            let fraction = total > 0
                ? Double(travelled / total)
                : Double(index + 1) / Double(lengths.count)
            let offset = travel * fraction
            let previous = timed[timed.count - 1]
            let isLast = index == lengths.count - 1
            if offset - previous.offset < PointerPath.minimumWaypointSpacing {
                // Keep the destination; drop whichever waypoint crowds it.
                if isLast, timed.count > 1 {
                    timed.removeLast()
                } else if !isLast {
                    continue
                }
            }
            timed.append((waypoints[index + 1], offset))
        }
        return timed
    }

    func describe() -> String {
        let route = waypoints
            .map { "(\(Int($0.x)),\(Int($0.y)))" }
            .joined(separator: " -> ")
        return "\(route) over \(Int(duration * 1000))ms"
    }
}

private struct PinchSpec {
    let start1: (x: Double, y: Double)
    let end1: (x: Double, y: Double)
    let start2: (x: Double, y: Double)
    let end2: (x: Double, y: Double)
    let pauseMs: Int
    let moveMs: Int

    static func from(pointerGroupActions groups: [[WebDriverAction]]) -> PinchSpec? {
        guard groups.count == 2 else { return nil }

        func parseFinger(_ actions: [WebDriverAction]) -> (start: (Double, Double), end: (Double, Double), pauseMs: Int, moveMs: Int)? {
            guard actions.count == 5 else { return nil }
            guard actions[0].type == "pointerMove",
                  let sx = actions[0].x, let sy = actions[0].y else { return nil }
            guard actions[1].type == "pointerDown" else { return nil }
            guard actions[2].type == "pause",
                  let pause = actions[2].duration else { return nil }
            guard actions[3].type == "pointerMove",
                  let move = actions[3].duration,
                  let ex = actions[3].x, let ey = actions[3].y else { return nil }
            guard actions[4].type == "pointerUp" else { return nil }
            return ((sx, sy), (ex, ey), pause, move)
        }

        guard let f1 = parseFinger(groups[0]),
              let f2 = parseFinger(groups[1]) else { return nil }

        let pauseMs = max(f1.pauseMs, f2.pauseMs)
        let moveMs = max(f1.moveMs, f2.moveMs)

        return PinchSpec(
            start1: (f1.start.0, f1.start.1),
            end1: (f1.end.0, f1.end.1),
            start2: (f2.start.0, f2.start.1),
            end2: (f2.end.0, f2.end.1),
            pauseMs: pauseMs,
            moveMs: moveMs
        )
    }
}

// MARK: - GptDriver Class
public class GptDriver {
    // MARK: - Properties
    private let apiKey: String
    private let appiumServerUrl: URL?
    private let deviceName: String?
    private let platform: String?
    private let platformVersion: String?
    
    private let nativeApp: XCUIApplication?
    
    private var appiumSessionId: String?
    private var appiumSessionStarted = false
    private let gptDriverBaseUrl: URL
    private var gptDriverSessionId: String?
    public private(set) var sessionURL: String?
    
    private let cachingMode: CachingMode
    private let testId: String
    private let additionalUserContext: String
    private let logNativeExecutions: Bool
    private let charactersPerSecond: Int?
    private let metadata: [String: String]
    private let excludeFromBaseline: Bool
    private let logCommandText: Bool
    private var stepCounter: Int = 1

    /// Knows what this session has typed so far, to remove it from log lines and server messages.
    private let redactor: SessionRedactor
    
    /// Optional callback that is invoked when a new session is created.
    /// Use this to capture the session URL for logging, attachments, or custom handling.
    /// - Parameter sessionURL: The live session URL
    public var onSessionCreated: ((String) -> Void)?
    
    private let structuredLogger = Logger(subsystem: "com.gptdriver", category: "GPTD-Client")
    
    private lazy var customURLSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 90
        configuration.timeoutIntervalForResource = 180
        configuration.allowsCellularAccess = true
        configuration.waitsForConnectivity = true
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData

        let delegateQueue = OperationQueue()
        delegateQueue.maxConcurrentOperationCount = 1
        delegateQueue.qualityOfService = .userInitiated
        delegateQueue.name = "com.gptdriver.network"
        
        return URLSession(configuration: configuration, 
                         delegate: nil, 
                         delegateQueue: delegateQueue)
    }()
    
    private func log(_ level: GPTLogLevel, _ message: String, metadata: [String: Any] = [:]) {
        let sessionId = gptDriverSessionId ?? "no-session"
        let metadataString = describeMetadata(metadata, redact: redactor.redact)
        if metadataString.isEmpty {
            structuredLogger.log(level: level.osLogType, "[gptdriver][session:\(sessionId)] \(message, privacy: .public)")
        } else {
            structuredLogger.log(level: level.osLogType, "[gptdriver][session:\(sessionId)] \(message, privacy: .public) | \(metadataString, privacy: .public)")
        }
    }
    
    // MARK: - Initializer
    private init(apiKey: String,
                  appiumServerUrl: URL? = nil,
                  deviceName: String? = nil,
                  platform: String? = nil,
                  platformVersion: String? = nil,
                  nativeApp: XCUIApplication? = nil,
                  cachingMode: CachingMode = .none,
                  testId: String = "",
                  additionalUserContext: String = "",
                  logNativeExecutions: Bool = true,
                  charactersPerSecond: Int? = 10,
                  metadata: [String: String] = [:],
                  excludeFromBaseline: Bool = false,
                  logCommandText: Bool = true) {
        self.apiKey = apiKey
        self.appiumServerUrl = appiumServerUrl
        self.deviceName = deviceName
        self.platform = platform
        self.platformVersion = platformVersion
        self.gptDriverBaseUrl = URL(string: "https://api.mobileboost.io")!
        self.cachingMode = cachingMode
        self.testId = testId
        self.additionalUserContext = additionalUserContext
        self.logNativeExecutions = logNativeExecutions
        self.charactersPerSecond = charactersPerSecond
        self.metadata = metadata
        self.excludeFromBaseline = excludeFromBaseline
        self.logCommandText = logCommandText
        self.redactor = SessionRedactor(apiKey: apiKey)

        if appiumServerUrl == nil {
            self.nativeApp = nativeApp ?? XCUIApplication()
        } else {
            self.nativeApp = nil
        }
    }
    
    /// Initializes GptDriver for native XCUITest execution.
    /// - Parameters:
    ///   - apiKey: Your GPT Driver API key.
    ///   - nativeApp: The XCUIApplication instance representing the app under test. Defaults to `XCUIApplication()`
    ///   - cachingMode: The caching mode to use for interactions. Defaults to `.none`
    ///   - testId: Optional test identifier used for cache matching. Defaults to empty string.
    ///   - additionalUserContext: Optional free-form context string sent to the backend alongside the session. Defaults to empty string.
    ///   - logNativeExecutions: When `true`, successful `nativeAction` blocks are reported to the backend so they
    ///     appear as steps in the session recording. Each report captures and uploads a screenshot, so set this to
    ///     `false` to trade session visibility for speed in tests with many native steps. Defaults to `true`.
    ///   - charactersPerSecond: How fast to type text on the device. Defaults to `10`, which types one character at
    ///     a time and pauses `1 / charactersPerSecond` seconds in between, so apps that do per-keystroke work have
    ///     time to keep up. Lower it if characters still go missing on slow or heavily loaded devices. Pass `nil` to
    ///     type each string in a single `typeText` call instead, which is faster but can drop characters.
    ///   - metadata: Free-form key/values recorded on the session, e.g. `["branch": "master"]`. Nothing in the SDK
    ///     or the backend interprets them; they exist so a run can be found again by something only your CI knows -
    ///     which branch it built, which job started it, which shard it was - and so reporting can be sliced by them.
    ///     `language` and `version` are reserved for the SDK's own identity and cannot be overridden here.
    ///     Defaults to empty.
    ///   - excludeFromBaseline: When `true`, this session never becomes the caching baseline that later runs
    ///     replay, whatever status it ends in. It still replays an existing baseline when `cachingMode` is set.
    ///     Use it for exploratory or experimental runs of a test that should not replace its recorded steps.
    ///     Defaults to `false`.
    ///   - logCommandText: Defaults to `true`, which shows commands and assertions in full in the system log and
    ///     in test activity names. Set it to `false` when they contain a secret, e.g. `"Log in with password ..."`:
    ///     logs, activity names and the error of a failed assertion then show their length instead. They are still
    ///     sent to the backend and shown in the session recording.
    public convenience init(apiKey: String,
                            nativeApp: XCUIApplication = XCUIApplication(),
                            cachingMode: CachingMode = .none,
                            testId: String = "",
                            additionalUserContext: String = "",
                            logNativeExecutions: Bool = true,
                            charactersPerSecond: Int? = 10,
                            metadata: [String: String] = [:],
                            excludeFromBaseline: Bool = false,
                            logCommandText: Bool = true) {
        self.init(apiKey: apiKey, appiumServerUrl: nil, deviceName: nil, platform: nil, platformVersion: nil, nativeApp: nativeApp, cachingMode: cachingMode, testId: testId, additionalUserContext: additionalUserContext, logNativeExecutions: logNativeExecutions, charactersPerSecond: charactersPerSecond, metadata: metadata, excludeFromBaseline: excludeFromBaseline, logCommandText: logCommandText)
    }
    
    /// Initializes GptDriver for execution via a remote Appium server.
    /// - Parameters:
    ///   - apiKey: Your GPT Driver API key.
    ///   - appiumServerUrl: The URL of the Appium server.
    ///   - deviceName: The name of the target device (e.g., "iPhone 15 Pro").
    ///   - platform: The target platform (e.g., "iOS").
    ///   - platformVersion: The OS version of the target device (e.g., "18.2").
    ///   - cachingMode: The caching mode to use for interactions. Defaults to `.none`
    ///   - testId: Optional test identifier used for cache matching. Defaults to empty string.
    ///   - additionalUserContext: Optional free-form context string sent to the backend alongside the session. Defaults to empty string.
    ///   - logNativeExecutions: When `true`, successful `nativeAction` blocks are reported to the backend so they
    ///     appear as steps in the session recording. Each report captures and uploads a screenshot, so set this to
    ///     `false` to trade session visibility for speed in tests with many native steps. Defaults to `true`.
    ///   - charactersPerSecond: How fast to type text on the device. Defaults to `10`, which types one character at
    ///     a time and pauses `1 / charactersPerSecond` seconds in between, so apps that do per-keystroke work have
    ///     time to keep up. Lower it if characters still go missing on slow or heavily loaded devices. Pass `nil` to
    ///     type each string in a single `typeText` call instead, which is faster but can drop characters.
    ///   - metadata: Free-form key/values recorded on the session, e.g. `["branch": "master"]`. Nothing in the SDK
    ///     or the backend interprets them; they exist so a run can be found again by something only your CI knows -
    ///     which branch it built, which job started it, which shard it was - and so reporting can be sliced by them.
    ///     `language` and `version` are reserved for the SDK's own identity and cannot be overridden here.
    ///     Defaults to empty.
    ///   - excludeFromBaseline: When `true`, this session never becomes the caching baseline that later runs
    ///     replay, whatever status it ends in. It still replays an existing baseline when `cachingMode` is set.
    ///     Use it for exploratory or experimental runs of a test that should not replace its recorded steps.
    ///     Defaults to `false`.
    ///   - logCommandText: Defaults to `true`, which shows commands and assertions in full in the system log and
    ///     in test activity names. Set it to `false` when they contain a secret, e.g. `"Log in with password ..."`:
    ///     logs, activity names and the error of a failed assertion then show their length instead. They are still
    ///     sent to the backend and shown in the session recording.
    public convenience init(apiKey: String,
                            appiumServerUrl: URL,
                            deviceName: String,
                            platform: String,
                            platformVersion: String,
                            cachingMode: CachingMode = .none,
                            testId: String = "",
                            additionalUserContext: String = "",
                            logNativeExecutions: Bool = true,
                            charactersPerSecond: Int? = 10,
                            metadata: [String: String] = [:],
                            excludeFromBaseline: Bool = false,
                            logCommandText: Bool = true) {
        self.init(apiKey: apiKey, appiumServerUrl: appiumServerUrl, deviceName: deviceName, platform: platform, platformVersion: platformVersion, nativeApp: nil, cachingMode: cachingMode, testId: testId, additionalUserContext: additionalUserContext, logNativeExecutions: logNativeExecutions, charactersPerSecond: charactersPerSecond, metadata: metadata, excludeFromBaseline: excludeFromBaseline, logCommandText: logCommandText)
    }
    
    deinit {
        customURLSession.invalidateAndCancel()
    }
    
    /// A command or assertion the way logs, activity names and errors show it. It can repeat what
    /// the session typed earlier, which is never shown.
    func loggable(_ commandText: String) -> String {
        logCommandText ? redactor.redact(commandText) : TypedText.placeholder(count: commandText.count)
    }

    /// An error the way log lines show it. Its message can quote a command: the server's reason, or
    /// whatever the caller's own code threw in a `nativeAction`.
    func loggable(_ error: Error) -> String {
        guard !logCommandText else { return error.localizedDescription }
        switch error {
        case GPTDriverError.executionFailed(let message):
            return "GPT Driver execution failed: \(loggable(message))"
        case GPTDriverError.creationFailed(let message):
            return "GPT Driver session creation failed: \(loggable(message))"
        case GPTDriverError.httpError(let statusCode, let path, let detail):
            return "GPT Driver API returned HTTP \(statusCode) for \(path): \(loggable(detail))"
        case is GPTDriverError, is URLError, is CancellationError:
            return error.localizedDescription
        default:
            return "\(Swift.type(of: error)): \(loggable(error.localizedDescription))"
        }
    }

    // MARK: - Public Methods
    /// Executes a command using GPT Driver.
    /// - Parameters:
    ///   - command: The command to execute
    ///   - timeout: Maximum time to wait for the command to complete (default: 600s)
    ///   - cachingMode: Optional caching mode that overrides the global setting for this execution
    public func execute(_ command: String, timeout: TimeInterval = 600, cachingMode: CachingMode? = nil) throws {
        try performSync(timeout: timeout) {
            try await self._executeAsync(command, cachingMode: cachingMode)
        }
    }

    /// Internal async implementation of execute
    private func _executeAsync(_ command: String, cachingMode: CachingMode? = nil) async throws {
        if !appiumSessionStarted || gptDriverSessionId == nil {
            try await startSession()
        }
        
        guard let gptDriverSessionId = gptDriverSessionId else {
            throw GPTDriverError.missingSessionId
        }
        
        let effectiveCachingMode = cachingMode ?? self.cachingMode
        
        let currentStep = stepCounter
        stepCounter += 1
        
        XCTContext.runActivity(named: "GPTDriver Execute: \(loggable(command))") { _ in }

        var isDone = false
        var iteration = 1
        while !isDone {
            let currentIteration = iteration
            log(.info, "Execute iteration started", metadata: [
                "iteration": currentIteration,
                "command": loggable(command),
                "stepCounter": currentStep,
                "caching_mode": effectiveCachingMode.rawValue
            ])
            // Take screenshot once and reuse for both API call and test attachment
            // This prevents race conditions and ensures consistency
            let screenshot = await XCUIScreen.main.screenshot()
            let screenshotBase64 = try await screenshotToBase64(screenshot: screenshot)
            
            XCTContext.runActivity(named: "GPTDriver take screenshot & query API for next action #\(currentIteration)") { activity in
                let attachment = XCTAttachment(screenshot: screenshot)
                attachment.name = "Screenshot"
                attachment.lifetime = .keepAlways
                activity.add(attachment)
            }
            
            let requestBody: [String: Any] = [
                "api_key": apiKey,
                "command": command,
                "base64_screenshot": screenshotBase64,
                "step_counter": currentStep,
                "caching_mode": effectiveCachingMode.rawValue
            ]
            
            let requestUrl = gptDriverBaseUrl
                .appendingPathComponent("sessions")
                .appendingPathComponent(gptDriverSessionId)
                .appendingPathComponent("execute")
            
            let responseData = try await postJson(to: requestUrl, jsonObject: requestBody)
            
            let executeResponse = try JSONDecoder().decode(ExecuteResponse.self, from: responseData)
            log(.info, "Execute iteration response", metadata: [
                "iteration": currentIteration,
                "status": executeResponse.status,
                "commandCount": executeResponse.commands.count,
                "cache_hit": executeResponse.cache_hit
            ])
            
            switch executeResponse.status {
            case "failed":
                let errorMessages = executeResponse.commands.compactMap { command -> String? in
                    guard let data = command.data, let value = data["value"] as? String else { return nil }
                    return value
                }
                let errorMessage = redactor.redact(errorMessages.joined(separator: "; "))
                log(.error, "Execute iteration failed", metadata: [
                    "iteration": currentIteration,
                    "errorMessage": loggable(errorMessage),
                    "cache_hit": executeResponse.cache_hit
                ])
                throw GPTDriverError.executionFailed(errorMessage.isEmpty ? "GPT Driver execution failed" : errorMessage)
            case "inProgress":
                try await processCommands(executeResponse.commands, cacheHit: executeResponse.cache_hit)
            default:
                try await processCommands(executeResponse.commands, cacheHit: executeResponse.cache_hit)
                isDone = true
            }
            
            if !isDone {
                log(.info, "Execute waiting before next iteration", metadata: [
                    "currentIteration": currentIteration
                ])
                iteration += 1
                try await Task.sleep(nanoseconds: 1_500_000_000)
            }
        }
        log(.info, "Execute completed", metadata: ["iterations": iteration])
    }

    // MARK: - Native-First with AI Fallback

    /// Ensures a GPTDriver session is active (synchronously).
    /// Call before attempting native XCUI code so the session exists for tracking.
    private func ensureSession(timeout: TimeInterval = 30) throws {
        if appiumSessionStarted && gptDriverSessionId != nil { return }
        try performSync(timeout: timeout) {
            try await self.startSession()
        }
    }

    /// Runs a native action closure, catching Swift errors, ObjC exceptions,
    /// and XCTest assertion failures. Temporarily intercepts XCTestCase failure
    /// recording so that assertion failures inside the closure are not persisted
    /// to the test result -- the SDK will fall back to AI instead.
    private func runNativeAction(_ activityName: String,
                                 _ nativeAction: () throws -> Void) -> Error? {
        var nativeError: Error?
        XCTContext.runActivity(named: activityName) { _ in
            var caughtException: NSException?

            let hadInterceptedFailure = GPTDWithInterceptedTestFailures {
                caughtException = GPTDCatchObjCException {
                    do {
                        try nativeAction()
                    } catch {
                        nativeError = error
                    }
                }
            }

            guard nativeError == nil else { return }

            if let exception = caughtException {
                if exception.name.rawValue == GPTDInterceptedTestFailureException {
                    log(.warning, "XCTest assertion failure intercepted in native action; AI will take over")
                    nativeError = GPTDriverError.executionFailed(
                        "XCTest assertion failure detected in native action"
                    )
                } else {
                    log(.warning, "Native action threw ObjC exception",
                        metadata: ["exception": exception.name.rawValue,
                                   "reason": loggable(exception.reason ?? "unknown")])
                    nativeError = GPTDriverError.executionFailed(
                        "Native action exception: \(exception.name.rawValue) - \(exception.reason ?? "unknown")"
                    )
                }
            } else if hadInterceptedFailure {
                // Safety net: the swizzle set the captured flag but the thrown
                // exception was caught internally by XCTest before reaching
                // GPTDCatchObjCException. Unreachable in normal operation.
                log(.warning, "XCTest assertion failure intercepted in native action; AI will take over")
                nativeError = GPTDriverError.executionFailed(
                    "XCTest assertion failure detected in native action"
                )
            }
        }
        return nativeError
    }

    // MARK: - Native Step Reporting

    private func jsonArrayString(_ values: [String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: values, options: []),
              let jsonString = String(data: data, encoding: .utf8) else {
            return "\(values)"
        }
        return jsonString
    }

    private func assertionCommandLabel(_ assertions: [String]) -> String {
        return "Assert: \(jsonArrayString(assertions))"
    }

    private func captureScreenshotForNativeStep(timeout: TimeInterval = 60) -> String? {
        guard logNativeExecutions else { return nil }
        do {
            return try performSync(timeout: timeout) {
                try await self.takeScreenshotBase64()
            }
        } catch {
            log(.warning, "Failed to capture screenshot for native step", metadata: [
                "error": loggable(error)
            ])
            return nil
        }
    }

    private func logNativeStep(command: String, screenshotBase64: String?, timeout: TimeInterval = 30) {
        guard logNativeExecutions, gptDriverSessionId != nil else { return }
        do {
            try performSync(timeout: timeout) {
                try await self._logCodeExecutionAsync(command: command, screenshotBase64: screenshotBase64)
            }
        } catch {
            log(.warning, "Failed to report native step", metadata: [
                "command": loggable(command),
                "error": loggable(error)
            ])
        }
    }

    private func _logCodeExecutionAsync(command: String, screenshotBase64: String?) async throws {
        guard let gptDriverSessionId = gptDriverSessionId else { return }

        let currentStep = stepCounter
        stepCounter += 1

        let requestUrl = gptDriverBaseUrl
            .appendingPathComponent("sessions")
            .appendingPathComponent(gptDriverSessionId)
            .appendingPathComponent("log_code_execution")

        var requestBody: [String: Any] = [
            "api_key": apiKey,
            "command": command,
            "step_counter": currentStep,
            "caching_mode": cachingMode.rawValue
        ]
        if let screenshotBase64 = screenshotBase64 {
            requestBody["base64_screenshot"] = screenshotBase64
        }

        _ = try await postJson(to: requestUrl, jsonObject: requestBody)

        log(.info, "Native step reported", metadata: [
            "command": loggable(command),
            "stepNumber": currentStep,
            "hasScreenshot": screenshotBase64 != nil
        ])
    }

    /// Executes a command, trying native XCUITest code first and falling back to AI execution on failure.
    ///
    /// On success the native block is reported to the backend so it appears in the session recording;
    /// on failure the AI fallback records the step itself.
    ///
    /// - Parameters:
    ///   - command: The natural-language command used as AI fallback
    ///   - nativeAction: A closure containing native XCUITest code to attempt first
    ///   - timeout: Maximum time to wait for the command to complete (default: 600s)
    ///   - cachingMode: Optional caching mode that overrides the global setting for this execution
    public func execute(_ command: String,
                        nativeAction: () throws -> Void,
                        timeout: TimeInterval = 600,
                        cachingMode: CachingMode? = nil) throws {
        try ensureSession(timeout: timeout)

        log(.info, "Native execute attempt", metadata: ["command": loggable(command)])
        let screenshotBase64 = captureScreenshotForNativeStep()
        let nativeError = runNativeAction("GPTDriver Native Execute: \(loggable(command))", nativeAction)

        if let error = nativeError {
            log(.warning, "Native execute failed, falling back to AI", metadata: [
                "command": loggable(command),
                "nativeError": loggable(error)
            ])
            XCTContext.runActivity(named: "GPTDriver Native Failed, AI Fallback: \(loggable(command))") { _ in }
            try performSync(timeout: timeout) {
                try await self._executeAsync(command, cachingMode: cachingMode)
            }
        } else {
            log(.info, "Native execute succeeded", metadata: ["command": loggable(command)])
            XCTContext.runActivity(named: "GPTDriver Native Execute Succeeded: \(loggable(command))") { _ in }
            logNativeStep(command: command, screenshotBase64: screenshotBase64)
        }
    }

    /// Asserts a condition, trying native XCUITest code first and falling back to AI assertion on failure.
    ///
    /// - Parameters:
    ///   - assertion: The natural-language assertion used as AI fallback
    ///   - nativeAction: A closure containing native XCUITest assertion code to attempt first
    ///   - maxRetries: Number of retry attempts for the AI fallback (default: 2)
    ///   - retryDelay: Delay in seconds between retries for the AI fallback (default: 1.0)
    ///   - timeout: Maximum time to wait for the assertion (default: 60s)
    public func assert(_ assertion: String,
                       nativeAction: () throws -> Void,
                       maxRetries: Int = 2,
                       retryDelay: TimeInterval = 1.0,
                       timeout: TimeInterval = 60) throws {
        try ensureSession(timeout: timeout)

        log(.info, "Native assert attempt", metadata: ["assertion": loggable(assertion)])
        let screenshotBase64 = captureScreenshotForNativeStep()
        let nativeError = runNativeAction("GPTDriver Native Assert: \(loggable(assertion))", nativeAction)

        if let error = nativeError {
            log(.warning, "Native assert failed, falling back to AI", metadata: [
                "assertion": loggable(assertion),
                "nativeError": loggable(error)
            ])
            XCTContext.runActivity(named: "GPTDriver Native Assert Failed, AI Fallback: \(loggable(assertion))") { _ in }
            try performSync(timeout: timeout) {
                try await self._assertAsync(assertion, maxRetries: maxRetries, retryDelay: retryDelay)
            }
        } else {
            log(.info, "Native assert succeeded", metadata: ["assertion": loggable(assertion)])
            XCTContext.runActivity(named: "GPTDriver Native Assert Succeeded: \(loggable(assertion))") { _ in }
            logNativeStep(command: assertionCommandLabel([assertion]), screenshotBase64: screenshotBase64)
        }
    }

    /// Asserts multiple conditions, trying native XCUITest code first and falling back to AI assertions on failure.
    ///
    /// - Parameters:
    ///   - assertions: Array of natural-language assertions used as AI fallback
    ///   - nativeAction: A closure containing native XCUITest assertion code to attempt first
    ///   - maxRetries: Number of retry attempts for the AI fallback (default: 2)
    ///   - retryDelay: Delay in seconds between retries for the AI fallback (default: 1.0)
    ///   - timeout: Maximum time to wait for the assertions (default: 60s)
    public func assertBulk(_ assertions: [String],
                           nativeAction: () throws -> Void,
                           maxRetries: Int = 2,
                           retryDelay: TimeInterval = 1.0,
                           timeout: TimeInterval = 60) throws {
        try ensureSession(timeout: timeout)

        log(.info, "Native assertBulk attempt", metadata: ["count": assertions.count])
        let screenshotBase64 = captureScreenshotForNativeStep()
        let nativeError = runNativeAction(
            "GPTDriver Native AssertBulk (\(assertions.count) conditions)", nativeAction)

        if let error = nativeError {
            log(.warning, "Native assertBulk failed, falling back to AI", metadata: [
                "count": assertions.count,
                "nativeError": loggable(error)
            ])
            XCTContext.runActivity(named: "GPTDriver Native AssertBulk Failed, AI Fallback") { _ in }
            try performSync(timeout: timeout) {
                try await self._assertBulkAsync(assertions, maxRetries: maxRetries, retryDelay: retryDelay)
            }
        } else {
            log(.info, "Native assertBulk succeeded", metadata: ["count": assertions.count])
            XCTContext.runActivity(named: "GPTDriver Native AssertBulk Succeeded (\(assertions.count) conditions)") { _ in }
            logNativeStep(command: assertionCommandLabel(assertions), screenshotBase64: screenshotBase64)
        }
    }

    /// Checks multiple conditions, trying native XCUITest code first and falling back to AI checks on failure.
    ///
    /// - Parameters:
    ///   - conditions: Array of natural-language conditions used as AI fallback
    ///   - nativeAction: A closure containing native XCUITest check code to attempt first.
    ///     If the closure succeeds, all conditions are assumed to be `true`.
    ///   - maxRetries: Number of retry attempts for the AI fallback (default: 2)
    ///   - retryDelay: Delay in seconds between retries for the AI fallback (default: 1.0)
    ///   - timeout: Maximum time to wait for checks (default: 60s)
    /// - Returns: Dictionary mapping conditions to boolean results
    public func checkBulk(_ conditions: [String],
                          nativeAction: () throws -> Void,
                          maxRetries: Int = 2,
                          retryDelay: TimeInterval = 1.0,
                          timeout: TimeInterval = 60) throws -> [String: Bool] {
        try ensureSession(timeout: timeout)

        log(.info, "Native checkBulk attempt", metadata: ["count": conditions.count])
        let screenshotBase64 = captureScreenshotForNativeStep()
        let nativeError = runNativeAction(
            "GPTDriver Native CheckBulk (\(conditions.count) conditions)", nativeAction)

        if let error = nativeError {
            log(.warning, "Native checkBulk failed, falling back to AI", metadata: [
                "count": conditions.count,
                "nativeError": loggable(error)
            ])
            XCTContext.runActivity(named: "GPTDriver Native CheckBulk Failed, AI Fallback") { _ in }
            return try performSync(timeout: timeout) {
                try await self._checkBulkAsync(conditions, maxRetries: maxRetries, retryDelay: retryDelay)
            }
        } else {
            log(.info, "Native checkBulk succeeded", metadata: ["count": conditions.count])
            XCTContext.runActivity(named: "GPTDriver Native CheckBulk Succeeded (\(conditions.count) conditions)") { _ in }
            logNativeStep(command: assertionCommandLabel(conditions), screenshotBase64: screenshotBase64)
            return Dictionary(uniqueKeysWithValues: conditions.map { ($0, true) })
        }
    }

    // MARK: - Session Management
    private func startSession() async throws {
        if !appiumSessionStarted {
            if let _ = appiumServerUrl {
                if appiumSessionId == nil {
                    self.appiumSessionId = try await createAppiumSession()
                }
            } else {
                self.appiumSessionId = "native"
            }
            
            if (appiumSessionId != nil) {
                appiumSessionStarted = true
            } else {
                throw GPTDriverError.creationFailed("Could not obtain an Appium session ID.")
            }
        }
        
        if gptDriverSessionId == nil {
            try await createGptDriverSession()
        }
    }
    
    private func createAppiumSession() async throws -> String {
        guard let appiumUrl = appiumServerUrl else { return "native" }
        
        let url = appiumUrl.appendingPathComponent("session")
        let finalPlatform = platform ?? "iOS"
        let capabilities: [String: Any] = [
            "alwaysMatch": [
                "platformName": finalPlatform,
                "appium:automationName": (finalPlatform.lowercased() == "ios") ? "XCUITest" : "UiAutomator2",
                "appium:deviceName": deviceName ?? "iPhone16",
                "appium:platformVersion": platformVersion ?? "18.0"
            ]
        ]
        
        let requestBody: [String: Any] = [
            "capabilities": capabilities
        ]
        
        let responseData = try await postJson(to: url, jsonObject: requestBody)
        
        guard
            let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
            let value = json["value"] as? [String: Any],
            let sessionId = value["sessionId"] as? String
        else {
            throw GPTDriverError.invalidResponse
        }
        
        return sessionId
    }
    
    private func createGptDriverSession() async throws {
        guard let appiumSessionId = appiumSessionId else {
            throw GPTDriverError.missingSessionId
        }
        
        let url = gptDriverBaseUrl
            .appendingPathComponent("sessions")
            .appendingPathComponent("create")
        
        let deviceResolution: String
        if appiumServerUrl != nil {
            let windowSize = try await getAppiumWindowRect()
            deviceResolution = "\(Int(windowSize.width))x\(Int(windowSize.height))"
        } else {
            let nativeBounds = UIScreen.main.nativeBounds.size
            deviceResolution = "\(Int(nativeBounds.width))x\(Int(nativeBounds.height))"
        }
        
        let body: [String: Any] = [
            "api_key": apiKey,
            "appium_session_id": appiumSessionId,
            "device_config": [
                "platform": platform ?? "",
                "device": deviceName ?? "",
                "os": platformVersion ?? "",
                "screenResolution": deviceResolution
            ],
            "use_internal_virtual_device": false,
            "build_id": "",
            "test_id": testId,
            "caching_mode": cachingMode.rawValue,
            "additional_user_context": additionalUserContext,
            "exclude_from_baseline": excludeFromBaseline,
            // One `metadata` field on the wire, two things to say through it: which SDK opened
            // the session, and whatever the caller's harness knows about the run (the branch it
            // built, the CI job that started it). Shallow-merged with SDK identity LAST, so a
            // caller passing `language` or `version` cannot misreport the package - the dashboard
            // prints both of those as this session's SDK.
            "metadata": metadata.merging(sdkIdentity, uniquingKeysWith: { _, identity in identity })
        ]
        
        let responseData = try await postJson(to: url, jsonObject: body)
        
        guard
            let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
            let sessionId = json["sessionId"] as? String
        else {
            throw GPTDriverError.invalidResponse
        }
        redactor.reset()
        let sessionURL = "https://app.mobileboost.io/gpt-driver/sessions/\(sessionId)"
        log(.notice, "Live Session View", metadata: ["sessionURL": sessionURL])
        print("[gptdriver] GPTDriver Live Session URL: \(sessionURL)")
        self.gptDriverSessionId = sessionId
        self.sessionURL = sessionURL

        // The URL goes in the activity name on purpose. Activities reach the xcodebuild log through
        // the test manager connection on every destination, whereas on a physical device the runner's
        // stdout and stderr are discarded, so the print and os_log lines above never make it into the
        // log of a CI run such as Firebase Test Lab.
        XCTContext.runActivity(named: "GPTDriver Live Session URL: \(sessionURL)") { activity in
            if let url = URL(string: sessionURL) {
                let tempDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                let fileName = "gptd-session-link.webloc"
                let fileURL = tempDirectory.appendingPathComponent(fileName)
                let weblocPayload = ["URL": url.absoluteString]

                if let data = try? PropertyListSerialization.data(fromPropertyList: weblocPayload,
                                                                  format: .xml,
                                                                  options: 0) {
                    do {
                        try data.write(to: fileURL, options: [.atomic])
                        let linkAttachment = XCTAttachment(contentsOfFile: fileURL)
                        linkAttachment.name = "GPTDriver Session URL Link"
                        linkAttachment.lifetime = .keepAlways
                        linkAttachment.userInfo = ["link": url.absoluteString]
                        activity.add(linkAttachment)
                    } catch {
                        log(.warning, "Failed to persist live session link attachment",
                            metadata: ["error": loggable(error)])
                    }

                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
        }
        
        // Notify callback if provided
        onSessionCreated?(sessionURL)
    }
    
    // MARK: - Command Processing
    private func processCommands(_ commands: [AppiumCommand], cacheHit: Bool) async throws {
        let cacheLabel = cacheHit ? " [cached]" : ""
        for command in commands {
            redactor.record(TypedText.events(inCommandData: command.data))
            if let data = command.data,
               let actions = data["actions"] as? [[String: Any]],
               let firstAction = actions.first,
               let type = firstAction["type"] as? String,
               type == "pause",
               let duration = firstAction["duration"] as? Int {
                log(.info, "Executing pause", metadata: ["durationSeconds": duration, "cacheHit": cacheHit])
                XCTContext.runActivity(named: "GPTDriver Wait for \(duration)s\(cacheLabel)") { _ in }
                try await Task.sleep(nanoseconds: UInt64(duration) * 1_000_000_000)
                continue
            }
            
            if let _ = appiumServerUrl {
                try await executeAppiumRequest(command: command)
            } else {
                guard let nativeApp = self.nativeApp else {
                    throw GPTDriverError.executionFailed("No native XCUIApplication provided in native mode")
                }
                let executor = NativeActionExecutor(app: nativeApp,
                                                    logger: structuredLogger,
                                                    sessionIdProvider: { [weak self] in
                                                        self?.gptDriverSessionId
                                                    },
                                                    charactersPerSecond: charactersPerSecond,
                                                    redactor: redactor)
                if let data = command.data {
                    await executor.executeCommand(with: data, cacheHit: cacheHit)
                } else {
                    log(.error, "processCommands missing command data", metadata: ["endpoint": command.url])
                }
            }
        }
    }
    
    // MARK: - Network Helpers
    private func postJson(to url: URL, jsonObject: [String: Any]) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 90
        
        let bodyData = try JSONSerialization.data(withJSONObject: jsonObject)
        request.httpBody = bodyData
        request.addValue("application/json", forHTTPHeaderField: "Content-Type")
        
        return try await performRequestWithRetry(request: request)
    }
    
    private func performRequestWithRetry(request: URLRequest,
                                         maxRetries: Int = 3,
                                         mayEchoTyping: Bool = false) async throws -> Data {
        var lastError: Error?
        let path = request.url?.path ?? request.url?.absoluteString ?? "unknown"
        var retryBudget = Self.maxTotalRetryDelay
        
        for attempt in 0..<maxRetries {
            do {
                let (data, response) = try await customURLSession.data(for: request)
                
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw GPTDriverError.invalidResponse
                }
                
                if 200..<300 ~= httpResponse.statusCode {
                    if attempt > 0 {
                        log(.info, "Request succeeded after retry", metadata: ["attempt": attempt + 1])
                    }
                    return data
                }
                
                let retryAfter = Self.retryAfterSeconds(
                    from: httpResponse.value(forHTTPHeaderField: "Retry-After"))
                
                if shouldRetry(statusCode: httpResponse.statusCode), attempt < maxRetries - 1,
                   let delay = Self.retryDelay(attempt: attempt,
                                               retryAfter: retryAfter,
                                               budgetRemaining: retryBudget) {
                    retryBudget -= delay
                    log(.info, "Request failed with retryable status", metadata: [
                        "statusCode": httpResponse.statusCode,
                        "path": path,
                        "retryDelay": delay,
                        "retryAfterHonoured": retryAfter != nil,
                        "attempt": attempt + 1
                    ])
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }
                
                let detail = Self.describeResponseBody(data, redactor: redactor, mayEchoTyping: mayEchoTyping)
                log(.error, "Request refused by the API", metadata: [
                    "statusCode": httpResponse.statusCode,
                    "path": path,
                    "detail": loggable(detail),
                    "attempts": attempt + 1
                ])
                throw GPTDriverError.httpError(statusCode: httpResponse.statusCode,
                                               path: path,
                                               detail: detail)
            } catch let error as URLError {
                lastError = error
                log(.error, "Network error", metadata: [
                    "code": error.code.rawValue,
                    "description": error.localizedDescription,
                    "attempt": attempt + 1
                ])
                
                if shouldRetryURLError(error), attempt < maxRetries - 1,
                   let delay = Self.retryDelay(attempt: attempt,
                                               retryAfter: nil,
                                               budgetRemaining: retryBudget) {
                    retryBudget -= delay
                    log(.info, "Retrying after network error", metadata: [
                        "retryDelay": delay,
                        "description": error.localizedDescription,
                        "attempt": attempt + 1
                    ])
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }
                
                throw error
            } catch {
                lastError = error
                throw error
            }
        }
        
        throw lastError ?? GPTDriverError.invalidResponse
    }
    
    private func shouldRetry(statusCode: Int) -> Bool {
        // Retry on server errors and rate limiting
        return statusCode >= 500 || statusCode == 429 || statusCode == 408
    }
    
    private func shouldRetryURLError(_ error: URLError) -> Bool {
        switch error.code {
        case .timedOut,
             .networkConnectionLost,
             .notConnectedToInternet,
             .cannotConnectToHost,
             .cannotFindHost,
             .dnsLookupFailed:
            return true
        default:
            return false
        }
    }
    
    private static func exponentialBackoff(attempt: Int) -> Double {
        return min(pow(2.0, Double(attempt)) * 2.0, 16.0)
    }
    
    /// The longest single wait the SDK will take from a `Retry-After`.
    private static let maxRetryAfterDelay: TimeInterval = 60
    
    /// The longest one request may spend waiting across all of its attempts.
    /// The parallel session cap asks for 60s and there are three attempts, so
    /// without a ceiling a single call could sit in backoff for three minutes
    /// while the caller's own timeout - 60s on `assert`, 15s on
    /// `setSessionFailed` - fired long before and left it sleeping.
    private static let maxTotalRetryDelay: TimeInterval = 90
    
    private static let maxErrorDetailLength = 500
    
    /// How much of a refusal body is searched for typed text.
    private static let maxSearchedErrorLength = 20_000
    
    private static let httpDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter
    }()
    
    /// How long the server asked us to wait, in either form RFC 9110 allows:
    /// delta-seconds, or an HTTP-date. `nil` when the header is absent or is
    /// neither of those.
    static func retryAfterSeconds(from headerValue: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw = headerValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        
        if let seconds = TimeInterval(raw) {
            return seconds.isFinite ? max(0, seconds) : nil
        }
        
        if let date = httpDateFormatter.date(from: raw) {
            return max(0, date.timeIntervalSince(now))
        }
        
        return nil
    }
    
    /// How long to wait before the next attempt, or `nil` to stop retrying.
    ///
    /// A server that sends `Retry-After` knows something the backoff curve
    /// does not. Capacity refusals here free up on a fixed window - the
    /// parallel session cap counts sessions seen in the last 60 seconds - so
    /// retrying after 2s and then 4s spends every attempt inside the window
    /// that is already full and fails a test that waiting would have passed.
    static func retryDelay(attempt: Int,
                           retryAfter: TimeInterval?,
                           budgetRemaining: TimeInterval) -> TimeInterval? {
        guard budgetRemaining > 0 else { return nil }
        let requested = retryAfter.map { min($0, maxRetryAfterDelay) }
            ?? exponentialBackoff(attempt: attempt)
        return min(requested, budgetRemaining)
    }
    
    /// What the server said, for the error the caller sees. FastAPI puts the
    /// message in `detail`; anything else is passed through as text, truncated
    /// because a refusal body is occasionally an HTML page from a proxy rather
    /// than one of ours.
    ///
    /// The result is logged and thrown, so it should not repeat what was sent: `redactor` replaces
    /// the API key and typed text, the `input` a validation error quotes back is dropped, and
    /// `mayEchoTyping`, for a request that carried key presses, reduces the answer to its WebDriver
    /// error code.
    static func describeResponseBody(_ data: Data,
                                     redactor: SessionRedactor = SessionRedactor(),
                                     mayEchoTyping: Bool = false) -> String {
        guard !data.isEmpty else { return "<empty response body>" }
        
        let json = try? JSONSerialization.jsonObject(with: data)
        let body = json as? [String: Any]
        
        if mayEchoTyping {
            let code = (body?["value"] as? [String: Any])?["error"] as? String
            return code.flatMap(webDriverErrorCode) ?? "<response to a typing request, \(data.count) bytes>"
        }
        
        func describe(_ text: String) -> String {
            // Redacted before it is cut, or the first part of a long typed text would be left. Of
            // a very long body only the beginning is searched. Its end can hold such a first part,
            // so as much as one can be long is dropped there.
            let longestQuote = redactor.longestQuote
            let searched = String(text.prefix(maxSearchedErrorLength + longestQuote))
            let redacted = redactor.redact(searched)
            guard searched.utf8.count < text.utf8.count else { return truncateForError(redacted) }
            return String(redacted.dropLast(longestQuote).prefix(maxErrorDetailLength)) + "... (truncated)"
        }
        
        if let detail = body?["detail"] {
            return describe(detail as? String ?? String(describing: withoutInput(detail)))
        }
        if let json, let cleaned = try? JSONSerialization.data(withJSONObject: withoutInput(json)),
           String(decoding: data, as: UTF8.self).contains("\"input\"") {
            return describe(String(decoding: cleaned, as: UTF8.self))
        }
        
        guard let text = String(data: data, encoding: .utf8) else {
            return "<\(data.count) bytes of non-text response body>"
        }
        return describe(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    
    /// `json` without any `input` entry, however deep: validation errors put the request there.
    private static func withoutInput(_ json: Any) -> Any {
        if let object = json as? [String: Any] {
            return object.filter { $0.key != "input" }.mapValues(withoutInput)
        }
        return (json as? [Any])?.map(withoutInput) ?? json
    }
    
    /// `value` if it reads like a WebDriver error code ("stale element reference"), else nil.
    private static func webDriverErrorCode(_ value: String) -> String? {
        let isCode = value.count <= 40 && value.allSatisfy { $0 == " " || ("a"..."z").contains($0) }
        return isCode ? value : nil
    }
    
    private static func truncateForError(_ text: String) -> String {
        guard text.count > maxErrorDetailLength else { return text }
        return String(text.prefix(maxErrorDetailLength)) + "... (truncated)"
    }
    
    private func getJson(from url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 90
        
        let data = try await performRequestWithRetry(request: request)
        
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw GPTDriverError.invalidResponse
        }
        return json
    }
    
    private func executeAppiumRequest(command: AppiumCommand) async throws {
        guard let serverUrl = appiumServerUrl,
              let endpoint = URL(string: command.url, relativeTo: serverUrl) else {
            throw GPTDriverError.invalidResponse
        }
        
        var request = URLRequest(url: endpoint)
        request.httpMethod = command.method
        request.timeoutInterval = 90
        
        if let jsonDictionary = command.data {
            let bodyData = try JSONSerialization.data(withJSONObject: jsonDictionary)
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        
        _ = try await performRequestWithRetry(
            request: request,
            mayEchoTyping: !TypedText.events(inCommandData: command.data).isEmpty)
    }
    
    // MARK: - Screenshot Helper
    private func takeScreenshotBase64() async throws -> String {
        let screenshot = await XCUIScreen.main.screenshot()
        return try await screenshotToBase64(screenshot: screenshot)
    }
    
    private func screenshotToBase64(screenshot: XCUIScreenshot) async throws -> String {
        if appiumServerUrl == nil {
            return await screenshot.pngRepresentation.base64EncodedString()
        } else {
            let pngData = await screenshot.pngRepresentation
            guard let image = UIImage(data: pngData) else {
                throw GPTDriverError.invalidResponse
            }
            
            let windowSize = try await getAppiumWindowRect()
            let resizedImage = image.resize(to: CGSize(width: windowSize.width, height: windowSize.height))
            
            guard let resizedPngData = resizedImage.pngData() else {
                throw GPTDriverError.invalidResponse
            }
            return resizedPngData.base64EncodedString()
        }
    }

    
    private func getAppiumWindowRect() async throws -> CGSize {
        if let serverUrl = appiumServerUrl, let appiumSessionId = appiumSessionId {
            let url = serverUrl
                .appendingPathComponent("session")
                .appendingPathComponent(appiumSessionId)
                .appendingPathComponent("window")
                .appendingPathComponent("rect")
            
            let responseJson = try await getJson(from: url)
            
            guard let valueDict = responseJson["value"] as? [String: Any],
                  let width = valueDict["width"] as? CGFloat,
                  let height = valueDict["height"] as? CGFloat else {
                throw GPTDriverError.invalidResponse
            }
            
            return CGSize(width: width, height: height)
        } else {
            guard let app = nativeApp else {
                throw GPTDriverError.invalidResponse
            }
            let frame = await app.windows.firstMatch.frame
            return frame.size
        }
    }

    // MARK: - Assertion Methods
    /// Asserts a condition with automatic retries.
    ///
    /// - Parameters:
    ///   - assertion: The condition to assert
    ///   - maxRetries: Number of retry attempts (default: 2)
    ///   - retryDelay: Delay in seconds between retries (default: 1.0)
    ///   - timeout: Maximum time to wait for the assertion (default: 60s)
    public func assert(_ assertion: String, maxRetries: Int = 2, retryDelay: TimeInterval = 1.0, timeout: TimeInterval = 60) throws {
        try performSync(timeout: timeout) {
            try await self._assertAsync(assertion, maxRetries: maxRetries, retryDelay: retryDelay)
        }
    }

    /// Internal async implementation of assert
    private func _assertAsync(_ assertion: String, maxRetries: Int = 2, retryDelay: TimeInterval = 1.0) async throws {
        if !appiumSessionStarted || gptDriverSessionId == nil {
            try await startSession()
        }
        
        log(.info, "Assert start", metadata: [
            "assertion": loggable(assertion),
            "maxRetries": maxRetries,
            "retryDelaySeconds": retryDelay
        ])
        
        do {
            let results = try await _checkBulkAsync([assertion], maxRetries: maxRetries, retryDelay: retryDelay)
            guard let firstResult = results.values.first, firstResult else {
                let message = "Failed assertion: \(loggable(assertion))"
                log(.error, "Assert failed", metadata: ["assertion": loggable(assertion)])
                try await _setSessionStatusAsync(status: "failed")
                throw GPTDriverError.executionFailed(message)
            }
            log(.info, "Assert passed", metadata: ["assertion": loggable(assertion)])
        } catch {
            log(.error, "Assert threw error", metadata: ["error": loggable(error), "assertion": loggable(assertion)])
            try await _setSessionStatusAsync(status: "failed")
            throw error
        }
    }

    /// Asserts multiple conditions with automatic retries.
    ///
    /// - Parameters:
    ///   - assertions: Array of conditions to assert
    ///   - maxRetries: Number of retry attempts (default: 2)
    ///   - retryDelay: Delay in seconds between retries (default: 1.0)
    ///   - timeout: Maximum time to wait for the assertions (default: 60s)
    public func assertBulk(_ assertions: [String], maxRetries: Int = 2, retryDelay: TimeInterval = 1.0, timeout: TimeInterval = 60) throws {
        try performSync(timeout: timeout) {
            try await self._assertBulkAsync(assertions, maxRetries: maxRetries, retryDelay: retryDelay)
        }
    }

    /// Internal async implementation of assertBulk
    private func _assertBulkAsync(_ assertions: [String], maxRetries: Int = 2, retryDelay: TimeInterval = 1.0) async throws {
        if !appiumSessionStarted || gptDriverSessionId == nil {
            try await startSession()
        }
        
        log(.info, "AssertBulk start", metadata: [
            "count": assertions.count,
            "maxRetries": maxRetries,
            "retryDelaySeconds": retryDelay
        ])
        
        do {
            let results = try await _checkBulkAsync(assertions, maxRetries: maxRetries, retryDelay: retryDelay)

            var failedAssertions: [String] = []
            for (index, result) in results.values.enumerated() {
                if !result, index < assertions.count {
                    failedAssertions.append(assertions[index])
                }
            }

            if !failedAssertions.isEmpty {
                let message = "Failed assertions: \(failedAssertions.map(loggable).joined(separator: ", "))"
                log(.error, "AssertBulk failed", metadata: [
                    "failedCount": failedAssertions.count
                ])
                try await _setSessionStatusAsync(status: "failed")
                throw GPTDriverError.executionFailed(message)
            }
            log(.info, "AssertBulk passed", metadata: ["count": assertions.count])
        } catch {
            log(.error, "AssertBulk threw error", metadata: [
                "error": loggable(error)
            ])
            try await _setSessionStatusAsync(status: "failed")
            throw error
        }
    }

    /// Checks multiple conditions with automatic retries.
    ///
    /// - Parameters:
    ///   - conditions: Array of conditions to check
    ///   - maxRetries: Number of retry attempts (default: 2)
    ///   - retryDelay: Delay in seconds between retries (default: 1.0)
    ///   - timeout: Maximum time to wait for checks (default: 60s)
    /// - Returns: Dictionary mapping conditions to boolean results
    public func checkBulk(_ conditions: [String], maxRetries: Int = 2, retryDelay: TimeInterval = 1.0, timeout: TimeInterval = 60) throws -> [String: Bool] {
        return try performSync(timeout: timeout) {
            try await self._checkBulkAsync(conditions, maxRetries: maxRetries, retryDelay: retryDelay)
        }
    }

    /// Internal async implementation of checkBulk
    private func _checkBulkAsync(_ conditions: [String], maxRetries: Int = 2, retryDelay: TimeInterval = 1.0) async throws -> [String: Bool] {
        if !appiumSessionStarted || gptDriverSessionId == nil {
            try await startSession()
        }
        
        let currentStep = stepCounter
        stepCounter += 1
        
        log(.info, "Checking conditions", metadata: [
            "count": conditions.count,
            "maxRetries": maxRetries,
            "retryDelaySeconds": retryDelay,
            "stepCounter": currentStep,
            "caching_mode": cachingMode.rawValue
        ])
        
        var lastError: Error?
        var lastResults: [String: Bool]?
        
        for attempt in 0...maxRetries {
            do {
                log(.info, "Check attempt started", metadata: ["attempt": attempt + 1])
                // Take a screenshot and reuse for both API call and test attachment
                let screenshot = await XCUIScreen.main.screenshot()
                let screenshotBase64 = try await screenshotToBase64(screenshot: screenshot)
                
                // Build request to GPT Driver API
                let requestUrl = gptDriverBaseUrl
                    .appendingPathComponent("sessions")
                    .appendingPathComponent(gptDriverSessionId!)
                    .appendingPathComponent("assert")
                
                let requestBody: [String: Any] = [
                    "api_key": apiKey,
                    "base64_screenshot": screenshotBase64,
                    "assertions": conditions,
                    "command": assertionCommandLabel(conditions),
                    "step_counter": currentStep,
                    "caching_mode": cachingMode.rawValue
                ]
                
                let responseData = try await postJson(to: requestUrl, jsonObject: requestBody)
                
                // Parse the response to get results
                guard let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
                      let results = json["results"] as? [String: Bool] else {
                    throw GPTDriverError.invalidResponse
                }
                
                let cacheHit = json["cache_hit"] as? Bool ?? false
                let cacheLabel = cacheHit ? " [cached]" : ""
                
                lastResults = results
                
                // Check if all conditions passed
                let allPassed = results.values.allSatisfy { $0 }
                
                if allPassed {
                    log(.info, "Check succeeded", metadata: ["attempt": attempt + 1, "cacheHit": cacheHit])
                    XCTContext.runActivity(named: "GPTDriver Assert passed\(cacheLabel)") { activity in
                        let attachment = XCTAttachment(screenshot: screenshot)
                        attachment.name = "Screenshot"
                        attachment.lifetime = .keepAlways
                        activity.add(attachment)
                    }
                    return results
                }
                
                // Some conditions failed
                if attempt < maxRetries {
                    let failedConditions = results.filter { !$0.value }.keys.map(loggable).joined(separator: ", ")
                    log(.info, "Check failed will retry", metadata: [
                        "attempt": attempt + 1,
                        "failedConditions": failedConditions,
                        "retryDelaySeconds": retryDelay,
                        "cacheHit": cacheHit
                    ])
                    XCTContext.runActivity(named: "GPTDriver Assert failed, retrying\(cacheLabel)") { activity in
                        let attachment = XCTAttachment(screenshot: screenshot)
                        attachment.name = "Screenshot"
                        attachment.lifetime = .keepAlways
                        activity.add(attachment)
                    }
                    try await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
                    continue
                }
                
                // All retries exhausted, return the last results (with failures)
                log(.error, "Check exhausted retries with failures", metadata: [
                    "attempts": attempt + 1,
                    "cacheHit": cacheHit
                ])
                XCTContext.runActivity(named: "GPTDriver Assert failed\(cacheLabel)") { activity in
                    let attachment = XCTAttachment(screenshot: screenshot)
                    attachment.name = "Screenshot"
                    attachment.lifetime = .keepAlways
                    activity.add(attachment)
                }
                return results
                
            } catch {
                lastError = error
                
                if attempt < maxRetries {
                    log(.warning, "Check error will retry", metadata: [
                        "attempt": attempt + 1,
                        "error": loggable(error),
                        "retryDelaySeconds": retryDelay
                    ])
                    try await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
                    continue
                }
                
                log(.error, "CheckBulk exhausted retries with error", metadata: [
                    "attempt": attempt + 1,
                    "error": loggable(error)
                ])
                try await _setSessionStatusAsync(status: "failed")
                throw error
            }
        }
        
        // Fallback: return last results if available, otherwise throw last error
        if let results = lastResults {
            return results
        }
        throw lastError ?? GPTDriverError.invalidResponse
    }

    /// Marks the session as succeeded.
    /// - Parameter timeout: Maximum time to wait (default: 15s)
    public func setSessionSucceeded(timeout: TimeInterval = 15) throws {
        try performSync(timeout: timeout) {
            try await self._setSessionStatusAsync(status: "success")
        }
    }

    /// Marks the session as failed.
    /// - Parameter timeout: Maximum time to wait (default: 15s)
    public func setSessionFailed(timeout: TimeInterval = 15) throws {
        try performSync(timeout: timeout) {
            try await self._setSessionStatusAsync(status: "failed")
        }
    }

    /// Internal async implementation of setSessionStatus
    private func _setSessionStatusAsync(status: String) async throws {
        guard let gptDriverSessionId = gptDriverSessionId else {
            return
        }
        
        log(.info, "Stopping session", metadata: ["status": status])
        if let sessionURL {
            // Repeated at the end so it is next to the failure in a long log.
            XCTContext.runActivity(named: "GPTDriver Session \(status): \(sessionURL)") { _ in }
        }
        
        let requestUrl = gptDriverBaseUrl
            .appendingPathComponent("sessions")
            .appendingPathComponent(gptDriverSessionId)
            .appendingPathComponent("stop")
        
        let requestBody: [String: Any] = [
            "api_key": apiKey,
            "status": status
        ]
        
        _ = try await postJson(to: requestUrl, jsonObject: requestBody)
        
        log(.info, "Session stopped")
        appiumSessionStarted = false
        self.gptDriverSessionId = nil
        self.sessionURL = nil
    }
    
    /// Extracts values from the screen.
    /// - Parameters:
    ///   - extractions: List of items to extract
    ///   - timeout: Maximum time to wait for extraction (default: 60s)
    /// - Returns: Dictionary of extracted values
    public func extract(_ extractions: [String], timeout: TimeInterval = 60) throws -> [String: Any] {
        return try performSync(timeout: timeout) {
            try await self._extractAsync(extractions)
        }
    }

    /// Internal async implementation of extract
    private func _extractAsync(_ extractions: [String]) async throws -> [String: Any] {
        if !appiumSessionStarted || gptDriverSessionId == nil {
            try await startSession()
        }
        
        let currentStep = stepCounter
        stepCounter += 1
        
        log(.info, "Extracting values", metadata: [
            "count": extractions.count,
            "stepCounter": currentStep,
            "caching_mode": cachingMode.rawValue
        ])
        
        // Take a screenshot and reuse for both API call and test attachment
        let screenshot = await XCUIScreen.main.screenshot()
        let screenshotBase64 = try await screenshotToBase64(screenshot: screenshot)
        
        // Build request to GPT Driver API
        let requestUrl = gptDriverBaseUrl
            .appendingPathComponent("sessions")
            .appendingPathComponent(gptDriverSessionId!)
            .appendingPathComponent("extract")
        
        var extractionsJson = ""
        if let data = try? JSONSerialization.data(withJSONObject: extractions, options: []),
           let jsonString = String(data: data, encoding: .utf8) {
            extractionsJson = jsonString
        }
        
        let requestBody: [String: Any] = [
            "api_key": apiKey,
            "base64_screenshot": screenshotBase64,
            "extractions": extractions,
            "command": "Extract: \(extractionsJson)",
            "step_counter": currentStep,
            "caching_mode": cachingMode.rawValue
        ]
        
        let responseData = try await postJson(to: requestUrl, jsonObject: requestBody)
        
        // Parse the response to get results
        guard let json = try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
              let results = json["results"] as? [String: Any] else {
            throw GPTDriverError.invalidResponse
        }
        
        let cacheHit = json["cache_hit"] as? Bool ?? false
        let cacheLabel = cacheHit ? " [cached]" : ""
        
        log(.info, "Extract completed", metadata: [
            "count": results.count,
            "cacheHit": cacheHit
        ])
        XCTContext.runActivity(named: "GPTDriver Extract completed\(cacheLabel)") { activity in
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = "Screenshot"
            attachment.lifetime = .keepAlways
            activity.add(attachment)
        }
        
        return results
    }

    // MARK: - Synchronous Execution Helper
    /// Internal helper to execute async operations synchronously
    private func performSync<T>(timeout: TimeInterval, operation: @escaping () async throws -> T) throws -> T {
        let expectation = XCTestExpectation(description: "GptDriver sync operation")
        var result: Result<T, Error>?

        Task {
            do {
                let value = try await operation()
                result = .success(value)
            } catch {
                result = .failure(error)
            }
            expectation.fulfill()
        }

        let waiterResult = XCTWaiter.wait(for: [expectation], timeout: timeout)

        switch waiterResult {
        case .completed:
            guard let result = result else {
                throw GPTDriverError.executionFailed("Operation completed but no result found")
            }
            switch result {
            case .success(let value): return value
            case .failure(let error): throw error
            }
        case .timedOut:
            throw GPTDriverError.executionFailed("Operation timed out after \(timeout) seconds")
        default:
            throw GPTDriverError.executionFailed("Operation failed with waiter result: \(waiterResult)")
        }
    }
}

// MARK: - UIImage Resize Extension
extension UIImage {
    func resize(to targetSize: CGSize) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            self.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }
}

