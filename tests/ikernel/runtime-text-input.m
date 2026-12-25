// SPDX-License-Identifier: GPL-3.0-or-later
#import <Foundation/Foundation.h>
#import "../../guest/runtime-services/text-input/service.m"
#include <assert.h>

@interface FakeEditor : NSObject <RuntimeTextTraits, RuntimeDocument, RuntimeEditingSession, RuntimeTextOperations, RuntimeKeyboardOutput>
@property NSUUID *uuid;
@property NSMutableArray<NSString *> *operations;
@property(copy) void (^reply)(NSUInteger);
@property BOOL secure;
@property BOOL annotationsCleared;
@end
@implementation FakeEditor
- (instancetype)init { if ((self = [super init])) { _uuid = [NSUUID UUID]; _operations = [NSMutableArray array]; } return self; }
- (id)copyWithZone:(NSZone *)zone { (void)zone; return self; }
- (pid_t)processId { return 20; }
- (NSString *)sceneID { return @"application.main.7"; }
- (BOOL)isSingleLineDocument { return YES; }
- (id)textInputTraits { return self; }
- (void)setTextCheckingAnnotatedString:(NSAttributedString *)value { assert(!value); self.annotationsCleared = YES; }
- (BOOL)secureTextEntry { return self.secure; }
- (NSInteger)keyboardType { return 0; }
- (NSInteger)returnKeyType { return 1; }
- (NSRange)selectedTextRange { return NSMakeRange(3, 0); }
- (NSRange)markedTextRange { return NSMakeRange(NSNotFound, 0); }
- (NSRange)selectedRangeInMarkedText { return NSMakeRange(NSNotFound, 0); }
- (id)documentState { assert(!self.secure); return self; }
- (NSString *)string { return @"a😀b"; }
- (NSString *)markedText { return nil; }
- (NSString *)contextBeforeInput { return @"a😀"; }
- (NSString *)contextAfterInput { return @"b"; }
- (void)documentTraitsSafeAccess:(void (^)(id<RuntimeTextTraits>))body { body(self); }
- (void)documentStateSafeAccess:(void (^)(id<RuntimeDocument>))body { body(self); }
- (void)modifyAndFlushTextOperations:(void (^)(id<RuntimeTextOperations>))edit resultHandler:(void (^)(NSUInteger))reply {
    assert(!self.reply);
    edit(self);
    self.reply = reply;
}
- (id<RuntimeKeyboardOutput>)keyboardOutput { return self; }
- (void)insertText:(NSString *)text { [self.operations addObject:[@"insert:" stringByAppendingString:text]]; }
- (void)setTextToCommit:(NSString *)text { [self.operations addObject:[@"commit:" stringByAppendingString:text]]; }
- (void)setUnmarkIfNecessary:(BOOL)value { assert(value); [self.operations addObject:@"finish"]; }
- (void)deleteBackward:(NSUInteger)count { [self.operations addObject:[NSString stringWithFormat:@"back:%lu", (unsigned long)count]]; }
- (void)deleteForward:(NSUInteger)count { [self.operations addObject:[NSString stringWithFormat:@"forward:%lu", (unsigned long)count]]; }
- (void)setSelectionRangeToAssert:(NSRange)range { [self.operations addObject:NSStringFromRange(range)]; }
- (void)setStyledIntermediateText:(id)text { [self.operations addObject:[@"compose:" stringByAppendingString:text]]; }
- (void)setEditingActionSelector:(SEL)selector { [self.operations addObject:NSStringFromSelector(selector)]; }
@end
@interface RTIStyledIntermediateText : NSObject
@end
@implementation RTIStyledIntermediateText
+ (id)intermediateTextWithInputString:(NSString *)input displayString:(NSAttributedString *)display selectionLocation:(NSUInteger)location {
    assert(location == display.length && [input isEqual:display.string]);
    return input;
}
@end
@interface TextInputUnderTest : RuntimeTextInput
@property NSMutableArray<NSData *> *sent;
@property BOOL allowed;
@property NSMutableArray<NSNumber *> *focusChanges;
@property uint32_t display;
@end
@implementation TextInputUnderTest
- (void)reportFocus:(BOOL)focused entry:(RuntimeTextSession *)entry {
    [self.focusChanges addObject:@(focused ? (NSInteger)entry.display + 1 : 0)];
}
- (BOOL)send:(NSData *)data { [self.sent addObject:data]; return YES; }
- (void)validate:(RuntimeTextSession *)entry completion:(void (^)(BOOL))completion {
    if (self.allowed) [self route:entry toDisplay:self.display];
    else [self blur:entry];
    completion(self.allowed);
}
@end
static void issue(TextInputUnderTest *input, uint32_t identifier, uint32_t operation, NSData *data) {
    dispatch_sync(input.queue, ^{
        HL_PanelTextOutput message = {.magic = HL_TEXT_MAGIC, .session = identifier,
            .operation = operation, .length = (uint32_t)data.length, .text = data.bytes};
        [input edit:message];
    });
}
static void finish(TextInputUnderTest *input, FakeEditor *editor) {
    void (^reply)(NSUInteger) = editor.reply;
    assert(reply);
    editor.reply = nil;
    reply(2);
    dispatch_sync(input.queue, ^{});
}
static void testDelayedFocus(void) {
    TextInputUnderTest *input = [TextInputUnderTest new];
    input.focusChanges = [NSMutableArray array];
    FakeEditor *first = [FakeEditor new], *second = [FakeEditor new];
    [input inputSystemService:nil inputSessionDidBegin:first];
    dispatch_sync(input.queue, ^{});
    assert(!input.active.count && !input.focusChanges.count);
    input.allowed = YES;
    [input inputSystemService:nil inputSession:first documentStateDidChange:first];
    dispatch_sync(input.queue, ^{});
    assert(input.active[@0].session == first);
    [input inputSystemService:nil inputSession:first documentStateDidChange:first];
    dispatch_sync(input.queue, ^{});
    assert(([input.focusChanges isEqual:@[@1]]));
    [input inputSystemService:nil inputSessionDidBegin:second];
    [input inputSystemService:nil inputSession:first documentStateDidChange:first];
    dispatch_sync(input.queue, ^{});
    assert(input.active[@0].session == second);
    [input inputSystemService:nil inputSessionDidEnd:second];
    [input inputSystemService:nil inputSession:first documentStateDidChange:first];
    dispatch_sync(input.queue, ^{});
    assert(!input.active.count);
    assert(([input.focusChanges isEqual:@[@1, @1, @0]]));
}

