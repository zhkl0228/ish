//
//  TerminalView.m
//  iSH
//
//  Created by Theodore Dubois on 11/3/17.
//

#import "iSH-Swift.h"
#import "TerminalView.h"
#import "ClipboardUI.h"
#import "UserPreferences.h"
#import "UIApplication+OpenURL.h"
#import "NSObject+SaneKVO.h"
#include "debug.h"

struct rowcol {
    int row;
    int col;
};

@interface TerminalView () <UIGestureRecognizerDelegate>

@property (nonatomic) NSMutableArray<UIKeyCommand *> *keyCommands;
// Down to the terminal's bottom, shown while it is scrolled up more than a
// screen (showBottomButton:)
@property UIButton *bottomButton;
// The size changed here: the next style shows it (sizeLabel)
@property BOOL showsSizeAtNextStyle;
@property (nullable) UIVisualEffectView *sizeView;
@property (nullable) UILabel *sizeLabel;
@property UITapGestureRecognizer *marginTap;
@property (nonatomic, nullable) NSString *markedText;
@property UITextRange *markedRange;
@property UITextRange *selectedRange;
@property struct rowcol floatingCursor;
@property CGSize actualFloatingCursorSensitivity;

@end

@implementation TerminalView
@synthesize inputDelegate;
@synthesize tokenizer;
@synthesize canBecomeFirstResponder;

- (void)awakeFromNib {
    [super awakeFromNib];
    self.inputAssistantItem.leadingBarButtonGroups = @[];
    self.inputAssistantItem.trailingBarButtonGroups = @[];

    UITapGestureRecognizer *marginTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(tappedMargin:)];
    marginTap.delegate = self;
    [self addGestureRecognizer:marginTap];
    self.marginTap = marginTap;

    UserPreferences *prefs = UserPreferences.shared;
    [prefs observe:@[@"capsLockMapping", @"optionMapping", @"backtickMapEscape", @"overrideControlSpace"]
           options:0 owner:self usingBlock:^(typeof(self) self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_keyCommands = nil;
        });
    }];
    [prefs observe:@[@"colorScheme", @"fontFamily", @"fontSize", @"theme", @"cursorStyle", @"blinkCursor"]
           options:0 owner:self usingBlock:^(typeof(self) self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _updateStyle];
        });
    }];
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(darkerColorsChanged:)
                                               name:UIAccessibilityDarkerSystemColorsStatusDidChangeNotification
                                             object:nil];

    // Scrolled up more than a screen: a button to go back down (bottomButton)
    __weak typeof(self) weakSelf = self;
    UIButtonConfiguration *config = [UIButtonConfiguration grayButtonConfiguration];
    config.image = [UIImage systemImageNamed:@"arrow.down"];
    config.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    UIButton *bottom = [UIButton buttonWithConfiguration:config primaryAction:[UIAction actionWithHandler:^(UIAction *_) {
        [weakSelf.terminal scrollToBottom];
    }]];
    bottom.accessibilityLabel = @"Scroll to Bottom";
    bottom.translatesAutoresizingMaskIntoConstraints = NO;
    bottom.alpha = 0;
    bottom.userInteractionEnabled = NO;
    [self addSubview:bottom];
    [NSLayoutConstraint activateConstraints:@[
        [bottom.widthAnchor constraintEqualToConstant:40],
        [bottom.heightAnchor constraintEqualToConstant:40],
        [bottom.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-12],
        [bottom.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-12],
    ]];
    self.bottomButton = bottom;

    self.markedRange = [UITextRange new];
    self.selectedRange = [UITextRange new];
}

- (void)dealloc {
    self.terminal = nil;
}

