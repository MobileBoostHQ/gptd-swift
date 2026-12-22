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
            // XCTest's own activities, through the hook.
            XCTAssertEqual(result.xctestActivities, charactersPerSecond == nil
                ? ["Type 13 characters"]
                : Array(repeating: "Type 1 character", count: 13))
            XCTAssertTrue(result.log.contains { $0.contains("characterCount=13") }, "\(result.log)")
            XCTAssertFalse(result.log.contains { $0.contains(secret) }, "\(result.log)")
        }
    }

    func testSpecialKeysStayReadable() async throws {
        let result = try await type("\u{E003}\u{E003}123456\u{E007}", charactersPerSecond: nil)

        XCTAssertEqual(result.typed, "\(XCUIKeyboardKey.delete.rawValue)\(XCUIKeyboardKey.delete.rawValue)123456\n")
        XCTAssertEqual(result.activities, ["GPTDriver Typing Text: ⌫⌫<6 characters>⏎ [cached]"])
    }

    func testTypingWarnsWhenXCTestNamesNoActivityAfterTheText() async throws {
        let result = try await type(secret, charactersPerSecond: 1000, xctestTitle: { _ in "Enter something" })

        let warning = "This version of XCTest may record typed text in its own activities and logs"
        XCTAssertEqual(result.activities.filter { $0 == "GPTDriver Warning: \(warning)" }.count, 1)
        XCTAssertEqual(result.log.filter { $0.contains(warning) }.count, 1)
    }

    /// Every command gets its own executor.
    func testTypingWarnsOncePerSession() async throws {
        let session = SessionRedactor()
        func warnings() async throws -> Int {
            try await type("a", charactersPerSecond: nil, redactor: session, xctestTitle: { _ in "Enter something" })
                .activities.filter { $0.contains("Warning") }.count
        }
        var counts = [try await warnings(), try await warnings()]
        XCTAssertEqual(counts, [1, 0])

        session.reset()
        counts = [try await warnings()]
        XCTAssertEqual(counts, [1])
    }

    func testTypingLeavesXCTestAloneWhenSwitchedOff() async throws {
        let result = try await type(secret, charactersPerSecond: nil, hidesTypingFromXCTest: false)

        XCTAssertEqual(result.typed, secret)
        XCTAssertEqual(result.xctestActivities, ["Type '\(secret)' into Application"])
        XCTAssertEqual(result.activities, ["GPTDriver Typing Text: <13 characters> [cached]"])
    }

    func testSwitchIsReadFromTheEnvironment() {
        func hides(_ environment: [String: String]) -> Bool {
            NativeActionExecutor.hidesTypingFromXCTest(environment: environment)
        }
        XCTAssertTrue(hides([:]))
        XCTAssertTrue(hides(["GPTDRIVER_DISABLE_TYPING_HOOKS": "0"]))
        XCTAssertFalse(hides(["GPTDRIVER_DISABLE_TYPING_HOOKS": "1"]))
        XCTAssertFalse(hides(["GPTDRIVER_DISABLE_TYPING_HOOKS": "TRUE"]))
    }

    // MARK: - What XCTest records itself

    /// If one of these fails on a new Xcode, look for what replaced the methods
    /// GPTDTypingRedaction.m hooks.
    func testXCTestActivityForTypingIsRewritten() {
        var names: [String] = []
        let hidden = GPTDTypeWithoutRecordingText(secret) {
            names = ["Type '\(secret)' into Application",
                     "Type 'Zq7-pa...' into Application",
                     "Retrying `Type '\(secret)' into Application` (attempt #2)",
                     "Enter \"\(secret)\"",
                     "Enter \(secret) now",
                     "Find the Application"].map(Self.nameOfActivity)
            _ = KeyboardEvent(typing: self.secret)
        }

        XCTAssertTrue(hidden)
        XCTAssertEqual(names, ["Type 13 characters", "Type 13 characters", "Retrying to type 13 characters",
                               "Enter <13 characters>", "Enter <13 characters> now", "Find the Application"])
    }

    func testShortTextIsOnlyRecognisedInQuotes() {
        GPTDTypeWithoutRecordingText("a") {
            XCTAssertEqual(Self.nameOfActivity("Find the Application"), "Find the Application")
            XCTAssertEqual(Self.nameOfActivity("Enter 'a'"), "Enter <1 character>")
        }
    }

    /// The hooked methods can still exist in an Xcode that no longer uses them for typing.
    func testReportsWhenAHookedMethodWasNotUsed() {
        func isHidden(title: String?, parts: KeyboardEvent.Parts) -> Bool {
            GPTDTypeWithoutRecordingText(secret) {
                if let title { _ = Self.nameOfActivity(title) }
                _ = KeyboardEvent(typing: self.secret, parts: parts)
            }
        }
        let title = "Type '\(secret)' into Application"
        XCTAssertTrue(isHidden(title: title, parts: .all))
        XCTAssertFalse(isHidden(title: "Enter something", parts: .all))
        XCTAssertFalse(isHidden(title: nil, parts: .all))
        XCTAssertFalse(isHidden(title: title, parts: .other), "An event XCTest created in another way")
        XCTAssertTrue(isHidden(title: title, parts: .none), "Typing failed before there was an event")
        XCTAssertFalse(isHidden(title: title, parts: .path))
        XCTAssertFalse(isHidden(title: title, parts: .record))
    }

    func testActivitiesOutsideTypingAreLeftAlone() {
        let title = "Type 'hello' into Application"
        GPTDTypeWithoutRecordingText("hello") {}
        XCTAssertEqual(Self.nameOfActivity(title), title)

        let exception = GPTDCatchObjCException {
            GPTDTypeWithoutRecordingText("hello") {
                NSException(name: .genericException, reason: nil, userInfo: nil).raise()
            }
        }
        XCTAssertNotNil(exception)
        XCTAssertEqual(Self.nameOfActivity(title), title, "An exception must end the redaction")
    }

    func testNestedTypingReturnsToTheOuterText() {
        var names: [String] = []
        let hidden = GPTDTypeWithoutRecordingText("outer") {
            GPTDTypeWithoutRecordingText("in") { names.append(Self.nameOfActivity("Type 'in' into App")) }
            names.append(Self.nameOfActivity("Type 'outer' into App"))
            _ = KeyboardEvent(typing: "outer")
        }
        XCTAssertTrue(hidden)
        XCTAssertEqual(names, ["Type 2 characters", "Type 5 characters"])
    }

    func testKeyboardEventIsNotAttachedWhileTyping() {
        func keptAttachments() -> [String?] {
            XCTContext.runActivity(named: "Type") { activity in
                for type in ["com.apple.dt.xctest.synthesized-event-record", "public.plain-text"] {
                    activity.add(XCTAttachment(uniformTypeIdentifier: type, name: type, payload: Data(), userInfo: nil))
                }
                return ((activity as AnyObject).value(forKey: "attachments") as? [XCTAttachment] ?? []).map(\.name)
            }
        }
        var whileTyping: [String?] = []
        GPTDTypeWithoutRecordingText(secret) { whileTyping = keptAttachments() }

        XCTAssertEqual(whileTyping, ["public.plain-text"])
        XCTAssertEqual(keptAttachments().count, 2)
    }

    func testKeyboardEventIsRedacted() {
        var whileTyping: KeyboardEvent?
        GPTDTypeWithoutRecordingText(secret) { whileTyping = KeyboardEvent(typing: self.secret) }
        XCTAssertEqual(whileTyping?.redacted, true)
        XCTAssertEqual(whileTyping?.name, "Type 13 characters")

        let outside = KeyboardEvent(typing: secret)
        XCTAssertEqual(outside?.redacted, false)
        XCTAssertEqual(outside?.name, "Type '\(secret)'")
    }

    // MARK: - Messages from the server

    func testCommandDataIsReadInOrder() {
        XCTAssertEqual(TypedText.events(inCommandData: Self.keyData("\u{E003}abc def\u{E007}123")),
                       [.delete, .text("abc def"), .text("123")])
        XCTAssertEqual(TypedText.events(inCommandData: ["value": "error detected"]), [])
        XCTAssertEqual(TypedText.events(inCommandData: nil), [])
    }

    func testTypedTextIsRemoved() {
        assertRedacted([secret], "Typed '\(secret)' twice: ZQ7-PASS WORD", "Typed '<13 characters>' twice: <13 characters>")
        assertRedacted(["hunter2"], "Typed xhunter2x", "Typed x<7 characters>x")
        assertRedacted([" hunter2 "], "Typed hunter2.", "Typed <7 characters>.")
        assertRedacted(["correct horse battery"], "Got correct horse battery", "Got <21 characters>")
    }

    func testCodeTypedOneDigitAtATimeIsRemoved() {
        assertRedacted(["me@example.com", "1", "2", "3", "4", "5", "6"],
                       "Code 123456 for me@example.com is wrong", "Code <6 characters> for <14 characters> is wrong")
        assertRedacted(["123", "456"], "Code 123456 is wrong", "Code <6 characters> is wrong")
    }

    func testBackspacesAreApplied() {
        let redactor = SessionRedactor()
        redactor.record([.text("hunter3"), .delete, .text("2")])
        XCTAssertEqual(redactor.redact("Typed hunter2"), "Typed <7 characters>")

        // Clearing the next field must not forget the one before.
        redactor.record(Array(repeating: .delete, count: 30))
        XCTAssertEqual(redactor.redact("Typed hunter3"), "Typed <7 characters>")
    }

    func testEscapedTextIsRemoved() {
        assertRedacted(["a\"b\\c1"], #"{"text": "a\"b\\c1"}"#, #"{"text": "<6 characters>"}"#)
        assertRedacted(["ab/cd/1"], #"{"text": "ab\/cd\/1"} ab/cd/1"#, #"{"text": "<7 characters>"} <7 characters>"#)
        assertRedacted(["ü/1\r2"], #"\u00fc\/1\r2"#, "<5 characters>")
        assertRedacted(["p@ss w&rd"], "/x?p=p%40ss%20w%26rd&q=p%40ss+w%26rd", "/x?p=<9 characters>&q=<9 characters>")
        assertRedacted(["<b>&'1"], "&lt;b&gt;&amp;&#39;1", "<6 characters>")
        assertRedacted(["müller1"], #"m\u00fcller1 M\U00FCLLER1 m%C3%BCller1"#,
                       "<7 characters> <7 characters> <7 characters>")
    }

    /// What common encoders write: JSONSerialization, Go, Gson, encodeURIComponent, Python's quote,
    /// URLSearchParams, PHP and Go templates.
    func testEscapingOfOtherEncodersIsRecognised() {
        let text = "a<b>&'\"!/~1"
        for quote in [#"a\u003cb\u003e\u0026'\"!/~1"#, #"a\u003Cb\u003E\u0026\u0027\"!\/~1"#,
                      "a%3Cb%3E%26'%22!%2F~1", "a%3Cb%3E%26%27%22%21/~1", "a%3Cb%3E%26%27%22%21%2F%7E1",
                      "a&lt;b&gt;&amp;&#039;&quot;!/~1", "a&lt;b&gt;&amp;&#39;&#34;!/~1", "a&#60;b&#x3E;&amp;&apos;&quot;!/~1"] {
            assertRedacted([text], "Got \(quote).", "Got <11 characters>.", quote)
        }
        assertRedacted(["100%25 a&amp;b"], "Got 100%25 a&amp;b", "Got <14 characters>", "Typed with an escape in it")
        assertRedacted(["12 = 100%"], "12 = 100% & 5%, \\u12 &#; &#x; &; %E3%81", "<9 characters> & 5%, \\u12 &#; &#x; &; %E3%81")
    }

    func testOrdinaryWordsAreRemovedInEscapedQuotes() {
        for (open, close) in [("%22", "%22"), ("%27", "%27"), ("%E2%80%9C", "%E2%80%9D"), ("&quot;", "&quot;"),
                              ("&#34;", "&#34;"), ("&#39;", "&#39;"), ("&apos;", "&apos;"),
                              (#"\u0022"#, #"\u0022"#), (#"\u201c"#, #"\u201d"#)] {
            assertRedacted(["password"], "a \(open)password\(close) b", "a \(open)<8 characters>\(close) b")
        }
        assertRedacted(["Sign In"], "%22sign%20in%22", "%22<7 characters>%22")
    }

    /// A server can quote the lines or columns of one text separately.
    func testPartsOfATextWithLineBreaksAreRemoved() {
        for separator in ["\n", "\r", "\r\n", "\t"] {
            let redactor = SessionRedactor()
            redactor.record(TypedText.events(inCommandData: Self.keyData("Ml9-first\(separator)Ml9-second")))
            XCTAssertEqual(redactor.redact("Bad: 'Ml9-second', 'Ml9-first'"), "Bad: '<10 characters>', '<9 characters>'")
        }
        // Too short to be found on their own, but not together.
        assertRedacted(["ab\nc1"], "Got ab\nc1", "Got <5 characters>")
        assertRedacted(["a", "b", "\n", "c", "1", "2"], "Got abc12", "Got <5 characters>")
    }

    func testTextInOtherScriptsIsRemoved() {
        assertRedacted(["müller1"], "Typed MU\u{0308}LLER1", "Typed <7 characters>")
        assertRedacted(["пароль7"], "Введено пароль7", "Введено <7 characters>")
        assertRedacted(["東京都港区"], "東京都港区を入力できません", "<5 characters>を入力できません")
        assertRedacted(["東京"], "東京を入力、「東京」", "東京を入力、「東京」", "Two characters are never replaced")
        assertRedacted(["東京都"], "東京都を入力、「東京都」", "東京都を入力、「<3 characters>」")
    }

    /// The other side of the trade-off described at SessionRedactor.
    func testOrdinaryWordsAreOnlyRemovedInQuotes() {
        let typed = ["password", "the", "Sign In", "1"]
        assertRedacted(typed, "Could not find the password field, 1 sign in button",
                       "Could not find the password field, 1 sign in button")
        assertRedacted(typed, #"Typed 'password', "sign in" and \"the\""#,
                       #"Typed '<8 characters>', "<7 characters>" and \"<3 characters>\""#)
        assertRedacted(["123"], "Error 1234, code 123", "Error 1234, code <3 characters>")
    }

    /// "5<4 characters>67" would say which digits were typed.
    func testNumbersAreNotRemovedInsideLongerOnes() {
        assertRedacted(["1234"], "Order 51234567, 91234, 12345, code 1234.", "Order 51234567, 91234, 12345, code <4 characters>.")
        assertRedacted(["12/05/1990"], "112/05/1990 or 12/05/1990", "112/05/1990 or <10 characters>")
        assertRedacted(["1", "2", "3", "4"], "PIN=1234, x1234x, 912345", "PIN=<4 characters>, x<4 characters>x, 912345")
        // Digits of an escape are not part of the number after it.
        assertRedacted(["1234"], #"q=%201234 \u00201234"#, #"q=%20<4 characters> \u0020<4 characters>"#)
        assertRedacted(["123"], #"q=%3D123 \n123"#, #"q=%3D<3 characters> \n<3 characters>"#)
        // Other texts are still replaced anywhere.
        assertRedacted(["ab12"], "9ab129", "9<4 characters>9")
    }

    func testOnlyTheLatestTextsAreRemembered() {
        let redactor = SessionRedactor()
        redactor.record([.text("first-1"), .text("second-2")])
        redactor.record((1..<SessionRedactor.maxPieces).map { _ in .text("a") })
        XCTAssertEqual(redactor.redact("first-1 second-2"), "first-1 <8 characters>")
    }

    /// Measured in processor time, so a busy machine does not matter.
    func testRedactionTimeIsLimited() {
        func seconds(_ block: () -> Void) -> Double {
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            block()
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9
        }
        let session = SessionRedactor()
        session.record((0..<500).map { .text("typed text number \($0)") } + [.text(secret)])
        let message = String(repeating: "Could not find the field. ", count: 80) + secret
        let perMessage = seconds {
            for _ in 0..<10 { XCTAssertFalse(session.redact(message).contains(secret)) }
        } / 10
        print("Redaction: \(perMessage) s per message")
        XCTAssertLessThan(perMessage, 0.05)

        let repetitive = SessionRedactor()
        repetitive.record(Array(repeating: .text("1"), count: 500))
        var redacted = ""
        let worst = seconds { redacted = repetitive.redact(String(repeating: "1", count: 2000)) }
        print("Redaction: \(worst) s for a repetitive message")
        XCTAssertLessThan(worst, 2)
        XCTAssertEqual(redacted, "<2000 characters, not shown because they repeat typed text too often>")

        // Texts that begin like many places of the message, but are not there.
        let similar = SessionRedactor()
        similar.record((0..<1000).map { .text("abc-\($0)") } + [.text(secret)])
        let unfavourable = seconds { redacted = similar.redact(String(repeating: "abc ", count: 5000) + secret) }
        print("Redaction: \(unfavourable) s for a message similar to many texts")
        XCTAssertLessThan(unfavourable, 0.5)
        XCTAssertFalse(redacted.contains(secret))

        let long = SessionRedactor()
        long.record((0..<100).map { .text(String(repeating: "a", count: 5000) + "\($0)") })
        let longTexts = seconds { redacted = long.redact(String(repeating: "a", count: 20_000)) }
        print("Redaction: \(longTexts) s for long similar texts")
        XCTAssertLessThan(longTexts, 0.5)
        XCTAssertEqual(redacted, "<20000 characters, not shown because they repeat typed text too often>")
    }

    func testRefusalDoesNotRepeatWhatWasSent() throws {
        let error: [String: Any] = ["msg": "Field required", "input": ["value": "sent-1"], "ctx": ["input": "sent-2"]]
        for body in [["detail": [error]], ["detail": error], ["errors": [error]]] as [[String: Any]] {
            let description = GptDriver.describeResponseBody(try JSONSerialization.data(withJSONObject: body))
            XCTAssertTrue(description.contains("Field required"), description)
            XCTAssertFalse(description.contains("sent-"), description)
        }

        let redactor = SessionRedactor(apiKey: "my-api-key")
        redactor.record([.text(secret)])
        let quoted = try JSONSerialization.data(withJSONObject: ["detail": "Cannot type \(secret) with my-api-key"])
        XCTAssertEqual(GptDriver.describeResponseBody(quoted, redactor: redactor),
                       "Cannot type <13 characters> with <API key>")
    }

    func testTypedTextIsRemovedBeforeTheMessageIsCut() {
        let redactor = SessionRedactor()
        redactor.record([.text(secret)])
        let body = Data((String(repeating: "x", count: 494) + " " + secret).utf8)
        XCTAssertFalse(GptDriver.describeResponseBody(body, redactor: redactor).contains("Zq7"))
    }

    func testLongTypedTextIsRemovedBeforeTheMessageIsCut() {
        let text = (0..<2500).map { "k\($0)" }.joined()
        let redactor = SessionRedactor()
        redactor.record([.text(text)])
        func describe(_ body: String) -> String {
            GptDriver.describeResponseBody(Data(body.utf8), redactor: redactor)
        }
        XCTAssertEqual(describe("Got \(text)"), "Got <\(text.count) characters>")
        // Longer than what is searched, so the last repetition is only partly seen.
        let long = describe("Got " + String(repeating: text, count: 12))
        XCTAssertFalse(long.contains("k0"), long)
        XCTAssertTrue(long.hasSuffix("... (truncated)"), long)
        // An ordinary long page keeps its beginning.
        XCTAssertTrue(describe("Bad Gateway " + String(repeating: "-", count: 200_000)).hasPrefix("Bad Gateway ---"))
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

    func testRedactorCanBeUsedFromSeveralThreads() {
        let redactor = SessionRedactor()
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            redactor.record([.text("text-\(index)"), .delete])
            _ = redactor.redact("Typed text-\(index)")
            if index % 50 == 0 { redactor.reset() }
        }
        redactor.record([.text(secret)])
        XCTAssertEqual(redactor.redact(secret), "<13 characters>")
    }

    // MARK: - Commands

    func testCommandsAreLoggedUnlessTurnedOff() {
        let command = "Type \(secret)"
        XCTAssertEqual(driver(logCommandText: true).loggable(command), command)
        XCTAssertEqual(driver(logCommandText: false).loggable(command), "<18 characters>")
    }

    func testErrorsAreLoggedUnlessTurnedOff() {
        struct Custom: LocalizedError { var errorDescription: String? { "about Zq7" } }
        let quoting: [Error] = [GPTDriverError.executionFailed("Zq7"), GPTDriverError.creationFailed("Zq7"),
                                GPTDriverError.httpError(statusCode: 422, path: "/x", detail: "Zq7"), Custom()]
        for error in quoting {
            XCTAssertTrue(driver(logCommandText: true).loggable(error).contains("Zq7"))
            XCTAssertFalse(driver(logCommandText: false).loggable(error).contains("Zq7"))
        }
        XCTAssertEqual(driver(logCommandText: false).loggable(quoting[2]),
                       "GPT Driver API returned HTTP 422 for /x: <3 characters>")
    }

    // MARK: - Helpers

    private func assertRedacted(_ typed: [String], _ message: String, _ expected: String,
                                _ reason: String = "", line: UInt = #line) {
        let redactor = SessionRedactor()
        redactor.record(typed.map { .text($0) })
        XCTAssertEqual(redactor.redact(message), expected, reason, line: line)
    }

    private static func nameOfActivity(_ title: String) -> String {
        XCTContext.runActivity(named: title) { $0.name }
    }

    /// Driving Appium, because the native driver cannot be created outside a UI test.
    private func driver(logCommandText: Bool) -> GptDriver {
        GptDriver(apiKey: "key",
                  appiumServerUrl: URL(string: "http://localhost:4723")!,
                  deviceName: "iPhone",
                  platform: "iOS",
                  platformVersion: "26.2",
                  logCommandText: logCommandText)
    }

    private static func keyData(_ keys: String) -> [String: Any] {
        ["actions": [[
            "type": "key",
            "id": "keyboard",
            "actions": keys.flatMap { key in
                [["type": "keyDown", "value": String(key)], ["type": "keyUp", "value": String(key)]]
            }
        ]]]
    }

    private struct Typing {
        var typed = ""
        var activities: [String] = []
        var xctestActivities: [String] = []
        var log: [String] = []
    }

    /// Runs the key actions through the executor and collects everything it writes. The log is
    /// read back from the system, so this covers how it is formatted and its privacy as well.
    /// In place of `XCUIElement.typeText`, an activity named like XCTest's is recorded and a
    /// keyboard event is created.
    private func type(_ keys: String,
                      charactersPerSecond: Int?,
                      hidesTypingFromXCTest: Bool = true,
                      redactor: SessionRedactor = SessionRedactor(),
                      xctestTitle: @escaping (String) -> String = { "Type '\($0)' into Application" }
    ) async throws -> Typing {
        let subsystem = "gptd-swift-tests-\(UUID().uuidString)"
        var result = Typing()
        let executor = NativeActionExecutor(app: { fatalError("Typing is replaced, so no app is needed") }(),
                                            logger: Logger(subsystem: subsystem, category: "test"),
                                            sessionIdProvider: { "session" },
                                            charactersPerSecond: charactersPerSecond,
                                            hidesTypingFromXCTest: hidesTypingFromXCTest,
                                            redactor: redactor,
                                            typeText: {
                                                result.typed += $0
                                                result.xctestActivities.append(Self.nameOfActivity(xctestTitle($0)))
                                                _ = KeyboardEvent(typing: $0)
                                            },
                                            recordActivity: { result.activities.append($0) })
        await executor.executeCommand(with: Self.keyData(keys), cacheHit: true)

        guard #available(iOS 15.0, *) else { throw XCTSkip("Reading the log back needs iOS 15") }
        result.log = try OSLogStore(scope: .currentProcessIdentifier)
            .getEntries(matching: NSPredicate(format: "subsystem == %@", subsystem))
            .map(\.composedMessage)
        return result
    }
}

/// The event XCTest sends to testmanagerd for typing, built the way XCTest does.
private struct KeyboardEvent {
    /// `other` is an event with a path, created without the methods the SDK hooks to hide the text.
    enum Parts { case all, path, record, other, none }

    let redacted: Bool
    let name: String

    /// Nil unless both parts are created.
    init?(typing text: String, parts: Parts = .all) {
        typealias InitPath = @convention(c) (AnyObject, Selector) -> Unmanaged<NSObject>
        typealias TypeText = @convention(c) (NSObject, Selector, NSString, Double, UInt64, Bool) -> Void
        typealias InitRecord = @convention(c) (AnyObject, Selector, NSString, UInt64, Int64) -> Unmanaged<NSObject>

        func new<T>(_ className: String, _ selector: String, _ type: T.Type,
                    _ call: (AnyObject, Selector, T) -> Unmanaged<NSObject>) -> NSObject? {
            guard let cls = NSClassFromString(className) as? NSObject.Type,
                  let instance = cls.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
                  let method = class_getInstanceMethod(cls, NSSelectorFromString(selector)) else { return nil }
            let implementation = unsafeBitCast(method_getImplementation(method), to: type)
            return call(instance, NSSelectorFromString(selector), implementation).takeUnretainedValue()
        }

        guard parts != .none else { return nil }
        guard parts != .other else {
            let other = (NSClassFromString("XCSynthesizedEventRecord") as? NSObject.Type)?.init()
            let path = new("XCPointerEventPath", "initForTextInput", InitPath.self, { $2($0, $1) })
            _ = other?.perform(NSSelectorFromString("addPointerEventPath:"), with: path)
            return nil
        }

        let record = parts == .path ? nil : new(
            "XCSynthesizedEventRecord", "initWithName:displayID:interfaceOrientation:",
            InitRecord.self, { $2($0, $1, "Type '\(text)'" as NSString, 0, 1) })
        guard parts != .record,
              let path = new("XCPointerEventPath", "initForTextInput", InitPath.self, { $2($0, $1) })
        else { return nil }

        let selector = NSSelectorFromString("typeText:atOffset:typingSpeed:shouldRedact:")
        guard let method = class_getInstanceMethod(Swift.type(of: path), selector) else { return nil }
        unsafeBitCast(method_getImplementation(method), to: TypeText.self)(path, selector, text as NSString, 0, 60, false)

        guard let event = (path.value(forKey: "pointerEvents") as? [NSObject])?.last,
              let redacted = event.value(forKey: "shouldRedact") as? Bool,
              let name = record?.value(forKey: "name") as? String else { return nil }
        self.redacted = redacted
        self.name = name
    }
}
