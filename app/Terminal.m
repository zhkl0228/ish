//
//  Terminal.m
//  iSH
//
//  Created by Theodore Dubois on 10/18/17.
//

#import "Terminal.h"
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

@interface Terminal () <WKScriptMessageHandler, WKNavigationDelegate> {
    lock_t _dataLock;
    cond_t _dataConsumed;
    CFTimeInterval _lastDrain;   // under _dataLock
    NSMutableData *_spareData;   // main thread only
    // Main thread: a write's answer from a page that ended is not this one's.
    unsigned _pageGeneration;
    // Main thread: the next batch's timer fired before WebKit finished the last write.
    BOOL _refreshDue;
}

@property BOOL loaded;
@property (nonatomic) tty_t tty;
// lock with dataLock for !linux and @synchronized(self) for linux
@property (nonatomic) NSMutableData *pendingData;
// Main thread: WebKit is still parsing a write or replay for the current page.
@property (nonatomic) BOOL outputInProgress;
// set by destroy (under dataLock for !linux); output is discarded from then on
@property (nonatomic) BOOL destroyed;
// set by hangup; the signals are only sent once
@property (nonatomic) BOOL hungUp;
// under dataLock: a page asked for, for output no view has taken (sendOutput:)
@property (nonatomic) BOOL pageAsked;

@property DelayedUITask *refreshTask;
@property DelayedUITask *scrollToBottomTask;

@property BOOL applicationCursor;
// The modes the program set, as the escape sequences that set them (term.js's
// modesToRestore), for a page loaded again (webViewWebContentProcessDidTerminate:)
@property NSString *modes;
// The page loading again, its web content process having ended: the modes and
// a redraw to come once it has (redrawProgram)
@property BOOL reloading;
// Its web content process ended with the app in the background, its page not
// loaded again yet: it is on output for it (refresh), or as the app comes
// back (applicationWillEnterForeground:)
@property BOOL reloadWaiting;

@property NSNumber *terminalsKey;
@property NSUUID *uuid;
// The tty's winsize_reads when its size was last set: how many times the
// program owning it read that size before the next (syncWindowSize's log)
@property unsigned winsizeReadsAtSet;
// The program's size a row short (redrawProgram), till the page's is set back
@property BOOL redrawing;
// Each change of the size, for the one the screen is drawn again after (redrawOnceSettled)
@property NSUInteger sizeChanges;

@end

@implementation WeakScriptMessageHandler {
    __weak id <WKScriptMessageHandler> _handler;
}
- (instancetype)initWithHandler:(id <WKScriptMessageHandler>)handler {
    if (self = [super init])
        _handler = handler;
    return self;
}
- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    [_handler userContentController:userContentController didReceiveScriptMessage:message];
}
@end

@interface CustomWebView : WKWebView
@end
@implementation CustomWebView
- (BOOL)canPerformAction:(SEL)action withSender:(id)sender {
    if (action == @selector(copy:) || action == @selector(paste:)) {
        return NO;
    }
    return [super canPerformAction:action withSender:sender];
}
@end

// WKProcessPool is deprecated as of iOS 15 ("Creating and using multiple
// instances of WKProcessPool no longer has any effect"), yet a web view's
// configuration still takes one, and its pool is what decides its process
// (WebKit's WKWebViewConfiguration.mm, WebProcessPool.cpp, 2026-12-01)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

// WebKit's private interface for a pool of one web content process
// (_WKProcessPoolConfiguration.h, WKProcessPoolPrivate.h)
@protocol ISHWKProcessPoolConfiguration <NSObject>
@property (nonatomic) BOOL usesSingleWebProcess;
@end
@interface WKProcessPool (ISHPrivate)
- (instancetype)_initWithConfiguration:(id<ISHWKProcessPoolConfiguration>)configuration;
@end