- (void)setTerminal:(Terminal *)terminal {
    if (terminal == _terminal)
        return;

    GhosttyBridge *previous = _terminal.ghostty;
    self.markedText = nil;
    previous.cursorMoved = nil;
    [previous.transfers cancel];
    previous.transfers.foregroundGroup = nil;
    previous.transfers.failed = nil;
    previous.requestPaste = nil;
    previous.requestKeyboard = nil;
    previous.openURL = nil;
    previous.findResults = nil;
    previous.scrollChanged = nil;
    if (previous.view.superview == self)
        [previous prepareForBackgroundOutput];

    _terminal = terminal;
    GhosttyBridge *bridge = terminal.ghostty;
    [self showBottomButton:bridge.farFromBottom];
    if (!bridge)
        return;
    __weak typeof(self) weakSelf = self;
    bridge.requestPaste = ^{
        [weakSelf paste:nil];
    };
    bridge.transfers.foregroundGroup = ^int32_t {
        return weakSelf.terminal.foregroundProcessGroup;
    };
    bridge.transfers.failed = ^(NSString *message) {
        if (weakSelf)
            ClipShowToast(weakSelf, message, @"exclamationmark.triangle");
    };
    bridge.requestKeyboard = ^(CGFloat y) {
        TerminalView *view = weakSelf;
        if (!view || view.keyboardWithheld)
            return;
        GhosttyBridge *current = view.terminal.ghostty;
        CGRect cursor = current.cursorRect;
        TerminalKeyboardTapMode mode = view.keyboardTapMode ? view.keyboardTapMode(current.mouseCaptured) : TerminalKeyboardTapAnywhere;
        if (mode != TerminalKeyboardTapAnywhere &&
                cursor.origin.y > cursor.size.height && fabs(y - CGRectGetMidY(cursor)) > 1.5 * cursor.size.height)
            return;
        [current toggleKeyboardFor:view softwareKeyboardVisible:view.softwareKeyboardVisible
                       agentPrompt:mode == TerminalKeyboardTapAgentPrompt];
    };
    bridge.openURL = ^(NSString *url) {
        [UIApplication askToOpenURL:url];
    };
    bridge.findResults = ^(NSInteger index, NSInteger count) {
        TerminalView *view = weakSelf;
        if (view.findResults)
            view.findResults(index, count);
    };
    bridge.scrollChanged = ^(BOOL far) {
        [weakSelf showBottomButton:far];
    };
    [self updateCursorTracking];
    [self _updateStyle];
    [self layoutTerminal];
    [self insertSubview:bridge.view atIndex:0];
    [bridge setVisible:YES];
}

- (void)setKeyboardWithheld:(BOOL)keyboardWithheld {
    _keyboardWithheld = keyboardWithheld;
    [self updateCursorTracking];
}

- (void)updateCursorTracking {
    GhosttyBridge *bridge = self.terminal.ghostty;
    if (!self.keyboardWithheld) {
        bridge.cursorMoved = nil;
        return;
    }
    __weak typeof(self) weakSelf = self;
    bridge.cursorMoved = ^{
        TerminalView *view = weakSelf;
        if (view.cursorMoved)
            view.cursorMoved();
    };
}

#pragma mark Styling

- (void)_updateStyle {
    NSAssert(NSThread.isMainThread, @"This method needs to be called on the main thread");
    if (!self.terminal)
        return;
    BOOL showSize = self.showsSizeAtNextStyle;
    self.showsSizeAtNextStyle = NO;
    UserPreferences *prefs = [UserPreferences shared];
    Palette *palette = prefs.palette;
    if (self.overrideAppearance != OverrideAppearanceNone) {
        palette = self.overrideAppearance == OverrideAppearanceLight ? prefs.theme.lightPalette : prefs.theme.darkPalette;
    }
    GhosttyBridge *bridge = self.terminal.ghostty;
    [bridge updateStyle:[prefs terminalStyleWithPalette:palette]];
    if (showSize)
        [self showFontSize:prefs.fontSize.intValue columns:(int)bridge.columns rows:(int)bridge.rows];
}

// Increase Contrast, turned on or off in Settings: the terminal's colors
// lightened or darkened to read, or not (_updateStyle)
- (void)darkerColorsChanged:(NSNotification *)notification {
    [self _updateStyle];
}

- (void)setOverrideAppearance:(enum OverrideAppearance)overrideAppearance {
    _overrideAppearance = overrideAppearance;
    [self _updateStyle];
}

// The sizes the font can be: as small as can still be read, as big as
// Settings' stepper goes
static const int kMinFontSize = 6;
static const int kMaxFontSize = 72;

- (void)changeFontSize:(int)size {
    size = MAX(kMinFontSize, MIN(kMaxFontSize, size));
    UserPreferences *prefs = UserPreferences.shared;
    if (size == prefs.fontSize.intValue)
        return;
    // shown once the terminal has it: _updateStyle, which the preference's
    // observer calls on the main queue after this
    self.showsSizeAtNextStyle = YES;
    prefs.fontSize = @(size);
}

