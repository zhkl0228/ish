//
//  FlickPadView.h
//  iSH
//

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Letters and symbols to type with the system's keyboard put away (the
// column's letter pad: TerminalViewController's padKey). Fifteen keys, three
// across, each doing one thing tapped and up to four more flicked left, up,
// right or down, a touched key's choices shown round it until the finger lets
// go, which does the one marked.
//
// The letters' page is the iPhone's own 12-key English layout, its Japanese
// keyboard's ABC mode, as azooKey's FlickEnglishCustard has it (MIT,
// https://github.com/azooKey/azooKey): @#/&_, abc, def / ghi, jkl, mno /
// pqrs, tuv, wxyz / shift, '"(), .,?!. The digits' page is after its
// FlickNumberSymbolsCustard, a phone's digits, with the ASCII a terminal
// takes where it has Japanese symbols: every printable ASCII character is on
// one of the two pages. Under them both, the page's switch, space and
// backspace.
//
// What a terminal wants besides, flicked (2026-12-01): shift up, ctrl for the
// next key; space left and right, the cursor, up tab, down shift-tab;
// backspace left Ctrl-W (a word back), up Ctrl-U (the line). Backspace and
// the cursor's flicks, held, repeat.
@interface FlickPadView : UIView

// What it types: text (upper case with shift on), a key's control character
// (with ctrl on, Ctrl-W, Ctrl-U), a character taken back, the cursor moved
// ('C' right, 'D' left, as an arrow's sequence ends), a sequence as it is
// (shift-tab)
@property (copy, nullable) void (^insertText)(NSString *text);
@property (copy, nullable) void (^insertControl)(unichar key);
@property (copy, nullable) void (^deleteBackward)(void);
@property (copy, nullable) void (^moveCursor)(char direction);
@property (copy, nullable) void (^insertSequence)(NSString *sequence);
// Where a touched key's choices show, round the key: a view over the pad's
// glass, which clips what goes past its edges
@property (weak, nullable) UIView *overlayView;
// The keys' names, and their fill, of the terminal theme's foreground
@property (nonatomic) UIColor *foregroundColor;

// Keys of 52 by 44 points, 4 apart and 4 from its edges: 172 by 244
@property (class, readonly) CGSize preferredSize;
// Letters, lower case, shift and ctrl off, no key touched: as it is opened
- (void)reset;

@end

NS_ASSUME_NONNULL_END
