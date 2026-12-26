#import <XCTest/XCTest.h>
#import "TabBarView.h"
#import "MainMenu.h"
#include "kernel/calls.h"
#include "kernel/init.h"
#include "fs/tty.h"

// The test bundle has its own guest process table. Exercise the app's
// TerminalSession and tab strip without launching a login shell.
NSString *const ProcessExitedNotification = @"ProcessExitedNotification";
__thread struct task *current;
lock_t pids_lock = LOCK_INITIALIZER;
lock_t ttys_lock = LOCK_INITIALIZER;
static struct fd directory = {.refcount = 1};
static struct fs_info files = {.lock = LOCK_INITIALIZER, .pwd = &directory};
static struct task shell = {.pid = 2, .comm = "zsh", .general_lock = LOCK_INITIALIZER, .fs = &files};
static struct task job = {.pid = 20, .comm = "codex", .general_lock = LOCK_INITIALIZER, .fs = &files};
static struct task pager = {.pid = 21, .comm = "less", .general_lock = LOCK_INITIALIZER};
static struct tgroup commandGroup = {
    .leader = &job, .pgid = 20, .sid = 2, .lock = LOCK_INITIALIZER, .stopped_cond = COND_INITIALIZER,
};
static struct tgroup pagerGroup = {.leader = &pager};
static struct pid foregroundGroup;
static int directoryFD;
static unsigned lookups, paths;
static BOOL readPathOnMain, pathHeldProcessLock, pathHeldFilesLock;

struct task *pid_get_task(dword_t id) {
    lookups++;
    return id == shell.pid ? &shell : id == job.pid ? &job : NULL;
}

struct pid *pid_get(dword_t id) { return id == job.pid ? &foregroundGroup : NULL; }

int generic_getpath(struct fd *fd, char *buf) {
    paths++;
    readPathOnMain = NSThread.isMainThread;
    if (!readPathOnMain) {
        pathHeldProcessLock = trylock(&pids_lock) != 0;
        if (!pathHeldProcessLock)
            unlock(&pids_lock);
        pathHeldFilesLock = trylock(&files.lock) != 0;
        if (!pathHeldFilesLock)
            unlock(&files.lock);
    }
    return fcntl(directoryFD, F_GETPATH, buf);
}

// No test should reach any of the guest boot or shutdown entry points.
int become_new_init_child(void) { abort(); }
bool reap_init_child(pid_t_ pid) { abort(); }
int create_stdio(const char *file, int major, int minor) { abort(); }
int task_start(struct task *task) { abort(); }
void exit_unstarted(int status) { abort(); }
int do_execve(const char *file, size_t argc, const char *argv, const char *envp) { abort(); }
void tty_release(struct tty *tty) { abort(); }
int generic_statat(struct fd *at, const char *path, struct statbuf *stat, bool follow_links) { abort(); }
int generic_unlinkat(struct fd *at, const char *path) { abort(); }
int generic_mkdirat(struct fd *at, const char *path, mode_t_ mode) { abort(); }
int generic_accessat(struct fd *at, const char *path, int mode) { abort(); }
struct fd *generic_open(const char *path, int flags, int mode) { abort(); }
struct fd *fd_retain(struct fd *fd) {
    fd->refcount++;
    return fd;
}

int fd_close(struct fd *fd) {
    fd->refcount--;
    return 0;
}

@implementation MainMenu
+ (UIDeferredMenuElement *)quickSessions {
    return [UIDeferredMenuElement elementWithProvider:^(void (^completion)(NSArray<UIMenuElement *> *)) {
        completion(@[]);
    }];
}
+ (void)buildWithBuilder:(id<UIMenuBuilder>)builder { abort(); }
+ (UIMenu *)commandsMenu { abort(); }
@end

@interface SessionTerminal : NSObject
@property NSUUID *uuid;
@property int foregroundProcessGroup;
@property int sessionId;
@property NSString *windowTitle;
@property int windowTitleGroup;
@property NSString *programStatus;
@property NSString *programStatusApp;
@property int programStatusGroup;
@property NSUInteger outputCount;
@property NSUInteger attentionCount;
@end
@implementation SessionTerminal
@end

