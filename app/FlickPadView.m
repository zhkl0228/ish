//
//  FlickPadView.m
//  iSH
//

#import "FlickPadView.h"

static const CGFloat kKeyWidth = 52;
static const CGFloat kKeyHeight = 44;
static const CGFloat kKeyGap = 4;
static const NSInteger kColumns = 3;
static const NSInteger kRows = 5;
// How far the finger goes from where it touched for a flick: less is the tap
static const CGFloat kFlickDistance = 18;
// A choice that repeats (backspace, the arrows), held this long, repeats this
// often, as the system keyboard's backspace does
static const NSTimeInterval kRepeatDelay = 0.4;
static const NSTimeInterval kRepeatInterval = 1.0 / 12;

// The ways a finger flicks, in the order a key's flicks are given; none is
// the tap
typedef NS_ENUM(NSInteger, FlickWay) {
    FlickWayNone = -1,
    FlickWayLeft,
    FlickWayUp,
    FlickWayRight,
    FlickWayDown,
};

// Shift: off; on for the next letter; locked on (shift tapped twice)
typedef NS_ENUM(NSInteger, FlickShift) {
    FlickShiftOff,
    FlickShiftOnce,
    FlickShiftLocked,
};

// What a key does tapped, or flicked one way
typedef NS_ENUM(NSInteger, FlickDo) {
    // its text: upper case with shift on, its control character with ctrl
    FlickDoText,
    // a character back
    FlickDoDelete,
    // its text's control character: Ctrl-W (a word back), Ctrl-U (the line)
    FlickDoControl,
    // the cursor left or right
    FlickDoLeft,
    FlickDoRight,
    // shift-tab
    FlickDoBacktab,
    FlickDoShift,
    // ctrl on (or off again) for the next key that types
    FlickDoCtrl,
    // the other page
    FlickDoPage,
};

// A choice of a key's: what it does, with what text, what its choice shows
// (its text, where nil) and what VoiceOver calls it
@interface FlickChoice : NSObject
@property FlickDo what;
@property (nullable) NSString *text;
@property (nullable) NSString *shown;
@property (nullable) NSString *name;
@end
@implementation FlickChoice
@end

static FlickChoice *Choice(FlickDo what, NSString *_Nullable text, NSString *_Nullable shown, NSString *_Nullable name) {
    FlickChoice *choice = [FlickChoice new];
    choice.what = what;
    choice.text = text;
    choice.shown = shown;
    choice.name = name;
    return choice;
}

// A key: its name on it, or its symbol's image; small under them, what it
// is flicked to where its name does not say (hint); its tap, and its flicks
// left, up, right and down (NSNull for none)
@interface FlickKeySpec : NSObject
@property (nullable) NSString *label;
@property (nullable) NSString *symbol;
@property (nullable) NSString *hint;
@property FlickChoice *tap;
@property NSArray *flicks;
// The key's name in upper case with shift on
@property BOOL letters;
// The page's switch: its name by the page shown
@property BOOL page;
@end
@implementation FlickKeySpec
@end

// A key of text: the first of chars tapped, the rest flicked left, up, right
// and down, each one character
static FlickKeySpec *TextKey(NSString *label, NSString *chars, BOOL letters) {
    FlickKeySpec *key = [FlickKeySpec new];
    key.label = label;
    key.letters = letters;
    NSMutableArray *choices = [NSMutableArray array];
    for (NSUInteger i = 0; i < chars.length; i++)
        [choices addObject:Choice(FlickDoText, [chars substringWithRange:NSMakeRange(i, 1)], nil, nil)];
    key.tap = choices.firstObject;
    [choices removeObjectAtIndex:0];
    key.flicks = choices;
    return key;
}

// A digit, its flicks small under it
static FlickKeySpec *DigitKey(NSString *chars) {
    FlickKeySpec *key = TextKey([chars substringToIndex:1], chars, NO);
    key.hint = [chars substringFromIndex:1];
    return key;
}

static FlickKeySpec *ShiftKey(void) {
    FlickKeySpec *key = [FlickKeySpec new];
    key.hint = @"⌃";
    key.tap = Choice(FlickDoShift, nil, @"⇧", nil);
    key.flicks = @[NSNull.null,
                   Choice(FlickDoCtrl, nil, @"⌃", NSLocalizedString(@"Control", @"The letter pad's shift key flicked up: ctrl for the next key, read aloud"))];
    return key;
}

