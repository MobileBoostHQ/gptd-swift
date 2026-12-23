#import "GPTDTypingRedaction.h"
#import <objc/runtime.h>

/// What is being typed on the current thread while a block runs.
@interface GPTDTypingScope : NSObject
@property (nonatomic, copy) NSString *text;
@property (nonatomic) BOOL rewroteTitle;
@property (nonatomic) BOOL createdEvent;
@property (nonatomic) BOOL redactedEvent;
@property (nonatomic) BOOL namedEvent;
@end

@implementation GPTDTypingScope
@end

static NSString * const kScopeKey = @"GPTDTypingScope";

static GPTDTypingScope *GPTDCurrentScope(void) {
    return NSThread.currentThread.threadDictionary[kScopeKey];
}

/// Counts what a person would call characters, like Swift does.
static NSString *GPTDCharacterCount(NSString *text) {
    __block NSUInteger count = 0;
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length)
                             options:NSStringEnumerationByComposedCharacterSequences
                                     | NSStringEnumerationSubstringNotRequired
                          usingBlock:^(NSString *substring, NSRange range, NSRange enclosing, BOOL *stop) {
        count++;
    }];
    return count == 1 ? @"1 character" : [NSString stringWithFormat:@"%lu characters", (unsigned long)count];
}

/// XCTest's own wording for typing is "Type '<text>' into <element>", or "Retrying `Type ...`"
/// when the first attempt found no keyboard focus; long texts are cut short. Should the wording
/// change, the text itself is still recognised: in quotes, or anywhere if it is long enough not
/// to be part of another word by chance.
///
/// `found` is set if the text was recognised in quotes.
static NSString *GPTDTitleWithoutTypedText(NSString *title, BOOL *found) {
    GPTDTypingScope *scope = GPTDCurrentScope();
    if (scope == nil || scope.text.length == 0 || title == nil) {
        return title;
    }
    NSString *count = GPTDCharacterCount(scope.text);
    if ([title containsString:@"Type '"]) {
        *found = YES;
        return [title hasPrefix:@"Retrying"]
            ? [@"Retrying to type " stringByAppendingString:count]
            : [@"Type " stringByAppendingString:count];
    }

    NSString *placeholder = [NSString stringWithFormat:@"<%@>", count];
    for (NSArray<NSString *> *quotes in @[@[@"'", @"'"], @[@"\"", @"\""], @[@"“", @"”"], @[@"‘", @"’"], @[@"`", @"`"]]) {
        NSString *quoted = [NSString stringWithFormat:@"%@%@%@", quotes[0], scope.text, quotes[1]];
        if ([title containsString:quoted]) {
            *found = YES;
            title = [title stringByReplacingOccurrencesOfString:quoted withString:placeholder];
        }
    }
    return scope.text.length < 4
        ? title
        : [title stringByReplacingOccurrencesOfString:scope.text withString:placeholder];
}

#pragma mark - Replacements

typedef void (*SetTitleIMP)(id, SEL, NSString *);
static SetTitleIMP sOriginalSetTitle = NULL;

static void gptd_setTitle(id self, SEL _cmd, NSString *title) {
    BOOL found = NO;
    title = GPTDTitleWithoutTypedText(title, &found);
    if (found) { GPTDCurrentScope().rewroteTitle = YES; }
    sOriginalSetTitle(self, _cmd, title);
}

/// The part of XCTAttachment needed here, so this target does not have to link XCTest.
@protocol GPTDAttachment <NSObject>
- (NSString *)uniformTypeIdentifier;
@end

typedef void (*AddAttachmentIMP)(id, SEL, id<GPTDAttachment>);
static AddAttachmentIMP sOriginalAddAttachment = NULL;

/// XCTest attaches an archive of the event, text included, and keeps it when the test fails.
static void gptd_addAttachment(id self, SEL _cmd, id<GPTDAttachment> attachment) {
    if (GPTDCurrentScope() != nil
        && [attachment.uniformTypeIdentifier.lowercaseString containsString:@"synthesized"]) {
        return;
    }
    sOriginalAddAttachment(self, _cmd, attachment);
}

typedef void (*TypeTextIMP)(id, SEL, NSString *, double, unsigned long long, BOOL);
static TypeTextIMP sOriginalTypeText = NULL;

static void gptd_typeText(id self, SEL _cmd, NSString *text, double offset,
                          unsigned long long speed, BOOL shouldRedact) {
    GPTDTypingScope *scope = GPTDCurrentScope();
    scope.createdEvent = YES;
    scope.redactedEvent = YES;
    sOriginalTypeText(self, _cmd, text, offset, speed, shouldRedact || scope != nil);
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
    GPTDTypingScope *scope = GPTDCurrentScope();
    scope.createdEvent = YES;
    scope.namedEvent = YES;
    BOOL found = NO;
    return sOriginalInitRecord(self, _cmd, GPTDTitleWithoutTypedText(name, &found), displayID, orientation);
}

typedef void (*AddPathIMP)(id, SEL, id);
static AddPathIMP sOriginalAddPath = NULL;

/// Changes nothing. Every event needs a path, so this notices one that was not created through the
/// two methods above.
static void gptd_addPath(id self, SEL _cmd, id path) {
    GPTDCurrentScope().createdEvent = YES;
    sOriginalAddPath(self, _cmd, path);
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

        Method addPath = GPTDFindMethod(@"XCSynthesizedEventRecord", @"addPointerEventPath:", "@");
        if (addPath) {
            sOriginalAddPath = (AddPathIMP)method_getImplementation(addPath);
            method_setImplementation(addPath, (IMP)gptd_addPath);
        }

        complete = setTitle && addAttachment && typeText && initRecord && addPath;
    });
    return complete;
}

BOOL GPTDTypeWithoutRecordingText(NSString *text, NS_NOESCAPE void (^block)(void)) {
    BOOL complete = GPTDInstallTypingRedaction();

    GPTDTypingScope *scope = [GPTDTypingScope new];
    scope.text = text;
    NSMutableDictionary *threadDictionary = NSThread.currentThread.threadDictionary;
    GPTDTypingScope *previous = threadDictionary[kScopeKey];
    threadDictionary[kScopeKey] = scope;
    @try {
        block();
    } @finally {
        threadDictionary[kScopeKey] = previous; // nil removes the entry
    }
    // Without keyboard focus XCTest gives up before it creates an event, so nothing was typed.
    BOOL hidden = scope.rewroteTitle && scope.redactedEvent && scope.namedEvent;
    return complete && (hidden || !scope.createdEvent);
}
