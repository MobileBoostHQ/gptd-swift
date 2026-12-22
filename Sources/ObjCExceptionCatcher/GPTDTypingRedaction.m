#import "GPTDTypingRedaction.h"
#import <objc/runtime.h>

// Set to the number of characters being typed while a block runs, absent otherwise.
static NSString * const kTypingKey = @"GPTDTypingCharacterCount";

static NSNumber *GPTDTypingCharacterCount(void) {
    return NSThread.currentThread.threadDictionary[kTypingKey];
}

/// XCTest's own wording for typing is "Type '<text>' into <element>", or "Retrying `Type ...`"
/// when the first attempt found no keyboard focus. Anything else is left alone.
static NSString *GPTDTitleWithoutTypedText(NSString *title) {
    NSNumber *count = GPTDTypingCharacterCount();
    if (count == nil || ![title containsString:@"Type '"]) {
        return title;
    }
    NSString *what = count.unsignedIntegerValue == 1
        ? @"1 character"
        : [NSString stringWithFormat:@"%@ characters", count];
    return [title hasPrefix:@"Retrying"]
        ? [NSString stringWithFormat:@"Retrying to type %@", what]
        : [NSString stringWithFormat:@"Type %@", what];
}

#pragma mark - Replacements

typedef void (*SetTitleIMP)(id, SEL, NSString *);
static SetTitleIMP sOriginalSetTitle = NULL;

static void gptd_setTitle(id self, SEL _cmd, NSString *title) {
    sOriginalSetTitle(self, _cmd, GPTDTitleWithoutTypedText(title));
}

/// The part of XCTAttachment needed here, so this target does not have to link XCTest.
@protocol GPTDAttachment <NSObject>
- (NSString *)uniformTypeIdentifier;
@end

typedef void (*AddAttachmentIMP)(id, SEL, id<GPTDAttachment>);
static AddAttachmentIMP sOriginalAddAttachment = NULL;

/// XCTest attaches an archive of the event, text included, and keeps it when the test fails.
static void gptd_addAttachment(id self, SEL _cmd, id<GPTDAttachment> attachment) {
    if (GPTDTypingCharacterCount() != nil
        && [attachment.uniformTypeIdentifier.lowercaseString containsString:@"synthesized"]) {
        return;
    }
    sOriginalAddAttachment(self, _cmd, attachment);
}

typedef void (*TypeTextIMP)(id, SEL, NSString *, double, unsigned long long, BOOL);
static TypeTextIMP sOriginalTypeText = NULL;

static void gptd_typeText(id self, SEL _cmd, NSString *text, double offset,
                          unsigned long long speed, BOOL shouldRedact) {
    BOOL redact = shouldRedact || GPTDTypingCharacterCount() != nil;
    sOriginalTypeText(self, _cmd, text, offset, speed, redact);
}

// An init method consumes its receiver and returns an owned object. ARC only knows that from the
// selector, so a plain function has to spell it out.
typedef id (*InitRecordIMP)(__attribute__((ns_consumed)) id, SEL, NSString *,
                            unsigned long long, long long) __attribute__((ns_returns_retained));
static InitRecordIMP sOriginalInitRecord = NULL;

static __attribute__((ns_returns_retained)) id gptd_initRecord(__attribute__((ns_consumed)) id self,
                                                                SEL _cmd,
                                                                NSString *name,
                                                                unsigned long long displayID,
                                                                long long orientation) {
    return sOriginalInitRecord(self, _cmd, GPTDTitleWithoutTypedText(name), displayID, orientation);
}

#pragma mark - Installation

/// The method, provided its arguments still have the types the replacement expects. `types` holds
/// one encoding character per argument after self and _cmd.
static Method GPTDFindMethod(NSString *className, NSString *selectorName, const char *types) {
    Class cls = NSClassFromString(className);
    Method method = cls ? class_getInstanceMethod(cls, NSSelectorFromString(selectorName)) : NULL;
    if (method == NULL || method_getNumberOfArguments(method) != strlen(types) + 2) {
        return NULL;
    }
    for (unsigned int index = 0; index < strlen(types); index++) {
        char *actual = method_copyArgumentType(method, index + 2);
        // BOOL is encoded as 'B' or 'c' depending on the architecture.
        BOOL matches = actual != NULL
            && (actual[0] == types[index] || (types[index] == 'B' && actual[0] == 'c'));
        free(actual);
        if (!matches) { return NULL; }
    }
    return method;
}

/// Returns whether every replacement is in place.
static BOOL GPTDInstallTypingRedaction(void) {
    static BOOL complete = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // The original is stored before the replacement goes live, so it can never be called as NULL.
        Method setTitle = GPTDFindMethod(@"XCActivityRecord", @"setTitle:", "@");
        if (setTitle) {
            sOriginalSetTitle = (SetTitleIMP)method_getImplementation(setTitle);
            method_setImplementation(setTitle, (IMP)gptd_setTitle);
        }

        Method addAttachment = GPTDFindMethod(@"XCActivityRecord", @"addAttachment:", "@");
        if (addAttachment) {
            sOriginalAddAttachment = (AddAttachmentIMP)method_getImplementation(addAttachment);
            method_setImplementation(addAttachment, (IMP)gptd_addAttachment);
        }

        Method typeText = GPTDFindMethod(@"XCPointerEventPath",
                                         @"typeText:atOffset:typingSpeed:shouldRedact:", "@dQB");
        if (typeText) {
            sOriginalTypeText = (TypeTextIMP)method_getImplementation(typeText);
            method_setImplementation(typeText, (IMP)gptd_typeText);
        }

        Method initRecord = GPTDFindMethod(@"XCSynthesizedEventRecord",
                                           @"initWithName:displayID:interfaceOrientation:", "@Qq");
        if (initRecord) {
            sOriginalInitRecord = (InitRecordIMP)method_getImplementation(initRecord);
            method_setImplementation(initRecord, (IMP)gptd_initRecord);
        }

        complete = setTitle && addAttachment && typeText && initRecord;
    });
    return complete;
}

BOOL GPTDTypeWithoutRecordingText(NSUInteger characterCount, NS_NOESCAPE void (^block)(void)) {
    BOOL complete = GPTDInstallTypingRedaction();

    NSMutableDictionary *threadDictionary = NSThread.currentThread.threadDictionary;
    NSNumber *previous = threadDictionary[kTypingKey];
    threadDictionary[kTypingKey] = @(characterCount);
    @try {
        block();
    } @finally {
        threadDictionary[kTypingKey] = previous; // nil removes the entry
    }
    return complete;
}
