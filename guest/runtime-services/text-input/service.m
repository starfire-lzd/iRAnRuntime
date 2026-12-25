// SPDX-License-Identifier: GPL-3.0-or-later
#import "service.h"
#import "interfaces.h"
#import "../../runtime-manager/running-board.h"
#import "../../ipc/unix.h"
#import "../../../app/src/main/cpp/kernel/hostlink/protocol.h"
#import <dlfcn.h>
#import <sys/socket.h>
#import <xpc/xpc.h>

static NSString *documentContext(id<RuntimeDocument> state, NSRange *selection, NSRange *marked) {
    NSObject *document = [state documentState];
    NSString *composition = [document markedText];
    *selection = state.selectedTextRange;
    *marked = state.markedTextRange;
    if (!composition) return [document string] ?: @"";
    if (marked->location != NSNotFound) {
        NSRange within = [document selectedRangeInMarkedText];
        if (within.location != NSNotFound)
            *selection = NSMakeRange(marked->location + within.location, within.length);
    }
    return [NSString stringWithFormat:@"%@%@%@", [document contextBeforeInput] ?: @"", composition,
        [document contextAfterInput] ?: @""];
}

static NSUInteger deletionCount(NSString *text, NSUInteger cursor, NSUInteger units, BOOL forward) {
    if (cursor > text.length) return 0;
    NSUInteger target = forward ? cursor + MIN(units, text.length - cursor) : cursor - MIN(units, cursor);
    NSUInteger count = 0;
    while (forward ? cursor < target : cursor > target) {
        NSRange cluster = [text rangeOfComposedCharacterSequenceAtIndex:forward ? cursor : cursor - 1];
        cursor = forward ? NSMaxRange(cluster) : cluster.location;
        ++count;
    }
    return count;
}

@interface RuntimeTextSession : NSObject
@property(nonatomic, strong) id<RuntimeEditingSession> session;
@property(nonatomic, copy) NSUUID *uuid;
@property(nonatomic, strong) id<RuntimeTextTraits> traits;
@property(nonatomic, strong) id<RuntimeDocument> document;
@property(nonatomic) uint32_t identifier, generation, display;
@property(nonatomic) NSUInteger order, revision;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *pending;
@property(nonatomic) BOOL editing;
@end
@implementation RuntimeTextSession
@end

@interface RuntimeTextInput : NSObject {
    NSUInteger _focusOrder[2];
}
@property(nonatomic, strong) id<RuntimeInputSystemService> service;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) dispatch_source_t reader;
@property(nonatomic, strong) NSMutableData *received;
@property(nonatomic, strong) NSMutableDictionary<NSUUID *, RuntimeTextSession *> *sessions;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, RuntimeTextSession *> *active;
@property(nonatomic, strong) xpc_connection_t sceneConnection;
@property(nonatomic) int socket;
@property(nonatomic) BOOL stopped;
@property(nonatomic) NSUInteger order;
- (void)connectPanel;
- (void)disconnectPanel;
- (void)refresh:(RuntimeTextSession *)entry;
- (void)drainEdits:(RuntimeTextSession *)entry;
@end