// The pool of every terminal's web view: all their pages in one web content
// process (WebKit's usesSingleWebProcess), not a process each. iOS ends a web
// content process none of whose pages has been shown for about 5 minutes
// (2026-12-01: "killing_idle_process ... (long-idle-exit 0 326s ...)", jetsam
// reason 17, with memory to spare): a hidden tab's own process was ended, its
// page loaded again with its scrollback gone, and ended again 5 minutes on.
// In the shown tab's process, a hidden tab's page lives while the app is in
// the foreground. It saves a process's memory for each tab too.
static WKProcessPool *TerminalProcessPool(void) {
    static WKProcessPool *pool;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class configurationClass = NSClassFromString(@"_WKProcessPoolConfiguration");
        if (![WKProcessPool instancesRespondToSelector:@selector(_initWithConfiguration:)] ||
            ![configurationClass instancesRespondToSelector:@selector(setUsesSingleWebProcess:)]) {
            printk("terminal: WebKit has no single web content process mode (_WKProcessPoolConfiguration %s): a process for each tab's page\n",
                   configurationClass == nil ? "missing" : "without usesSingleWebProcess, or WKProcessPool without _initWithConfiguration:");
            pool = [WKProcessPool new];
            return;
        }
        id<ISHWKProcessPoolConfiguration> configuration = [configurationClass new];
        configuration.usesSingleWebProcess = YES;
        pool = [[WKProcessPool alloc] _initWithConfiguration:configuration];
    });
    return pool;
}
#pragma clang diagnostic pop

@implementation Terminal
@synthesize webView = _webView;

// Let a burst fill the next batch while WebKit parses the current one.
// Backpressure starts at the high water mark and ends on a full drain.
static const NSUInteger OutputBatch = 32 * 1024;
static const NSUInteger OutputHighWater = 64 * 1024;
static const CFTimeInterval OutputIdle = 2.0 / 60;

static NSMapTable<NSNumber *, Terminal *> *terminals;
static NSMapTable<NSUUID *, Terminal *> *terminalsByUUID;

// The size a shown terminal's page last gave its tty, kept by window width for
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
            self.pendingData = [NSMutableData data];
            // none set yet
            self.modes = @"";
            self.refreshTask = [[DelayedUITask alloc] initWithTarget:self action:@selector(refresh)];
            self.scrollToBottomTask = [[DelayedUITask alloc] initWithTarget:self action:@selector(scrollToBottom)];
            lock_init(&_dataLock);
            cond_init(&_dataConsumed);

            [terminals setObject:self forKey:self.terminalsKey];
            self.uuid = [NSUUID UUID];
            [terminalsByUUID setObject:self forKey:self.uuid];
            [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(applicationWillEnterForeground:)
                                                       name:UIApplicationWillEnterForegroundNotification object:nil];
        }
        return self;
    }
}

static NSString *const TERMINAL_HANDLERS[] = {@"load", @"log", @"sendInput", @"sendBinary", @"resize", @"propUpdate", @"setTitle", @"copyText",
                                              @"notify", @"programStatus"};

NSNotificationName const TerminalTitleDidChangeNotification = @"TerminalTitleDidChangeNotification";
NSNotificationName const TerminalAttentionNotification = @"TerminalAttentionNotification";
NSNotificationName const TerminalProgramStatusDidChangeNotification = @"TerminalProgramStatusDidChangeNotification";

- (WKWebView *)webView {
    if (_webView == nil) {
        WKWebViewConfiguration *config = [WKWebViewConfiguration new];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        config.processPool = TerminalProcessPool();
#pragma clang diagnostic pop
        id <WKScriptMessageHandler> handler = [[WeakScriptMessageHandler alloc] initWithHandler:self];
        for (size_t i = 0; i < sizeof(TERMINAL_HANDLERS)/sizeof(TERMINAL_HANDLERS[0]); i++)
            [config.userContentController addScriptMessageHandler:handler name:TERMINAL_HANDLERS[i]];
        // Start at the size of the screen, so that output written before the
        // terminal is shown wraps about where it will. Not much bigger: WebKit
        // gives a tiled layer whose tiles would take over 156 MB a reduced
        // contents scale, and keeps that scale when the layer shrinks back to
        // an untiled one (GraphicsLayerCA's contentsScaleLimitingFactor is only
        // recomputed while tiled). This used to be 10000x10000; when a
        // compositing pass ran at that size, as it now and then did for the
        // first terminal at launch, its text stayed blurry until it closed.
        CGRect webviewSize = {CGPointZero, UIScreen.mainScreen.bounds.size};
        _webView = [[CustomWebView alloc] initWithFrame:webviewSize configuration:config];
        if (@available(macOS 13.3, iOS 16.4, tvOS 16.4, *))
            _webView.inspectable = YES;
        _webView.scrollView.scrollEnabled = NO;
        _webView.navigationDelegate = self;
        [self loadPage];
    }
    return _webView;
}

