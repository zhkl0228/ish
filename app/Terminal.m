//
//  Terminal.m
//  iSH
//
//  Created by Theodore Dubois on 10/18/17.
//

#import "Terminal.h"
#import "iSH-Swift.h"
#import <QuartzCore/QuartzCore.h>
#import <os/signpost.h>
#import "DelayedUITask.h"
#import "UserPreferences.h"
#include "fs/devices.h"
#include "fs/tty.h"
#include "kernel/signal.h"
#include "debug.h"

// For the kernel log: the app's state
static const char *ApplicationStateName(UIApplicationState state) {
    switch (state) {
        case UIApplicationStateActive: return "active";
        case UIApplicationStateInactive: return "inactive";
        case UIApplicationStateBackground: return "in the background";
    }
    return "in a state not known";
}

extern struct tty_driver ios_pty_driver;

typedef struct tty *tty_t;

@interface Terminal () {
    lock_t _dataLock;
    cond_t _dataConsumed;
    CFTimeInterval _lastPartialDrain;
    CFTimeInterval _frameInterval; // Zero while the surface is hidden.
    CFTimeInterval _lastSyncHint;
    NSMutableData *_pendingData;
    BOOL _destroyed;
    BOOL _hungUp; // Protected by @synchronized (self).
    // Protected by _dataLock. The output queue never accesses UIKit.
    GhosttyOutput *_output;
    dispatch_source_t _drainTimer;
    enum { DrainIdle, DrainDelayed, DrainImmediate } _drainState;
    BOOL _awaitingEcho;
    dispatch_queue_t _inputQueue;
}
@property (nonatomic) tty_t tty;
@property (nonatomic, readwrite) BOOL hasUserInput;
@property (atomic) NSUInteger outputCount;
@property DelayedUITask *scrollToBottomTask;
@property NSNumber *terminalsKey;
@property NSUUID *uuid;
@end

@implementation Terminal
@synthesize ghostty = _ghostty;

// Batch small writes before submitting the raw bytes to Ghostty's parser.
static char inputQueueKey;
// Correlate the tty queues with input and display events in Instruments.
// Never include terminal content in the trace.
static os_log_t terminalLog;
static const NSUInteger OutputBatch = 32 * 1024;
static const NSUInteger OutputHighWater = 64 * 1024;
static const CFTimeInterval OutputIdle = 2.0 / 60;

static NSMapTable<NSNumber *, Terminal *> *terminals;
static NSMapTable<NSUUID *, Terminal *> *terminalsByUUID;

// The size a shown terminal last gave its tty, kept by window width for
// the app's next start (defaults; main thread): a new tty starts at the size
// for the current window width (setTty:), falling back to the last overall
// size, not at 0x0. On a foldable, keeping sizes by width avoids giving an
// outer-screen cold start the inner screen's 105-column width, which wrapped
// zsh's PROMPT_SP mark above the prompt (2026-12-01, 2026-12-04).
static NSString *const kLastWinsizeKey = @"Terminal Size";
static NSString *const kLastWinsizesByWidthKey = @"Terminal Sizes";
static struct winsize_ lastWinsize;
static NSMutableDictionary<NSString *, NSArray<NSNumber *> *> *lastWinsizesByWidth;

// Older preferences contain only columns and rows.
static struct winsize_ WinsizeFromDimensions(NSArray<NSNumber *> *size) {
    if (size.count < 2)
        return (struct winsize_) {0};
    return (struct winsize_) {
        .col = size[0].unsignedShortValue, .row = size[1].unsignedShortValue,
        .xpixel = size.count >= 4 ? size[2].unsignedShortValue : 0,
        .ypixel = size.count >= 4 ? size[3].unsignedShortValue : 0,
    };
}

static struct winsize_ InitialWinsize(void) {
    NSInteger width = 0;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class])
            continue;
        CGFloat w = ((UIWindowScene *) scene).coordinateSpace.bounds.size.width;
        if (w > 0) {
            width = lround(w);
            break;
        }
    }
    if (width > 0) {
        NSArray<NSNumber *> *size = lastWinsizesByWidth[[NSString stringWithFormat:@"%ld", (long) width]];
        if (size.count >= 2)
            return WinsizeFromDimensions(size);
    }
    return lastWinsize;
}

