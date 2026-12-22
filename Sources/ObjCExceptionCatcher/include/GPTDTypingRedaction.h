#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Runs `block`, which types `text` into the app, without XCTest writing down what it types.
///
/// `-[XCUIElement typeText:]` puts the string in the name of the activity it records
/// ("Type 'hello' into ..."), which ends up in the xcodebuild log and in the result bundle,
/// attaches an archive of the keyboard event that a failing test keeps, and hands the string to
/// testmanagerd, which writes it to the system log. Inside the block the activity says how many
/// characters are typed, the archive is not attached, and testmanagerd is asked to redact the
/// string, which it supports but XCTest offers no public way to request. How the text is typed
/// does not change.
///
/// Scoped to the calling thread and to the block. The hooks are installed on first use and look
/// XCTest's internals up at runtime: if a future Xcode renames one, the block still runs and only
/// that piece stops being hidden.
///
/// @return NO if the text may have been recorded: one of those pieces was not found, or XCTest
///         named no activity after the text, which means it now records typing in another way.
FOUNDATION_EXPORT BOOL GPTDTypeWithoutRecordingText(NSString *text, NS_NOESCAPE void (^block)(void));

NS_ASSUME_NONNULL_END