static FlickKeySpec *PageKey(void) {
    FlickKeySpec *key = [FlickKeySpec new];
    key.page = YES;
    key.tap = Choice(FlickDoPage, nil, nil, nil);
    key.flicks = @[];
    return key;
}

// Space; flicked left and right the cursor, up tab, down shift-tab (an AI
// agent's next mode)
static FlickKeySpec *SpaceKey(void) {
    FlickKeySpec *key = [FlickKeySpec new];
    key.symbol = @"space";
    key.hint = @"← ⇥ →";
    key.tap = Choice(FlickDoText, @" ", @"␣", nil);
    key.flicks = @[Choice(FlickDoLeft, nil, @"←", NSLocalizedString(@"Cursor Left", @"The letter pad's space key flicked left, read aloud")),
                   Choice(FlickDoText, @"\t", @"⇥", NSLocalizedString(@"Tab", @"The column's tab key, read aloud")),
                   Choice(FlickDoRight, nil, @"→", NSLocalizedString(@"Cursor Right", @"The letter pad's space key flicked right, read aloud")),
                   Choice(FlickDoBacktab, nil, @"⇧⇥", NSLocalizedString(@"Shift-Tab", @"The letter pad's space key flicked down, read aloud"))];
    return key;
}

static FlickKeySpec *DeleteKey(void) {
    FlickKeySpec *key = [FlickKeySpec new];
    key.symbol = @"delete.left";
    key.hint = @"⌃W ⌃U";
    key.tap = Choice(FlickDoDelete, nil, @"⌫", nil);
    key.flicks = @[Choice(FlickDoControl, @"w", @"⌃W", NSLocalizedString(@"Delete Word", @"The letter pad's backspace key flicked left (Ctrl-W), read aloud")),
                   Choice(FlickDoControl, @"u", @"⌃U", NSLocalizedString(@"Clear Line", @"The letter pad's backspace key flicked up (Ctrl-U), read aloud"))];
    return key;
}

// azooKey's FlickEnglishCustard, its columns of text keys and its a/A
static NSArray<FlickKeySpec *> *LetterPage(void) {
    return @[
        TextKey(@"@#/&_", @"@#/&_", NO),
        TextKey(@"abc", @"abc", YES),
        TextKey(@"def", @"def", YES),
        TextKey(@"ghi", @"ghi", YES),
        TextKey(@"jkl", @"jkl", YES),
        TextKey(@"mno", @"mno", YES),
        TextKey(@"pqrs", @"pqrs", YES),
        TextKey(@"tuv", @"tuv", YES),
        TextKey(@"wxyz", @"wxyz", YES),
        ShiftKey(),
        TextKey(@"'\"()", @"'\"()", NO),
        TextKey(@".,?!", @".,?!", NO),
        PageKey(),
        SpaceKey(),
        DeleteKey(),
    ];
}

// azooKey's FlickNumberSymbolsCustard, its ¥ € ° ○ ・ × ÷ 「 」 〒 々 〆 〜 …
// ☆ ♪ → given up for the ASCII the letters' page has not: $ % * + - : ; < =
// > [ \ ] ^ ` { | } ~
static NSArray<FlickKeySpec *> *DigitPage(void) {
    return @[
        DigitKey(@"1~`|"),
        DigitKey(@"2${}"),
        DigitKey(@"3%^#"),
        DigitKey(@"4*@&"),
        DigitKey(@"5+-="),
        DigitKey(@"6<=>"),
        DigitKey(@"7[]:"),
        DigitKey(@"8;'\""),
        DigitKey(@"9^|\\"),
        TextKey(@"()[]", @"()[]", NO),
        DigitKey(@"0~_"),
        TextKey(@".,-/", @".,-/", NO),
        PageKey(),
        SpaceKey(),
        DeleteKey(),
    ];
}

@interface FlickPadView ()
@property (readonly) FlickShift shift;
@property (readonly) BOOL control;
@property (readonly) BOOL digits;
- (void)perform:(FlickChoice *)choice;
// What a choice shows: its text, upper case with shift on
- (NSString *)shownChoice:(FlickChoice *)choice;
@end