- (instancetype)initWithType:(int)type number:(int)num {
    @synchronized (Terminal.class) {
        self.terminalsKey = @(dev_make(type, num));
        Terminal *terminal = [terminals objectForKey:self.terminalsKey];
        if (terminal)
            return terminal;

        if (self = [super init]) {
            _pendingData = [NSMutableData data];
            dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
            _inputQueue = dispatch_queue_create("app.ish.tty.input", attr);
            dispatch_queue_set_specific(_inputQueue, &inputQueueKey, (__bridge void *)self, NULL);
            dispatch_queue_t outputQueue = dispatch_queue_create("app.ish.tty.output", attr);
            _drainTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, outputQueue);
            __weak Terminal *weakSelf = self;
            dispatch_source_set_event_handler(_drainTimer, ^{
                [weakSelf drainOutput];
            });
            dispatch_activate(_drainTimer);
            self.scrollToBottomTask = [[DelayedUITask alloc] initWithTarget:self action:@selector(scrollToBottom)];
            lock_init(&_dataLock);
            cond_init(&_dataConsumed);

            [terminals setObject:self forKey:self.terminalsKey];
            self.uuid = [NSUUID UUID];
            [terminalsByUUID setObject:self forKey:self.uuid];
        }
        return self;
    }
}

NSNotificationName const TerminalTitleDidChangeNotification = @"TerminalTitleDidChangeNotification";
NSNotificationName const TerminalAttentionNotification = @"TerminalAttentionNotification";
NSNotificationName const TerminalProgramStatusDidChangeNotification = @"TerminalProgramStatusDidChangeNotification";

- (GhosttyBridge *)ghostty {
    NSAssert(NSThread.isMainThread, @"Create terminal views on the main thread");
    if (_ghostty)
        return _ghostty;
    UserPreferences *prefs = UserPreferences.shared;
    _ghostty = [[GhosttyBridge alloc] initWithStyle:[prefs terminalStyleWithPalette:prefs.palette]];
    __weak Terminal *weakSelf = self;
    for (UIGestureRecognizer *gesture in _ghostty.view.gestureRecognizers)
        if ([gesture isKindOfClass:UIPanGestureRecognizer.class])
            [gesture addTarget:self action:@selector(traceTerminalPan:)];
    _ghostty.codexForegroundGroup = ^int {
        Terminal *terminal = weakSelf;
        if (![terminal.programStatusApp isEqualToString:@"codex"])
            return 0;
        int group = terminal.programStatusGroup;
        return group == terminal.foregroundProcessGroup ? group : 0;
    };
    _ghostty.willSendUserInput = ^{
        weakSelf.hasUserInput = YES;
    };
    _ghostty.input = ^(NSData *bytes) {
        [weakSelf sendInputBytes:bytes];
    };
    _ghostty.resize = ^(NSArray<NSNumber *> *dimensions) {
        [weakSelf applyDimensions:dimensions];
    };
    _ghostty.programStatus = ^(NSString *report, NSData *frame) {
        [weakSelf programStatusReported:report frame:frame];
    };
    _ghostty.titleChanged = ^(NSString *title) {
        [weakSelf reportTitle:title];
    };
    _ghostty.notice = ^(NSString *text) {
        [weakSelf reportAttention:text];
    };
    _ghostty.surfaceChanged = ^{
        [weakSelf surfaceChanged];
    };
    _ghostty.outputFrameRateChanged = ^(NSInteger rate) {
        [weakSelf setOutputFrameRate:rate];
    };
    [_ghostty.output onResume:^{
        [weakSelf resumeOutput];
    }];
    return _ghostty;
}

+ (Terminal *)createPseudoTerminal:(struct tty **)tty {
    *tty = pty_open_fake(&ios_pty_driver);
    if (IS_ERR(*tty))
        return nil;
    return (__bridge Terminal *) (*tty)->data;
}