static void testRouteChanges(void) {
    TextInputUnderTest *input = [TextInputUnderTest new];
    input.allowed = YES;
    input.sent = [NSMutableArray array];
    FakeEditor *editor = [FakeEditor new];
    [input inputSystemService:nil inputSessionDidBegin:editor];
    dispatch_sync(input.queue, ^{});
    RuntimeTextSession *entry = input.active[@0];
    uint32_t main = entry.identifier;
    NSData *value = [@"x" dataUsingEncoding:NSUTF8StringEncoding];
    input.display = 1;
    issue(input, main, HL_EDIT_COMMIT, value);
    assert(!editor.operations.count && !input.active[@0] && input.active[@1] == entry);
    uint32_t external = entry.identifier;
    assert(external && external != main);
    issue(input, main, HL_EDIT_COMMIT, value);
    assert(!editor.operations.count);
    issue(input, external, HL_EDIT_COMMIT, value);
    issue(input, external, HL_EDIT_COMMIT, value);
    assert(entry.pending.count == 1);
    dispatch_sync(input.queue, ^{
        input.stopped = YES;
        [input disconnectPanel];
        input.stopped = NO;
        [input refresh:entry];
    });
    uint32_t connected = entry.identifier;
    assert(connected && connected != external && !entry.pending.count);
    issue(input, external, HL_EDIT_COMMIT, value);
    issue(input, connected, HL_EDIT_COMMIT, value);
    assert(entry.pending.count == 1);
    finish(input, editor);
    finish(input, editor);
    assert(editor.operations.count == 2 && !editor.reply);
    input.display = 0;
    [input inputSystemService:nil inputSession:editor documentStateDidChange:editor];
    dispatch_sync(input.queue, ^{});
    assert(input.active[@0] == entry && !input.active[@1] && entry.identifier != connected);
    issue(input, connected, HL_EDIT_COMMIT, value);
    assert(editor.operations.count == 2);
    uint32_t retired = entry.identifier;
    issue(input, retired, HL_EDIT_COMMIT, value);
    issue(input, retired, HL_EDIT_COMMIT, value);
    owner = input;
    runtime_text_stop();
    TextInputUnderTest *replacement = [TextInputUnderTest new];
    replacement.allowed = YES;
    FakeEditor *next = [FakeEditor new];
    [replacement inputSystemService:nil inputSessionDidBegin:next];
    dispatch_sync(replacement.queue, ^{});
    finish(input, editor);
    assert(editor.operations.count == 3 && !input.active.count && !input.sessions.count);
    issue(replacement, retired, HL_EDIT_COMMIT, value);
    assert(!next.operations.count);
    uint32_t current = replacement.active[@0].identifier;
    HL_EditorRange selection = {.first = 1, .second = 3};
    uint8_t encoded[HL_EDITOR_RANGE_MIN_BYTES];
    hl_write_EditorRange(encoded, sizeof encoded, &selection);
    issue(replacement, current, HL_EDIT_SELECT, [NSData dataWithBytes:encoded length:sizeof encoded]);
    issue(replacement, current, HL_EDIT_COMMIT, value);
    assert(([next.operations isEqual:@[NSStringFromRange(NSMakeRange(1, 2))]]));
    finish(replacement, next);
    finish(replacement, next);
    assert(next.operations.count == 2 && [next.operations.lastObject isEqual:@"commit:x"]);
}