// A key on the pad: its name (or its symbol's image) and small under it its
// hint, on a fill of the theme's foreground, more of it pressed, or for
// shift while shift or ctrl is on
@interface FlickKeyView : UIView
@property (nonatomic) FlickKeySpec *spec;
@property (weak) FlickPadView *pad;
@property UILabel *name;
@property UILabel *hint;
@property UIImageView *icon;
@property (nonatomic) BOOL pressed;
@property (nonatomic) UIColor *foregroundColor;
@end

@implementation FlickKeyView

- (instancetype)initWithFrame:(CGRect)frame {
    if (self = [super initWithFrame:frame]) {
        self.layer.cornerRadius = 8;
        self.userInteractionEnabled = NO;
        self.isAccessibilityElement = YES;
        self.name = [UILabel new];
        self.name.textAlignment = NSTextAlignmentCenter;
        self.name.adjustsFontSizeToFitWidth = YES;
        self.name.minimumScaleFactor = 0.6;
        [self addSubview:self.name];
        self.hint = [UILabel new];
        self.hint.textAlignment = NSTextAlignmentCenter;
        self.hint.font = [UIFont monospacedSystemFontOfSize:9 weight:UIFontWeightRegular];
        self.hint.adjustsFontSizeToFitWidth = YES;
        self.hint.minimumScaleFactor = 0.7;
        [self addSubview:self.hint];
        self.icon = [UIImageView new];
        self.icon.contentMode = UIViewContentModeCenter;
        self.icon.preferredSymbolConfiguration = [UIImageSymbolConfiguration configurationWithPointSize:17
                                                                                                weight:UIImageSymbolWeightMedium];
        [self addSubview:self.icon];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.bounds;
    if (self.hint.text.length > 0) {
        CGRect top = CGRectMake(2, 3, bounds.size.width - 4, bounds.size.height * 0.6);
        self.name.frame = top;
        self.icon.frame = top;
        self.hint.frame = CGRectMake(2, bounds.size.height * 0.6, bounds.size.width - 4, bounds.size.height * 0.3);
    } else {
        self.name.frame = CGRectInset(bounds, 3, 0);
        self.icon.frame = bounds;
        self.hint.frame = CGRectZero;
    }
}

- (NSString *)nameOnIt {
    FlickKeySpec *spec = self.spec;
    if (spec.page)
        return self.pad.digits ? @"abc" : @"123";
    return spec.letters && self.pad.shift != FlickShiftOff ? spec.label.uppercaseString : spec.label;
}

- (nullable NSString *)symbolOnIt {
    if (self.spec.tap.what == FlickDoShift) {
        FlickShift shift = self.pad.shift;
        return shift == FlickShiftLocked ? @"capslock.fill" : shift == FlickShiftOnce ? @"shift.fill" : @"shift";
    }
    return self.spec.symbol;
}

// Its name, image and hint as the pad's shift, ctrl and page are; what
// VoiceOver says of it and does with it
- (void)refresh {
    FlickKeySpec *spec = self.spec;
    NSString *label = [self nameOnIt], *symbol = [self symbolOnIt];
    self.name.text = label;
    self.name.font = [UIFont systemFontOfSize:label.length > 3 ? 15 : 17 weight:UIFontWeightMedium];
    self.hint.text = spec.hint;
    self.icon.image = symbol != nil ? [UIImage systemImageNamed:symbol] : nil;
    [self applyColors];
    [self setNeedsLayout];

    // A key named by what it types tapped, or what it is; its flicks its
    // actions
    self.accessibilityTraits = UIAccessibilityTraitKeyboardKey;
    self.accessibilityValue = nil;
    switch (spec.tap.what) {
        case FlickDoText:
            self.accessibilityLabel = [spec.tap.text isEqualToString:@" "]
                ? NSLocalizedString(@"Space", @"The letter pad's space key, read aloud") : label;
            break;
        case FlickDoDelete:
            self.accessibilityLabel = NSLocalizedString(@"Delete", @"The letter pad's backspace key, read aloud");
            break;
        case FlickDoShift:
            self.accessibilityLabel = NSLocalizedString(@"Shift", @"The letter pad's shift key, read aloud");
            if (self.pad.shift == FlickShiftLocked)
                self.accessibilityValue = NSLocalizedString(@"Caps Lock", @"The letter pad's shift key locked on, read aloud");
            if (self.pad.shift != FlickShiftOff)
                self.accessibilityTraits |= UIAccessibilityTraitSelected;
            break;
        case FlickDoPage:
            self.accessibilityLabel = self.pad.digits ? NSLocalizedString(@"Letters", @"The letter pad's key back to its letters, read aloud")
                                                      : NSLocalizedString(@"Digits", @"The letter pad's key to its digits, read aloud");
            break;
        default:
            break;
    }
    NSMutableArray<UIAccessibilityCustomAction *> *actions = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    for (FlickChoice *choice in spec.flicks) {
        if (![choice isKindOfClass:FlickChoice.class])
            continue;
        NSString *name = choice.name != nil ? choice.name : [self.pad shownChoice:choice];
        [actions addObject:[[UIAccessibilityCustomAction alloc] initWithName:name actionHandler:^BOOL(UIAccessibilityCustomAction *_) {
            [weakSelf.pad perform:choice];
            return YES;
        }]];
    }
    self.accessibilityCustomActions = actions;
}

- (BOOL)accessibilityActivate {
    [self.pad perform:self.spec.tap];
    return YES;
}

- (void)setSpec:(FlickKeySpec *)spec {
    _spec = spec;
    [self refresh];
}

- (void)setPressed:(BOOL)pressed {
    _pressed = pressed;
    [self applyColors];
}

- (void)setForegroundColor:(UIColor *)foregroundColor {
    _foregroundColor = foregroundColor;
    [self applyColors];
}

- (void)applyColors {
    UIColor *foreground = self.foregroundColor != nil ? self.foregroundColor : UIColor.labelColor;
    // Shift or ctrl on, as pressed: the system keyboard's shift is filled
    // while on. Ctrl's mark, its hint, then as bright as the key's name.
    BOOL shiftKey = self.spec.tap.what == FlickDoShift;
    BOOL on = shiftKey && (self.pad.shift != FlickShiftOff || self.pad.control);
    self.backgroundColor = [foreground colorWithAlphaComponent:self.pressed || on ? 0.28 : 0.1];
    self.name.textColor = foreground;
    self.hint.textColor = shiftKey && self.pad.control ? foreground : [foreground colorWithAlphaComponent:0.6];
    self.icon.tintColor = foreground;
}

@end

@implementation FlickPadView {
    NSArray<FlickKeyView *> *_keys;
    // When shift was last turned on: tapped again soon after, it locks
    NSTimeInterval _shiftOnAt;
    // The touch on a key, the one the pad follows; another touch lets it go
    // (done), as a thumb comes down while the other leaves its key
    UITouch *_touch;
    FlickKeyView *_touched;
    CGPoint _touchedAt;
    FlickWay _way;
    // The choice held repeated since it was chosen: letting go does it no more
    BOOL _repeated;
    NSTimer *_repeat;
    // The touched key's choices round it (showChoices)
    UIView *_choices;
    UIImpactFeedbackGenerator *_tap;
    UISelectionFeedbackGenerator *_tick;
}

+ (CGSize)preferredSize {
    return CGSizeMake(kColumns * kKeyWidth + (kColumns + 1) * kKeyGap, kRows * kKeyHeight + (kRows + 1) * kKeyGap);
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (self = [super initWithFrame:frame]) {
        self.multipleTouchEnabled = YES;
        _tap = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        _tick = [UISelectionFeedbackGenerator new];
        NSMutableArray<FlickKeyView *> *keys = [NSMutableArray array];
        for (NSInteger i = 0; i < kColumns * kRows; i++) {
            FlickKeyView *key = [FlickKeyView new];
            key.pad = self;
            [self addSubview:key];
            [keys addObject:key];
        }
        _keys = keys;
        [self showPage];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize size = self.bounds.size;
    CGFloat width = (size.width - (kColumns + 1) * kKeyGap) / kColumns;
    CGFloat height = (size.height - (kRows + 1) * kKeyGap) / kRows;
    [_keys enumerateObjectsUsingBlock:^(FlickKeyView *key, NSUInteger i, BOOL *_) {
        NSInteger column = i % kColumns, row = i / kColumns;
        key.frame = CGRectMake(kKeyGap + column * (width + kKeyGap), kKeyGap + row * (height + kKeyGap), width, height);
    }];
}

- (void)setForegroundColor:(UIColor *)foregroundColor {
    _foregroundColor = foregroundColor;
    for (FlickKeyView *key in _keys)
        key.foregroundColor = foregroundColor;
}

- (void)reset {
    [self letGo:NO];
    _digits = NO;
    _shift = FlickShiftOff;
    _control = NO;
    [self showPage];
}

- (void)showPage {
    NSArray<FlickKeySpec *> *page = _digits ? DigitPage() : LetterPage();
    [_keys enumerateObjectsUsingBlock:^(FlickKeyView *key, NSUInteger i, BOOL *_) {
        key.spec = page[i];
    }];
}

- (void)refreshKeys {
    for (FlickKeyView *key in _keys)
        [key refresh];
}

#pragma mark Typing

- (NSString *)shownChoice:(FlickChoice *)choice {
    if (choice.shown != nil)
        return choice.shown;
    return _shift != FlickShiftOff ? choice.text.uppercaseString : choice.text;
}

- (void)perform:(FlickChoice *)choice {
    switch (choice.what) {
        case FlickDoText: {
            NSString *text = _shift != FlickShiftOff ? choice.text.uppercaseString : choice.text;
            if (_control) {
                _control = NO;
                if (self.insertControl != nil)
                    self.insertControl([text characterAtIndex:0]);
            } else if (self.insertText != nil) {
                self.insertText(text);
            }
            // Shift on for one letter is used up by it, not by a symbol
            BOOL letter = [choice.text rangeOfCharacterFromSet:NSCharacterSet.lowercaseLetterCharacterSet].location != NSNotFound;
            if (letter && _shift == FlickShiftOnce)
                _shift = FlickShiftOff;
            [self refreshKeys];
            break;
        }
        case FlickDoDelete:
            if (self.deleteBackward != nil)
                self.deleteBackward();
            break;
        case FlickDoControl:
            if (self.insertControl != nil)
                self.insertControl([choice.text characterAtIndex:0]);
            break;
        case FlickDoLeft:
            if (self.moveCursor != nil)
                self.moveCursor('D');
            break;
        case FlickDoRight:
            if (self.moveCursor != nil)
                self.moveCursor('C');
            break;
        case FlickDoBacktab:
            if (self.insertSequence != nil)
                self.insertSequence(@"\x1b[Z");
            break;
        case FlickDoShift: {
            // Off, on for a letter, off again; tapped twice quickly, locked
            NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            if (_shift == FlickShiftOnce && now - _shiftOnAt < 0.35) {
                _shift = FlickShiftLocked;
            } else if (_shift == FlickShiftOff) {
                _shift = FlickShiftOnce;
                _shiftOnAt = now;
            } else {
                _shift = FlickShiftOff;
            }
            [self refreshKeys];
            break;
        }
        case FlickDoCtrl:
            _control = !_control;
            [self refreshKeys];
            break;
        case FlickDoPage:
            _digits = !_digits;
            [self showPage];
            break;
    }
}

// The touched key's choice the way it is flicked: nil, a way it has nothing
- (nullable FlickChoice *)chosen {
    FlickKeySpec *spec = _touched.spec;
    if (_way == FlickWayNone)
        return spec.tap;
    id choice = (NSUInteger) _way < spec.flicks.count ? spec.flicks[_way] : nil;
    return [choice isKindOfClass:FlickChoice.class] ? choice : nil;
}

// Held on a choice that repeats, it is done after a moment, then again and
// again until the finger lets go or flicks another way
- (void)armRepeat {
    [_repeat invalidate];
    _repeat = nil;
    _repeated = NO;
    FlickChoice *choice = [self chosen];
    FlickDo what = choice.what;
    if (choice == nil || (what != FlickDoDelete && what != FlickDoLeft && what != FlickDoRight))
        return;
    __weak typeof(self) weakSelf = self;
    _repeat = [NSTimer scheduledTimerWithTimeInterval:kRepeatDelay repeats:NO block:^(NSTimer *_) {
        typeof(self) strongSelf = weakSelf;
        if (strongSelf == nil)
            return;
        strongSelf->_repeated = YES;
        [strongSelf perform:choice];
        strongSelf->_repeat = [NSTimer scheduledTimerWithTimeInterval:kRepeatInterval repeats:YES block:^(NSTimer *_) {
            [weakSelf perform:choice];
        }];
    }];
}

#pragma mark Touches

// The key a point is on, or in the gap beside: the nearest
- (nullable FlickKeyView *)keyAt:(CGPoint)point {
    FlickKeyView *nearest = nil;
    CGFloat best = CGFLOAT_MAX;
    for (FlickKeyView *key in _keys) {
        CGRect frame = key.frame;
        CGFloat dx = MAX(MAX(CGRectGetMinX(frame) - point.x, point.x - CGRectGetMaxX(frame)), 0);
        CGFloat dy = MAX(MAX(CGRectGetMinY(frame) - point.y, point.y - CGRectGetMaxY(frame)), 0);
        CGFloat distance = dx * dx + dy * dy;
        if (distance < best) {
            best = distance;
            nearest = key;
        }
    }
    return best <= kKeyGap * kKeyGap ? nearest : nil;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *touch in touches) {
        if (_touch != nil)
            [self letGo:YES];
        CGPoint at = [touch locationInView:self];
        FlickKeyView *key = [self keyAt:at];
        if (key == nil)
            continue;
        _touch = touch;
        _touched = key;
        _touchedAt = at;
        _way = FlickWayNone;
        key.pressed = YES;
        [_tap impactOccurred];
        [_tick prepare];
        [self showChoices];
        [self armRepeat];
    }
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_touch == nil || ![touches containsObject:_touch] || _touched.spec.flicks.count == 0)
        return;
    CGPoint at = [_touch locationInView:self];
    CGFloat dx = at.x - _touchedAt.x, dy = at.y - _touchedAt.y;
    FlickWay way = FlickWayNone;
    if (hypot(dx, dy) >= kFlickDistance) {
        if (fabs(dx) > fabs(dy))
            way = dx < 0 ? FlickWayLeft : FlickWayRight;
        else
            way = dy < 0 ? FlickWayUp : FlickWayDown;
    }
    if (way == _way)
        return;
    _way = way;
    [_tick selectionChanged];
    [self showChoices];
    [self armRepeat];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_touch != nil && [touches containsObject:_touch])
        [self letGo:YES];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_touch != nil && [touches containsObject:_touch])
        [self letGo:NO];
}