- (void)setTty:(tty_t)tty {
    @synchronized (self) {
        _tty = tty;
    }
    // a new tty, no one else's yet: its opener waits for this (ios_tty_init)
    if (tty != NULL)
        tty->winsize = InitialWinsize();
}

- (void)reportTitle:(NSString *)title {
    _windowTitle = title;
    _windowTitleGroup = self.foregroundProcessGroup;
    [NSNotificationCenter.defaultCenter postNotificationName:TerminalTitleDidChangeNotification object:self];
}

- (void)reportAttention:(NSString *)text {
    _attentionText = text;
    _attentionCount++;
    [NSNotificationCenter.defaultCenter postNotificationName:TerminalAttentionNotification object:self];
}

// A program status report (OSC 7501, its text after "7501;"), as Kimi Code's
// were recorded (2026-11-28, PI_PROGRAM_STATUS=1): state=idle:app=kimi-code,
// state=working:app=kimi-code:msg=<base64 of its session's title>, the same
// with state=done, and state=clear (as it starts and as it exits); and as
// Claude Code 2.1.332's were, iSH answering its query (2026-11-28, 851, in
// the kernel log): state=idle:app=claude-code, state=working:app=claude-code,
// the same with msg=<base64 of what it does> (a tool call's description, or
// "1 shell still running": it says it works while a background task of its
// runs, its turn over), state=done:app=claude-code as its turn ends, and
// state=blocked:app=claude-code:kind=permission:msg=<base64 of what it asks
// to be allowed> (2026-11-28, 854: "trust this folder") while it waits for
// the person to allow it. Codex's state=idle, state=working and state=done,
// each with app=codex, were recorded in the kernel log (2026-12-03). Antigravity
// CLI 1.5.24's state=idle, state=working and state=done (with a message as a
// print-mode turn ends), and its blocked kinds auth ("Sign in required"),
// question ("Finish setup") and permission ("Trust this folder?"), were
// recorded after answering its OSC 7501 query (2026-12-04).
// Pairs of
// key=value by ':'. Those of the program as a whole have no id=; those of one
// of its tasks do, Claude Code's background shells' (2026-11-28):
// state=working:app=claude-code:id=<the task's
// id>:title=<base64 of its description> as one starts, state=clear:id=<the
// task's id> as it ends, taken for nothing, the program's own telling of
// what it does. One with a key, a state or an app not recorded is said in
// the kernel log, whole, and taken for nothing: what it would mean is not
// known.
- (void)programStatusReported:(NSString *)report frame:(NSData *)frame {
    void (^unrecognized)(NSString *) = ^(NSString *expected) {
        NSMutableString *hex = [NSMutableString stringWithCapacity:2 * frame.length];
        const uint8_t *bytes = frame.bytes;
        for (NSUInteger i = 0; i < frame.length; i++)
            [hex appendFormat:@"%02x", bytes[i]];
        printk("Ignoring OSC 7501 status from %s, expected %s, got %s (hex %s)\n",
               self.ttyName.UTF8String, expected.UTF8String, report.UTF8String, hex.UTF8String);
    };
    NSMutableDictionary<NSString *, NSString *> *pairs = [NSMutableDictionary new];
    for (NSString *pair in [report componentsSeparatedByString:@":"]) {
        // msg's base64 has '=' of its own
        NSRange equals = [pair rangeOfString:@"="];
        if (equals.location == NSNotFound) {
            unrecognized(@"key=value pairs separated by ':'");
            return;
        }
        pairs[[pair substringToIndex:equals.location]] = [pair substringFromIndex:NSMaxRange(equals)];
    }
    static NSSet<NSString *> *keys, *taskStartKeys, *taskEndKeys;
    // Each app's states recorded; clear, alone, Kimi Code's only
    static NSDictionary<NSString *, NSSet<NSString *> *> *states;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = [NSSet setWithArray:@[@"state", @"app", @"kind", @"msg"]];
        taskStartKeys = [NSSet setWithArray:@[@"state", @"app", @"id", @"title"]];
        taskEndKeys = [NSSet setWithArray:@[@"state", @"id"]];
        states = @{
            @"kimi-code": [NSSet setWithArray:@[@"idle", @"working", @"done"]],
            @"claude-code": [NSSet setWithArray:@[@"idle", @"working", @"done", @"blocked"]],
            @"codex": [NSSet setWithArray:@[@"idle", @"working", @"done"]],
            @"antigravity": [NSSet setWithArray:@[@"idle", @"working", @"done", @"blocked"]],
        };
    });
    NSString *state = pairs[@"state"];
    BOOL clear = [state isEqualToString:@"clear"];
    NSSet<NSString *> *reportKeys = [NSSet setWithArray:pairs.allKeys];
    if (pairs[@"id"] != nil) {
        BOOL taskStarts = [state isEqualToString:@"working"] && [pairs[@"app"] isEqualToString:@"claude-code"] &&
            [reportKeys isEqualToSet:taskStartKeys];
        BOOL taskEnds = clear && [reportKeys isEqualToSet:taskEndKeys];
        if (!taskStarts && !taskEnds)
            unrecognized(@"a recorded task start or end");
        return;
    }
    // kind=, blocked's alone: Claude's permission and Antigravity's auth,
    // question and permission, the ones recorded
    // pts/0, 2026-12-26: ESC ] 7501 ; state=error:app=codex ST.
    // Only the two-field form was recorded.
    BOOL codexError = [report isEqualToString:@"state=error:app=codex"];
    BOOL blocked = [state isEqualToString:@"blocked"];
    BOOL agyBlocked = [pairs[@"app"] isEqualToString:@"antigravity"] &&
        ([pairs[@"kind"] isEqualToString:@"auth"] || [pairs[@"kind"] isEqualToString:@"question"] ||
         [pairs[@"kind"] isEqualToString:@"permission"]);
    BOOL knownBlockedKind = ([pairs[@"app"] isEqualToString:@"claude-code"] && [pairs[@"kind"] isEqualToString:@"permission"]) || agyBlocked;
    if (![reportKeys isSubsetOfSet:keys] ||
            (clear ? pairs.count != 1 : !codexError && ![states[pairs[@"app"]] containsObject:state]) ||
            (blocked ? !knownBlockedKind : pairs[@"kind"] != nil)) {
        unrecognized(@"a recorded program, state and fields");
        return;
    }
    _programStatus = clear ? nil : state;
    _programStatusApp = clear ? nil : pairs[@"app"];
    _programStatusGroup = self.foregroundProcessGroup;
    [NSNotificationCenter.defaultCenter postNotificationName:TerminalProgramStatusDidChangeNotification object:self];
}