int main(void) {
    @autoreleasepool {
        testDelayedFocus();
        testRouteChanges();
        TextInputUnderTest *input = [TextInputUnderTest new];
        input.sent = [NSMutableArray array];
        input.allowed = YES;
        FakeEditor *editor = [FakeEditor new];
        RuntimeTextSession *entry = [RuntimeTextSession new];
        entry.session = editor;
        entry.uuid = editor.uuid;
        entry.identifier = 7;
        entry.traits = editor;
        entry.document = editor;
        entry.pending = [NSMutableArray array];
        input.sessions[entry.uuid] = entry;
        input.active[@0] = entry;
        issue(input, 8, HL_EDIT_COMMIT, [@"stale" dataUsingEncoding:NSUTF8StringEncoding]);
        assert(!editor.operations.count);
        issue(input, 7, HL_EDIT_COMMIT, [@"first" dataUsingEncoding:NSUTF8StringEncoding]);
        issue(input, 7, HL_EDIT_COMMIT, [@"second" dataUsingEncoding:NSUTF8StringEncoding]);
        assert(editor.operations.count == 1 && entry.pending.count == 1);
        finish(input, editor);
        assert(([editor.operations isEqual:@[@"commit:first", @"commit:second"]]));
        finish(input, editor);
        issue(input, 7, HL_EDIT_COMPOSE, [@"拼音" dataUsingEncoding:NSUTF8StringEncoding]);
        finish(input, editor);
        assert([editor.operations.lastObject isEqual:@"compose:拼音"]);
        issue(input, 7, HL_EDIT_FINISH, [NSData data]);
        finish(input, editor);
        assert([editor.operations.lastObject isEqual:@"finish"]);
        HL_EditorRange range = {.first = 2, .second = 0};
        uint8_t encoded[HL_EDITOR_RANGE_MIN_BYTES];
        hl_write_EditorRange(encoded, sizeof encoded, &range);
        issue(input, 7, HL_EDIT_DELETE, [NSData dataWithBytes:encoded length:sizeof encoded]);
        finish(input, editor);
        assert([editor.operations[editor.operations.count - 2] isEqual:@"back:1"]);
        assert(editor.annotationsCleared);
        editor.annotationsCleared = NO;
        range.first = 3;
        hl_write_EditorRange(encoded, sizeof encoded, &range);
        issue(input, 7, HL_EDIT_DELETE, [NSData dataWithBytes:encoded length:sizeof encoded]);
        assert(editor.annotationsCleared);
        finish(input, editor);
        assert([editor.operations[editor.operations.count - 2] isEqual:@"back:2"]);
        range.first = 2;
        hl_write_EditorRange(encoded, sizeof encoded, &range);
        issue(input, 7, HL_EDIT_RETURN, [NSData data]);
        finish(input, editor);
        assert([editor.operations.lastObject isEqual:@"insertNewline:"]);
        editor.secure = YES;
        dispatch_sync(input.queue, ^{ [input publish:entry]; });
        HL_PanelFocusInput focus;
        NSData *packet = input.sent.lastObject;
        assert(hl_read_PanelFocusInput(packet.bytes, packet.length, &focus));
        HL_EditorState state;
        assert(hl_read_EditorState(focus.data, focus.length, &state));
        assert((state.flags & 2) && !state.length && state.selectionStart == 3);
        issue(input, 7, HL_EDIT_DELETE, [NSData dataWithBytes:encoded length:sizeof encoded]);
        finish(input, editor);
        assert([editor.operations[editor.operations.count - 2] isEqual:@"back:2"]);
        NSUInteger committed = editor.operations.count;
        issue(input, 7, HL_EDIT_COMPOSE, [@"a" dataUsingEncoding:NSUTF8StringEncoding]);
        issue(input, 7, HL_EDIT_COMPOSE, [@"ab" dataUsingEncoding:NSUTF8StringEncoding]);
        issue(input, 7, HL_EDIT_COMMIT, [@"ab" dataUsingEncoding:NSUTF8StringEncoding]);
        issue(input, 7, HL_EDIT_COMMIT, [NSData data]);
        issue(input, 7, HL_EDIT_COMMIT, [@"d" dataUsingEncoding:NSUTF8StringEncoding]);
        assert(editor.operations.count == committed + 1 && entry.pending.count == 4);
        finish(input, editor);
        finish(input, editor);
        finish(input, editor);
        finish(input, editor);
        assert(!editor.reply && !entry.editing && !entry.pending.count);
        issue(input, 7, HL_EDIT_COMMIT, [NSData data]);
        assert(editor.operations.count == committed + 4 && !editor.reply && !entry.editing);
        issue(input, 7, HL_EDIT_COMPOSE, [@"c" dataUsingEncoding:NSUTF8StringEncoding]);
        finish(input, editor);
        issue(input, 7, HL_EDIT_COMPOSE, [NSData data]);
        finish(input, editor);
        issue(input, 7, HL_EDIT_FINISH, [NSData data]);
        finish(input, editor);
        issue(input, 7, HL_EDIT_COMPOSE, [@"e" dataUsingEncoding:NSUTF8StringEncoding]);
        finish(input, editor);
        issue(input, 7, HL_EDIT_COMMIT, [@"x" dataUsingEncoding:NSUTF8StringEncoding]);
        finish(input, editor);
        NSArray *secureOperations = [editor.operations subarrayWithRange:NSMakeRange(committed,
            editor.operations.count - committed)];
        assert(([secureOperations isEqual:@[@"compose:a", @"compose:ab", @"insert:ab", @"insert:d",
            @"compose:c", @"compose:", @"finish", @"compose:e", @"insert:x"]]));
        input.allowed = NO;
        NSUInteger before = editor.operations.count;
        issue(input, 7, HL_EDIT_COMMIT, [@"rejected" dataUsingEncoding:NSUTF8StringEncoding]);
        assert(editor.operations.count == before && !entry.editing);
        input.stopped = YES;
        NSUInteger revision = entry.revision;
        for (NSNumber *magic in @[@(HL_POWER_MAGIC), @(HL_SENSOR_RATE_MAGIC), @(HL_FRAME_MAGIC)]) {
            HL_PanelOutput output = {.magic = magic.unsignedIntValue};
            uint8_t header[HL_PANEL_OUTPUT_MIN_BYTES];
            hl_write_PanelOutput(header, sizeof header, &output);
            [input.received appendBytes:header length:sizeof header];
        }
        dispatch_sync(input.queue, ^{ [input consume]; });
        assert(!input.received.length && entry.revision == revision);
        input.stopped = NO;
        input.allowed = YES;
        dispatch_sync(input.queue, ^{ [input refresh:entry]; });
        issue(input, entry.identifier, HL_EDIT_COMMIT, [@"pending" dataUsingEncoding:NSUTF8StringEncoding]);
        issue(input, entry.identifier, HL_EDIT_COMMIT, [@"discard" dataUsingEncoding:NSUTF8StringEncoding]);
        [input inputSystemService:nil inputSessionDidEnd:editor];
        dispatch_sync(input.queue, ^{});
        assert(!input.sessions.count && !input.active.count && !entry.pending.count);
        before = editor.operations.count;
        finish(input, editor);
        assert(editor.operations.count == before);
        puts("PASS native text session ordering, composition, privacy and cleanup");
    }
    return 0;
}
