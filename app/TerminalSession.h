//
//  TerminalSession.h
//  iSH
//
//  A shell process plus the Terminal it is attached to. Sessions live in the
//  TerminalSessionStore independently of any view or window showing them.
//

#import <Foundation/Foundation.h>
#import "Terminal.h"

NS_ASSUME_NONNULL_BEGIN

// The boot (/usr/libexec/ish-sysinit, init's first sysinit action) writes
// this file when it is done, and the app removes it before it boots: the
// sessions' processes run once it is there (TerminalSession.m)
#define ISH_BOOT_DONE_PATH "/run/ish-sysinit.done"

// What a session did since its tab was last looked at (markSeen)
typedef NS_ENUM(NSInteger, TerminalSessionActivity) {
    TerminalSessionActivityNone,
    TerminalSessionActivityOutput,   // it wrote something
    TerminalSessionActivityFinished, // the job that owned its terminal ended
    TerminalSessionActivityBell,     // a program rang the bell or sent a notification
};

// What an AI agent owning the terminal says of itself, as recorded on a
// phone with script(1) around it. Claude Code in the title it sets
// (2026-11-27): ✳ and a space before its title while it waits for the person
// (for a prompt, or to be allowed a tool), ◐ or ◑ (in turn, a turning glyph)
// while it works, and no title once it exits; or, the terminal answering its
// query as iSH's does since 851, in its program status reports (2026-11-28,
// Terminal's programStatus): working, and idle or done (its turn over), or
// blocked (to be allowed), while it waits. Kimi Code in its reports:
// working, and idle or done (finished, not yet seen) while it waits. Codex in
// its OSC 7501 reports: idle, working and done. Antigravity
// CLI in its OSC 7501 reports: idle, working, done and blocked (auth, question
// or permission); in its OSC 2 titles: ◇ and ✋ while it waits, ✦ while it works.
typedef NS_ENUM(NSInteger, TerminalSessionAgent) {
    TerminalSessionAgentNone,    // no agent it can tell of owns the terminal
    TerminalSessionAgentWaiting, // ✳ ◇ ✋; idle, done, blocked
    TerminalSessionAgentWorking, // ◐ ◑ ✦; working
};

typedef NS_ENUM(NSInteger, TerminalSessionState) {
    TerminalSessionStateRunning,
    TerminalSessionStateExited, // the shell exited; the terminal still shows its last output
    TerminalSessionStateClosed, // removed from the store
};

@interface TerminalSession : NSObject

// OSC 7501 app identifier for a known guest process name.
+ (nullable NSString *)agentAppForProgram:(nullable NSString *)program;

@property (readonly) NSUUID *uuid; // same as terminal.uuid
@property (readonly) Terminal *terminal;
@property (readonly) int pid;
@property (readonly) TerminalSessionState state;
@property (readonly) int exitCode; // valid once state is Exited
@property (readonly) NSUInteger number; // 1-based, in order of creation, for the default title
@property (readonly) NSDate *startDate;

// Set by the user (tab rename). nil means use the default title.
@property (nonatomic, copy, nullable) NSString *title;
// Its tab's keyboard: up (the terminal, or its find bar, typed in) as the
// tab was left, to be put back as it is shown again; each tab's of its own
// (TerminalViewController's setSelectedSession:). A new tab's is down, but
// with a hardware keyboard (NewTabKeyboardUp).
@property BOOL keyboardUp;
// The tab's title: the user's, else the title the job owning the terminal set
// (OSC 0 or 2: claude, vim; an agent's without the glyph of what it does,
// which agent tells), else that job's program and the directory (top ·
// ~), else the directory while the shell owns the terminal (~ for root's
// home, else its last component), else "Shell <number>". It follows the
// terminal: title and status events update it immediately. A background
// sample follows silent changes once a second. The tab strip and Live
// Activity read the same values on TerminalSessionDidChangeNotification.
@property (readonly) NSString *displayTitle;
// What it did since its tab was last looked at: a program asked to be told
// of (the bell, a notification: claude waiting for an answer), else a job
// that owned the terminal for a second or more ended, else it wrote
// something. Checked with the title, a change posted the same way; the first
// at once, and with the app away, a notification of the system's too. None
// once it is not running.
@property (readonly) TerminalSessionActivity activity;
// Its tab is looked at: what it did so far is seen
- (void)markSeen;
// What the agent owning the terminal does, by its title; checked, and a
// change posted, with displayTitle
@property (readonly) TerminalSessionAgent agent;
// The agent stopped working since the tab was last looked at (working, then
// waiting): done, or asking to be allowed a tool, which its title does not
// tell apart. Over once it works again, and by markSeen.
@property (readonly) BOOL agentStoppedUnseen;
// The agent's name, as a person says it (Claude, Kimi, Codex, Antigravity), while one it
// can tell of owns the terminal (agent not none)
@property (readonly, nullable) NSString *agentName;
// The foreground program as last sampled for display, nil for a shell.
// Use the live queries below for actions that depend on the current job.
@property (readonly, nullable) NSString *foregroundProgram;
@property (readonly) BOOL displaysShell;
@property (readonly) NSArray<NSString *> *displayedPrograms;

// The shell's working directory, or nil if it cannot be determined (e.g. after
// the shell exited).
@property (readonly, nullable) NSString *currentDirectory;
// Whether a shell, rather than a job like vim or ssh, owns the terminal: typed
// text goes to a prompt.
@property (readonly) BOOL shellIsForeground;
// Check the shell and read its directory from the same foreground task.
@property (readonly, nullable) NSString *foregroundShellDirectory;
// The programs of the job that owns the terminal when the shell does not
// (claude, top, a script): what closing the tab ends, as the hangup goes to
// them. Empty while the shell owns it.
@property (readonly) NSArray<NSString *> *foregroundJobPrograms;

@end

// Posted on the main thread with the session as the object whenever its state
// or title changes.
extern NSNotificationName const TerminalSessionDidChangeNotification;
// In the userInfo of a session's notification of the system's (a program
// asked to be told of with the app away): the session's uuid, a string
extern NSString *const TerminalSessionNotificationUUIDKey;

@interface TerminalSessionStore : NSObject

+ (instancetype)shared;

// Every session that has not been closed, in creation order.
@property (readonly) NSArray<TerminalSession *> *sessions;

// Starts the configured launch command in a new pseudo terminal. Returns nil
// and sets *error (a negative errno) on failure. Main thread only.
- (nullable TerminalSession *)startSessionWithError:(int *_Nullable)error;
// Restored tabs and quick sessions ask the login shell to change
// to directory (nil: home, as any shell), through /ish/session/<pts>, which
// /etc/profile.d/ish-session.sh reads.
- (nullable TerminalSession *)startSessionInDirectory:(nullable NSString *)directory
                                                 error:(int *_Nullable)error;

- (nullable TerminalSession *)sessionWithUUID:(NSUUID *)uuid;

// Hangs up the terminal (the foreground job gets SIGHUP) and forgets the
// session. Idempotent.
- (void)closeSession:(TerminalSession *)session;

// The app being terminated (applicationWillTerminate:): every running
// session's terminal hung up, as a closed tab's is, and the sessions'
// processes given till timeout (seconds) to exit. Main thread, which it holds
// while it waits.
- (void)hangUpForTerminationWaiting:(NSTimeInterval)timeout;

@end

NS_ASSUME_NONNULL_END