- (void)redrawProgram {
    [self sendSignalToForegroundJob:SIGWINCH_];
}

- (void)applyDimensions:(NSArray<NSNumber *> *)dimensions {
    UIView *view = _ghostty.view;
    struct winsize_ size = WinsizeFromDimensions(dimensions);
    int cols = size.col, rows = size.row;
    if (!cols || !rows)
        return;
    struct tty *tty = [self retainTty];
    if (!tty)
        return;
    pid_t_ winchGroup = 0;
    lock(&tty->lock);
    struct winsize_ was = tty->winsize;
    if (memcmp(&was, &size, sizeof(size)) != 0)
        winchGroup = tty_set_winsize_locked(tty, size);
    unlock(&tty->lock);
    // tty_open holds pids_lock while waiting for tty->lock.
    if (winchGroup != 0)
        send_group_signal(winchGroup, SIGWINCH_, SIGINFO_NIL);
    [self releaseTty:tty];
    if (view.window != nil && !view.window.hidden &&
            UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) {
        NSInteger width = lround(view.window.bounds.size.width);
        if (width > 0) {
            NSString *widthKey = [NSString stringWithFormat:@"%ld", (long) width];
            if (![lastWinsizesByWidth[widthKey] isEqualToArray:dimensions]) {
                lastWinsizesByWidth[widthKey] = dimensions;
                [NSUserDefaults.standardUserDefaults setObject:[lastWinsizesByWidth copy] forKey:kLastWinsizesByWidthKey];
            }
        }
        if (memcmp(&lastWinsize, &size, sizeof(size)) != 0) {
            lastWinsize = size;
            [NSUserDefaults.standardUserDefaults setObject:dimensions forKey:kLastWinsizeKey];
        }
    }
    if (was.row != rows || was.col != cols)
        printk("terminal size: %s %dx%d, was %dx%d, the app %s\n", self.ttyName.UTF8String, cols, rows,
               was.col, was.row, ApplicationStateName(UIApplication.sharedApplication.applicationState));
}

