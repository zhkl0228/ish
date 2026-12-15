//
//  TerminalSession.m
//  iSH
//

#import <UserNotifications/UserNotifications.h>
#import "TerminalSession.h"
#import "AppDelegate.h"
#import "UserPreferences.h"
#include <stdatomic.h>
#include "kernel/init.h"
#include "TerminalShell.h"
#include "kernel/calls.h"
#include "fs/devices.h"
#include "fs/path.h"
#include "debug.h"

NSNotificationName const TerminalSessionDidChangeNotification = @"TerminalSessionDidChangeNotification";
NSString *const TerminalSessionNotificationUUIDKey = @"session";

// Sampled together. Only display code uses this snapshot. Actions such as
// closing a tab or starting a command still query the foreground task.
@interface TerminalForeground : NSObject
@property int group;
@property BOOL shell;
@property NSArray<NSString *> *programs;
@property (nullable) NSString *program;
@property (nullable) NSString *directory;
@end

@implementation TerminalForeground
@end

@interface TerminalSession ()
@property Terminal *terminal;
@property int pid;
@property TerminalSessionState state;
@property int exitCode;
@property NSUInteger number;
@property NSDate *startDate;
@property (nullable) TerminalForeground *foreground;
@property BOOL polling;
@property BOOL inBackground;
@property int waitingAgentPid;
@property (nullable) NSString *waitingAgentProgram;
@property uint64_t waitingAgentStart;
@property NSTimeInterval agentPauseDelay;
@property BOOL agentPaused;
@property (nullable) NSTimer *pauseTimer;
@property (nullable) NSString *shownTitle; // displayTitle as last announced
@property TerminalSessionActivity shownActivity; // activity as last announced
@property TerminalSessionAgent shownAgent; // agent as last announced
@property BOOL agentStoppedUnseen;
// agentStoppedUnseen as last announced: markSeen may end it with nothing
// else changed, the Live Activity still telling of it as stopped
@property BOOL shownAgentStoppedUnseen;
// What of it is seen: its output and its programs' bells and notifications
// so far, and whether a job ended since
@property NSUInteger seenOutputCount;
@property NSUInteger seenAttentionCount;
@property BOOL finishedUnseen;
- (void)refreshState;
- (void)pollOnQueue:(dispatch_queue_t)queue;
- (void)observeTerminal;
- (void)stopObservingTerminal;
- (void)clearWaitingAgent;
@end

@implementation TerminalSession

- (NSUUID *)uuid {
    return self.terminal.uuid;
}

- (NSString *)displayTitle {
    if (self.title.length > 0)
        return self.title;
    if (self.state == TerminalSessionStateRunning && self.shownTitle)
        return self.shownTitle;
    return [NSString stringWithFormat:@"Shell %lu", (unsigned long) self.number];
}

- (nullable NSString *)foregroundProgram {
    return self.state == TerminalSessionStateRunning ? self.foreground.program : nil;
}

- (BOOL)displaysShell {
    return self.state == TerminalSessionStateRunning && self.foreground.shell;
}

- (NSArray<NSString *> *)displayedPrograms {
    return self.state == TerminalSessionStateRunning ? self.foreground.programs : @[];
}

// Claude Code's titles' glyphs (TerminalSessionAgent), each with the space
// after it
static NSDictionary<NSString *, NSNumber *> *ClaudeTitleGlyphs(void) {
    static NSDictionary<NSString *, NSNumber *> *glyphs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        glyphs = @{
            @"✳ ": @(TerminalSessionAgentWaiting),
            @"◐ ": @(TerminalSessionAgentWorking),
            @"◑ ": @(TerminalSessionAgentWorking),
        };
    });
    return glyphs;
}

// Antigravity CLI's OSC 2 titles from agy-wrapper's official title command,
// each icon with its two spaces after it
static NSDictionary<NSString *, NSNumber *> *AgyTitleGlyphs(void) {
    static NSDictionary<NSString *, NSNumber *> *glyphs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        glyphs = @{
            @"◇  ": @(TerminalSessionAgentWaiting),
            @"✋  ": @(TerminalSessionAgentWaiting),
            @"✦  ": @(TerminalSessionAgentWorking),
        };
    });
    return glyphs;
}

+ (NSString *)agentAppForProgram:(NSString *)program {
    static NSDictionary<NSString *, NSString *> *apps;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        apps = @{@"codex": @"codex", @"agy": @"antigravity", @"kimi-code": @"kimi-code", @"claude": @"claude-code"};
    });
    return program ? apps[program] : nil;
}