+ (NSDictionary<NSString *, id> *)styleWithPalette:(Palette *)palette {
    UserPreferences *prefs = UserPreferences.shared;
    NSMutableDictionary<NSString *, id> *style = [@{
        @"fontFamily": prefs.fontFamily,
        @"fontSize": prefs.fontSize,
        @"foregroundColor": palette.foregroundColor,
        @"backgroundColor": palette.backgroundColor,
        @"blinkCursor": @(prefs.blinkCursor),
        @"minimumContrastRatio": @(UIAccessibilityDarkerSystemColorsEnabled() ? 4.5 : 1),
        @"cursorShape": prefs.cursorShapeName,
    } mutableCopy];
    if (prefs.palette.colorPaletteOverrides) {
        style[@"colorPaletteOverrides"] = palette.colorPaletteOverrides;
    }
    return style;
}

- (void)loadPage {
    NSURL *xtermHtmlFile = [NSBundle.mainBundle URLForResource:@"term" withExtension:@"html"];
    [_webView loadFileURL:xtermHtmlFile allowingReadAccessToURL:xtermHtmlFile];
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
    // The window's size from the page, if it has loaded: a terminal no view
    // has shown (the consoles init's gettys open, tty1 to tty6) gets a page
    // as a view shows it, the size then once it loads. Asking made it one, a
    // web content process loading the page for each console as the app
    // started: seven of them for one tab, a tenth of a second of a core each.
    // Asked of a page still loading, its getSize had no answer, read as 0x0:
    // the size above taken back (2026-12-01, a tab as the app started).
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.loaded)
            [self syncWindowSize];
    });
}

// Main thread with _dataLock held. The producer can start filling the
// other buffer before we convert this one for WebKit.
- (NSMutableData *)takeOutput {
    NSMutableData *data = _pendingData;
    _pendingData = _spareData ?: [NSMutableData data];
    _spareData = nil;
    _lastDrain = CACurrentMediaTime();
    _outputInProgress = YES;
    notify(&_dataConsumed);
    return data;
}

