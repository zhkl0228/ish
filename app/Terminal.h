//
//  Terminal.h
//  iSH
//
//  Created by Theodore Dubois on 10/18/17.
//

#import <UIKit/UIKit.h>

struct tty;
@class GhosttyBridge;

@interface Terminal : NSObject

+ (Terminal *)terminalWithType:(int)type number:(int)number;
// Returns a strong struct tty and a Terminal that has a weak reference to the same tty
+ (Terminal *)createPseudoTerminal:(struct tty **)tty;

+ (Terminal *)terminalWithUUID:(NSUUID *)uuid;
@property (readonly) NSUUID *uuid;

+ (void)convertCommand:(NSArray<NSString *> *)command toArgs:(char *)argv limitSize:(size_t)maxSize;

- (int)sendOutput:(const void *)buf length:(int)len;
// A pending startup command yields to typing or pasting into its new tab.
@property (nonatomic, readonly) BOOL hasUserInput;
- (void)sendInput:(NSData *)input;
// The surface applies the program's bracketed paste mode.
- (void)pasteText:(NSString *)text;
- (void)scrollToBottom;
- (void)redrawProgram;

// Make this terminal no longer be the singleton terminal with its type and number. Will happen eventually if all references go away, but sometimes you want it to happen now.
// Hangs up the tty: reads fail, the foreground job gets SIGHUP, and the
// terminal is no longer found by device number (so a new pty reusing the
// number gets a fresh Terminal). Output already buffered is still rendered.
// Safe to call more than once, and after the process has gone.
- (void)hangup;
// hangup, plus: drop any output still waiting to be rendered and unblock a
// writer waiting for it. For terminals nobody will look at again.
- (void)destroy;

// The process group that owns the terminal right now (0 if none), and a way to
// signal it, e.g. to kill a job that ignores Ctrl+C.
@property (readonly) int foregroundProcessGroup;
- (void)sendSignalToForegroundJob:(int)signal;
// The controlling session's leader (login or the shell), or 0 if none.
@property (readonly) int sessionId;
// The title a program set (OSC 0 or 2), and the process group that owned the
// terminal then: the title is that job's (TerminalSession.displayTitle).
// Each change posts TerminalTitleDidChangeNotification.
@property (readonly) NSString *windowTitle; // nil until a program sets one
@property (readonly) int windowTitleGroup;
// What the program owning the terminal says it does (Kimi Code, Claude Code,
// Codex and Antigravity CLI program status, OSC 7501): working, idle,
// done (its turn over; Kimi's: and not yet seen, idle again once it thinks it was),
// nil before any report and after clear; and the process group that owned
// the terminal then, as with the title. Each change posts
// TerminalProgramStatusDidChangeNotification.
@property (readonly) NSString *programStatus;
@property (readonly) NSString *programStatusApp;
@property (readonly) int programStatusGroup;
// Batches submitted on the tty output queue, read by the tab on the main thread.
@property (atomic, readonly) NSUInteger outputCount;
// What a program asked to be told of (a bell or notification),
// counted, and the text of the last ("" for the bell). Each posts
// TerminalAttentionNotification. Main thread.
@property (readonly) NSUInteger attentionCount;
@property (readonly) NSString *attentionText;

// The surface lives with its tty, including while a different tab is visible.
@property (nonatomic, readonly) GhosttyBridge *ghostty;
// The tty's name for the kernel log (pts/3, tty1), "no tty" without one
@property (readonly) NSString *ttyName;
@end

extern NSNotificationName const TerminalTitleDidChangeNotification;
extern NSNotificationName const TerminalAttentionNotification;
extern NSNotificationName const TerminalProgramStatusDidChangeNotification;

extern struct tty_driver ios_console_driver;