// The same whole-program notification drives the tab and background
// policy. Match the reporter to the foreground job before using its state.
- (NSString *)reportedStatusForProgram:(NSString *)program group:(int)group {
    if (!group || self.terminal.programStatusGroup != group ||
        ![[TerminalSession agentAppForProgram:program] isEqualToString:self.terminal.programStatusApp])
        return nil;
    return self.terminal.programStatus;
}

// The title the job owning the terminal set, nil if none, and the agent's
// state: Kimi Code's and Codex's by their OSC 7501 reports;
// Claude Code's by its reports too, which it makes once the terminal answers
// its query (iSH's does since 851), its title then without a glyph (2026-11-28:
// "Claude Code", its session's summary), else by its title's glyph, which the
// title returned leaves off. Antigravity CLI reports idle, working, done and
// blocked (auth, question or permission) too; its OSC 2 title from agy-wrapper
// begins with its status glyph (AgyTitleGlyphs), which is stripped even while
// OSC 7501 is reporting so the tab does not show both a spinner and the glyph.
// A title of either not reporting begins with a glyph of those recorded; one it
// begins otherwise is said in the kernel log (the first of each), and is shown
// as it is, telling no state.
- (nullable NSString *)jobTitleForProgram:(NSString *)program agent:(TerminalSessionAgent *)agent {
    *agent = TerminalSessionAgentNone;
    if (self.state != TerminalSessionStateRunning)
        return nil;
    int fg_group = self.foreground.group;
    NSString *status = [self reportedStatusForProgram:program group:fg_group];
    if (status)
        *agent = [status isEqualToString:@"working"] ? TerminalSessionAgentWorking : TerminalSessionAgentWaiting;
    NSString *title = self.terminal.windowTitle;
    if (title.length == 0 || self.terminal.windowTitleGroup != fg_group)
        return nil;
    // Codex 0.174.0 cycles through these ten OSC title prefixes while
    // working. Keep the tab and Live Activity titles stable between frames.
    if ([program isEqualToString:@"codex"]) {
        static NSCharacterSet *spinnerFrames;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            spinnerFrames = [NSCharacterSet characterSetWithCharactersInString:@"⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"];
        });
        if (title.length > 2 && [spinnerFrames characterIsMember:[title characterAtIndex:0]] &&
            [title characterAtIndex:1] == ' ')
            return [title substringFromIndex:2];
        return title;
    }
    NSDictionary<NSString *, NSNumber *> *glyphs;
    if ([program isEqualToString:@"claude"]) {
        glyphs = ClaudeTitleGlyphs();
    } else if ([program isEqualToString:@"agy"]) {
        glyphs = AgyTitleGlyphs();
    } else {
        return title;
    }
    if (*agent != TerminalSessionAgentNone) {
        if ([program isEqualToString:@"agy"]) {
            for (NSString *glyph in glyphs) {
                if ([title hasPrefix:glyph])
                    return [title substringFromIndex:glyph.length];
            }
        }
        return title;
    }
    for (NSString *glyph in glyphs) {
        if ([title hasPrefix:glyph]) {
            *agent = glyphs[glyph].integerValue;
            return [title substringFromIndex:glyph.length];
        }
    }
    static NSMutableSet<NSString *> *unknown;
    NSString *first = [title substringWithRange:[title rangeOfComposedCharacterSequenceAtIndex:0]];
    NSString *unknownKey = [program stringByAppendingString:first];
    if (unknown == nil)
        unknown = [NSMutableSet new];
    if (![unknown containsObject:unknownKey]) {
        [unknown addObject:unknownKey];
        NSData *bytes = [title dataUsingEncoding:NSUTF8StringEncoding];
        NSMutableString *hex = [NSMutableString new];
        for (NSUInteger i = 0; i < MIN(bytes.length, 16); i++)
            [hex appendFormat:@"%02x", ((const uint8_t *) bytes.bytes)[i]];
        printk("%s's title begins with none of its glyphs known, shown as it is: %s (%s)\n",
               program.UTF8String, title.UTF8String, hex.UTF8String);
    }
    return title;
}

- (TerminalSessionAgent)agent {
    return self.state == TerminalSessionStateRunning ? self.shownAgent : TerminalSessionAgentNone;
}

- (nullable NSString *)agentName {
    if (self.agent == TerminalSessionAgentNone)
        return nil;
    NSString *program = self.foregroundProgram;
    if ([program isEqualToString:@"kimi-code"])
        return @"Kimi";
    if ([program isEqualToString:@"codex"])
        return @"Codex";
    if ([program isEqualToString:@"agy"])
        return @"Antigravity";
    return @"Claude";
}