// The font's size and the terminal's columns and rows, over the terminal for
// a moment, as the font changes
- (void)showFontSize:(int)fontSize columns:(int)columns rows:(int)rows {
    if (self.sizeView == nil) {
        UIVisualEffectView *view = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterial]];
        view.userInteractionEnabled = NO;
        view.layer.cornerRadius = 12;
        view.clipsToBounds = YES;
        view.translatesAutoresizingMaskIntoConstraints = NO;
        UILabel *label = [UILabel new];
        label.font = [UIFont monospacedDigitSystemFontOfSize:17 weight:UIFontWeightSemibold];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        [view.contentView addSubview:label];
        [self addSubview:view];
        [NSLayoutConstraint activateConstraints:@[
            [label.leadingAnchor constraintEqualToAnchor:view.contentView.leadingAnchor constant:16],
            [label.trailingAnchor constraintEqualToAnchor:view.contentView.trailingAnchor constant:-16],
            [label.topAnchor constraintEqualToAnchor:view.contentView.topAnchor constant:10],
            [label.bottomAnchor constraintEqualToAnchor:view.contentView.bottomAnchor constant:-10],
            [view.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [view.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        ]];
        self.sizeView = view;
        self.sizeLabel = label;
    }
    UIView *view = self.sizeView;
    view.overrideUserInterfaceStyle = UserPreferences.shared.requestingDarkAppearance ? UIUserInterfaceStyleDark : UIUserInterfaceStyleLight;
    self.sizeLabel.text = [NSString stringWithFormat:@"%d pt · %d × %d", fontSize, columns, rows];
    [self bringSubviewToFront:view];
    [view.layer removeAllAnimations];
    view.alpha = 1;
    [UIView animateWithDuration:0.3 delay:1 options:0 animations:^{
        view.alpha = 0;
    } completion:nil];
}

#pragma mark Focus and scrolling

- (IBAction)loseFocus:(id)sender {
    [self resignFirstResponder];
}

- (void)setMarginView:(UIView *)marginView {
    if (marginView == _marginView)
        return;
    [_marginView removeFromSuperview];
    _marginView = marginView;
    if (marginView)
        [self insertSubview:marginView belowSubview:self.bottomButton];
    [self setNeedsLayout];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}

// The margin view's tap has the touches in it, while it shows
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    if (gestureRecognizer != self.marginTap)
        return YES;
    UIView *margin = self.marginView;
    return margin != nil && !margin.hidden && CGRectContainsPoint(margin.frame, [touch locationInView:self]);
}

- (void)tappedMargin:(UITapGestureRecognizer *)tap {
    if (self.marginTapped)
        self.marginTapped();
}

- (void)showBottomButton:(BOOL)shown {
    if (shown == self.bottomButton.userInteractionEnabled)
        return;
    self.bottomButton.userInteractionEnabled = shown;
    [UIView animateWithDuration:0.2 animations:^{
        self.bottomButton.alpha = shown ? 1 : 0;
    }];
}

- (void)layoutTerminal {
    // Reserve space for the meters outside the last column of the tty.
    CGFloat margin = self.marginView ? 18 : 4;
    CGFloat width = CGRectGetWidth(self.bounds);
    CGFloat height = CGRectGetHeight(self.bounds);
    CGRect frame = CGRectMake(4, 4, MAX(0, width - margin - 4), MAX(0, height - 8));
    [self.terminal.ghostty setTerminalFrame:frame sceneState:self.window.windowScene.activationState];
    self.marginView.frame = CGRectMake(width - margin, 0, margin, height);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    [self layoutTerminal];
}

- (void)setKeyboardAppearance:(UIKeyboardAppearance)keyboardAppearance {
    BOOL needsFirstResponderDance = self.isFirstResponder && _keyboardAppearance != keyboardAppearance;
    if (needsFirstResponderDance) {
        [self resignFirstResponder];
    }
    _keyboardAppearance = keyboardAppearance;
    if (needsFirstResponderDance) {
        [self becomeFirstResponder];
    }
}

#pragma mark Keyboard Input

// implementing these makes a keyboard pop up when this view is first responder

// Whether a bar modifier key applies to the next key. One held down applies
// while it is held; one toggled on applies once and is cleared.
static BOOL takeBarKey(UIButton *key) {
    if (key.highlighted)
        key.selected = YES;
    if (!key.selected)
        return NO;
    if (!key.highlighted)
        key.selected = NO;
    return YES;
}

