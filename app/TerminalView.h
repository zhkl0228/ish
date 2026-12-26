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

typedef NS_ENUM(NSInteger, TerminalKeyboardTapMode) {
    TerminalKeyboardTapAnywhere,
    TerminalKeyboardTapInputLine,
    TerminalKeyboardTapAgentPrompt,
};

@interface TerminalView : UIView <UITextInput>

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

// The meters and their tap target to the right of the terminal grid.
@property (nonatomic, nullable) UIView *marginView;
// A tap on the margin view, set with marginView.
@property (copy, nullable) void (^marginTapped)(void);

// Hardware keyboard focus alone must survive a tap.
@property (nonatomic) BOOL softwareKeyboardVisible;
// Agent prompts can reposition the cursor even when mouse tracking
// changes during a redraw. Keep their keyboard up away from the caret.
@property (copy, nullable) TerminalKeyboardTapMode (^keyboardTapMode)(BOOL mouseCaptured);
// A tap brings the keyboard up nowhere: the column's letter pad is shown
// (TerminalViewController's padShown), what is typed is typed on it
@property (nonatomic) BOOL keyboardWithheld;
// The cursor's cell in this view (an input method's candidates go by it), and
// the callback used while the letter pad needs to stay clear of it.
- (CGRect)cursorRectInView;
@property (copy, nullable) void (^cursorMoved)(void);
@property (weak) IBOutlet UIInputView *inputAccessoryView;
@property (weak) IBOutlet UIButton *controlKey;

// The bar's ctrl key as a modifier for the next key, as insertText: applies
// it: held down it counts, toggled on it counts once and is cleared.
- (UIKeyModifierFlags)takeBarModifiers;
// Sends an already encoded key sequence (an arrow with its modifiers) without
// applying the bar's ctrl key again.
- (void)insertSequence:(nonnull NSString *)sequence;
- (void)sendCursorKey:(char)direction modifiers:(UIKeyModifierFlags)modifiers;
- (void)sendShortcutArrow:(char)direction modifiers:(UIKeyModifierFlags)modifiers;
// What Ctrl and a key send, as xterm sends it (a letter's control character),
// or the key as it is where it has none: the letter pad's ctrl
- (void)insertControlChar:(unichar)key;

@property (nonatomic, nullable) Terminal *terminal;

+ (BOOL)canPasteClipboard;
// Paste an item already chosen in the shelf or stack without popping another.
- (void)pasteSystemClipboard;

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
- (void)clearScreen;
- (void)clearScrollback;
- (void)resetTerminal; // full VT reset, then the theme is reapplied
// Everything in the scrollback and on screen, as text.
- (void)fetchTextWithCompletion:(nonnull void (^)(NSString *_Nonnull text))completion;

@end