// What runs in the terminal, and where: the title the job owning it set,
// else, while a job rather than the shell owns it, the job's program and
// the directory, else the directory. A title set by a job that has since
// given the terminal back is that job's, not the shell's.
- (NSString *)displayTitleForProgram:(NSString *)program agent:(TerminalSessionAgent *)agent {
    NSString *jobTitle = [self jobTitleForProgram:program agent:agent];
    if (self.title.length > 0)
        return self.title;
    if (jobTitle != nil)
        return jobTitle;
    NSString *place = self.placeName;
    if (program != nil && place != nil)
        return [NSString stringWithFormat:@"%@ · %@", program, place];
    return program ?: place ?: [NSString stringWithFormat:@"Shell %lu", (unsigned long) self.number];
}

// With pids_lock held. Keep the directory alive after dropping the task
// and filesystem locks. F_GETPATH can involve a filesystem traversal.
static struct fd *RetainDirectory(struct task *task) {
    if (task == NULL || task->fs == NULL)
        return NULL;
    lock(&task->fs->lock);
    struct fd *pwd = fd_retain(task->fs->pwd);
    unlock(&task->fs->lock);
    return pwd;
}

static NSString *ReadDirectory(struct fd *pwd) {
    if (pwd == NULL)
        return nil;
    char path[MAX_PATH + 1];
    int err = generic_getpath(pwd, path);
    fd_close(pwd);
    return err < 0 ? nil : [NSString stringWithUTF8String:path];
}

// Called with pids_lock held. A thread can rename itself under general_lock.
static NSString *ProgramName(struct task *task) {
    char name[sizeof(task->comm) + 1] = {};
    lock(&task->general_lock);
    memcpy(name, task->comm, sizeof(task->comm));
    unlock(&task->general_lock);
    // Linux comm can end in the middle of a UTF-8 character. Keep
    // that process identifiable in the tab and close confirmation.
    return [NSString stringWithUTF8String:name] ?: [NSString stringWithFormat:@"PID %d", task->pid];
}

// A pipeline can outlive its leader. Keep the other names too, for
// programs such as git's pager that don't own the terminal title.
static void ReadPrograms(TerminalForeground *info, struct task *leader) {
    struct pid *pid = pid_get(info.group);
    NSString *name = leader ? ProgramName(leader) : nil;
    NSMutableOrderedSet<NSString *> *programs = [NSMutableOrderedSet orderedSet];
    if (pid != NULL) {
        struct tgroup *member;
        list_for_each_entry(&pid->pgroup, member, pgroup) {
            if (!member->leader->zombie)
                [programs addObject:member->leader == leader ? name : ProgramName(member->leader)];
        }
    }
    info.programs = programs.array;
    info.program = name ?: info.programs.firstObject;
}

- (TerminalForeground *)readForeground:(int)group directory:(BOOL)needsDirectory {
    TerminalForeground *info = [TerminalForeground new];
    info.group = group;
    int session = self.terminal.sessionId;
    lock(&pids_lock);
    struct task *leader = pid_get_task(group ?: self.pid);
    info.shell = group && TerminalIsSessionShell(leader, session);
    if (group && group != session && !info.shell)
        ReadPrograms(info, leader);
    else
        info.programs = @[];
    struct fd *pwd = needsDirectory ? RetainDirectory(leader) : NULL;
    unlock(&pids_lock);
    info.directory = ReadDirectory(pwd);
    return info;
}

// The working directory as a tab shows it: ~ for root's home, else its last
// component
- (nullable NSString *)placeName {
    NSString *directory = self.foreground.directory;
    if (directory == nil)
        return nil;
    if ([directory isEqualToString:@"/root"])
        return @"~";
    if ([directory isEqualToString:@"/"])
        return directory;
    return directory.lastPathComponent;
}

- (TerminalSessionActivity)activity {
    if (self.state != TerminalSessionStateRunning)
        return TerminalSessionActivityNone;
    if (self.terminal.attentionCount != self.seenAttentionCount)
        return TerminalSessionActivityBell;
    if (self.finishedUnseen)
        return TerminalSessionActivityFinished;
    if (self.terminal.outputCount != self.seenOutputCount)
        return TerminalSessionActivityOutput;
    return TerminalSessionActivityNone;
}

- (void)markSeen {
    self.seenOutputCount = self.terminal.outputCount;
    self.seenAttentionCount = self.terminal.attentionCount;
    if (self.state == TerminalSessionStateRunning)
        [self refreshGroup:self.terminal.foregroundProcessGroup seen:YES];
}

