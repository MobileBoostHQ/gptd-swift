import OSLog
import XCTest
@testable import gptd_swift

/// Runs the driver against a real app and a stubbed server, and checks everything it wrote: the
/// names of all activities, XCTest's own included, and its lines in the system log.
final class TypingUITests: XCTestCase {
    private let plainText = "Kv5-typed"
    private let secureText = "Zq7-secret"
    private let marker = "PROMPTMARK"
    private var app: XCUIApplication!

    private var testStart = Date()

    override func setUpWithError() throws {
        testStart = Date()
        continueAfterFailure = true
        StubServer.install()
        ActivityNames.startRecording()
        app = XCUIApplication()
        app.launch()
    }

    func testTypedTextIsNotWritten() throws {
        for charactersPerSecond in [10, nil] as [Int?] {
            let driver = GptDriver(apiKey: "stub-api-key", nativeApp: app, charactersPerSecond: charactersPerSecond)
            try type(with: driver)
        }

        let written = try written()
        XCTAssertTrue(written.contains("Type 1 character"))
        XCTAssertTrue(written.contains("Type 11 characters"))
        XCTAssertEqual(written.filter { $0.contains("may record typed text") }, [], "All hooks are used")
        XCTAssertTrue(written.contains { $0.contains("Execute") && $0.contains(marker) }, "Commands are shown by default")
        assertNothingContains([plainText, secureText, "stub-api-key"], in: written)
    }

    func testCommandsAreNotWrittenWhenTurnedOff() throws {
        let driver = GptDriver(apiKey: "stub-api-key", nativeApp: app, charactersPerSecond: nil, logCommandText: false)
        let command = "Do \(marker)"
        struct Failure: LocalizedError { let errorDescription: String? }
        let fail = { throw Failure(errorDescription: command) }
        let raise = { NSException(name: .genericException, reason: command, userInfo: nil).raise() }

        try type(with: driver)

        StubServer.executeReplies = [StubServer.done, StubServer.done]
        try driver.execute(command, nativeAction: {})
        try driver.execute(command, nativeAction: fail)
        try driver.execute(command, nativeAction: raise)
        try driver.assert(command, nativeAction: {})
        try driver.assert(command, nativeAction: fail)
        try driver.assertBulk([command], nativeAction: fail)
        _ = try driver.checkBulk([command], nativeAction: fail)

        StubServer.refusesNativeSteps = true
        try driver.execute(command, nativeAction: {})
        StubServer.refusesNativeSteps = false

        StubServer.executeReplies = [(422, ["detail": "Cannot run \(command)"])]
        XCTAssertThrowsError(try driver.execute(command))

        StubServer.executeReplies = [StubServer.failure("Could not finish \(command)")]
        XCTAssertThrowsError(try driver.execute(command))

        StubServer.assertionResult = false
        XCTAssertThrowsError(try driver.assert(command, maxRetries: 1, retryDelay: 0.1)) {
            XCTAssertFalse("\($0)".contains(self.marker))
        }
        XCTAssertThrowsError(try driver.assertBulk([command], maxRetries: 0)) {
            XCTAssertFalse("\($0)".contains(self.marker))
        }

        StubServer.refusesAssertions = true
        XCTAssertThrowsError(try driver.assert(command, maxRetries: 1, retryDelay: 0.1))

        assertNothingContains([marker, plainText, secureText], in: try written())
    }

    /// The server can quote what was typed, and so can the next command.
    func testTypedTextIsRemovedFromWhatFollows() throws {
        let driver = GptDriver(apiKey: "stub-api-key", nativeApp: app, charactersPerSecond: nil)
        app.secureTextFields["secure"].tap()
        StubServer.executeReplies = [StubServer.typing(secureText, status: "success")]
        try driver.execute("Fill the secure field")

        StubServer.executeReplies = [
            StubServer.done,
            (422, ["detail": "Cannot run \(secureText) for stub-api-key"]),
            // The log line about an unknown group names its type.
            (200, ["status": "success", "cache_hit": false, "commands": [
                ["method": "POST", "url": "/actions", "data": ["actions": [["type": secureText, "actions": [Any]()]]]],
                // So does the one about a command without data, with its endpoint.
                ["method": "POST", "url": "/\(secureText)"]
            ]])
        ]
        try driver.execute("Look for \(secureText)")
        XCTAssertThrowsError(try driver.execute("Continue")) {
            XCTAssertTrue("\($0)".contains("Cannot run <10 characters> for <API key>"), "\($0)")
        }
        try driver.execute("Continue")

        let written = try written()
        XCTAssertTrue(written.contains("GPTDriver Execute: Look for <10 characters>"))
        XCTAssertTrue(written.contains { $0.contains("command=Look for <10 characters>") })
        XCTAssertTrue(written.contains { $0.contains("groupType=<10 characters>") })
        XCTAssertTrue(written.contains { $0.contains("endpoint=/<10 characters>") })
        assertNothingContains([secureText, "stub-api-key"], in: written)
    }