- (NSString *)outputString:(NSMutableData *)data {
    NSString *string = [[NSString alloc] initWithBytes:data.bytes length:data.length encoding:NSISOLatin1StringEncoding];
    if (data.length <= OutputHighWater) {
        data.length = 0;
        _spareData = data;
    }
    return string;
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if ([message.name isEqualToString:@"load"]) {
        BOOL reloaded = self.reloading;
        self.reloading = NO;
        struct winsize_ ttySize = {0};
        struct tty *tty = [self retainTty];
        if (tty != NULL) {
            lock(&tty->lock);
            ttySize = tty->winsize;
            unlock(&tty->lock);
            [self releaseTty:tty];
        }
        NSMutableData *initialData = nil;
        BOOL hadPending = NO;
        unsigned generation = 0;
        lock(&_dataLock);
        hadPending = _pendingData.length > 0;
        if (reloaded) {
            // the modes before the output that came since
            NSMutableData *data = [[self.modes dataUsingEncoding:NSASCIIStringEncoding] mutableCopy];
            [data appendData:_pendingData];
            _pendingData = data;
        }
        if (ttySize.col > 0 && ttySize.row > 0 && _pendingData.length > 0) {
            initialData = [self takeOutput];
            generation = _pageGeneration;
        }
        BOOL needsRefresh = _pendingData.length > 0;
        unlock(&_dataLock);
        // The preferences' style, before the size is taken: a page no view
        // shows has no other (TerminalView's, as it shows it), xterm.js's own
        // font not the preferences'. A hidden tab's page loaded again was 51x18,
        // not 43x15, its program given that size till the tab was shown
        // (2026-12-01).
        // Sent before loaded is set, for a view's style, its palette maybe
        // not the preferences', to come after it.
        // If output arrived before the page loaded (e.g. a background tab
        // started while unfolded and first shown folded), replay it at the
        // tty's size first so zsh's PROMPT_SP erase matches what the program
        // saw, then fit to the view and sync the tty's size.
        NSDictionary<NSString *, id> *style = [Terminal styleWithPalette:UserPreferences.shared.palette];
        if (initialData != nil) {
            if (hadPending)
                _outputCount++;
            NSString *dataString = [self outputString:initialData];
            [self.webView callAsyncJavaScript:@"return exports.replayOutput(data, cols, rows, style)"
                                    arguments:@{@"data": dataString, @"cols": @(ttySize.col), @"rows": @(ttySize.row), @"style": style}
                                      inFrame:nil
                               inContentWorld:WKContentWorld.pageWorld
                            completionHandler:^(id _, NSError *error) {
                if (error != nil)
                    NSLog(@"replayOutput: %@", error);
                if (self->_pageGeneration != generation)
                    return;
                [self syncWindowSize];
                if (reloaded)
                    [self redrawProgram];
                [self finishOutput];
            }];
        } else {
            NSString *json = [[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:style options:0 error:nil] encoding:NSUTF8StringEncoding];
            [self.webView evaluateJavaScript:[NSString stringWithFormat:@"exports.updateStyle(%@)", json] completionHandler:^(id _, NSError *error) {
                // the tty's size, which it may not have had (setTty:)
                [self syncWindowSize];
                if (reloaded)
                    [self redrawProgram];
            }];
        }
        self.loaded = YES;
        if (needsRefresh)
            [self.refreshTask schedule];
        // make sure this setting works if it's set before loading
        self.enableVoiceOverAnnounce = self.enableVoiceOverAnnounce;
    } else if ([message.name isEqualToString:@"log"]) {
        NSLog(@"%@", message.body);
    } else if ([message.name isEqualToString:@"sendInput"]) {
        NSData *data = [message.body dataUsingEncoding:NSUTF8StringEncoding];
        [self sendInput:data];
    } else if ([message.name isEqualToString:@"sendBinary"]) {
        // bytes, one to a character (xterm.js's onBinary: old mouse reports)
        NSData *data = [message.body dataUsingEncoding:NSISOLatin1StringEncoding];
        [self sendInput:data];
    } else if ([message.name isEqualToString:@"copyText"]) {
        // a program's copy (OSC 52)
        UIPasteboard.generalPasteboard.string = message.body;
    } else if ([message.name isEqualToString:@"resize"]) {
        // xterm.js took a size, its alternate screen cut to it or grown: said
        // with the window it was laid out in and the web view's size then
        // (which of them was late, if the page's size is not the view's), and
        // given to the tty, which checks it is the size the page has by then
        NSArray<NSNumber *> *size = message.body;
        printk("terminal %s: its page %dx%d, its window %dx%d, the web view %s\n", self.ttyName.UTF8String,
               size[0].intValue, size[1].intValue, size[2].intValue, size[3].intValue,
               NSStringFromCGSize(self.webView.frame.size).UTF8String);
        [self syncWindowSizeAfterPageCols:size[0].intValue rows:size[1].intValue];
    } else if ([message.name isEqualToString:@"propUpdate"]) {
        [self setValue:message.body[1] forKey:message.body[0]];
    } else if ([message.name isEqualToString:@"setTitle"]) {
        _windowTitle = message.body;
        _windowTitleGroup = self.foregroundProcessGroup;
        [NSNotificationCenter.defaultCenter postNotificationName:TerminalTitleDidChangeNotification object:self];
    } else if ([message.name isEqualToString:@"programStatus"]) {
        [self programStatusReported:message.body];
    } else if ([message.name isEqualToString:@"notify"]) {
        // [title, text]: the bell's both empty; iTerm2's, no title. The tab
        // shows its own title for it, which says where it came from.
        NSArray<NSString *> *notice = message.body;
        _attentionText = notice[1];
        _attentionCount++;
        [NSNotificationCenter.defaultCenter postNotificationName:TerminalAttentionNotification object:self];
    }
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
- (void)programStatusReported:(NSString *)report {
    NSMutableDictionary<NSString *, NSString *> *pairs = [NSMutableDictionary new];
    for (NSString *pair in [report componentsSeparatedByString:@":"]) {
        // msg's base64 has '=' of its own
        NSRange equals = [pair rangeOfString:@"="];
        if (equals.location == NSNotFound) {
            printk("program status (OSC 7501): a pair not key=value (%s), taken for nothing: %s\n",
                   pair.UTF8String, report.UTF8String);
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
            printk("program status (OSC 7501) of a task, its keys, state or app not recorded, taken for nothing: %s\n",
                   report.UTF8String);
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
        printk("program status (OSC 7501) of a key, a state or an app not recorded, taken for nothing: %s\n",
               report.UTF8String);
        return;
    }
    _programStatus = clear ? nil : state;
    _programStatusGroup = self.foregroundProcessGroup;
    [NSNotificationCenter.defaultCenter postNotificationName:TerminalProgramStatusDidChangeNotification object:self];
}

// Its page's web content process ended (iOS ends one idle for some minutes,
// with no page of it shown, the app in the background: TerminalProcessPool;
// or as the memory runs short): the page is loaded again, given the modes the
// program had set before its output goes on, and the program is made to draw
// its screen again (redrawProgram). What the page showed, the scrollback
// too, is gone. Without this WebKit loaded the page again of itself, blank:
// 2026-11-28, Claude Code in full screen, its output went on over a normal
// screen, as repeated and overlapping lines, its scrollback the drags'
// (mouse reporting gone), its history out of their reach.
// With the app in the background and no output waiting (a writer may be
// waiting for it to be taken), the page waits for output for it or for the
// app to come back (reloadWaiting): loaded at once, its new process was as
// idle, and was ended again some minutes on, each tab's page loaded and its
// program drawing its screen again each time (2026-12-01).
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    lock(&_dataLock);
    _pageGeneration++;
    _refreshDue = NO;
    // the write it was given as it ended has no answer to wait for
    _outputInProgress = NO;
    NSUInteger waiting = _pendingData.length;
    unlock(&_dataLock);
    BOOL wait = UIApplication.sharedApplication.applicationState == UIApplicationStateBackground && waiting == 0;
    printk("terminal %s: its page's web content process ended; %s, %lu bytes of output waiting, the modes to give back: %s\n",
           self.uuid.UUIDString.UTF8String,
           wait ? "the app in the background: the page loads again on output or as the app comes back" : "the page loaded again",
           (unsigned long) waiting,
           [self.modes stringByReplacingOccurrencesOfString:@"\x1b" withString:@"\\e"].UTF8String);
    self.loaded = NO;
    self.reloading = YES;
    if (wait) {
        self.reloadWaiting = YES;
        return;
    }
    [self loadPage];
}

// The page waiting to load again (reloadWaiting), loaded: why, for the log
- (void)loadWaitingPage:(const char *)why {
    if (!self.reloadWaiting)
        return;
    self.reloadWaiting = NO;
    printk("terminal %s: its page loaded again, %s\n", self.uuid.UUIDString.UTF8String, why);
    [self loadPage];
}

- (void)applicationWillEnterForeground:(NSNotification *)notification {
    [self loadWaitingPage:"the app coming back"];
}

// The program owning the terminal made to draw its screen again (the page
// loaded again, or the size settled: redrawOnceSettled): the terminal a row
// shorter, for the program only (the page keeps its rows), till a program has
// asked for its size (its SIGWINCH's TIOCGWINSZ), or for 3 seconds, then as
// tall as the page again, as a resize would, which a full-screen program
// draws its screen again for. A SIGWINCH alone, the size as it was, it may
// not: Claude Code 2.1.332 draws again only for a size that changed.
- (void)redrawProgram {
    [self.webView evaluateJavaScript:@"exports.getSize()" completionHandler:^(NSArray<NSNumber *> *dimensions, NSError *error) {
        struct winsize_ size = WinsizeFromDimensions(dimensions);
        if (self.tty == NULL || size.row < 2 || !size.col)
            return;
        size.ypixel -= size.ypixel / size.row;
        size.row--;
        lock(&self.tty->lock);
        unsigned reads = self.tty->winsize_reads;
        tty_set_winsize(self.tty, size);
        unlock(&self.tty->lock);
        self.redrawing = YES;
        [self syncWindowSizeOnceRead:reads waited:0];
    }];
}

// waited: in 50 ms
- (void)syncWindowSizeOnceRead:(unsigned)reads waited:(int)waited {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (self.tty == NULL)
            return;
        lock(&self.tty->lock);
        BOOL read = self.tty->winsize_reads != reads;
        unlock(&self.tty->lock);
        if (!read && waited < 60) {
            [self syncWindowSizeOnceRead:reads waited:waited + 1];
            return;
        }
        [self syncWindowSize];
    });
}