// A title or a status report needs an immediate update, including brief
// working -> waiting transitions. Reuse the last sample for that job.
- (void)refreshState {
    if (self.state != TerminalSessionStateRunning)
        return;
    [self refreshGroup:self.terminal.foregroundProcessGroup seen:NO];
}

- (void)refreshGroup:(int)group seen:(BOOL)seen {
    BOOL needsDirectory = !self.title.length &&
            (!self.terminal.windowTitle.length || self.terminal.windowTitleGroup != group);
    TerminalForeground *info = self.foreground;
    if (!info || info.group != group || (needsDirectory && !info.directory))
        info = [self readForeground:group directory:needsDirectory];
    [self applyForeground:info seen:seen];
}

// Shell directory changes, jobs without titles and exec in an existing
// group need a periodic check. Keep at most one outstanding per tab.
- (void)pollOnQueue:(dispatch_queue_t)queue {
    if (self.state != TerminalSessionStateRunning || self.polling)
        return;
    self.polling = YES;
    TerminalForeground *previous = self.foreground;
    BOOL customTitle = self.title.length > 0;
    int titleGroup = self.terminal.windowTitle.length ? self.terminal.windowTitleGroup : -1;
    dispatch_async(queue, ^{
        int group = self.terminal.foregroundProcessGroup;
        BOOL needsDirectory = !customTitle && group != titleGroup;
        TerminalForeground *info = [self readForeground:group directory:needsDirectory];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.polling = NO;
            // A synchronous change may have switched jobs or restored
            // the directory while this sample was in flight.
            if (self.state != TerminalSessionStateRunning || self.foreground != previous)
                return;
            if (!needsDirectory && !self.title.length &&
                    (!self.terminal.windowTitle.length || self.terminal.windowTitleGroup != group))
                return;
            [self applyForeground:info seen:NO];
        });
    });
}

- (void)applyForeground:(TerminalForeground *)info seen:(BOOL)seen {
    if (self.waitingAgentPid && info.group != self.waitingAgentPid &&
        self.terminal.foregroundProcessGroup != self.waitingAgentPid) {
        [self clearWaitingAgent];
    }
    TerminalForeground *old = self.foreground;
    self.foreground = info;
    NSString *program = info.program;
    if (seen)
        self.finishedUnseen = NO;
    else if (old.program && !program)
        self.finishedUnseen = YES;
    // An icon can change even if a custom title stays the same.
    BOOL sameProgram = (old.program == program || [old.program isEqualToString:program]) &&
            old.shell == info.shell && [old.programs isEqualToArray:info.programs];
    TerminalSessionAgent agent;
    NSString *title = [self displayTitleForProgram:program agent:&agent];
    TerminalSessionActivity activity = self.activity;
    if (seen || agent == TerminalSessionAgentWorking)
        self.agentStoppedUnseen = NO;
    else if (self.shownAgent == TerminalSessionAgentWorking)
        self.agentStoppedUnseen = YES;
    if (sameProgram && [title isEqualToString:self.shownTitle] && activity == self.shownActivity && agent == self.shownAgent &&
        self.agentStoppedUnseen == self.shownAgentStoppedUnseen)
        return;
    self.shownTitle = title;
    self.shownActivity = activity;
    self.shownAgent = agent;
    self.shownAgentStoppedUnseen = self.agentStoppedUnseen;
    [self notifyChanged];
}

// A program asked to be told of: with the app away (in the background, a
// keep-alive's, or behind Control Center), a notification of the system's,
// the tab's title over what it said ("Bell" for the bell). A session's next
// takes the place of its last. Tapped, it shows the tab (AppDelegate).
- (void)attentionAsked:(NSNotification *)notification {
    [self refreshState];
    if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive)
        return;
    UNMutableNotificationContent *content = [UNMutableNotificationContent new];
    content.title = self.displayTitle;
    content.body = self.terminal.attentionText.length > 0 ? self.terminal.attentionText : @"Bell";
    content.sound = UNNotificationSound.defaultSound;
    content.threadIdentifier = self.uuid.UUIDString;
    content.userInfo = @{TerminalSessionNotificationUUIDKey: self.uuid.UUIDString};
    UNNotificationRequest *request = [UNNotificationRequest requestWithIdentifier:self.uuid.UUIDString content:content trigger:nil];
    [UNUserNotificationCenter.currentNotificationCenter addNotificationRequest:request withCompletionHandler:^(NSError *error) {
        if (error != nil)
            NSLog(@"notification of %@: %@", self.uuid, error);
    }];
}

