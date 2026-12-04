//
//  TerminalView.h
//  iSH
//
//  Created by Theodore Dubois on 11/3/17.
//

#import <UIKit/UIKit.h>
#import "Terminal.h"

enum OverrideAppearance {
    OverrideAppearanceNone,
    OverrideAppearanceLight,
    OverrideAppearanceDark,
};

@interface TerminalView : UIView <UITextInput, WKScriptMessageHandler, UIScrollViewDelegate>

@property IBInspectable (nonatomic) BOOL canBecomeFirstResponder;

// The font size, the one in Settings (UserPreferences' fontSize): ⌘+ and ⌘-
// change it, within the sizes it can be, and the terminal shows the size and
// the columns and rows it makes. No pinch does: the font stays at the size
// Settings has.
- (void)changeFontSize:(int)size;
// Puts the keyboard away (the bar's Hide Keyboard key, the View menu's)
- (IBAction)loseFocus:(nullable id)sender;
@property (nonatomic) enum OverrideAppearance overrideAppearance;

@property (nonatomic) UIKeyboardAppearance keyboardAppearance;

// A view in what the terminal leaves right of its last column (its meters:
// TerminalViewController's MonitorStripView), from there to this view's right
// edge and all its height: over the terminal, which its touches are to go
// through to. The page leaves the room the fit keeps for xterm.js's scroll bar
// and what is less than a column, 18 to 18 + a column's width (term.js's
// screenEdge). Hidden until the page says where its cells end.
@property (nonatomic, nullable) UIView *marginView;
// A tap on the margin view, which the page does not have (a drag from there
// still scrolls, a long press still selects). Set with marginView.
@property (copy, nullable) void (^marginTapped)(void);

// A tap brings the keyboard up in the input only, not on what was written
// above it (2026-11-28: asked for; a tap on Claude Code's conversation, or on
// a shell's output, brought it up): the cursor's logical line, the one above
// it (Claude Code's box's top edge) and those under it. A new or cleared
// screen, its input alone at the top, takes a tap anywhere. A hardware
// keyboard gets input focus without the software keyboard, as elsewhere. So
// on the normal screen, whatever runs (a shell, a REPL), and on the alternate
// screen where an AI agent owns the terminal
// (agentInput: Claude Code draws its input there, and puts the cursor in it);
// a full-screen program's taps (vi, less) are its input anywhere.
@property BOOL agentInput;
// A tap brings the keyboard up nowhere: the column's letter pad is shown
// (TerminalViewController's padShown), what is typed is typed on it
@property BOOL keyboardWithheld;
// The cursor's cell in this view (an input method's candidates go by it), and
// told each time the page says it moved: the letter pad keeps off it
- (CGRect)cursorRectInView;
@property (copy, nullable) void (^cursorMoved)(void);
// The lines a full-screen program's wheel report scrolls: the finger's way
// for each the drag sends (scrollPanned:, term.js's wheel). 2 for Claude Code,
// which claude-wrapper's CLAUDE_CODE_SCROLL_SPEED makes scroll 2; 1 for the
// others (vim, tmux; less and man take arrow keys).
@property NSUInteger wheelLines;
// The reports a program takes for nothing as the wheel turns the other way,
// sent with the first of the new way so that it moves at once: Claude Code's
// first (2.1.332: a turn within 1.5 s of the last report is pendingFlip, 0
// lines). 0 for the others.
@property NSUInteger wheelTurnEaten;

@property (weak) IBOutlet UIInputView *inputAccessoryView;
@property (weak) IBOutlet UIButton *controlKey;

// The bar's ctrl key as a modifier for the next key, as insertText: applies
// it: held down it counts, toggled on it counts once and is cleared.
- (UIKeyModifierFlags)takeBarModifiers;
// Sends an already encoded key sequence (an arrow with its modifiers) without
// applying the bar's ctrl key again.
- (void)insertSequence:(nonnull NSString *)sequence;
// What Ctrl and a key send, as xterm sends it (a letter's control character),
// or the key as it is where it has none: the letter pad's ctrl
- (void)insertControlChar:(unichar)key;

@property (nonatomic, nullable) Terminal *terminal;

// Consulted by paste: before it pastes the system clipboard; returns YES if it
// pasted something itself (the clipboard manager's Paste Stack).
@property (copy, nullable) BOOL (^pasteInterceptor)(void);

// Find in what the terminal holds: the matches highlighted, the next one (or
// the previous one) selected and scrolled to; as the text is typed
// (incremental), the one found stays while it still matches. clearFind takes
// the highlights and the selection away.
- (void)find:(nonnull NSString *)text backwards:(BOOL)backwards incremental:(BOOL)incremental;
- (void)clearFind;
// Which match is found (-1 for none) of how many, after a find and again as
// output changes them
@property (copy, nullable) void (^findResults)(NSInteger index, NSInteger count);

// Screen housekeeping, for the menu commands.
- (void)clearScreen; // the screen but for the line being typed (term.js)
- (void)clearScrollback;
- (void)resetTerminal; // full VT reset, then the theme is reapplied
// Everything in the scrollback and on screen, as text.
- (void)fetchTextWithCompletion:(nonnull void (^)(NSString *_Nonnull text))completion;

@end