@implementation RuntimeTextInput
- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("dev.iosruntime.text-input", DISPATCH_QUEUE_SERIAL);
        _sessions = [NSMutableDictionary dictionary];
        _active = [NSMutableDictionary dictionary];
        _received = [NSMutableData data];
        _socket = -1;
    }
    return self;
}
- (RuntimeTextSession *)entryForSession:(id<RuntimeEditingSession>)session {
    RuntimeTextSession *entry = self.sessions[session.uuid];
    return entry.session == session ? entry : nil;
}
- (BOOL)send:(NSData *)data {
    if (self.socket < 0) return NO;
    if (runtime_write_all(self.socket, data.bytes, data.length)) return YES;
    [self disconnectPanel];
    return NO;
}
- (uint32_t)newIdentifier {
    uint32_t identifier;
    do {
        identifier = arc4random();
    } while (!identifier || [self identifierInUse:identifier]);
    return identifier;
}
- (void)invalidateRoute:(RuntimeTextSession *)entry {
    ++entry.revision;
    [entry.pending removeAllObjects];
    entry.identifier = [self newIdentifier];
}
- (xpc_object_t)sceneRequest:(const char *)operation entry:(RuntimeTextSession *)entry {
    xpc_object_t request = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(request, "op", operation);
    xpc_dictionary_set_uint64(request, "pid", entry.traits.processId);
    xpc_dictionary_set_uint64(request, "generation", entry.generation);
    xpc_dictionary_set_string(request, "scene-id", entry.traits.sceneID.UTF8String);
    return request;
}
- (void)reportFocus:(BOOL)focused entry:(RuntimeTextSession *)entry {
    if (!self.sceneConnection) return;
    if (focused) {
        xpc_connection_send_message(self.sceneConnection, [self sceneRequest:"input-focus" entry:entry]);
    } else {
        xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_string(message, "op", "input-blur");
        xpc_dictionary_set_uint64(message, "display", entry.display);
        xpc_connection_send_message(self.sceneConnection, message);
    }
}
- (void)blur:(RuntimeTextSession *)entry {
    if (self.active[@(entry.display)] != entry) return;
    [self reportFocus:NO entry:entry];
    [self.active removeObjectForKey:@(entry.display)];
    [self invalidateRoute:entry];
    HL_PanelFocusInput focus = {.magic = HL_FOCUS_MAGIC, .display = entry.display};
    uint8_t packet[HL_PANEL_FOCUS_INPUT_MIN_BYTES];
    hl_write_PanelFocusInput(packet, sizeof packet, &focus);
    [self send:[NSData dataWithBytes:packet length:sizeof packet]];
}
- (void)publish:(RuntimeTextSession *)entry {
    if (self.active[@(entry.display)] != entry || !entry.document) return;
    NSObject *input = [entry.traits textInputTraits];
    BOOL secure = [input respondsToSelector:@selector(secureTextEntry)] && input.secureTextEntry;
    NSRange selection = entry.document.selectedTextRange, marked = entry.document.markedTextRange;
    NSString *text = secure ? @"" : documentContext(entry.document, &selection, &marked);
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    HL_EditorState state = {
        .flags = ([entry.traits isSingleLineDocument] ? 1U : 0U) | (secure ? 2U : 0U),
        .keyboardType = [input respondsToSelector:@selector(keyboardType)] ? (uint32_t)input.keyboardType : 0,
        .returnKeyType = [input respondsToSelector:@selector(returnKeyType)] ? (uint32_t)input.returnKeyType : 0,
        .selectionStart = selection.location == NSNotFound ? 0 : (uint32_t)selection.location,
        .selectionEnd = selection.location == NSNotFound ? 0 : (uint32_t)NSMaxRange(selection),
        .markedStart = marked.location == NSNotFound ? UINT32_MAX : (uint32_t)marked.location,
        .markedEnd = marked.location == NSNotFound ? UINT32_MAX : (uint32_t)NSMaxRange(marked),
        .length = (uint32_t)utf8.length, .text = utf8.bytes,
    };
    NSMutableData *payload = [NSMutableData dataWithLength:hl_size_EditorState(&state)];
    if (!hl_write_EditorState(payload.mutableBytes, payload.length, &state)) return;
    HL_PanelFocusInput focus = {.magic = HL_FOCUS_MAGIC, .session = entry.identifier,
        .display = entry.display, .length = (uint32_t)payload.length, .data = payload.bytes};
    NSMutableData *packet = [NSMutableData dataWithLength:hl_size_PanelFocusInput(&focus)];
    if (hl_write_PanelFocusInput(packet.mutableBytes, packet.length, &focus)) [self send:packet];
}
- (void)route:(RuntimeTextSession *)entry toDisplay:(uint32_t)display {
    if (entry.display == display) return;
    [self blur:entry];
    entry.display = display;
}
- (BOOL)connectScene {
    if (!self.sceneConnection) {
        xpc_connection_t (*createConnection)(const char *, dispatch_queue_t, uint64_t) =
            dlsym(RTLD_DEFAULT, "xpc_connection_create_mach_service");
        if (!createConnection) return NO;
        self.sceneConnection = createConnection(RB_SCENE_SERVICE, self.queue, 0);
        if (!self.sceneConnection) return NO;
        __weak RuntimeTextInput *weakSelf = self;
        xpc_connection_set_event_handler(self.sceneConnection, ^(xpc_object_t event) {
            if (xpc_get_type(event) != XPC_TYPE_ERROR) return;
            RuntimeTextInput *self = weakSelf;
            if (!self || self.stopped) return;
            if (event == XPC_ERROR_CONNECTION_INVALID) self.sceneConnection = nil;
            for (RuntimeTextSession *entry in self.active.allValues) [self blur:entry];
        });
        xpc_connection_resume(self.sceneConnection);
    }
    return YES;
}
- (void)notifySceneReady {
    if (![self connectScene]) return;
    xpc_object_t message = xpc_dictionary_create(NULL, NULL, 0);
    xpc_dictionary_set_string(message, "op", "input-ready");
    xpc_connection_send_message(self.sceneConnection, message);
}
- (void)validate:(RuntimeTextSession *)entry completion:(void (^)(BOOL))completion {
    RBRecord app = {.role = RB_APP, .pid = entry.traits.processId};
    if (self.stopped || self.sessions[entry.uuid] != entry || !entry.traits.sceneID.length ||
        app.pid <= 0 || rb_call(RB_QUERY, &app, 0) || app.pid != entry.traits.processId ||
        app.state == RB_EXITED || app.state == RB_TERMINATING ||
        (app.state != RB_FOREGROUND && !app.visible) ||
        (entry.generation && entry.generation != app.generation)) {
        NSLog(@"TextInputService rejected session=%u pid=%d reason=process", entry.identifier, entry.traits.processId);
        [self blur:entry]; completion(NO); return;
    }
    entry.generation = app.generation;
    if (![self connectScene]) { [self blur:entry]; completion(NO); return; }
    xpc_object_t request = [self sceneRequest:"input-target" entry:entry];
    NSUInteger revision = entry.revision;
    xpc_connection_send_message_with_reply(self.sceneConnection, request, self.queue, ^(xpc_object_t reply) {
        BOOL current = !self.stopped && self.sessions[entry.uuid] == entry && entry.revision == revision;
        BOOL allowed = current && xpc_get_type(reply) == XPC_TYPE_DICTIONARY &&
            xpc_dictionary_get_bool(reply, "allowed");
        uint64_t display = allowed ? xpc_dictionary_get_uint64(reply, "display") : 0;
        if (allowed && display <= 1) {
            [self route:entry toDisplay:(uint32_t)display];
            if (self.active[@(entry.display)] != entry)
                NSLog(@"TextInputService validated session=%u pid=%d generation=%u display=%u", entry.identifier,
                    entry.traits.processId, entry.generation, entry.display);
        } else {
            NSLog(@"TextInputService rejected session=%u pid=%d reason=scene", entry.identifier, entry.traits.processId);
            allowed = NO;
            if (current) [self blur:entry];
        }
        completion(allowed);
    });
}
- (void)refresh:(RuntimeTextSession *)entry {
    [entry.session documentTraitsSafeAccess:^(id<RuntimeTextTraits> traits) { entry.traits = [(NSObject *)traits copy]; }];
    [entry.session documentStateSafeAccess:^(id<RuntimeDocument> document) { entry.document = [(NSObject *)document copy]; }];
    [self validate:entry completion:^(BOOL allowed) {
        if (allowed) [self activate:entry];
    }];
}
- (void)activate:(RuntimeTextSession *)entry {
    // A returning scene can reclaim its display until a newer session takes focus.
    if (entry.order < self->_focusOrder[entry.display]) return;
    RuntimeTextSession *previous = self.active[@(entry.display)];
    if (previous && previous != entry) [self invalidateRoute:previous];
    self->_focusOrder[entry.display] = entry.order;
    self.active[@(entry.display)] = entry;
    if (previous != entry) [self reportFocus:YES entry:entry];
    [self publish:entry];
}
- (void)inputSystemService:(id)service inputSessionDidBegin:(id<RuntimeEditingSession>)session {
    (void)service;
    dispatch_async(self.queue, ^{
        if (self.stopped) return;
        RuntimeTextSession *old = self.sessions[session.uuid];
        if (old) [self blur:old];
        RuntimeTextSession *entry = [RuntimeTextSession new];
        entry.session = session;
        entry.uuid = session.uuid;
        entry.identifier = [self newIdentifier];
        entry.order = ++self.order;
        entry.pending = [NSMutableArray array];
        NSLog(@"TextInputService begin session=%u", entry.identifier);
        self.sessions[entry.uuid] = entry;
        [self refresh:entry];
    });
}
- (BOOL)identifierInUse:(uint32_t)identifier {
    for (RuntimeTextSession *entry in self.sessions.allValues)
        if (entry.identifier == identifier) return YES;
    return NO;
}
- (void)inputSystemService:(id)service inputSession:(id<RuntimeEditingSession>)session documentStateDidChange:(id)state {
    (void)service; (void)state;
    dispatch_async(self.queue, ^{
        RuntimeTextSession *entry = [self entryForSession:session];
        if (!self.stopped && entry) [self refresh:entry];
    });
}
- (void)inputSystemService:(id)service inputSession:(id<RuntimeEditingSession>)session documentTraitsDidChange:(id)traits {
    [self inputSystemService:service inputSession:session documentStateDidChange:traits];
}
- (void)inputSystemService:(id)service inputSessionDidEnd:(id<RuntimeEditingSession>)session {
    (void)service;
    dispatch_async(self.queue, ^{
        RuntimeTextSession *entry = [self entryForSession:session];
        if (!entry) return;
        NSLog(@"TextInputService end session=%u pid=%d", entry.identifier, entry.traits.processId);
        [self blur:entry];
        [self.sessions removeObjectForKey:entry.uuid];
    });
}
- (void)inputSystemService:(id)service inputSessionDidDie:(id<RuntimeEditingSession>)session {
    [self inputSystemService:service inputSessionDidEnd:session];
}
- (void)edit:(HL_PanelTextOutput)message {
    RuntimeTextSession *entry = nil;
    for (RuntimeTextSession *candidate in self.active.allValues)
        if (candidate.identifier == message.session) { entry = candidate; break; }
    if (!entry) return;
    NSData *payload = [NSData dataWithBytes:message.text length:message.length];
    [entry.pending addObject:@{@"operation": @(message.operation), @"payload": payload}];
    [self drainEdits:entry];
}
- (void)drainEdits:(RuntimeTextSession *)entry {
    if (entry.editing || !entry.pending.count || self.stopped) return;
    NSDictionary *command = entry.pending.firstObject;
    [entry.pending removeObjectAtIndex:0];
    NSData *payload = command[@"payload"];
    uint32_t operation = [command[@"operation"] unsignedIntValue];
    NSString *text = nil;
    HL_EditorRange decoded = {0};
    BOOL valid;
    if (operation == HL_EDIT_COMMIT || operation == HL_EDIT_COMPOSE) {
        text = [[NSString alloc] initWithData:payload encoding:NSUTF8StringEncoding];
        valid = text != nil;
    } else if (operation == HL_EDIT_SELECT || operation == HL_EDIT_DELETE) {
        valid = payload.length == HL_EDITOR_RANGE_MIN_BYTES &&
            hl_read_EditorRange(payload.bytes, payload.length, &decoded) &&
            (operation != HL_EDIT_SELECT || decoded.second >= decoded.first);
    } else {
        valid = (operation == HL_EDIT_FINISH || operation == HL_EDIT_RETURN) && !payload.length;
    }
    if (!valid) { [self drainEdits:entry]; return; }
    BOOL secure = [entry.traits.textInputTraits secureTextEntry];
    if (secure && operation == HL_EDIT_COMMIT && !text.length) {
        [self drainEdits:entry];
        return;
    }
    entry.editing = YES;
    NSUInteger revision = entry.revision;
    [self validate:entry completion:^(BOOL allowed) {
        if (!allowed || entry.revision != revision || self.active[@(entry.display)] != entry) {
            if (allowed && entry.revision != revision) [self activate:entry];
            entry.editing = NO;
            if (entry.revision == revision) [entry.pending removeAllObjects];
            else [self drainEdits:entry];
            return;
        }
        HL_EditorRange range = decoded;
        if (operation == HL_EDIT_DELETE && !secure) {
            NSRange selection, marked;
            NSString *context = documentContext(entry.document, &selection, &marked);
            range.first = (uint32_t)deletionCount(context, selection.location, range.first, NO);
            range.second = (uint32_t)deletionCount(context, NSMaxRange(selection), range.second, YES);
        }
        // RTI cannot rebuild spelling annotations when deletion leaves no contextBeforeInput.
        if (secure || operation == HL_EDIT_DELETE) [entry.session documentStateSafeAccess:^(id<RuntimeDocument> document) {
            [document setTextCheckingAnnotatedString:nil];
        }];
        id intermediate = nil;
        if (operation == HL_EDIT_COMPOSE)
            intermediate = [NSClassFromString(@"RTIStyledIntermediateText") intermediateTextWithInputString:text
                displayString:[[NSAttributedString alloc] initWithString:text] selectionLocation:text.length];
        NSLog(@"TextInputService operation session=%u operation=%u", entry.identifier, operation);
        [entry.session modifyAndFlushTextOperations:^(id<RuntimeTextOperations> edit) {
            id<RuntimeKeyboardOutput> output = edit.keyboardOutput;
            switch (operation) {
                case HL_EDIT_COMMIT:
                    if (secure) [output insertText:text];
                    else [output setTextToCommit:text];
                    break;
                case HL_EDIT_COMPOSE: [edit setStyledIntermediateText:intermediate]; break;
                case HL_EDIT_FINISH: [output setUnmarkIfNecessary:YES]; break;
                case HL_EDIT_DELETE: [output deleteBackward:range.first]; [output deleteForward:range.second]; break;
                case HL_EDIT_SELECT: [edit setSelectionRangeToAssert:NSMakeRange(range.first, range.second - range.first)]; break;
                case HL_EDIT_RETURN:
                    if ([entry.traits isSingleLineDocument]) [edit setEditingActionSelector:NSSelectorFromString(@"insertNewline:")];
                    else [output insertText:@"\n"];
                    break;
            }
        } resultHandler:^(NSUInteger result) {
            dispatch_async(self.queue, ^{
                NSLog(@"TextInputService result session=%u operation=%u result=%lu", entry.identifier,
                    operation, (unsigned long)result);
                entry.editing = NO;
                if (!self.stopped && self.sessions[entry.uuid] == entry && entry.revision == revision) {
                    [self refresh:entry];
                }
                if (!self.stopped && self.sessions[entry.uuid] == entry) [self drainEdits:entry];
            });
        }];
    }];
}
- (void)consume {
    while (self.received.length >= HL_PANEL_OUTPUT_MIN_BYTES) {
        HL_PanelOutput header;
        if (!hl_read_PanelOutput(self.received.bytes, HL_PANEL_OUTPUT_MIN_BYTES, &header)) { [self disconnectPanel]; return; }
        size_t length = HL_PANEL_OUTPUT_MIN_BYTES;
        if (header.magic == HL_TEXT_MAGIC || header.magic == HL_PANEL_FOREGROUND_MAGIC) length += header.width;
        else if (header.magic == HL_FRAME_MAGIC || header.magic == HL_CURSOR_IMAGE_MAGIC)
            length += (size_t)header.width * header.height * 4;
        else if (header.magic == HL_TOUCH_MAGIC) length = HL_PANEL_TOUCH_MIN_BYTES;
        else if (header.magic != HL_CURSOR_POS_MAGIC && header.magic != HL_POWER_MAGIC &&
                 header.magic != HL_SENSOR_RATE_MAGIC) { [self disconnectPanel]; return; }
        if (self.received.length < length) return;
        if (header.magic == HL_TEXT_MAGIC) {
            HL_PanelTextOutput message;
            if (!hl_read_PanelTextOutput(self.received.bytes, length, &message)) { [self disconnectPanel]; return; }
            [self edit:message];
        } else if (header.magic == HL_PANEL_FOREGROUND_MAGIC) {
            for (RuntimeTextSession *entry in self.active.allValues) [self refresh:entry];
        }
        [self.received replaceBytesInRange:NSMakeRange(0, length) withBytes:NULL length:0];
    }
}
- (void)connectPanel {
    if (self.stopped || self.socket >= 0) return;
    int fd = runtime_connect_unix("/private/var/tmp/hl-panel");
    if (fd < 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), self.queue, ^{ [self connectPanel]; });
        return;
    }
    self.socket = fd;
    HL_PanelControl control = {.magic = HL_NO_PICTURES_MAGIC, .version = 2, .reserved0 = 3};
    uint8_t packet[HL_PANEL_CONTROL_MIN_BYTES];
    hl_write_PanelControl(packet, sizeof packet, &control);
    if (![self send:[NSData dataWithBytes:packet length:sizeof packet]]) return;
    self.reader = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, self.queue);
    __weak RuntimeTextInput *weakSelf = self;
    dispatch_source_set_event_handler(self.reader, ^{
        RuntimeTextInput *self = weakSelf;
        if (!self || self.socket != fd) return;
        uint8_t bytes[16384];
        ssize_t count = recv(fd, bytes, sizeof bytes, MSG_DONTWAIT);
        if (count > 0) { [self.received appendBytes:bytes length:(NSUInteger)count]; [self consume]; }
        else if (!count || (errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) [self disconnectPanel];
    });
    dispatch_source_set_cancel_handler(self.reader, ^{ close(fd); });
    dispatch_resume(self.reader);
    for (RuntimeTextSession *entry in self.active.allValues) [self refresh:entry];
}
- (void)disconnectPanel {
    for (RuntimeTextSession *entry in self.active.allValues) [self invalidateRoute:entry];
    if (self.reader) { dispatch_source_cancel(self.reader); self.reader = nil; }
    else if (self.socket >= 0) close(self.socket);
    self.socket = -1;
    [self.received setLength:0];
    if (!self.stopped)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC), self.queue, ^{ [self connectPanel]; });
}
@end