- (void)setTitle:(NSString *)title {
    _title = [title copy];
    if (self.state == TerminalSessionStateRunning)
        [self refreshState];
    else
        [self notifyChanged];
}

- (void)notifyChanged {
    NSAssert(NSThread.isMainThread, @"session changes are main thread only");
    [NSNotificationCenter.defaultCenter postNotificationName:TerminalSessionDidChangeNotification object:self];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<TerminalSession %@ pid=%d state=%ld>", self.displayTitle, self.pid, (long) self.state];
}

- (NSString *)currentDirectory {
    return [self directoryRequiringShell:NO];
}

- (NSString *)foregroundShellDirectory {
    return [self directoryRequiringShell:YES];
}

- (NSString *)directoryRequiringShell:(BOOL)requireShell {
    if (self.state != TerminalSessionStateRunning)
        return nil;
    // login forks the shell, so the process that owns the terminal (the shell, or
    // a job it started from the same directory) is the one to ask; the session's
    // own process is login, whose directory never changes.
    int fg_group = self.terminal.foregroundProcessGroup;
    int session = requireShell ? self.terminal.sessionId : 0;
    lock(&pids_lock);
    struct task *task = pid_get_task(fg_group ?: self.pid);
    BOOL accept = !requireShell || (fg_group && TerminalIsSessionShell(task, session));
    struct fd *pwd = accept ? RetainDirectory(task) : NULL;
    unlock(&pids_lock);
    return ReadDirectory(pwd);
}

- (BOOL)shellIsForeground {
    if (self.state != TerminalSessionStateRunning)
        return NO;
    int fg_group = self.terminal.foregroundProcessGroup;
    int session = self.terminal.sessionId;
    if (fg_group == 0)
        return NO;
    lock(&pids_lock);
    BOOL shell = TerminalIsSessionShell(pid_get_task(fg_group), session);
    unlock(&pids_lock);
    return shell;
}

- (NSArray<NSString *> *)foregroundJobPrograms {
    if (self.state != TerminalSessionStateRunning)
        return @[];
    return [self readForeground:self.terminal.foregroundProcessGroup directory:NO].programs;
}

// Only a matching agent status report can nominate a process. Recheck its identity
// before parking it, and never signal a whole job or one of its children.
static BOOL IsJobLeader(struct task *task, int session) {
    return session && task && task->group && !task->exiting && task_is_leader(task) &&
        task->group->pgid == task->pid && task->group->sid == session;
}

- (void)resumeAgent {
    [self.pauseTimer invalidate];
    self.pauseTimer = nil;
    if (!self.agentPaused)
        return;
    lock(&pids_lock);
    struct task *task = pid_get_task(self.waitingAgentPid);
    if (task && task->group && task->start_ticks == self.waitingAgentStart)
        task_set_background_paused(task->group, false);
    unlock(&pids_lock);
    self.agentPaused = NO;
}

- (void)clearWaitingAgent {
    [self resumeAgent];
    self.waitingAgentPid = 0;
    self.waitingAgentProgram = nil;
    self.waitingAgentStart = 0;
    self.agentPauseDelay = 0;
}

// Give the user time to answer a prompt. A completed turn only needs
// enough time to send its notification and start any queued turn.
static NSTimeInterval AgentPauseDelay(NSString *status) {
    if ([status isEqualToString:@"blocked"])
        return 30;
    if ([status isEqualToString:@"idle"] || [status isEqualToString:@"done"])
        return 1;
    return 0;
}

- (void)scheduleAgentPause {
    if (!self.inBackground || !self.waitingAgentPid || self.agentPaused || self.pauseTimer)
        return;
    // Start when both conditions hold, regardless of which came first.
    __weak typeof(self) weakSelf = self;
    self.pauseTimer = [NSTimer scheduledTimerWithTimeInterval:self.agentPauseDelay repeats:NO block:^(NSTimer *_) {
        [weakSelf pauseWaitingAgent];
    }];
}

- (void)pauseWaitingAgent {
    self.pauseTimer = nil;
    int pid = self.waitingAgentPid;
    NSString *program = self.waitingAgentProgram;
    if (!pid || !self.inBackground || self.state != TerminalSessionStateRunning ||
        self.terminal.foregroundProcessGroup != pid)
        return;
    int session = self.terminal.sessionId;
    lock(&pids_lock);
    struct task *task = pid_get_task(pid);
    BOOL paused = NO;
    if (IsJobLeader(task, session) && task->start_ticks == self.waitingAgentStart) {
        // Serialize with exec changing comm. A later exec clears the pause.
        lock(&task->general_lock);
        if (strncmp(task->comm, program.UTF8String, sizeof(task->comm)) == 0)
            paused = task_set_background_paused(task->group, true);
        unlock(&task->general_lock);
    }
    unlock(&pids_lock);
    self.agentPaused = paused;
}

