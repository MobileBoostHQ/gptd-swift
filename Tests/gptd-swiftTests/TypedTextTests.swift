import ObjCExceptionCatcher
import OSLog
import XCTest
@testable import gptd_swift

final class TypedTextTests: XCTestCase {
    private let secret = "Zq7-pass word"

    // MARK: - Typing

    func testTypingShowsOnlyTheNumberOfCharacters() async throws {
        for charactersPerSecond in [nil, 1000] as [Int?] {
            let result = try await type(secret, charactersPerSecond: charactersPerSecond)

            XCTAssertEqual(result.typed, secret)
            XCTAssertEqual(result.activities, ["GPTDriver Typing Text: <13 characters> [cached]"])
            XCTAssertTrue(result.log.contains { $0.contains("characterCount=13") }, "\(result.log)")
            XCTAssertFalse(result.log.contains { $0.contains(secret) }, "\(result.log)")
        }
    }

    func testSpecialKeysStayReadable() async throws {
        let result = try await type("\u{E003}\u{E003}123456\u{E007}", charactersPerSecond: nil)

        XCTAssertEqual(result.typed, "\(XCUIKeyboardKey.delete.rawValue)\(XCUIKeyboardKey.delete.rawValue)123456\n")
        XCTAssertEqual(result.activities, ["GPTDriver Typing Text: ⌫⌫<6 characters>⏎ [cached]"])
    }

    // MARK: - What XCTest records itself

    /// XCTest names its own activity after the text. If this fails on a new Xcode, look for what
    /// replaced the methods GPTDTypingRedaction.m hooks.
    func testXCTestActivityForTypingIsRewritten() {
        var names: [String] = []
        let complete = GPTDTypeWithoutRecordingText(13) {
            for name in ["Type '\(secret)' into Application",
                         "Retrying `Type '\(secret)' into Application` (attempt #2)",
                         "Find the Application"] {
                XCTContext.runActivity(named: name) { names.append($0.name) }
            }
        }

        XCTAssertTrue(complete, "Part of XCTest's typing internals was not found")
        XCTAssertEqual(names, ["Type 13 characters", "Retrying to type 13 characters", "Find the Application"])
    }

    func testKeyboardEventIsNotAttachedWhileTyping() {
        var kept: [String?] = []
        GPTDTypeWithoutRecordingText(13) {
            XCTContext.runActivity(named: "Type") { activity in
                for type in ["com.apple.dt.xctest.synthesized-event-record", "public.plain-text"] {
                    activity.add(XCTAttachment(uniformTypeIdentifier: type, name: type, payload: Data(), userInfo: nil))
                }
                let attachments = (activity as AnyObject).value(forKey: "attachments") as? [XCTAttachment]
                kept = (attachments ?? []).map(\.name)
            }
        }
        XCTAssertEqual(kept, ["public.plain-text"])
    }

    func testActivitiesOutsideTypingAreLeftAlone() {
        GPTDTypeWithoutRecordingText(1) {}
        XCTContext.runActivity(named: "Type 'hello' into Application") {
            XCTAssertEqual($0.name, "Type 'hello' into Application")
        }
    }

    // MARK: - Messages from the server

    func testTypedTextIsFoundInCommandData() {
        XCTAssertEqual(TypedText.texts(inCommandData: keyData("\u{E003}abc def\u{E007}123")), ["abc def", "123"])
        XCTAssertEqual(TypedText.texts(inCommandData: ["value": "error detected"]), [])
        XCTAssertEqual(TypedText.texts(inCommandData: nil), [])
    }

    func testTypedTextIsRemovedFromMessages() {
        XCTAssertEqual(
            TypedText.removing([secret, "app", "1"], from: "Typed '\(secret)' in the app, 1 error happened"),
            "Typed '<13 characters>' in the <3 characters>, 1 error happened")
    }

    func testRefusalDoesNotRepeatWhatWasSent() throws {
        let validation = try JSONSerialization.data(withJSONObject: [
            "detail": [["msg": "Field required", "loc": ["body", "command"], "input": ["api_key": "key-1"]]]
        ])
        let description = GptDriver.describeResponseBody(validation)
        XCTAssertTrue(description.contains("Field required"))
        XCTAssertFalse(description.contains("key-1"))

        let quoted = try JSONSerialization.data(withJSONObject: ["detail": "Cannot type \(secret)"])
        XCTAssertEqual(GptDriver.describeResponseBody(quoted, removing: [secret]), "Cannot type <13 characters>")
    }

    func testTypedTextIsRemovedBeforeTheMessageIsCut() {
        let body = Data((String(repeating: "x", count: 494) + " " + secret).utf8)
        XCTAssertFalse(GptDriver.describeResponseBody(body, removing: [secret]).contains("Zq7"))
    }

    func testRefusedTypingRequestReportsOnlyTheErrorCode() throws {
        let known = try JSONSerialization.data(withJSONObject: [
            "value": ["error": "invalid argument", "message": "Bad key action: Z, q, 7"]
        ])
        XCTAssertEqual(GptDriver.describeResponseBody(known, mayEchoTyping: true), "invalid argument")

        let unknown = Data("Z, q, 7".utf8)
        XCTAssertEqual(GptDriver.describeResponseBody(unknown, mayEchoTyping: true),
                       "<response to a typing request, 7 bytes>")
    }

    // MARK: - Commands

    func testCommandsAreLoggedUnlessTurnedOff() {
        let command = "Type \(secret)"
        XCTAssertEqual(driver(logCommandText: true).loggable(command), command)
        XCTAssertEqual(driver(logCommandText: false).loggable(command), "<18 characters>")
    }

    // MARK: - Helpers

    /// Driving Appium, because the native driver cannot be created outside a UI test.
    private func driver(logCommandText: Bool) -> GptDriver {
        GptDriver(apiKey: "key",
                  appiumServerUrl: URL(string: "http://localhost:4723")!,
                  deviceName: "iPhone",
                  platform: "iOS",
                  platformVersion: "26.2",
                  logCommandText: logCommandText)
    }

    private func keyData(_ keys: String) -> [String: Any] {
        ["actions": [[
            "type": "key",
            "id": "keyboard",
            "actions": keys.flatMap { key in
                [["type": "keyDown", "value": String(key)], ["type": "keyUp", "value": String(key)]]
            }
        ]]]
    }

    /// Runs the key actions through the executor and collects everything it writes. The log is
    /// read back from the system, so this covers how it is formatted and its privacy as well.
    private func type(_ keys: String,
                      charactersPerSecond: Int?) async throws -> (typed: String, activities: [String], log: [String]) {
        let subsystem = "gptd-swift-tests-\(UUID().uuidString)"
        var typed = ""
        var activities: [String] = []
        let executor = NativeActionExecutor(app: { fatalError("Typing is replaced, so no app is needed") }(),
                                            logger: Logger(subsystem: subsystem, category: "test"),
                                            sessionIdProvider: { "session" },
                                            charactersPerSecond: charactersPerSecond,
                                            typeText: { typed += $0 },
                                            recordActivity: { activities.append($0) })
        await executor.executeCommand(with: keyData(keys), cacheHit: true)

        guard #available(iOS 15.0, *) else { throw XCTSkip("Reading the log back needs iOS 15") }
        let entries = try OSLogStore(scope: .currentProcessIdentifier)
            .getEntries(matching: NSPredicate(format: "subsystem == %@", subsystem))
        return (typed, activities, entries.map(\.composedMessage))
    }
}