- (NSString *)ttyName {
    @synchronized (self) {
        if (_tty == NULL)
            return @"no tty";
        return [NSString stringWithFormat:@"%s%d", _tty->type == TTY_PSEUDO_SLAVE_MAJOR ? "pts/" : "tty", _tty->num];
    }
}

// Only observe layer handoffs when tracing is enabled. Refresh on a new
// gesture as well as visibility changes: recording can start mid-session.
- (void)updateLayerTrace:(BOOL)visible {
    if (visible && os_signpost_enabled(terminalLog)) {
        os_signpost_id_t identifier = os_signpost_id_make_with_id(terminalLog, self);
        [_ghostty traceFrames:^{
            os_signpost_event_emit(terminalLog, identifier, "Ghostty layer");
        }];
    } else {
        [_ghostty traceFrames:nil];
    }
}

// Observe Ghostty's existing recognizers without changing gesture arbitration.
// Local history scrolling may never produce an input event at the tty.
- (void)traceTerminalPan:(UIPanGestureRecognizer *)pan {
    if (pan.state == UIGestureRecognizerStateBegan)
        [self updateLayerTrace:YES];
    if (os_signpost_enabled(terminalLog))
        os_signpost_event_emit(terminalLog, os_signpost_id_make_with_id(terminalLog, self), "Terminal pan",
                "state=%ld mouseCaptured=%d", (long)pan.state, _ghostty.mouseCaptured);
}

- (void)setOutputFrameRate:(NSInteger)rate {
    lock(&_dataLock);
    _frameInterval = rate > 0 ? 1.0 / rate : 0;
    unlock(&_dataLock);

    [self updateLayerTrace:rate > 0];
}

// A scheduling hint only. Codex 0.177.3 ends synchronized redraws with
// these bytes, sometimes in a separate write. Ghostty still gets every
// byte and is the only parser. All other writes keep their normal timer.
static BOOL EndsSynchronizedUpdate(NSData *data) {
    static const char end[] = "\033[?2026l";
    const NSUInteger size = sizeof(end) - 1;
    return data.length >= size && !memcmp((const char *)data.bytes + data.length - size, end, size);
}

// Called with _dataLock held. A full batch, an echo or a completed
// redraw can advance a pending timer. Later writes never postpone it.
- (void)scheduleDrainLockedAfter:(CFTimeInterval)delay {
    if (!_output || !_pendingData.length || _destroyed || _drainState == DrainImmediate)
        return;
    if (_drainState == DrainDelayed && delay > 0)
        return;
    _drainState = delay > 0 ? DrainDelayed : DrainImmediate;
    dispatch_time_t deadline = delay > 0 ? dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)) : DISPATCH_TIME_NOW;
    dispatch_source_set_timer(_drainTimer, deadline, DISPATCH_TIME_FOREVER, 0);
}