- (void)programStatusChanged:(NSNotification *)notification {
    if (self.state != TerminalSessionStateRunning)
        return;
    // Only a program status report starts the timer. Bells, desktop
    // notifications and title glyphs do not identify a waiting state.
    int group = self.terminal.programStatusGroup;
    NSTimeInterval delay = AgentPauseDelay(self.terminal.programStatus);
    NSString *program = nil;
    uint64_t start = 0;
    BOOL paused = NO;
    if (delay > 0 && group && self.terminal.foregroundProcessGroup == group) {
        int session = self.terminal.sessionId;
        lock(&pids_lock);
        struct task *task = pid_get_task(group);
        if (IsJobLeader(task, session)) {
            program = ProgramName(task);
            start = task->start_ticks;
            paused = task->group->background_paused;
        }
        unlock(&pids_lock);
    }

    if (!program || ![self reportedStatusForProgram:program group:group]) {
        [self clearWaitingAgent];
    } else {
        // Repeated waiting reports must not push back the deadline. A
        // signal can wake a paused agent before its next status report.
        if (delay != self.agentPauseDelay || group != self.waitingAgentPid ||
            start != self.waitingAgentStart || ![program isEqualToString:self.waitingAgentProgram]) {
            [self resumeAgent];
            self.waitingAgentPid = group;
            self.waitingAgentProgram = program;
            self.waitingAgentStart = start;
            self.agentPauseDelay = delay;
        }
        if (!paused)
            self.agentPaused = NO;
        [self scheduleAgentPause];
    }
    [self refreshGroup:group seen:NO];
}

// App-wide notifications: a single window going away should not pause a
// visible terminal in another window. A temporary interruption isn't sleep.
- (void)enteredBackground:(NSNotification *)notification {
    self.inBackground = YES;
    [self scheduleAgentPause];
}

- (void)enteringForeground:(NSNotification *)notification {
    self.inBackground = NO;
    [self resumeAgent];
}

- (void)stopObservingTerminal {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [self clearWaitingAgent];
}

- (void)observeTerminal {
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    self.inBackground = UIApplication.sharedApplication.applicationState == UIApplicationStateBackground;
    [center addObserver:self selector:@selector(enteredBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(enteringForeground:) name:UIApplicationWillEnterForegroundNotification object:nil];
    [center addObserver:self selector:@selector(titleChanged:) name:TerminalTitleDidChangeNotification object:self.terminal];
    [center addObserver:self selector:@selector(programStatusChanged:) name:TerminalProgramStatusDidChangeNotification object:self.terminal];
    [center addObserver:self selector:@selector(attentionAsked:) name:TerminalAttentionNotification object:self.terminal];
}

- (void)titleChanged:(NSNotification *)notification {
    if (self.state == TerminalSessionStateRunning)
        [self refreshGroup:self.terminal.windowTitleGroup seen:NO];
}

@end

@interface TerminalSessionStore ()
@property NSMutableArray<TerminalSession *> *mutableSessions;
@property NSUInteger nextNumber;
// pids of every process started here that has not been reaped yet, including
// those of sessions already closed
@property NSMutableSet<NSNumber *> *livePids;
@end

@implementation TerminalSessionStore

+ (instancetype)shared {
    static TerminalSessionStore *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [TerminalSessionStore new];
    });
    return store;
}

- (instancetype)init {
    if (self = [super init]) {
        self.mutableSessions = [NSMutableArray new];
        self.livePids = [NSMutableSet new];
        self.nextNumber = 1;
        dispatch_queue_t queue = dispatch_queue_create("app.ish.tabs.poll", DISPATCH_QUEUE_SERIAL);
        __weak typeof(self) weakSelf = self;
        NSTimer *titles = [NSTimer timerWithTimeInterval:1 repeats:YES block:^(NSTimer *_) {
            for (TerminalSession *session in [weakSelf.mutableSessions copy])
                [session pollOnQueue:queue];
        }];
        titles.tolerance = 0.1;
        [NSRunLoop.mainRunLoop addTimer:titles forMode:NSRunLoopCommonModes];
        [NSNotificationCenter.defaultCenter addObserver:self
                                               selector:@selector(processExited:)
                                                   name:ProcessExitedNotification
                                                 object:nil];
    }
    return self;
}