// Use Terminal's real OSC 7501 handler with a controlled foreground job.
@interface Terminal (StatusTesting)
- (void)programStatusReported:(NSString *)report frame:(NSData *)frame;
@end

@interface ReportingTerminal : Terminal
@end
@implementation ReportingTerminal
- (int)foregroundProcessGroup { return job.pid; }
- (int)sessionId { return shell.pid; }
@end

@interface TerminalSession (Testing)
- (void)setTerminal:(Terminal *)terminal;
- (void)setPid:(int)pid;
- (void)setState:(TerminalSessionState)state;
- (void)refreshState;
- (BOOL)displaysShell;
- (NSArray<NSString *> *)displayedPrograms;
- (void)observeTerminal;
- (void)stopObservingTerminal;
@property (readonly) NSTimer *pauseTimer;
- (void)pollOnQueue:(dispatch_queue_t)queue;
@end

// Also compile the benchmark against the previous tab implementation.
@interface TabBarView (Benchmark)
- (void)updateSession:(TerminalSession *)session;
@end

@interface TerminalSessionTests : XCTestCase
@end

@implementation TerminalSessionTests

- (void)setUp {
    [super setUp];
    job.tgid = job.pid;
    job.group = &commandGroup;
    list_init(&foregroundGroup.pgroup);
    list_add(&foregroundGroup.pgroup, &commandGroup.pgroup);
    directoryFD = open(NSTemporaryDirectory().fileSystemRepresentation, O_RDONLY);
    XCTAssertGreaterThanOrEqual(directoryFD, 0);
}

- (void)tearDown {
    XCTAssertEqual(atomic_load(&directory.refcount), 1);
    close(directoryFD);
    [super tearDown];
}

- (TerminalSession *)newSession {
    SessionTerminal *terminal = [SessionTerminal new];
    terminal.uuid = NSUUID.UUID;
    terminal.sessionId = shell.pid;
    terminal.foregroundProcessGroup = shell.pid;
    TerminalSession *session = [TerminalSession new];
    [session setTerminal:(Terminal *)terminal];
    [session setPid:shell.pid];
    [session refreshState];
    return session;
}

- (TerminalSession *)agentSession:(NSString *)app {
    TerminalSession *session = [self newSession];
    SessionTerminal *terminal = (SessionTerminal *)session.terminal;
    terminal.foregroundProcessGroup = terminal.programStatusGroup = job.pid;
    terminal.programStatusApp = app;
    [session observeTerminal];
    return session;
}

- (void)report:(NSString *)state toSession:(TerminalSession *)session {
    SessionTerminal *terminal = (SessionTerminal *)session.terminal;
    terminal.programStatus = state;
    [NSNotificationCenter.defaultCenter postNotificationName:TerminalProgramStatusDidChangeNotification object:terminal];
}

