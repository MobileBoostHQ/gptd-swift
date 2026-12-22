# gptd-swift

A Swift package to utilize GPT Driver for executing commands on iOS devices.

## Overview

**gptd-swift** provides a convenient way to execute natural language commands via GPT Driver on your app. It runs either directly against XCUITest or through a remote Appium server. It's designed for developers who want to integrate these capabilities into their iOS projects.

## Features

- **Session Management:** Automatically starts and manages sessions.
- **Screenshot Capture:** Uses built-in iOS APIs to capture and process screenshots.
- **Command Execution:** Based on natural language instructions and screenshots executes commands on the device.
- **Native-First Execution:** Run your own XCUITest code with automatic AI fallback when it fails.
- **Assertions and Extraction:** Verify screen state and pull values off the screen in natural language.

## Installation

Add this package in Xcode by navigating to **File > Swift Packages > Add Package Dependency** and entering the repository URL

## Usage

Reach out to us at [mobileboost.io](https://mobileboost.io) to get your API key.

All methods are synchronous and throwing, so call them with `try` from your test methods.

### Setup

```swift
import gptd_swift
import XCTest

final class MyUITests: XCTestCase {
    let app = XCUIApplication()
    var gptDriver: GptDriver!

    override func setUpWithError() throws {
        app.launch()
        gptDriver = GptDriver(apiKey: "YOUR_API_KEY", nativeApp: app)
    }
}
```

To drive a device through a remote Appium server instead:

```swift
let gptDriver = GptDriver(
    apiKey: "YOUR_API_KEY",
    appiumServerUrl: URL(string: "http://localhost:4723")!,
    deviceName: "iPhone 15 Pro",
    platform: "iOS",
    platformVersion: "18.2"
)
```

The live session URL is printed on session creation and is also available via `gptDriver.sessionURL` or the `onSessionCreated` callback.

It is also recorded as an XCTest activity, so it appears in the `xcodebuild` log and in the `.xcresult` on simulators, physical devices and device farms such as Firebase Test Lab, where the test runner's stdout is not captured:

```
t =    12.34s GPTDriver Live Session URL: https://app.mobileboost.io/gpt-driver/sessions/<id>
...
t =    98.76s GPTDriver Session success: https://app.mobileboost.io/gpt-driver/sessions/<id>
```

On Buildkite, grep the xcodebuild output for `GPTDriver Live Session URL` and pass the match to `buildkite-agent annotate` to surface it at the top of the build.

### Executing commands

```swift
try gptDriver.execute("Tap the first 'Add to Cart' button")
```

### Native-first execution with AI fallback

Pass a `nativeAction` closure to run your own XCUITest code first. If it succeeds, the step is recorded and the test moves on without an AI round trip. If it throws, raises an Objective-C exception, or hits a failing `XCTAssert`, the SDK falls back to executing the natural language command with AI.

```swift
func searchFor(_ query: String) throws {
    try gptDriver.execute("Tap on Search, type '\(query)', and submit", nativeAction: {
        let searchField = app.textFields["Navigation.TopNav.SearchBar.Input.Aid"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 15))
        searchField.tap()
        searchField.typeText(query)
        app.keyboards.buttons["Search"].tap()
    })
}
```

XCTest assertion failures inside the closure are intercepted and are **not** recorded as test failures, since the AI fallback takes over. Only a failure of the fallback itself fails the test.

The natural language command is not just a fallback, it is also the label the step carries in the session recording, so keep it descriptive of what the native code does.

`nativeAction` works the same way for assertions and checks:

```swift
try gptDriver.assert("Verify 'Haul Away' option is visible", nativeAction: {
    XCTAssertTrue(app.staticTexts["Haul Away"].waitForExistence(timeout: 5))
})

try gptDriver.assertBulk([
    "The subtotal is visible",
    "The grand total is visible"
], nativeAction: {
    XCTAssertTrue(app.staticTexts["Subtotal"].exists)
    XCTAssertTrue(app.staticTexts["Grand Total"].exists)
})

// If the closure succeeds, every condition is reported as true.
let results = try gptDriver.checkBulk(["Cart badge shows 1"], nativeAction: {
    XCTAssertEqual(app.buttons["TabBar.Cart.Aid"].value as? String, "1")
})
```

#### Native steps in the session recording

Successful `nativeAction` blocks are reported to the GPT Driver backend so they appear as steps in the session recording alongside AI-driven steps. Each report captures and uploads a screenshot taken just before the closure runs.

Reporting is best-effort telemetry. If the screenshot or the upload fails, a warning is logged and the test continues.

For tests with many native steps, the per-step screenshot and upload is the main cost of this visibility. Turn it off to trade the session recording for speed:

```swift
let gptDriver = GptDriver(
    apiKey: "YOUR_API_KEY",
    nativeApp: app,
    logNativeExecutions: false
)
```

With `logNativeExecutions: false`, native blocks still run and still fall back to AI on failure, they just leave no entry in the session. Steps that run via the AI fallback are always recorded regardless of this flag.

### Assertions and extraction

```swift
try gptDriver.assert("The cart shows one item")

try gptDriver.assertBulk([
    "The subtotal equals $499",
    "Grand Total is correctly calculated"
])

let results = try gptDriver.checkBulk(["A promo banner is visible"])

let costs = try gptDriver.extract(["cost of item", "cost of haul away"])
let itemCost = costs["cost of item"]
```

`assert` and `assertBulk` fail the test when a condition is not met. `checkBulk` returns the results instead so you can branch on them.

### When the API refuses a call

Every SDK method throws `GPTDriverError`. When the API refuses a request, the error is `.httpError` and carries the status code, the endpoint and the server's own message, so a CI log says what went wrong:

```
GPT Driver API returned HTTP 429 for /sessions/create: Maximum number of parallel sessions (16) reached for this organisation. Sessions free up as running tests finish.
```

Branch on it if a particular refusal needs its own handling:

```swift
do {
    try gptDriver.execute("Tap Checkout")
} catch GPTDriverError.httpError(let statusCode, _, let detail) where statusCode == 429 {
    throw XCTSkip("No GPT Driver capacity right now: \(detail)")
}
```

The ones worth knowing:

| Status | What it means | Retried by the SDK |
|---|---|---|
| `429` | Your organisation is at its parallel session cap | yes |
| `503` | The API is shedding load | yes |
| `5xx`, `408` | Transient server or gateway failure | yes |
| `401` | The API key is not valid | no |
| `402` | The organisation is past its booked AI volume | no |

`.invalidResponse` now means only what its name says: the call succeeded but the body was not the shape the SDK expected.

#### Retries

Retryable failures are attempted three times. When the response carries a `Retry-After`, the SDK waits for as long as it asks rather than using its own backoff, in either form the standard allows (a number of seconds, or an HTTP date). That matters for `429`: capacity frees up on a fixed window, so retrying sooner than the server suggests just spends the attempts inside a window that is already full.

A single wait is capped at 60 seconds and one request will not spend more than 90 seconds in total waiting, so a long `Retry-After` cannot outlast the `timeout` you passed to the calling method. Without a `Retry-After`, the SDK falls back to exponential backoff starting at 2 seconds.

### Session status

```swift
try gptDriver.setSessionSucceeded()
try gptDriver.setSessionFailed()
```

Assertion failures mark the session as failed automatically.

### Typing

The SDK types text one character at a time, pausing between characters so that apps doing work on every keystroke can keep up. Without that pause, apps can drop characters when keystrokes arrive faster than they are processed, and a 10-digit value ends up only partially entered. Text fields with a formatting delegate, and React Native or Flutter inputs crossing a bridge, are the most affected.

The default is 10 characters per second. Lower it if characters still go missing, which is most likely on slow or heavily loaded devices such as those in cloud device farms:

```swift
let gptDriver = GptDriver(
    apiKey: "YOUR_API_KEY",
    nativeApp: app,
    charactersPerSecond: 5
)
```

The pause falls between characters rather than after each one, so typing costs `(length - 1) / charactersPerSecond` seconds. At the default rate a 10-character entry adds roughly 0.9 seconds.

Pass `nil` to type each string in a single `typeText` call instead:

```swift
let gptDriver = GptDriver(
    apiKey: "YOUR_API_KEY",
    nativeApp: app,
    charactersPerSecond: nil
)
```

That is faster and is how the SDK behaved before this setting existed, but it is also what causes the dropped characters described above.

### What reaches your logs

**If a command contains a secret, pass `logCommandText: false`.** Commands and assertions are shown in full by default, in the system log and in test activity names, because they are what makes a log readable:

```swift
let gptDriver = GptDriver(
    apiKey: "YOUR_API_KEY",
    nativeApp: app,
    logCommandText: false
)
```

Logs, activity names and the error of a failed assertion then show their length instead. They are still sent to the backend and shown in the session recording. When a step fails, the error you catch still carries the backend's explanation, which may quote the command.

The text the SDK types is shown by its length, whatever `logCommandText` is:

```
t =    21.40s GPTDriver Typing Text: <12 characters>⏎
```

Text that comes back from the server, and log lines and activity names written after typing, are searched for what the session typed, commands and assertions included. This is best effort:

- One or two ordinary words are only replaced inside quotes. Otherwise typing "password" would make "Could not find the password field" unreadable. A password that is a plain word can therefore stay visible in a message that does not quote it.
- A number is not replaced inside a longer number: showing "51234567" as "5<4 characters>67" would say which digits were typed. A typed number therefore stays visible where other digits directly precede or follow it.
- One or two characters are never replaced on their own.
- A text is also found with one level of escaping: JSON (`\"`, `\/`, `\n`, `\u003c`), URL (`%40`, and `+` for a space) or HTML (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;` and numbers such as `&#39;`). Other HTML names, several levels (JSON inside JSON), a mix of them within one text, and other encodings such as Base64 are not recognised.
- A text that the message shortens or splits ("1234 5678" for "12345678") is not recognised. The lines of a text with line breaks or tabs are also found separately.
- The latest 1,000 typed pieces are remembered. A message that takes too long to check, because much of it resembles them, is replaced as a whole.
- Typed text is forgotten when the same driver starts a new session. A later message that repeats text from the previous session shows it.

XCTest records typing itself, in an activity ("Type '...' into ..."), in an attachment of a failing test and in the system log. While the SDK types, it hooks XCTest to hide the text there too. The hooks rely on XCTest internals. If an Xcode version changes them, typing still works, the text may be recorded again, and the test log shows a "GPTDriver Warning" activity, once per session. Two changes go unnoticed: if XCTest attaches its record of the typing in another way, or creates the keyboard event without any of the methods the SDK knows.

If the hooks get in your way, switch them off with the environment variable `GPTDRIVER_DISABLE_TYPING_HOOKS=1` in the test runner. They are then never installed, and XCTest records typed text as usual. From the command line, `xcodebuild` passes on variables with this prefix:

```
TEST_RUNNER_GPTDRIVER_DISABLE_TYPING_HOOKS=1 xcodebuild test ...
```

The SDK does not hide:

- Text that your own code types, for example in a `nativeAction`.
- Taps. Logs and activity names show where the SDK taps, so the taps on an on-screen PIN pad can be read as digits.
- The logs of the Appium server, if you use one. It receives the text to type and may log it.
- What is sent to the backend. Commands and assertions are sent in full, also with `logCommandText: false`, and so are the commands reported for a successful `nativeAction`. The session shows them.
- What is on screen. Screenshots and screen recordings show it, and XCTest's own diagnostics can include the contents of ordinary text fields. iOS masks secure text fields, but can show the last typed character for a moment.

### Caching

Pass a `CachingMode` to reuse previously recorded interactions instead of querying the AI on every step:

```swift
let gptDriver = GptDriver(
    apiKey: "YOUR_API_KEY",
    nativeApp: app,
    cachingMode: .interactionRegion,
    testId: "add-to-cart-haul-away"
)
```

Available modes are `.none` (default), `.interactionRegion`, and `.fullScreen`. `execute` accepts a `cachingMode` argument to override the mode for a single step. Setting `testId` improves cache matching across runs of the same test.

Each successful (or auto-completed) session becomes the baseline that later runs of the same test replay. To run a session that uses the cache but never replaces that baseline, for example an experimental variant of a test, pass `excludeFromBaseline: true`:

```swift
let gptDriver = GptDriver(
    apiKey: "YOUR_API_KEY",
    nativeApp: app,
    cachingMode: .interactionRegion,
    testId: "add-to-cart-haul-away",
    excludeFromBaseline: true
)
```

### Session metadata

Pass `metadata` to record your own key/values on the session - anything your CI knows and the SDK does not:

```swift
let gptDriver = GptDriver(
    apiKey: "YOUR_API_KEY",
    nativeApp: app,
    metadata: [
        "branch": ProcessInfo.processInfo.environment["BUILDKITE_BRANCH"] ?? "unknown",
        "job": ProcessInfo.processInfo.environment["BUILDKITE_JOB_ID"] ?? "unknown"
    ]
)
```

Nothing in the SDK or the backend interprets these. They are stored on the session so a run can be found again, and so reporting can be sliced by them - failure rates on `master` only, say. Keys are free-form, values are strings; `language` and `version` are reserved for the SDK's own identity and cannot be overridden.

## License

This project is licensed under the Business Source License. See the LICENSE file for details.