- (int)sendOutput:(const void *)buf length:(int)len {
    lock(&_dataLock);
    // Echo runs with tty->lock held. Neither it nor a UI caller can wait
    // for a surface that may still need the main thread to attach.
    if (!NSThread.isMainThread && dispatch_get_specific(&inputQueueKey) != (__bridge void *)self) {
        while (_pendingData.length >= OutputHighWater && !_destroyed)
            wait_for_ignore_signals(&_dataConsumed, &_dataLock, NULL);
    }
    if (_destroyed) {
        unlock(&_dataLock);
        return len;
    }
    NSUInteger before = _pendingData.length;
    [_pendingData appendBytes:buf length:len];
    if (!_output && before < OutputHighWater && _pendingData.length >= OutputHighWater) {
        // Most consoles are never shown. Create their first surface only
        // when another write would otherwise wait indefinitely.
        dispatch_async(dispatch_get_main_queue(), ^{
            [self prepareBackgroundOutput];
        });
    }
    BOOL full = before < OutputBatch && _pendingData.length >= OutputBatch;
    BOOL syncEnd = _frameInterval > 0 && _drainState != DrainImmediate && len > 0 &&
            ((const char *)buf)[len - 1] == 'l' && EndsSynchronizedUpdate(_pendingData);
    if (!before || _awaitingEcho || full || syncEnd) {
        CFTimeInterval now = CACurrentMediaTime();
        CFTimeInterval elapsed = now - _lastPartialDrain;
        // Charge the gap between writes to the frame budget. Hidden tabs
        // keep the original batching policy. Allow at most one sync hint
        // per frame to advance the tail of a split redraw.
        CFTimeInterval delay = _frameInterval > 0 ? _frameInterval - elapsed :
                (elapsed >= OutputIdle ? 0 : 1.0 / 60);
        // npm 11.12.1 writes CSI 1 G, CSI 0 K and a spinner glyph separately
        // every 80 ms. Give a standalone return to column one a frame to
        // collect the redraw instead of flashing the cursor over the glyph.
        static const char columnOne[] = "\033[1G";
        if (_frameInterval > 0 && !before && len == sizeof(columnOne) - 1 &&
                !memcmp(buf, columnOne, sizeof(columnOne) - 1))
            delay = _frameInterval;
        if (syncEnd && now - _lastSyncHint >= _frameInterval) {
            _lastSyncHint = now;
            delay = 0;
        }
        if (_awaitingEcho || full)
            delay = 0;
        if (os_signpost_enabled(terminalLog))
            os_signpost_event_emit(terminalLog, os_signpost_id_make_with_id(terminalLog, self), "TTY output",
                    "bytes=%lu echo=%d sync=%d", (unsigned long)_pendingData.length, _awaitingEcho, syncEnd);
        _awaitingEcho = NO;
        [self scheduleDrainLockedAfter:delay];
    }
    unlock(&_dataLock);
    return len;
}

- (void)prepareBackgroundOutput {
    lock(&_dataLock);
    BOOL needsSurface = !_destroyed && !_output && _pendingData.length >= OutputHighWater;
    unlock(&_dataLock);
    // The tab may have acquired a visible view before this main-queue block ran.
    if (!needsSurface || self.ghostty.view.superview != nil)
        return;
    [self.ghostty prepareForBackgroundOutput];
    if (!UIApplication.sharedApplication.connectedScenes.count)
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(sceneConnected:) name:UISceneDidActivateNotification object:nil];
}

- (void)sceneConnected:(NSNotification *)notification {
    [NSNotificationCenter.defaultCenter removeObserver:self name:UISceneDidActivateNotification object:nil];
    [self prepareBackgroundOutput];
}

- (void)surfaceChanged {
    GhosttyOutput *output = _ghostty.attachedOutput;
    lock(&_dataLock);
    _output = output;
    [self scheduleDrainLockedAfter:0];
    unlock(&_dataLock);
}

- (void)resumeOutput {
    lock(&_dataLock);
    [self scheduleDrainLockedAfter:0];
    unlock(&_dataLock);
}

- (void)drainOutput {
    lock(&_dataLock);
    _drainState = DrainIdle;
    GhosttyOutput *output = _output;
    if (_destroyed || !_pendingData.length || !output.acceptsOutput) {
        unlock(&_dataLock);
        return;
    }
    NSMutableData *data = _pendingData;
    _pendingData = [NSMutableData data];
    // Don't hold the tail of a large burst for another frame. Once a
    // partial batch goes out, small writes resume their usual cadence.
    _lastPartialDrain = data.length >= OutputBatch ? 0 : CACurrentMediaTime();
    notify(&_dataConsumed);
    unlock(&_dataLock);
    self.outputCount++;
    if (os_signpost_enabled(terminalLog))
        os_signpost_event_emit(terminalLog, os_signpost_id_make_with_id(terminalLog, self), "Ghostty submit",
                "bytes=%lu", (unsigned long)data.length);
    [output receive:data];
}