- (void)testIdleCodexWaitsForTheWholeAppAndWakesOnReturn {
    TerminalSession *session = [self agentSession:@"codex"];
    [self report:@"idle" toSession:session];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center postNotificationName:UISceneDidEnterBackgroundNotification object:nil];
    XCTAssertNil(session.pauseTimer);
    [center postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
    XCTAssertNotNil(session.pauseTimer);
    [session.pauseTimer fire];
    XCTAssertTrue(commandGroup.background_paused);
    XCTAssertFalse(commandGroup.stopped);
    XCTAssertFalse(pagerGroup.background_paused);

    // Exercise the kernel wait with real sleepers. No SIGCONT or shell
    // job-control state change should be needed to let them run again.
    dispatch_group_t workers = dispatch_group_create();
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    for (int i = 0; i < 2; ++i) {
        dispatch_group_async(workers, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            lock(&commandGroup.lock);
            dispatch_semaphore_signal(entered);
            task_wait_for_resume(&commandGroup);
            unlock(&commandGroup.lock);
        });
    }
    for (int i = 0; i < 2; ++i)
        XCTAssertEqual(dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    XCTAssertNotEqual(dispatch_group_wait(workers, DISPATCH_TIME_NOW), 0);
    [center postNotificationName:UIApplicationWillEnterForegroundNotification object:nil];
    XCTAssertEqual(dispatch_group_wait(workers, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
    XCTAssertFalse(commandGroup.background_paused);
    XCTAssertFalse(commandGroup.continued_unwaited);
    [session stopObservingTerminal];
}

- (void)testAgentsFinishInBackgroundAndStartAnotherTurn {
    NSDictionary *apps = @{@"codex": @"codex", @"agy": @"antigravity", @"kimi-code": @"kimi-code", @"claude": @"claude-code"};
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSString *name in apps) {
        strcpy(job.comm, name.UTF8String);
        TerminalSession *session = [self agentSession:apps[name]];
        [self report:@"working" toSession:session];
        XCTAssertEqual(session.agent, TerminalSessionAgentWorking);
        [center postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
        XCTAssertNil(session.pauseTimer);

        if ([name isEqualToString:@"claude"] || [name isEqualToString:@"agy"]) {
            [self report:@"blocked" toSession:session];
            XCTAssertEqual(session.agent, TerminalSessionAgentWaiting);
            NSTimer *blocked = session.pauseTimer;
            XCTAssertEqualWithAccuracy(blocked.fireDate.timeIntervalSinceNow, 30, 0.5);
            [self report:@"blocked" toSession:session];
            XCTAssertEqual(blocked, session.pauseTimer);
            [self report:@"working" toSession:session];
            XCTAssertFalse(blocked.valid);
            XCTAssertNil(session.pauseTimer);
            XCTAssertFalse(commandGroup.background_paused);
        }

        [self report:@"done" toSession:session];
        XCTAssertTrue(session.agentStoppedUnseen);
        NSTimer *pending = session.pauseTimer;
        XCTAssertTrue(pending.valid);
        [self report:@"idle" toSession:session];
        XCTAssertEqual(pending, session.pauseTimer);
        [self report:@"working" toSession:session];
        XCTAssertFalse(pending.valid);
        XCTAssertFalse(commandGroup.background_paused);

        [self report:@"done" toSession:session];
        [session.pauseTimer fire];
        XCTAssertTrue(commandGroup.background_paused);
        [self report:@"working" toSession:session];
        XCTAssertFalse(commandGroup.background_paused);
        [self report:@"idle" toSession:session];
        [session.pauseTimer fire];
        XCTAssertTrue(commandGroup.background_paused);
        [center postNotificationName:UIApplicationWillEnterForegroundNotification object:nil];
        XCTAssertFalse(commandGroup.background_paused);
        [session stopObservingTerminal];
    }
    strcpy(job.comm, "codex");
}

- (void)testBlockedAgentNeedsContinuousTimeInBackground {
    strcpy(job.comm, "claude");
    TerminalSession *session = [self agentSession:@"claude-code"];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [self report:@"blocked" toSession:session];
    XCTAssertNil(session.pauseTimer);
    [center postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
    NSTimer *first = session.pauseTimer;
    XCTAssertEqualWithAccuracy(first.fireDate.timeIntervalSinceNow, 30, 0.5);
    [center postNotificationName:UIApplicationWillEnterForegroundNotification object:nil];
    XCTAssertFalse(first.valid);
    XCTAssertFalse(commandGroup.background_paused);

    [center postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
    XCTAssertEqualWithAccuracy(session.pauseTimer.fireDate.timeIntervalSinceNow, 30, 0.5);
    [session.pauseTimer fire];
    XCTAssertTrue(commandGroup.background_paused);
    [center postNotificationName:UIApplicationWillEnterForegroundNotification object:nil];
    XCTAssertFalse(commandGroup.background_paused);
    [session stopObservingTerminal];
    strcpy(job.comm, "codex");
}

- (void)testBlockedAndCompletedReportsReplaceEachOthersDeadline {
    strcpy(job.comm, "agy");
    TerminalSession *session = [self agentSession:@"antigravity"];
    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
    [self report:@"idle" toSession:session];
    NSTimer *idle = session.pauseTimer;
    [self report:@"blocked" toSession:session];
    XCTAssertFalse(idle.valid);
    NSTimer *blocked = session.pauseTimer;
    XCTAssertEqualWithAccuracy(blocked.fireDate.timeIntervalSinceNow, 30, 0.5);
    [self report:@"done" toSession:session];
    XCTAssertFalse(blocked.valid);
    XCTAssertEqualWithAccuracy(session.pauseTimer.fireDate.timeIntervalSinceNow, 1, 0.5);
    [session.pauseTimer fire];
    XCTAssertTrue(commandGroup.background_paused);
    [session stopObservingTerminal];
    XCTAssertFalse(commandGroup.background_paused);
    strcpy(job.comm, "codex");
}

- (void)testCodexErrorReplacesWorkingStatus {
    ReportingTerminal *terminal = [ReportingTerminal new];
    [terminal programStatusReported:@"state=working:app=codex"
                             frame:[@"\033]7501;state=working:app=codex\033\\" dataUsingEncoding:NSUTF8StringEncoding]];
    XCTAssertEqualObjects(terminal.programStatus, @"working");
    [terminal programStatusReported:@"state=error:app=codex"
                             frame:[@"\033]7501;state=error:app=codex\033\\" dataUsingEncoding:NSUTF8StringEncoding]];
    XCTAssertEqualObjects(terminal.programStatus, @"error");
    XCTAssertEqualObjects(terminal.programStatusApp, @"codex");
    XCTAssertEqual(terminal.programStatusGroup, job.pid);
}

- (void)testProgramStatusNotificationAndClear {
    strcpy(job.comm, "kimi-code");
    ReportingTerminal *terminal = [ReportingTerminal new];
    TerminalSession *session = [TerminalSession new];
    [session setTerminal:terminal];
    [session setPid:shell.pid];
    [session observeTerminal];
    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
    [terminal programStatusReported:@"state=idle:app=kimi-code"
                             frame:[@"\033]7501;state=idle:app=kimi-code\007" dataUsingEncoding:NSUTF8StringEncoding]];
    XCTAssertEqualObjects(session.agentName, @"Kimi");
    NSTimer *pending = session.pauseTimer;
    XCTAssertTrue(pending.valid);
    [terminal programStatusReported:@"state=clear"
                             frame:[@"\033]7501;state=clear\007" dataUsingEncoding:NSUTF8StringEncoding]];
    XCTAssertFalse(pending.valid);
    XCTAssertNil(session.pauseTimer);
    XCTAssertEqual(session.agent, TerminalSessionAgentNone);
    [session stopObservingTerminal];
    strcpy(job.comm, "codex");
}

- (void)testTitleAloneDoesNotPauseAnAgent {
    strcpy(job.comm, "claude");
    TerminalSession *session = [self agentSession:@"claude-code"];
    SessionTerminal *terminal = (SessionTerminal *)session.terminal;
    terminal.windowTitleGroup = job.pid;
    terminal.windowTitle = @"✳ Editing";
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center postNotificationName:TerminalTitleDidChangeNotification object:terminal];
    [center postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
    XCTAssertEqual(session.agent, TerminalSessionAgentWaiting);
    XCTAssertNil(session.pauseTimer);
    [session stopObservingTerminal];
    strcpy(job.comm, "codex");
}

- (void)testPauseRequiresTheSameCodexProcessAndReport {
    TerminalSession *session = [self agentSession:@"codex"];
    SessionTerminal *terminal = (SessionTerminal *)session.terminal;
    [NSNotificationCenter.defaultCenter postNotificationName:UIApplicationDidEnterBackgroundNotification object:nil];
    terminal.programStatusApp = @"claude-code";
    [self report:@"idle" toSession:session];
    XCTAssertNil(session.pauseTimer);
    terminal.programStatusApp = @"codex";
    [self report:@"idle" toSession:session];
    job.start_ticks++;
    [session.pauseTimer fire];
    XCTAssertFalse(commandGroup.background_paused);
    [self report:@"done" toSession:session];
    terminal.foregroundProcessGroup = shell.pid;
    [session.pauseTimer fire];
    XCTAssertFalse(commandGroup.background_paused);
    terminal.foregroundProcessGroup = job.pid;
    [self report:@"idle" toSession:session];
    strcpy(job.comm, "ssh");
    [session.pauseTimer fire];
    XCTAssertFalse(commandGroup.background_paused);
    strcpy(job.comm, "codex");
    [self report:@"idle" toSession:session];
    commandGroup.stopped = true;
    [session.pauseTimer fire];
    [session stopObservingTerminal];
    XCTAssertFalse(commandGroup.background_paused);
    XCTAssertTrue(commandGroup.stopped);
    commandGroup.stopped = false;
}

- (void)testAgentReportsAndTabSelection {
    TerminalSession *active = [self newSession];
    TerminalSession *other = [self newSession];
    [active observeTerminal];
    [other observeTerminal];
    SessionTerminal *terminal = (SessionTerminal *)active.terminal;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    __block NSInteger changes = 0;
    id observer = [center addObserverForName:TerminalSessionDidChangeNotification object:active queue:nil
                                  usingBlock:^(NSNotification *_) {
        changes++;
        XCTAssertTrue(NSThread.isMainThread);
    }];
    terminal.foregroundProcessGroup = terminal.windowTitleGroup = terminal.programStatusGroup = job.pid;
    terminal.programStatusApp = @"codex";
    terminal.windowTitle = @"⠋ Editing";
    [center postNotificationName:TerminalTitleDidChangeNotification object:terminal];
    XCTAssertEqualObjects(active.displayTitle, @"Editing");
    XCTAssertEqualObjects(active.foregroundProgram, @"codex");
    terminal.programStatus = @"working";
    [center postNotificationName:TerminalProgramStatusDidChangeNotification object:terminal];
    XCTAssertEqual(active.agent, TerminalSessionAgentWorking);
    XCTAssertEqualObjects(active.agentName, @"Codex");
    XCTAssertNil(other.agentName);
    XCTAssertNil(other.foregroundProgram);

    TabBarView *bar = [[TabBarView alloc] initWithFrame:CGRectMake(0, 0, 600, 44)];
    [bar setSessions:@[other, active] selectedIndex:0];
    UIStackView *stack = [bar valueForKey:@"stack"];
    UIView *first = stack.arrangedSubviews.firstObject;
    UIView *item = stack.arrangedSubviews.lastObject;
    XCTAssertEqualObjects(item.accessibilityValue, @"working");
    terminal.windowTitle = @"⠙ Editing";
    [center postNotificationName:TerminalTitleDidChangeNotification object:terminal];
    XCTAssertEqual(changes, 2);
    terminal.programStatus = @"done";
    [center postNotificationName:TerminalProgramStatusDidChangeNotification object:terminal];
    XCTAssertEqual(active.agent, TerminalSessionAgentWaiting);
    XCTAssertTrue(active.agentStoppedUnseen);
    [bar updateSession:active];
    XCTAssertEqualObjects(item.accessibilityValue, @"stopped");
    XCTAssertEqual(stack.arrangedSubviews.firstObject, first);
    XCTAssertEqual(stack.arrangedSubviews.lastObject, item);

    active.title = @"Project";
    [active markSeen];
    XCTAssertFalse(active.agentStoppedUnseen);
    [bar setSessions:@[active, other] selectedIndex:0];
    XCTAssertEqual(stack.arrangedSubviews.firstObject, item);
    XCTAssertEqualObjects(item.accessibilityLabel, @"Project");
    XCTAssertNil(item.accessibilityValue);
    active.title = nil;
    [bar updateSession:active];
    XCTAssertEqualObjects(item.accessibilityLabel, @"Editing");
    terminal.attentionCount++;
    [center postNotificationName:TerminalAttentionNotification object:terminal];
    XCTAssertEqual(active.activity, TerminalSessionActivityBell);
    [active markSeen];
    XCTAssertEqual(active.activity, TerminalSessionActivityNone);
    [center removeObserver:observer];
}

// Enqueue a barrier after the sample. Its main-queue callback runs after
// the session has had a chance to publish or discard the result.
- (void)finishPoll:(dispatch_queue_t)queue {
    XCTestExpectation *finished = [self expectationWithDescription:@"Session poll"];
    dispatch_async(queue, ^{
        dispatch_async(dispatch_get_main_queue(), ^{ [finished fulfill]; });
    });
    [self waitForExpectations:@[finished] timeout:3];
}

- (void)testSilentJobAndDirectoryChanges {
    TerminalSession *session = [self newSession];
    SessionTerminal *terminal = (SessionTerminal *)session.terminal;
    dispatch_queue_t queue = dispatch_queue_create("test.tabs.silent", DISPATCH_QUEUE_SERIAL);
    NSString *original = session.displayTitle;
    close(directoryFD);
    directoryFD = open(NSHomeDirectory().fileSystemRepresentation, O_RDONLY);
    XCTAssertGreaterThanOrEqual(directoryFD, 0);
    lookups = paths = 0;
    [session pollOnQueue:queue];
    [session pollOnQueue:queue];
    [self finishPoll:queue];
    XCTAssertEqual(lookups, 1u);
    XCTAssertEqual(paths, 1u);
    XCTAssertFalse(readPathOnMain);
    XCTAssertFalse(pathHeldProcessLock);
    XCTAssertFalse(pathHeldFilesLock);
    XCTAssertNotEqualObjects(original, session.displayTitle);
    XCTAssertEqualObjects(session.displayTitle, session.foregroundShellDirectory.lastPathComponent);
    terminal.foregroundProcessGroup = job.pid;
    XCTAssertFalse(session.shellIsForeground);
    XCTAssertNil(session.foregroundShellDirectory);
    [session pollOnQueue:queue];
    [self finishPoll:queue];
    XCTAssertEqualObjects(session.foregroundProgram, @"codex");
    terminal.foregroundProcessGroup = shell.pid;
    terminal.outputCount++;
    [session pollOnQueue:queue];
    [self finishPoll:queue];
    XCTAssertNil(session.foregroundProgram);
    XCTAssertEqual(session.activity, TerminalSessionActivityFinished);
    [session markSeen];
    XCTAssertEqual(session.activity, TerminalSessionActivityNone);
}

- (void)testPagerJoinsForegroundGroupWithoutChangingTitle {
    TerminalSession *session = [self newSession];
    SessionTerminal *terminal = (SessionTerminal *)session.terminal;
    XCTAssertTrue([session displaysShell]);
    terminal.foregroundProcessGroup = job.pid;
    [session refreshState];
    XCTAssertFalse([session displaysShell]);
    XCTAssertEqualObjects([session displayedPrograms], @[@"codex"]);
    NSString *title = session.displayTitle;
    list_add_tail(&foregroundGroup.pgroup, &pagerGroup.pgroup);
    XCTAssertEqualObjects(session.foregroundJobPrograms, (@[@"codex", @"less"]));
    XCTAssertEqualObjects([session displayedPrograms], @[@"codex"]);
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    __block NSInteger changes = 0;
    id observer = [center addObserverForName:TerminalSessionDidChangeNotification object:session queue:nil
                                  usingBlock:^(NSNotification *_) {
        changes++;
    }];
    dispatch_queue_t queue = dispatch_queue_create("test.tabs.pager", DISPATCH_QUEUE_SERIAL);
    [session pollOnQueue:queue];
    [self finishPoll:queue];
    XCTAssertEqualObjects(session.displayTitle, title);
    XCTAssertEqualObjects([session displayedPrograms], session.foregroundJobPrograms);
    XCTAssertEqual(changes, 1);
    [center removeObserver:observer];
}

- (void)testTruncatedCommandNameStillIdentifiesTheProcess {
    // The first byte of a multibyte character at the end of comm.
    static struct task truncated = {.pid = 22, .comm = "12345678901234\xe4", .general_lock = LOCK_INITIALIZER};
    static struct tgroup member = {.leader = &truncated};
    list_add_tail(&foregroundGroup.pgroup, &member.pgroup);
    TerminalSession *session = [self newSession];
    SessionTerminal *terminal = (SessionTerminal *)session.terminal;
    terminal.foregroundProcessGroup = job.pid;
    [session refreshState];
    XCTAssertEqualObjects([session displayedPrograms], (@[@"codex", @"PID 22"]));
    XCTAssertEqualObjects([session displayedPrograms], session.foregroundJobPrograms);
}

- (void)testNewReportAndExitWinOverPendingPoll {
    TerminalSession *session = [self newSession];
    SessionTerminal *terminal = (SessionTerminal *)session.terminal;
    dispatch_queue_t queue = dispatch_queue_create("test.tabs.stale", DISPATCH_QUEUE_SERIAL);
    [session pollOnQueue:queue];
    dispatch_sync(queue, ^{});
    terminal.foregroundProcessGroup = terminal.windowTitleGroup = job.pid;
    terminal.windowTitle = @"New job";
    [session refreshState];
    [self finishPoll:queue];
    XCTAssertEqualObjects(session.displayTitle, @"New job");
    XCTAssertEqualObjects(session.foregroundProgram, @"codex");
    [session pollOnQueue:queue];
    [session setState:TerminalSessionStateExited];
    [self finishPoll:queue];
    XCTAssertNil(session.foregroundProgram);
    XCTAssertEqual(session.agent, TerminalSessionAgentNone);
    XCTAssertEqual(session.activity, TerminalSessionActivityNone);
}

- (void)testTabBenchmark {
    for (int count = 1; count <= 8; count = count == 1 ? 4 : count * 2) {
        @autoreleasepool {
            NSMutableArray<TerminalSession *> *tabs = [NSMutableArray new];
            for (int i = 0; i < count; i++)
                [tabs addObject:[self newSession]];
            TerminalSession *active = tabs.firstObject;
            SessionTerminal *terminal = (SessionTerminal *)active.terminal;
            terminal.foregroundProcessGroup = terminal.windowTitleGroup = terminal.programStatusGroup = job.pid;
            terminal.programStatusApp = @"codex";
            terminal.windowTitle = @"Codex";
            terminal.programStatus = @"working";
            [active refreshState];
            TabBarView *bar = [[TabBarView alloc] initWithFrame:CGRectMake(0, 0, 600, 44)];
            [bar setSessions:tabs selectedIndex:0];

            BOOL incremental = [bar respondsToSelector:@selector(updateSession:)];
            lookups = paths = 0;
            const int rounds = 100;
            double start = CACurrentMediaTime();
            for (int i = 0; i < rounds; i++) {
                @autoreleasepool {
                    terminal.windowTitle = i % 2 ? @"Editing" : @"Planning";
                    [active refreshState];
                    if (incremental)
                        [bar updateSession:active];
                    else
                        [bar setSessions:tabs selectedIndex:0];
                    (void)active.agentName;
                    (void)active.agent;
                }
            }
            double elapsed = (CACurrentMediaTime() - start) * 1e6 / rounds;
            if (incremental) {
                XCTAssertEqual(lookups, 0);
                XCTAssertEqual(paths, 0);
            }
            unsigned queries = lookups / rounds;
            unsigned directories = paths / rounds;
            // Measure the cost of a title change while another thread
            // owns the process table. The timeout bounds the baseline.
            dispatch_semaphore_t locked = dispatch_semaphore_create(0);
            dispatch_semaphore_t release = dispatch_semaphore_create(0);
            dispatch_queue_t queue = dispatch_queue_create("test.tabs.lock", DISPATCH_QUEUE_SERIAL);
            dispatch_async(queue, ^{
                lock(&pids_lock);
                dispatch_semaphore_signal(locked);
                dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC));
                unlock(&pids_lock);
            });
            XCTAssertEqual(dispatch_semaphore_wait(locked, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)), 0);
            start = CACurrentMediaTime();
            terminal.windowTitle = @"Reviewing";
            [active refreshState];
            if (incremental)
                [bar updateSession:active];
            else
                [bar setSessions:tabs selectedIndex:0];
            double busy = (CACurrentMediaTime() - start) * 1e6;
            dispatch_semaphore_signal(release);
            dispatch_sync(queue, ^{});
            NSLog(@"TABBENCH tabs=%d refresh_us=%.2f pid_lookups=%u paths=%u busy_us=%.2f",
                  count, elapsed, queries, directories, busy);
        }
    }
}
@end