- (UIKeyModifierFlags)takeBarModifiers {
    UIKeyModifierFlags modifiers = 0;
    if (takeBarKey(self.controlKey))
        modifiers |= UIKeyModifierControl;
    return modifiers;
}

- (void)insertText:(NSString *)text {
    self.markedText = nil;

    // The bar's modifiers apply to a single key. Pasted text and the escape
    // sequences of arrows and other special keys use them up unchanged.
    UIKeyModifierFlags modifiers = [self takeBarModifiers];
    if (text.length == 1 && (modifiers & UIKeyModifierControl))
        return [self insertControlChar:[text characterAtIndex:0]];

    text = [text stringByReplacingOccurrencesOfString:@"\n" withString:@"\r"];
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    [self.terminal sendInput:data];
}

- (void)sendCursorKey:(char)direction modifiers:(UIKeyModifierFlags)modifiers {
    self.markedText = nil;
    [self.terminal.ghostty sendCursorKey:direction modifiers:modifiers];
}

- (void)sendShortcutArrow:(char)direction modifiers:(UIKeyModifierFlags)modifiers {
    if (UserPreferences.shared.columnKeysFollowProgram) {
        self.markedText = nil;
        [self.terminal.ghostty sendShortcutArrow:direction modifiers:modifiers];
    } else {
        [self sendCursorKey:direction modifiers:modifiers];
    }
}

- (void)insertSequence:(NSString *)sequence {
    self.markedText = nil;
    [self.terminal sendInput:[sequence dataUsingEncoding:NSUTF8StringEncoding]];
}

// What Ctrl and a key send, as xterm sends it: a letter's control character;
// NUL for space, @ and 2; ESC, FS, GS and RS for [ \ ] and ^ (and 6); US for
// _, - and /. A key with none (tab, esc, a digit, return) is sent as it is.
static int controlCharacter(unichar key) {
    if (key >= 'a' && key <= 'z')
        return key - 'a' + 1;
    if (key >= 'A' && key <= 'Z')
        return key - 'A' + 1;
    switch (key) {
        case ' ': case '@': case '2': return 0x00;
        case '[': return 0x1b;
        case '\\': return 0x1c;
        case ']': return 0x1d;
        case '^': case '6': return 0x1e;
        case '_': case '-': case '/': return 0x1f;
        default: return -1;
    }
}

- (void)insertControlChar:(unichar)key {
    int control = controlCharacter(key);
    if (control < 0) {
        NSString *text = key == '\n' ? @"\r" : [NSString stringWithCharacters:&key length:1];
        [self.terminal sendInput:[text dataUsingEncoding:NSUTF8StringEncoding]];
        return;
    }
    char byte = (char) control;
    [self.terminal sendInput:[NSData dataWithBytes:&byte length:1]];
}

- (void)deleteBackward {
    [self insertText:@"\x7f"];
}

- (BOOL)hasText {
    return YES; // it's always ok to send a "delete"
}

#pragma mark IME Input and Selection

- (void)setMarkedText:(nullable NSString *)markedText selectedRange:(NSRange)selectedRange {
    self.markedText = markedText;
}

- (void)setMarkedText:(NSString *)markedText {
    if (markedText == _markedText || [markedText isEqualToString:_markedText])
        return;
    _markedText = markedText;
    [self.terminal.ghostty setComposition:markedText ?: @""];
}

- (CGRect)cursorRectInView {
    GhosttyBridge *bridge = self.terminal.ghostty;
    return bridge ? [self convertRect:bridge.cursorRect fromView:bridge.view] : CGRectZero;
}

- (void)unmarkText {
    [self insertText:self.markedText];
}

- (UITextRange *)markedTextRange {
    if (self.markedText != nil)
        return self.markedRange;
    return nil;
}

// The only reason to have this selected range is to prevent the "speak selection" context action from failing to get the current selection and falling back on calling copy:. It doesn't even have to work, it seems...

- (UITextRange *)selectedTextRange {
    return self.selectedRange;
}

- (NSString *)textInRange:(UITextRange *)range {
    if (range == self.markedRange)
        return self.markedText;
    if (range == self.selectedRange)
        return @"";
    return nil;
}

- (id)insertDictationResultPlaceholder {
    return @"";
}
- (void)removeDictationResultPlaceholder:(id)placeholder willInsertResult:(BOOL)willInsertResult {
}

#pragma mark Keyboard Actions

+ (BOOL)canPasteClipboard {
    return TerminalPaste.canPaste || ClipboardStore.shared.stackActive;
}