    /// Without keyboard focus XCTest records a failure and types nothing.
    func testTypingWithoutFocusDoesNotWarn() throws {
        let driver = GptDriver(apiKey: "stub-api-key", nativeApp: app, charactersPerSecond: nil)
        StubServer.executeReplies = [StubServer.typing(secureText, status: "success")]
        // XCTest ends the test method with the expected failure, so the checks are in a teardown block.
        addTeardownBlock { [self] in
            let written = try written()
            XCTAssertTrue(written.contains("Type 10 characters"), "\(written)")
            XCTAssertTrue(written.contains("Retrying to type 10 characters"), "\(written)")
            XCTAssertEqual(written.filter { $0.contains("may record typed text") }, [])
            assertNothingContains([secureText], in: written)
        }
        let options = XCTExpectedFailure.Options()
        options.issueMatcher = { $0.compactDescription.contains("keyboard focus") }
        XCTExpectFailure("Nothing has keyboard focus", options: options) { try? driver.execute("Fill a field") }
    }

    /// The parts of a text typed with raw line breaks are found one by one.
    func testLinesAreRemovedFromErrors() throws {
        let driver = GptDriver(apiKey: "stub-api-key", nativeApp: app, charactersPerSecond: nil)
        app.textFields["plain"].tap()
        StubServer.executeReplies = [StubServer.typing("Ml9-first\tMl9-second", status: "inProgress"),
                                     StubServer.failure("Expected 'Ml9-second' after 'Ml9-first'")]
        XCTAssertThrowsError(try driver.execute("Fill the form")) {
            XCTAssertTrue("\($0)".contains("Expected '<10 characters>' after '<9 characters>'"), "\($0)")
        }
        assertNothingContains(["Ml9-"], in: try written())
    }

    func testRefusedAppiumTypingIsNotQuoted() throws {
        let driver = GptDriver(apiKey: "stub-api-key", appiumServerUrl: URL(string: "http://localhost:4723")!,
                               deviceName: "iPhone", platform: "iOS", platformVersion: "26.2")
        StubServer.executeReplies = [StubServer.typing(secureText, status: "success")]
        XCTAssertThrowsError(try driver.execute("Fill the secure field")) {
            XCTAssertTrue("\($0)".hasSuffix("invalid argument"), "\($0)")
        }
        assertNothingContains([StubServer.appiumEcho], in: try written())
    }

    // MARK: - Helpers

    /// Types into both fields, checks the app received it, and lets the server quote it back.
    private func type(with driver: GptDriver) throws {
        let plainField = app.textFields["plain"]
        let secureField = app.secureTextFields["secure"]
        app.terminate()
        app.launch()

        plainField.tap()
        StubServer.executeReplies = [StubServer.typing(plainText + "x\u{E003}", status: "success")]
        try driver.execute("Fill the plain field \(marker)")
        // iOS 27 can report the old value for a moment after the last key, also without the SDK.
        // Not an XCTest expectation, because that would write the text into an activity name.
        let deadline = Date().addingTimeInterval(5)
        while plainField.value as? String != plainText, Date() < deadline { usleep(200_000) }
        XCTAssertEqual(plainField.value as? String, plainText)

        secureField.tap()
        // One command per character, the way one-time code boxes are filled.
        StubServer.executeReplies = secureText.map { StubServer.typing(String($0), status: "inProgress") }
            + [StubServer.failure("Could not submit \(secureText)")]
        XCTAssertThrowsError(try driver.execute("Fill the secure field \(marker)")) {
            XCTAssertFalse("\($0)".contains(self.secureText), "\($0)")
            XCTAssertTrue("\($0)".contains("Could not submit"), "\($0)")
        }
        XCTAssertEqual(app.staticTexts["reversed"].label, String(secureText.reversed()))
    }

