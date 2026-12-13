//
//  Terminal.m
//  iSH
//
//  Created by Theodore Dubois on 10/18/17.
//

#import "Terminal.h"
#import "iSH-Swift.h"
#import <QuartzCore/QuartzCore.h>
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
    CFTimeInterval _lastDrain;
    NSMutableData *_pendingData;
    BOOL _destroyed;
}
@property (nonatomic) tty_t tty;
@property (nonatomic) BOOL hungUp;
@property DelayedUITask *refreshTask;
@property DelayedUITask *scrollToBottomTask;
@property NSNumber *terminalsKey;
@property NSUUID *uuid;
@end

@implementation Terminal
@synthesize ghostty = _ghostty;

// Batch small writes before submitting the raw bytes to Ghostty's parser.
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
            self.refreshTask = [[DelayedUITask alloc] initWithTarget:self action:@selector(refresh)];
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
    _ghostty.outputReady = ^{
        [weakSelf refresh];
    };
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
    BOOL blocked = [state isEqualToString:@"blocked"];
    BOOL agyBlocked = [pairs[@"app"] isEqualToString:@"antigravity"] &&
        ([pairs[@"kind"] isEqualToString:@"auth"] || [pairs[@"kind"] isEqualToString:@"question"] ||
         [pairs[@"kind"] isEqualToString:@"permission"]);
    BOOL knownBlockedKind = ([pairs[@"app"] isEqualToString:@"claude-code"] && [pairs[@"kind"] isEqualToString:@"permission"]) || agyBlocked;
    if (![reportKeys isSubsetOfSet:keys] ||
            (clear ? pairs.count != 1 : ![states[pairs[@"app"]] containsObject:state]) ||
            (blocked ? !knownBlockedKind : pairs[@"kind"] != nil)) {
        unrecognized(@"a recorded program, state and fields");
        return;
    }
    _programStatus = clear ? nil : state;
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
    lock(&tty->lock);
    struct winsize_ was = tty->winsize;
    if (memcmp(&was, &size, sizeof(size)) != 0)
        tty_set_winsize(tty, size);
    unlock(&tty->lock);
    [self releaseTty:tty];
    if (view.window != nil &&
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
    struct tty *tty = self.tty;
    if (tty == NULL)
        return @"no tty";
    return [NSString stringWithFormat:@"%s%d", tty->type == TTY_PSEUDO_SLAVE_MAJOR ? "pts/" : "tty", tty->num];
}

- (int)sendOutput:(const void *)buf length:(int)len {
    lock(&_dataLock);
    if (!NSThread.isMainThread) {
        // The main thread is the only one that can unblock this, so sleeping here would be a deadlock.
        // The only reason for this to be called on the main thread is if input is echoed.
        while (_pendingData.length >= OutputHighWater && !_destroyed) {
            wait_for_ignore_signals(&_dataConsumed, &_dataLock, NULL);
        }
    }
    if (_destroyed) {
        // Nobody will ever render this; pretend it was written so the writer moves on to its EIO.
        unlock(&_dataLock);
        return len;
    }
    NSUInteger before = _pendingData.length;
    [_pendingData appendBytes:buf length:len];
    BOOL first = before == 0 && len > 0;
    BOOL fullBatch = before < OutputBatch && _pendingData.length >= OutputBatch;
    // A partial batch may already have tried to drain before the tab
    // acquired a surface. Wake it again when the next writer would block.
    BOOL fullBuffer = before < OutputHighWater && _pendingData.length >= OutputHighWater;
    if (fullBuffer || fullBatch || (first && CACurrentMediaTime() - _lastDrain >= OutputIdle)) {
        // Echo after idle and a full batch need no frame delay. Even for a
        // main-thread echo, release _dataLock before entering refresh.
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.refreshTask cancel];
            [self refresh];
        });
    } else if (first) {
        [self.refreshTask schedule];
    }
    unlock(&_dataLock);
    return len;
}


// Terminal replies and mouse reports must not pull a reader back to the
// prompt. Only input from the app's keyboard scrolls the native view.
- (void)sendInputBytes:(NSData *)input {
    struct tty *tty = [self retainTty];
    if (!tty)
        return;
    tty_input(tty, input.bytes, input.length, 0);
    [self releaseTty:tty];
}

- (void)sendInput:(NSData *)input {
    [self sendInputBytes:input];
    [self.scrollToBottomTask schedule];
}

- (void)pasteText:(NSString *)text {
    [self.ghostty paste:text];
}

- (void)scrollToBottom {
    [_ghostty performAction:@"scroll_to_bottom"];
}

- (void)sceneConnected:(NSNotification *)notification {
    [NSNotificationCenter.defaultCenter removeObserver:self name:UISceneDidActivateNotification object:nil];
    [self refresh];
}

- (void)refresh {
    lock(&_dataLock);
    NSUInteger waiting = _pendingData.length;
    unlock(&_dataLock);
    if (!waiting)
        return;

    // Most login consoles are never shown. Only build an offscreen surface
    // when a writer would otherwise wait indefinitely for its first view.
    if (waiting >= OutputHighWater && !_ghostty.acceptsOutput) {
        [self.ghostty prepareForBackgroundOutput];
        if (!_ghostty.view.window && !_ghostty.acceptsOutput && !UIApplication.sharedApplication.connectedScenes.count)
            [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(sceneConnected:) name:UISceneDidActivateNotification object:nil];
    }
    if (!_ghostty.acceptsOutput)
        return;

    lock(&_dataLock);
    NSMutableData *data = _pendingData;
    _pendingData = [NSMutableData data];
    _lastDrain = CACurrentMediaTime();
    notify(&_dataConsumed);
    unlock(&_dataLock);
    if (data.length) {
        _outputCount++;
        [_ghostty receive:data];
    }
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
    [self hangup];
    // Drop unrendered output and wake a writer blocked in sendOutput; its next
    // write fails with EIO now that the tty is hung up.
    lock(&_dataLock);
    _destroyed = YES;
    _pendingData.length = 0;
    notify(&_dataConsumed);
    unlock(&_dataLock);
}

- (void)dealloc {
    // ios_tty_cleanup can drop the last reference on an emulator thread.
    // Release the surface and the timers together on the main thread.
    DelayedUITask *refreshTask = _refreshTask, *scrollToBottomTask = _scrollToBottomTask;
    GhosttyBridge *ghostty = _ghostty;
    _refreshTask = _scrollToBottomTask = nil;
    _ghostty = nil;
    dispatch_block_t cleanup = ^{
        [refreshTask cancel];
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