- (void)syncWindowSize {
    [self syncWindowSizeAfterPageCols:0 rows:0];
}

// The tty given the size the page has, and a full-screen program's screen
// drawn again once the size settles (redrawOnceSettled) if the program may
// have missed a size: the page took one (pageCols by pageRows, its resize's;
// 0 for none) that it no longer has as it is asked, the tty never given it
// (30 rows, 28 and 30 again as the keyboard went down: 2026-11-29, 862, the
// tty's 30 rows never changed, and Claude Code drew nothing again over its
// screen moved up two rows); or the tty's last size went unread, none of its
// programs having asked for it (TIOCGWINSZ) before this one. A size a
// program saw it draws for itself: made to draw again for every one (863),
// Claude Code drew four times as a tab was shown, at a row less among them.
- (void)syncWindowSizeAfterPageCols:(int)pageCols rows:(int)pageRows {
    [self.webView evaluateJavaScript:@"exports.getSize()" completionHandler:^(NSArray<NSNumber *> *dimensions, NSError *error) {
        struct winsize_ size = WinsizeFromDimensions(dimensions);
        int cols = size.col, rows = size.row;
        if (self.tty == NULL || !cols || !rows)
            return;
        lock(&self.tty->lock);
        struct winsize_ was = self.tty->winsize;
        unsigned reads = self.tty->winsize_reads - self.winsizeReadsAtSet;
        tty_set_winsize(self.tty, size);
        self.winsizeReadsAtSet = self.tty->winsize_reads;
        unlock(&self.tty->lock);
        if (self.webView.window != nil && cols > 0 && rows > 0 &&
                UIApplication.sharedApplication.applicationState != UIApplicationStateBackground) {
            NSInteger width = lround(self.webView.window.bounds.size.width);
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
        BOOL changed = was.row != rows || was.col != cols;
        BOOL unread = changed && reads == 0 && was.row != 0;
        BOOL passed = pageRows != 0 && (pageCols != cols || pageRows != rows);
        if (changed)
            printk("terminal size: %s %dx%d, was %dx%d (read %u times)%s, the app %s\n", self.ttyName.UTF8String, cols,
                   rows, was.col, was.row, reads, self.redrawing ? ", a redraw's" : "",
                   ApplicationStateName(UIApplication.sharedApplication.applicationState));
        if (passed)
            printk("terminal %s: its page %dx%d for a moment, %dx%d by now, the tty not given it\n",
                   self.ttyName.UTF8String, pageCols, pageRows, cols, rows);
        if (self.redrawing)
            self.redrawing = NO;
        else if (unread || passed)
            [self redrawOnceSettled];
    }];
}

// A full-screen program's screen drawn again once its size has stayed for
// 0.3 s. The keyboard going up and down as the app came back from the home
// screen took the size there and back (15, 28 and 30 rows; once 30, 15, 30
// in 14 ms). The terminal cuts its alternate screen to each size: going from
// 30 rows to 28 took Claude Code's bottom border and status line away, and
// back to 30 brought two empty rows. Claude Code, which had not read the 28,
// saw its own size again and drew nothing, the screen left so (2026-11-29).
// The program's own screen only: a shell's lines the page keeps whole.
- (void)redrawOnceSettled {
    NSUInteger change = ++self.sizeChanges;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (change != self.sizeChanges || self.reloading || ![self.modes containsString:@"\x1b[?1049h"])
            return;
        [self redrawProgram];
    });
}