- (void)paste:(id)sender {
    if (self.pasteInterceptor != nil && self.pasteInterceptor())
        return;
    [self pasteSystemClipboard];
}

- (void)pasteSystemClipboard {
    if ([self.terminal.ghostty.transfers pasteAttachments])
        return;
    UIPasteboard *board = UIPasteboard.generalPasteboard;
    NSString *string = board.hasStrings ? board.string : board.URL.absoluteString;
    if (string) {
        [ClipboardStore.shared notePastedItemProviders:@[[[NSItemProvider alloc] initWithObject:string]]];
        // bracketed if the program asked for that, so a pasted line is not
        // run as it comes
        [self.terminal pasteText:string];
    }
}

- (void)copy:(id)sender {
    [self.terminal.ghostty copySelection];
}

- (void)clearScrollback {
    [self.terminal.ghostty receive:[@"\x1b[3J" dataUsingEncoding:NSUTF8StringEncoding]];
}

- (void)clearScreen {
    [self.terminal.ghostty clearScreen];
}

- (void)resetTerminal {
    [self.terminal.ghostty performAction:@"reset"];
}

- (void)find:(NSString *)text backwards:(BOOL)backwards incremental:(BOOL)incremental {
    [self.terminal.ghostty find:text backwards:backwards incremental:incremental];
}

- (void)clearFind {
    [self.terminal.ghostty performAction:@"end_search"];
}

- (void)fetchTextWithCompletion:(void (^)(NSString *))completion {
    completion(self.terminal.ghostty.scrollbackText ?: @"");
}

#pragma mark Floating cursor

- (struct rowcol)rowcolFromPoint:(CGPoint)point {
    CGSize sensitivity = self.actualFloatingCursorSensitivity;
    return (struct rowcol) {
        .row = (int) (-point.y / sensitivity.height),
        .col = (int) (point.x / sensitivity.width),
    };
}

- (void)beginFloatingCursorAtPoint:(CGPoint)point {
    CGSize cell = self.terminal.ghostty.cellSize;
    self.actualFloatingCursorSensitivity = CGSizeMake(MAX(1, cell.width * 2), MAX(1, cell.height * 2));
    self.floatingCursor = [self rowcolFromPoint:point];
}

- (void)updateFloatingCursorAtPoint:(CGPoint)point {
    struct rowcol newPos = [self rowcolFromPoint:point];
    int rowDiff = newPos.row - self.floatingCursor.row;
    int colDiff = newPos.col - self.floatingCursor.col;
    for (int i = 0; i < abs(rowDiff); i++)
        [self sendCursorKey:rowDiff > 0 ? 'A' : 'B' modifiers:0];
    for (int i = 0; i < abs(colDiff); i++)
        [self sendCursorKey:colDiff > 0 ? 'C' : 'D' modifiers:0];
    self.floatingCursor = newPos;
}

- (void)endFloatingCursor {
    self.floatingCursor = (struct rowcol) {};
}

#pragma mark Keyboard Traits

- (UITextSmartDashesType)smartDashesType {
    return UITextSmartDashesTypeNo;
}
- (UITextSmartQuotesType)smartQuotesType {
    return UITextSmartQuotesTypeNo;
}
- (UITextSmartInsertDeleteType)smartInsertDeleteType {
    return UITextSmartInsertDeleteTypeNo;
}
- (UITextAutocapitalizationType)autocapitalizationType {
    return UITextAutocapitalizationTypeNone;
}
- (UITextAutocorrectionType)autocorrectionType {
    return UITextAutocorrectionTypeNo;
}
// Apparently required on iOS 15+: https://stackoverflow.com/a/72359764
- (UITextSpellCheckingType)spellCheckingType {
    return UITextSpellCheckingTypeNo;
}

#pragma mark Hardware Keyboard