// One serial queue per tty preserves the order of input and replies. Never
// hold the output buffer lock while entering the line discipline: it can
// echo synchronously through ios_tty_write.
- (void)sendInputBytes:(NSData *)input {
    if (os_signpost_enabled(terminalLog) && NSThread.isMainThread)
        os_signpost_event_emit(terminalLog, os_signpost_id_make_with_id(terminalLog, self), "Terminal input",
                "mouseCaptured=%d", _ghostty.mouseCaptured);
    NSData *bytes = [input copy];
    dispatch_async(_inputQueue, ^{
        @synchronized (self) {
            if (self->_hungUp)
                return;
        }
        struct tty *tty = [self retainTty];
        if (!tty)
            return;
        lock(&self->_dataLock);
        self->_awaitingEcho = YES;
        unlock(&self->_dataLock);
        if (os_signpost_enabled(terminalLog))
            os_signpost_event_emit(terminalLog, os_signpost_id_make_with_id(terminalLog, self), "TTY input");
        tty_input(tty, bytes.bytes, bytes.length, false);
        [self releaseTty:tty];
    });
}

// Mouse reports and terminal replies should leave the scroll position alone.
- (void)sendInput:(NSData *)input {
    _hasUserInput = YES;
    [self sendInputBytes:input];
    [self.scrollToBottomTask schedule];
}

- (void)pasteText:(NSString *)text {
    [self.ghostty paste:text];
}

- (void)scrollToBottom {
    [_ghostty performAction:@"scroll_to_bottom"];
}

+ (void)convertCommand:(NSArray<NSString *> *)command toArgs:(char *)argv limitSize:(size_t)maxSize {
    char *p = argv;
    for (NSString *cmd in command) {
        const char *c = cmd.UTF8String;
        // Save space for the final NUL byte in argv
        while (p < argv + maxSize - 1 && (*p++ = *c++));
        // If we reach the end of the buffer, the last string still needs to be
        // NUL terminated
        *p = '\0';
    }
    // Add the final NUL byte to argv
    *++p = '\0';
}

+ (Terminal *)terminalWithType:(int)type number:(int)number {
    return [[Terminal alloc] initWithType:type number:number];
}

+ (Terminal *)terminalWithUUID:(NSUUID *)uuid {
    @synchronized (Terminal.class) {
        return [terminalsByUUID objectForKey:uuid];
    }
}

// self.tty is a non-owning pointer that ios_tty_cleanup clears when the tty is
// freed; cleanup runs under ttys_lock, so take our own reference under it.
- (struct tty *)retainTty {
    lock(&ttys_lock);
    struct tty *tty = self.tty;
    if (tty != NULL) {
        lock(&tty->lock);
        tty->refcount++;
        unlock(&tty->lock);
    }
    unlock(&ttys_lock);
    return tty;
}

- (void)releaseTty:(struct tty *)tty {
    lock(&ttys_lock);
    tty_release(tty);
    unlock(&ttys_lock);
}

- (int)foregroundProcessGroup {
    struct tty *tty = [self retainTty];
    if (tty == NULL)
        return 0;
    lock(&tty->lock);
    pid_t_ fg_group = tty->fg_group;
    unlock(&tty->lock);
    [self releaseTty:tty];
    return fg_group;
}

- (int)sessionId {
    struct tty *tty = [self retainTty];
    if (tty == NULL)
        return 0;
    lock(&tty->lock);
    pid_t_ session = tty->session;
    unlock(&tty->lock);
    [self releaseTty:tty];
    return session;
}

- (void)sendSignalToForegroundJob:(int)signal {
    int fg_group = self.foregroundProcessGroup;
    if (fg_group != 0)
        send_group_signal(fg_group, signal, SIGINFO_NIL);
}