- (NSArray<TerminalSession *> *)sessions {
    return [self.mutableSessions copy];
}

- (TerminalSession *)sessionWithUUID:(NSUUID *)uuid {
    for (TerminalSession *session in self.mutableSessions) {
        if ([session.uuid isEqual:uuid])
            return session;
    }
    return nil;
}

// As Linux starts the logins after the boot's sysinit actions, a session's
// process runs once the boot (/usr/libexec/ish-sysinit) is done: its login
// is then recorded with utmpd (w, who), which the boot starts. A login before
// it went unrecorded, the first session's after the app started.
//
// Waited for on the process's own thread before it runs (task->before_run),
// not the main thread: the boot can take seconds without the JIT. 30 seconds
// at most, for an init that does not run it (an /etc/inittab of one's own);
// not again after that.
static atomic_bool boot_waited;

static bool boot_is_awaited(void) {
    if (atomic_load(&boot_waited))
        return false;
    struct statbuf stat;
    // a root the app has not given it, or a boot that is not init's
    if (generic_statat(AT_PWD, "/usr/libexec/ish-sysinit", &stat, true) < 0 ||
            ![UserPreferences.shared.bootCommand.firstObject isEqualToString:@"/sbin/init"]) {
        atomic_store(&boot_waited, true);
        return false;
    }
    return true;
}

// task->before_run: current is the session's task, on its thread
static void wait_for_boot(void) {
    struct statbuf stat;
    for (int i = 0; i < 3000; i++) {
        if (atomic_load(&boot_waited) || generic_statat(AT_PWD, ISH_BOOT_DONE_PATH, &stat, true) == 0) {
            atomic_store(&boot_waited, true);
            return;
        }
        usleep(10000);
    }
    atomic_store(&boot_waited, true);
    NSLog(@"the boot did not say it was done in 30 seconds (%s): the sessions start without it", ISH_BOOT_DONE_PATH);
}

// The directory a shell on the pts goes back to (/etc/profile.d/ish-session.sh):
// written for restored tabs and quick sessions. Remove any stale file so
// that no other shell takes it. Returns a negative errno.
static int set_start_directory(int pts, NSString *directory) {
    char path[64];
    snprintf(path, sizeof(path), "/ish/session/pts-%d", pts);
    generic_unlinkat(AT_PWD, path);
    if (directory == nil)
        return 0;
    generic_mkdirat(AT_PWD, "/ish", 0755);
    generic_mkdirat(AT_PWD, "/ish/session", 0755);
    struct fd *fd = generic_open(path, O_WRONLY_|O_CREAT_|O_TRUNC_, 0644);
    if (IS_ERR(fd))
        return (int) PTR_ERR(fd);
    const char *dir = directory.UTF8String;
    size_t length = strlen(dir);
    ssize_t written = fd->ops->write(fd, dir, length);
    fd_close(fd);
    if (written < 0)
        return (int) written;
    return (size_t) written == length ? 0 : _EIO;
}

// Creates the pty and the process, leaving it ready for task_start. Returns a negative errno.
static int start_process(NSArray<NSString *> *command, NSString *directory, Terminal **terminalOut) {
    int err = become_new_init_child();
    if (err < 0)
        return err;
    struct tty *tty;
    Terminal *terminal = [Terminal createPseudoTerminal:&tty];
    if (terminal == nil) {
        NSCAssert(IS_ERR(tty), @"tty should be error");
        return (int) PTR_ERR(tty);
    }
    *terminalOut = terminal;
    NSString *stdioFile = [NSString stringWithFormat:@"/dev/pts/%d", tty->num];
    err = create_stdio(stdioFile.fileSystemRepresentation, TTY_PSEUDO_SLAVE_MAJOR, tty->num);
    if (err < 0)
        return err;
    err = set_start_directory(tty->num, directory);
    if (err < 0)
        return err;
    tty_release(tty);

    char argv[4096];
    [Terminal convertCommand:command toArgs:argv limitSize:sizeof(argv)];
    const char *envp = generic_accessat(AT_PWD, "/etc/terminfo/x/xterm-ish-kitty", F_OK) == 0
        ? "TERM=xterm-ish-kitty\0" : "TERM=xterm-256color\0";
    err = do_execve(command[0].UTF8String, command.count, argv, envp);
    if (err < 0)
        return err;
    return current->pid;
}

- (TerminalSession *)startSessionWithError:(int *)errorOut {
    return [self startSessionInDirectory:nil error:errorOut];
}