// The touched key let go of: its choice the way it was flicked done, unless
// held it was done already (repeated), or the touch was cancelled
- (void)letGo:(BOOL)done {
    [_repeat invalidate];
    _repeat = nil;
    [_choices removeFromSuperview];
    _choices = nil;
    FlickKeyView *key = _touched;
    FlickChoice *choice = [self chosen];
    _touch = nil;
    _touched = nil;
    if (key == nil)
        return;
    key.pressed = NO;
    if (done && !_repeated && choice != nil)
        [self perform:choice];
}

// Round the touched key, as the system's flick keyboards show them: its tap
// on it, and each way it is flicked that way, the one letting go does
// marked (none, a way it has nothing). None for a key without flicks.
- (void)showChoices {
    [_choices removeFromSuperview];
    _choices = nil;
    FlickKeySpec *spec = _touched.spec;
    if (spec.flicks.count == 0)
        return;
    UIView *overlay = self.overlayView != nil ? self.overlayView : self;
    CGRect key = [overlay convertRect:_touched.bounds fromView:_touched];
    UIView *choices = [[UIView alloc] initWithFrame:overlay.bounds];
    choices.userInteractionEnabled = NO;
    CGFloat dx = key.size.width + 2, dy = key.size.height + 2;
    CGPoint offsets[] = {{0, 0}, {-dx, 0}, {0, -dy}, {dx, 0}, {0, dy}};
    for (NSInteger i = 0; i < 5; i++) {
        FlickWay way = (FlickWay) (i - 1);
        id choice = way == FlickWayNone ? spec.tap : (NSUInteger) way < spec.flicks.count ? spec.flicks[way] : nil;
        if (![choice isKindOfClass:FlickChoice.class])
            continue;
        BOOL chosen = way == _way;
        UILabel *cell = [[UILabel alloc] initWithFrame:CGRectOffset(key, offsets[i].x, offsets[i].y)];
        cell.text = [self shownChoice:choice];
        cell.textAlignment = NSTextAlignmentCenter;
        cell.font = [UIFont systemFontOfSize:cell.text.length > 1 ? 17 : 22 weight:UIFontWeightMedium];
        cell.textColor = chosen ? UIColor.whiteColor : UIColor.labelColor;
        cell.backgroundColor = chosen ? UIColor.systemBlueColor : UIColor.secondarySystemBackgroundColor;
        cell.layer.cornerRadius = 8;
        cell.layer.masksToBounds = YES;
        [choices addSubview:cell];
    }
    [overlay addSubview:choices];
    _choices = choices;
}

@end