- (void)handleKeyCommand:(UIKeyCommand *)command {
    NSString *key = command.input;
    // Shift-Tab: back tab, as xterm sends it (claude's next mode, a
    // completion menu's previous entry)
    if ([key isEqualToString:@"\t"] && command.modifierFlags == UIKeyModifierShift) {
        [self insertSequence:@"\x1b[Z"];
        return;
    }
    if ([self.terminal.ghostty sendSpecialKey:key modifiers:command.modifierFlags])
        return;
    if (command.modifierFlags == 0) {
        if ([key isEqualToString:@"`"] && UserPreferences.shared.backtickMapEscape)
            key = UIKeyInputEscape;
        if ([key isEqualToString:UIKeyInputEscape])
            key = @"\x1b";
        [self insertText:key];
    } else if (command.modifierFlags & UIKeyModifierShift) {
        [self insertText:[key uppercaseString]];
    } else if (command.modifierFlags & UIKeyModifierAlternate) {
        [self insertText:[@"\x1b" stringByAppendingString:key]];
    } else if (command.modifierFlags & UIKeyModifierAlphaShift) {
        [self handleCapsLockWithCommand:command];
    } else if (command.modifierFlags & UIKeyModifierControl || command.modifierFlags & UIKeyModifierAlphaShift) {
        if (key.length == 0)
            return;
        [self insertControlChar:[key characterAtIndex:0]];
    }
}

// The keys that have a control character (controlCharacter)
static const char *controlKeys = "abcdefghijklmnopqrstuvwxyz@^26-/[]\\ ";
static const char *metaKeys = "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./";

- (NSArray<UIKeyCommand *> *)keyCommands {
    if (_keyCommands != nil)
        return _keyCommands;
    _keyCommands = [NSMutableArray new];
    [self addKeys:controlKeys withModifiers:UIKeyModifierControl];
    for (NSString *specialKey in @[UIKeyInputEscape, @"\t"]) {
        [self addKey:specialKey withModifiers:0];
    }
    [self addKey:@"\t" withModifiers:UIKeyModifierShift];
    // Navigation and function keys, with every Shift/Alt/Ctrl combination, so that
    // (UIKeyInputDelete is deliberately absent: it matches Backspace, which must keep going through deleteBackward.)
    // e.g. Ctrl+Arrow reaches the terminal as \e[1;5C instead of being eaten by iPadOS.
    NSArray<NSString *> *navKeys = @[UIKeyInputUpArrow, UIKeyInputDownArrow, UIKeyInputLeftArrow, UIKeyInputRightArrow,
                                     UIKeyInputHome, UIKeyInputEnd, UIKeyInputPageUp, UIKeyInputPageDown,
                                     UIKeyInputF1, UIKeyInputF2, UIKeyInputF3, UIKeyInputF4, UIKeyInputF5, UIKeyInputF6,
                                     UIKeyInputF7, UIKeyInputF8, UIKeyInputF9, UIKeyInputF10, UIKeyInputF11, UIKeyInputF12];
    UIKeyModifierFlags modifierCombos[] = {
        0,
        UIKeyModifierShift,
        UIKeyModifierAlternate,
        UIKeyModifierControl,
        UIKeyModifierShift | UIKeyModifierAlternate,
        UIKeyModifierShift | UIKeyModifierControl,
        UIKeyModifierAlternate | UIKeyModifierControl,
        UIKeyModifierShift | UIKeyModifierAlternate | UIKeyModifierControl,
    };
    for (NSString *navKey in navKeys) {
        for (size_t i = 0; i < sizeof(modifierCombos) / sizeof(modifierCombos[0]); i++) {
            [self addKey:navKey withModifiers:modifierCombos[i]];
        }
    }
    if (UserPreferences.shared.optionMapping == OptionMapEsc) {
        [self addKeys:metaKeys withModifiers:UIKeyModifierAlternate];
        // ESC CR, as Terminal.app's Option as Meta sends it: Claude Code's
        // newline that does not send
        [self addKey:@"\r" withModifiers:UIKeyModifierAlternate];
    }
    if (UserPreferences.shared.backtickMapEscape) {
        [self addKey:@"`" withModifiers:0];
    }
    return _keyCommands;
}

- (void)addKeys:(const char *)keys withModifiers:(UIKeyModifierFlags)modifiers {
    for (size_t i = 0; keys[i] != '\0'; i++) {
        [self addKey:[NSString stringWithFormat:@"%c", keys[i]] withModifiers:modifiers];
    }
}

- (void)addKey:(NSString *)key withModifiers:(UIKeyModifierFlags)modifiers {
    UIKeyCommand *command = [UIKeyCommand keyCommandWithInput:key
                                                modifierFlags:modifiers
                                                       action:@selector(handleKeyCommand:)];
    command.wantsPriorityOverSystemBehavior = YES;
    [_keyCommands addObject:command];
}

- (void)keyCommandTriggered:(UIKeyCommand *)sender {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self handleKeyCommand:sender];
    });
}