- (NSString *)ttyName {
    struct tty *tty = self.tty;
    if (tty == NULL)
        return @"no tty";
    return [NSString stringWithFormat:@"%s%d", tty->type == TTY_PSEUDO_SLAVE_MAJOR ? "pts/" : "tty", tty->num];
}

- (void)setEnableVoiceOverAnnounce:(BOOL)enableVoiceOverAnnounce {
    _enableVoiceOverAnnounce = enableVoiceOverAnnounce;
    [self.webView evaluateJavaScript:[NSString stringWithFormat:@"exports.setAccessibilityEnabled(%@)",
                                      enableVoiceOverAnnounce ? @"true" : @"false"]
                   completionHandler:nil];
}

- (int)sendOutput:(const void *)buf length:(int)len {
    lock(&_dataLock);
    if (!NSThread.isMainThread) {
        // The main thread is the only one that can unblock this, so sleeping here would be a deadlock.
        // The only reason for this to be called on the main thread is if input is echoed.
        while (_pendingData.length >= OutputHighWater && !_destroyed) {
            // A terminal no view has shown has no page to take its output
            // (setTty:): one made for it now, or its writer waited for good
            if (!_pageAsked) {
                _pageAsked = YES;
                dispatch_async(dispatch_get_main_queue(), ^{
                    (void) self.webView;
                });
            }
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
    if (fullBatch || (first && CACurrentMediaTime() - _lastDrain >= OutputIdle)) {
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


- (void)sendInput:(NSData *)input {
    if (self.tty == NULL)
        return;
    tty_input(self.tty, input.bytes, input.length, 0);
    [self.scrollToBottomTask schedule];
}

- (void)pasteText:(NSString *)text {
    [self.webView callAsyncJavaScript:@"exports.paste(text)"
                            arguments:@{@"text": text}
                              inFrame:nil
                       inContentWorld:WKContentWorld.pageWorld
                    completionHandler:nil];
}

- (void)scrollToBottom {
    [self.webView evaluateJavaScript:@"exports.scrollToBottom()" completionHandler:nil];
}

- (NSString *)arrow:(char)direction {
    return [NSString stringWithFormat:@"\x1b%c%c", self.applicationCursor ? 'O' : '[', direction];
}

- (NSString *)arrow:(char)direction modifiers:(UIKeyModifierFlags)modifiers {
    int m = 1;
    if (modifiers & UIKeyModifierShift)     m += 1;
    if (modifiers & UIKeyModifierAlternate) m += 2;
    if (modifiers & UIKeyModifierControl)   m += 4;
    if (m == 1)
        return [self arrow:direction];
    return [NSString stringWithFormat:@"\x1b[1;%d%c", m, direction];
}

- (void)finishOutput {
    _outputInProgress = NO;
    if (_refreshDue) {
        _refreshDue = NO;
        [self refresh];
    }
}

- (void)refresh {
    lock(&_dataLock);
    BOOL hasOutput = _pendingData.length > 0;
    if (!hasOutput || _outputInProgress) {
        _refreshDue = hasOutput;
        unlock(&_dataLock);
        return;
    }
    if (!self.loaded) {
        unlock(&_dataLock);
        // output for a page not loaded yet, or one waiting to load again
        [self loadWaitingPage:"output for it"];
        return;
    }

    NSMutableData *data = [self takeOutput];
    unsigned generation = _pageGeneration;
    unlock(&_dataLock);

    _outputCount++;
    // The bytes, one to a character, as an argument: no escaping. The page
    // answers once xterm.js has parsed them, and only then is more sent.
    NSString *dataString = [self outputString:data];
    [self.webView callAsyncJavaScript:@"return exports.write(data)"
                            arguments:@{@"data": dataString}
                              inFrame:nil
                       inContentWorld:WKContentWorld.pageWorld
                    completionHandler:^(id result, NSError *error) {
        if (self->_pageGeneration == generation)
            [self finishOutput];
        if (error != nil)
            NSLog(@"error sending bytes to the terminal: %@", error);
    }];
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
    // The last reference can be dropped from the emulator thread (ios_tty_cleanup),
    // but WebKit and the timers are main-thread only. Ownership of those objects is
    // moved out of the ivars and into the block, so their final release happens
    // wherever the block is destroyed: on the main thread.
    DelayedUITask *refreshTask = _refreshTask, *scrollToBottomTask = _scrollToBottomTask;
    WKWebView *webView = _webView;
    _refreshTask = _scrollToBottomTask = nil;
    _webView = nil;
    NSLog(@"Terminal %@ deallocated", self.uuid);
    dispatch_block_t cleanup = ^{
        [refreshTask cancel];
        [scrollToBottomTask cancel];
        if (webView != nil) {
            WKUserContentController *controller = webView.configuration.userContentController;
            for (size_t i = 0; i < sizeof(TERMINAL_HANDLERS)/sizeof(TERMINAL_HANDLERS[0]); i++)
                [controller removeScriptMessageHandlerForName:TERMINAL_HANDLERS[i]];
        }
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