- (void)hangup {
    @synchronized (self) {
        if (_hungUp)
            return;
        _hungUp = YES;
    }
    struct tty *tty = [self retainTty];
    if (tty != NULL) {
        lock(&tty->lock);
        tty_hangup(tty);
        pid_t_ fg_group = tty->fg_group;
        unlock(&tty->lock);
        // Like Linux, tell the foreground job the terminal went away, or a process
        // blocked somewhere other than a tty read would never notice. Sent after
        // dropping tty->lock: send_group_signal takes pids_lock, and tty_open takes
        // the two in the opposite order.
        if (fg_group != 0) {
            send_group_signal(fg_group, SIGHUP_, SIGINFO_NIL);
            send_group_signal(fg_group, SIGCONT_, SIGINFO_NIL);
        }
        [self releaseTty:tty];
    }
    @synchronized (Terminal.class) {
        if ([terminals objectForKey:self.terminalsKey] == self)
            [terminals removeObjectForKey:self.terminalsKey];
    }
}

- (void)destroy {
    // Wake blocked writers before taking the tty locks during hangup.
    lock(&_dataLock);
    _destroyed = YES;
    _pendingData.length = 0;
    notify(&_dataConsumed);
    unlock(&_dataLock);
    [self hangup];
}

- (void)dealloc {
    // ios_tty_cleanup can drop the last reference on an emulator thread.
    // Release the surface and the timers together on the main thread.
    // A duplicate lookup returns the existing instance before creating a timer.
    if (_drainTimer)
        dispatch_source_cancel(_drainTimer);
    DelayedUITask *scrollToBottomTask = _scrollToBottomTask;
    GhosttyBridge *ghostty = _ghostty;
    _scrollToBottomTask = nil;
    _ghostty = nil;
    dispatch_block_t cleanup = ^{
        [scrollToBottomTask cancel];
        [ghostty setVisible:NO];
    };
    if (NSThread.isMainThread)
        cleanup();
    else
        dispatch_async(dispatch_get_main_queue(), cleanup);
}

+ (void)initialize {
    if (self == Terminal.class) {
        terminalLog = os_log_create("app.ish", OS_LOG_CATEGORY_DYNAMIC_TRACING);
        terminals = [NSMapTable strongToWeakObjectsMapTable];
        terminalsByUUID = [NSMapTable strongToWeakObjectsMapTable];
        NSArray<NSNumber *> *size = [NSUserDefaults.standardUserDefaults arrayForKey:kLastWinsizeKey];
        lastWinsize = WinsizeFromDimensions(size);
        NSDictionary *sizes = [NSUserDefaults.standardUserDefaults dictionaryForKey:kLastWinsizesByWidthKey];
        lastWinsizesByWidth = sizes != nil ? [sizes mutableCopy] : [NSMutableDictionary new];
    }
}

@end


static int ios_tty_init(struct tty *tty) {
    // This is called with ttys_lock but that results in deadlock since the main thread can also acquire ttys_lock. So release it.
    unlock(&ttys_lock);
    void (^init_block)(void) = ^{
        Terminal *terminal = [Terminal terminalWithType:tty->type number:tty->num];
        tty->data = (void *) CFBridgingRetain(terminal);
        terminal.tty = tty;
    };
    if ([NSThread isMainThread])
        init_block();
    else
        dispatch_sync(dispatch_get_main_queue(), init_block);

    lock(&ttys_lock);
    return 0;
}

static int ios_tty_write(struct tty *tty, const void *buf, size_t len, bool blocking) {
    Terminal *terminal = (__bridge Terminal *) tty->data;
    return [terminal sendOutput:buf length:(int) len];
}

static void ios_tty_cleanup(struct tty *tty) {
    Terminal *terminal = CFBridgingRelease(tty->data);
    tty->data = NULL;
    terminal.tty = NULL;
}

struct tty_driver_ops ios_tty_ops = {
    .init = ios_tty_init,
    .write = ios_tty_write,
    .cleanup = ios_tty_cleanup,
};
DEFINE_TTY_DRIVER(ios_console_driver, &ios_tty_ops, TTY_CONSOLE_MAJOR, 64);
struct tty_driver ios_pty_driver = {.ops = &ios_tty_ops};