- (void)handleCapsLockWithCommand:(UIKeyCommand *)command {
    CapsLockMapping target = UserPreferences.shared.capsLockMapping;
    NSString *newInput = command.input ? command.input : @"";
    UIKeyModifierFlags flags = command.modifierFlags;
    flags ^= UIKeyModifierAlphaShift;
    if(target == CapsLockMapEscape) {
        newInput = UIKeyInputEscape;
    } else if(target == CapsLockMapControl) {
        if([newInput length] == 0) {
            return;
        }
        flags |= UIKeyModifierControl;
    } else {
        return;
    }

    UIKeyCommand *newCommand = [UIKeyCommand keyCommandWithInput:newInput
                                                   modifierFlags:flags
                                                          action:@selector(keyCommandTriggered:)];
    [self handleKeyCommand:newCommand];
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    UIKey *key = presses.anyObject.key;
    if (UserPreferences.shared.overrideControlSpace &&
        key.keyCode == UIKeyboardHIDUsageKeyboardSpacebar &&
        key.modifierFlags & UIKeyModifierControl) {
        return [self insertControlChar:' '];
    }
    return [super pressesBegan:presses withEvent:event];
}

#pragma mark UITextInput stubs

#if 0
#define LogStub() NSLog(@"%s", __func__)
#else
#define LogStub()
#endif

- (NSWritingDirection)baseWritingDirectionForPosition:(nonnull UITextPosition *)position inDirection:(UITextStorageDirection)direction { LogStub(); return NSWritingDirectionLeftToRight; }
- (void)setBaseWritingDirection:(NSWritingDirection)writingDirection forRange:(nonnull UITextRange *)range { LogStub(); }
- (UITextPosition *)beginningOfDocument { LogStub(); return nil; }
- (CGRect)caretRectForPosition:(nonnull UITextPosition *)position { return [self cursorRectInView]; }
- (nullable UITextRange *)characterRangeAtPoint:(CGPoint)point { LogStub(); return nil; }
- (nullable UITextRange *)characterRangeByExtendingPosition:(nonnull UITextPosition *)position inDirection:(UITextLayoutDirection)direction { LogStub(); return nil; }
- (nullable UITextPosition *)closestPositionToPoint:(CGPoint)point { LogStub(); return nil; }
- (nullable UITextPosition *)closestPositionToPoint:(CGPoint)point withinRange:(nonnull UITextRange *)range { LogStub(); return nil; }
- (NSComparisonResult)comparePosition:(nonnull UITextPosition *)position toPosition:(nonnull UITextPosition *)other { LogStub(); return NSOrderedSame; }
- (UITextPosition *)endOfDocument { LogStub(); return nil; }
- (CGRect)firstRectForRange:(nonnull UITextRange *)range { return [self cursorRectInView]; }
- (NSDictionary<NSAttributedStringKey,id> *)markedTextStyle { LogStub(); return nil; }
- (void)setMarkedTextStyle:(NSDictionary<NSAttributedStringKey,id> *)markedTextStyle { LogStub(); }
- (NSInteger)offsetFromPosition:(nonnull UITextPosition *)from toPosition:(nonnull UITextPosition *)toPosition { LogStub(); return 0; }
- (nullable UITextPosition *)positionFromPosition:(nonnull UITextPosition *)position inDirection:(UITextLayoutDirection)direction offset:(NSInteger)offset { LogStub(); return nil; }
- (nullable UITextPosition *)positionFromPosition:(nonnull UITextPosition *)position offset:(NSInteger)offset { LogStub(); return nil; }
- (nullable UITextPosition *)positionWithinRange:(nonnull UITextRange *)range farthestInDirection:(UITextLayoutDirection)direction { LogStub(); return nil; }
- (void)replaceRange:(nonnull UITextRange *)range withText:(nonnull NSString *)text { LogStub(); }
- (void)setSelectedTextRange:(UITextRange *)selectedTextRange { LogStub(); }
- (nonnull NSArray<UITextSelectionRect *> *)selectionRectsForRange:(nonnull UITextRange *)range { LogStub(); return @[]; }
- (nullable UITextRange *)textRangeFromPosition:(nonnull UITextPosition *)fromPosition toPosition:(nonnull UITextPosition *)toPosition { LogStub(); return nil; }

// conforming to UITextInput makes this view default to being an accessibility element, which blocks selecting anything in it
- (BOOL)isAccessibilityElement { return NO; }

@end