- (TerminalSession *)startSessionInDirectory:(NSString *)directory error:(int *)errorOut {
    NSAssert(NSThread.isMainThread, @"sessions are started from the main thread");
    Terminal *terminal = nil;
    int pid = start_process(UserPreferences.shared.launchCommand, directory, &terminal);
    if (pid < 0) {
        if (terminal != nil)
            [terminal destroy];
        if (errorOut != NULL)
            *errorOut = pid;
        return nil;
    }

    TerminalSession *session = [TerminalSession new];
    session.terminal = terminal;
    session.pid = pid;
    session.state = TerminalSessionStateRunning;
    session.number = self.nextNumber++;
    session.startDate = [NSDate date];
    // Register before the process can run, so an immediately exiting command is still matched.
    [self.mutableSessions addObject:session];
    [self.livePids addObject:@(pid)];
    if (boot_is_awaited())
        current->before_run = wait_for_boot;
    int err = task_start(current);
    if (err < 0) {
        // No thread for it (the host out of them): it exits as one that never
        // ran (127, as a shell's command that could not run), is reaped here,
        // as processExited: does, and its terminal goes. No session, the error
        // said, rather than a terminal whose process never runs.
        exit_unstarted(127 << 8);
        reap_init_child(pid);
        [self.mutableSessions removeObject:session];
        [self.livePids removeObject:@(pid)];
        [terminal destroy];
        if (errorOut != NULL)
            *errorOut = err;
        return nil;
    }
    // The task now runs on its own thread. If main kept pointing at it, signals sent
    // from main (e.g. SIGHUP on close) would take the "signalling myself" path and
    // not wake the task's thread.
    current = NULL;
    [session observeTerminal];
    [session refreshState];
    return session;
}

- (void)closeSession:(TerminalSession *)session {
    NSAssert(NSThread.isMainThread, @"sessions are closed from the main thread");
    if (session.state == TerminalSessionStateClosed)
        return;
    [session stopObservingTerminal];
    [session.terminal destroy];
    session.state = TerminalSessionStateClosed;
    [self.mutableSessions removeObject:session];
    [session notifyChanged];
}

// The foreground jobs get SIGHUP, as when a tab is closed: Claude Code, for
// one, shuts down (its writes drained, its SessionEnd hooks run) rather than
// dying with the app as with kill -9. destroy, not hangup: a writer blocked
// till the page takes its output, which the main thread, held here, would
// never let it, gets EIO.
//
// Waited for: each session's process, its shell, which goes once its
// foreground job has and it reads the terminal, hung up. Polled in the process
// table, not told by processExited:, which comes on the main thread. Nothing
// reaps them, nor changes the sessions: the app is gone a moment after, and
// the tabs it saved as it went to the background come back at the next launch.
- (void)hangUpForTerminationWaiting:(NSTimeInterval)timeout {
    NSAssert(NSThread.isMainThread, @"sessions are hung up from the main thread");
    NSMutableArray<NSNumber *> *pids = [NSMutableArray new];
    for (TerminalSession *session in self.mutableSessions) {
        if (session.state != TerminalSessionStateRunning)
            continue;
        [session stopObservingTerminal];
        [session.terminal destroy];
        [pids addObject:@(session.pid)];
    }
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (pids.count > 0 && deadline.timeIntervalSinceNow > 0) {
        usleep(20 * 1000);
        lock(&pids_lock);
        NSIndexSet *exited = [pids indexesOfObjectsPassingTest:^BOOL(NSNumber *pid, NSUInteger index, BOOL *stop) {
            return pid_get_task(pid.intValue) == NULL; // a zombie, or gone
        }];
        unlock(&pids_lock);
        [pids removeObjectsAtIndexes:exited];
    }
}

- (void)processExited:(NSNotification *)notif {
    int pid = [notif.userInfo[@"pid"] intValue];
    int code = [notif.userInfo[@"code"] intValue];
    if (![self.livePids containsObject:@(pid)])
        return; // not ours (e.g. something init spawned itself)
    [self.livePids removeObject:@(pid)];
    // Sessions are children of init, and init does not wait for them. The zombie holds
    // a reference to its controlling terminal, so it must be reaped here (whether or not
    // its tab is still open) or the pty, and with it the Terminal and its web view,
    // live forever.
    reap_init_child(pid);
    for (TerminalSession *session in self.mutableSessions) {
        if (session.pid == pid && session.state == TerminalSessionStateRunning) {
            [session stopObservingTerminal];
            session.exitCode = code;
            session.state = TerminalSessionStateExited;
            // Not destroy: the tab stays visible, so output still in flight must be rendered.
            [session.terminal hangup];
            [session notifyChanged];
            return;
        }
    }
}

@end