static RuntimeTextInput *owner;
int runtime_text_start(void) {
    if (owner) return 0;
    if (!dlopen("/System/Library/PrivateFrameworks/RemoteTextInput.framework/RemoteTextInput", RTLD_NOW)) return ENOENT;
    Class cls = NSClassFromString(@"RTIInputSystemService");
    id<RuntimeInputSystemService> service = [[cls alloc] initWithMachName:@RUNTIME_TEXT_MACH];
    if (!service) return ENOTSUP;
    RuntimeTextInput *input = [RuntimeTextInput new];
    input.service = service;
    owner = input;
    [service setDelegate:input];
    [service setEnabled:YES];
    dispatch_async(input.queue, ^{ [input connectPanel]; [input notifySceneReady]; });
    return 0;
}
void runtime_text_stop(void) {
    RuntimeTextInput *input = owner;
    if (!input) return;
    owner = nil;
    [input.service setDelegate:nil];
    [input.service setEnabled:NO];
    [input.service _destroyListenerIfNecessary];
    dispatch_sync(input.queue, ^{
        for (RuntimeTextSession *entry in input.active.allValues) [input blur:entry];
        input.stopped = YES;
        for (RuntimeTextSession *entry in input.sessions.allValues) ++entry.revision;
        [input.sessions removeAllObjects];
        [input disconnectPanel];
        if (input.sceneConnection) xpc_connection_cancel(input.sceneConnection);
        input.sceneConnection = nil;
    });
}