    private func written() throws -> [String] {
        ActivityNames.recorded + (try log())
    }

    private func log() throws -> [String] {
        let log = try OSLogStore(scope: .currentProcessIdentifier)
            .getEntries(matching: NSPredicate(format: "subsystem == %@", "com.gptdriver"))
            .filter { $0.date >= testStart }
            .map(\.composedMessage)
        XCTAssertFalse(log.isEmpty)
        return log
    }

    private func assertNothingContains(_ secrets: [String], in written: [String]) {
        for line in Set(written) {
            XCTAssertFalse(secrets.contains(where: line.contains), "Written: \(line)")
        }
    }
}

/// Collects the names activities end up with.
private enum ActivityNames {
    static var recorded: [String] = []
    private static var installed = false

    static func startRecording() {
        recorded = []
        guard !installed else { return }
        installed = true
        // Installed before the SDK's own hook, which therefore runs first.
        let selector = NSSelectorFromString("setTitle:")
        guard let method = class_getInstanceMethod(NSClassFromString("XCActivityRecord"), selector) else {
            return XCTFail("XCTest records activities in another way")
        }
        typealias SetTitle = @convention(c) (AnyObject, Selector, NSString) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: SetTitle.self)
        let replacement: @convention(block) (AnyObject, NSString) -> Void = { record, title in
            recorded.append(title as String)
            original(record, selector, title)
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}

/// Answers every request of the SDK, so nothing leaves the machine.
private final class StubServer: URLProtocol {
    typealias Reply = (status: Int, body: [String: Any])

    static var executeReplies: [Reply] = []
    static var assertionResult = true
    static var refusesNativeSteps = false
    static var refusesAssertions = false
    static let appiumEcho = "Bad key action: Z, q, 7"
    static let done: Reply = (200, ["status": "success", "cache_hit": false, "commands": [Any]()])

    static func typing(_ keys: String, status: String) -> Reply {
        let actions = keys.map { ["type": "keyDown", "value": String($0)] }
        return (200, ["status": status, "cache_hit": false, "commands": [
            ["method": "POST", "url": "/actions", "data": ["actions": [["type": "key", "id": "k", "actions": actions]]]]
        ]])
    }

    static func failure(_ reason: String) -> Reply {
        (200, ["status": "failed", "cache_hit": false, "commands": [["method": "POST", "url": "", "data": reason]]])
    }

    private static var installed = false

    static func install() {
        executeReplies = []
        assertionResult = true
        refusesNativeSteps = false
        refusesAssertions = false
        guard !installed else { return }
        installed = true
        let type: AnyClass = URLSessionConfiguration.self
        method_exchangeImplementations(
            class_getClassMethod(type, #selector(getter: URLSessionConfiguration.default))!,
            class_getClassMethod(type, #selector(URLSessionConfiguration.stubbed))!)
    }

    private func reply() -> Reply {
        switch request.url!.lastPathComponent {
        case "create": return (200, ["sessionId": "stub-session"])
        case "execute": return Self.executeReplies.isEmpty ? Self.done : Self.executeReplies.removeFirst()
        case "assert" where Self.refusesAssertions: return (422, ["detail": "Refused PROMPTMARK"])
        case "assert": return (200, ["results": ["Do PROMPTMARK": Self.assertionResult]])
        case "log_code_execution" where Self.refusesNativeSteps: return (422, ["detail": "Refused PROMPTMARK"])
        case "session": return (200, ["value": ["sessionId": "stub-appium"]])
        case "rect": return (200, ["value": ["width": 402, "height": 874]])
        case "actions": return (400, ["value": ["error": "invalid argument", "message": Self.appiumEcho]])
        default: return (200, [:])
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let reply = reply()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply.body))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private extension URLSessionConfiguration {
    @objc class func stubbed() -> URLSessionConfiguration {
        let configuration = stubbed()
        configuration.protocolClasses = [StubServer.self]
        return configuration
    }
}
