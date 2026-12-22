#import "FloatingToolsView.h"

@interface FloatingToolsView () <UIScrollViewDelegate>
@end

static NSString *const kPositionKey = @"FloatingTerminalToolsPosition";
static NSString *const kOpensWithPadKey = @"FloatingTerminalToolsOpensWithPad";
static const CGFloat kHandleSize = 44;

@implementation FloatingToolsView {
    UIButton *_handle;
    UIScrollView *_panel;
    CGFloat _panelWidth;
    CGFloat _heightFraction;
    BOOL _dockedLeft;
    BOOL _dragging;
    CGPoint _dragOrigin;
    CGPoint _dragCenter;
}

- (instancetype)initWithPanelWidth:(CGFloat)width {
    if ((self = [super initWithFrame:CGRectZero])) {
        _panelWidth = width;
        NSDictionary *position = [NSUserDefaults.standardUserDefaults dictionaryForKey:kPositionKey];
        _dockedLeft = [position[@"left"] boolValue];
        _heightFraction = position ? [position[@"height"] doubleValue] : 0.5;

        _panel = [UIScrollView new];
        _panel.hidden = YES;
        _panel.delegate = self;
        _panel.showsVerticalScrollIndicator = NO;
        _panel.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        [self addSubview:_panel];
        _contentStack = [UIStackView new];
        _contentStack.axis = UILayoutConstraintAxisVertical;
        _contentStack.spacing = 4;
        [_panel addSubview:_contentStack];

        _handle = [UIButton buttonWithType:UIButtonTypeSystem];
        UIButtonConfiguration *style = [UIButtonConfiguration tintedButtonConfiguration];
        style.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        style.background.backgroundInsets = NSDirectionalEdgeInsetsMake(6, 6, 6, 6);
        style.baseForegroundColor = UIColor.labelColor;
        style.baseBackgroundColor = UIColor.secondarySystemBackgroundColor;
        _handle.configuration = style;
        NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:kOpensWithPadKey];
        _opensWithPad = saved == nil || saved.boolValue;
        [self updateHandleImage];
        _handle.accessibilityHint = NSLocalizedString(@"Drag to move to either edge.", @"Floating terminal tools handle");
        _handle.accessibilityValue = NSLocalizedString(@"Collapsed", @"Floating terminal tools");
        [_handle addTarget:self action:@selector(toggleTools) forControlEvents:UIControlEventPrimaryActionTriggered];
        [_handle addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
        [self addSubview:_handle];
    }
    return self;
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}

- (void)updateHandleImage {
    UIButtonConfiguration *style = _handle.configuration;
    style.image = [UIImage systemImageNamed:self.opensWithPad ? @"square.grid.3x3" : @"slider.horizontal.3"];
    _handle.configuration = style;
    _handle.accessibilityLabel = self.opensWithPad
        ? NSLocalizedString(@"Terminal Tools and Letter Pad", @"Floating terminal tools handle with the letter pad")
        : NSLocalizedString(@"Terminal Tools", @"Floating terminal tools handle");
}

- (void)setOpensWithPad:(BOOL)opensWithPad {
    _opensWithPad = opensWithPad;
    [NSUserDefaults.standardUserDefaults setBool:opensWithPad forKey:kOpensWithPadKey];
    [self updateHandleImage];
}

- (void)toggleTools {
    self.expanded = !self.expanded;
    if (self.didToggle)
        self.didToggle();
}

- (void)setExpanded:(BOOL)expanded {
    _expanded = expanded;
    _panel.hidden = !expanded;
    _handle.selected = expanded;
    _handle.accessibilityValue = expanded ? NSLocalizedString(@"Expanded", @"Floating terminal tools")
                                          : NSLocalizedString(@"Collapsed", @"Floating terminal tools");
    if (!expanded)
        [_panel setContentOffset:CGPointZero animated:NO];
    [self setNeedsLayout];
}

- (BOOL)onLeft {
    return _dragging ? _dragCenter.x < CGRectGetMidX(self.bounds) : _dockedLeft;
}

- (void)setMeterSize:(CGSize)meterSize {
    if (CGSizeEqualToSize(_meterSize, meterSize))
        return;
    _meterSize = meterSize;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = CGRectGetWidth(self.bounds), height = CGRectGetHeight(self.bounds);
    CGFloat travelX = MAX(0, width - kHandleSize), travelY = MAX(0, height - kHandleSize);
    CGFloat x = _dockedLeft ? 0 : travelX, y = _heightFraction * travelY;
    if (_dragging) {
        x = MAX(0, MIN(travelX, _dragCenter.x - kHandleSize / 2));
        y = MAX(0, MIN(travelY, _dragCenter.y - kHandleSize / 2));
    }
    // Keep the chosen height through drag and snap. Inset only the part of
    // the right edge occupied by the meters, leaving the rest available.
    if (_meterSize.width > 0 && y < _meterSize.height + 4)
        x = MIN(x, MAX(0, travelX - _meterSize.width - 4));
    _handle.frame = CGRectMake(x, y, kHandleSize, kHandleSize);
    if (!self.expanded)
        return;

    // The panel opens inward and shifts up as needed; the handle stays under
    // the finger even near the bottom. Short windows scroll the whole stack.
    CGFloat toolsHeight = [_contentStack systemLayoutSizeFittingSize:CGSizeMake(_panelWidth, 0)
                                withHorizontalFittingPriority:UILayoutPriorityRequired
                                      verticalFittingPriority:UILayoutPriorityFittingSizeLevel].height;
    CGFloat panelHeight = MIN(height, toolsHeight);
    CGFloat panelX = self.onLeft ? CGRectGetMaxX(_handle.frame) : x - _panelWidth;
    _panel.frame = CGRectMake(MAX(0, MIN(width - _panelWidth, panelX)), MIN(y, height - panelHeight),
                              _panelWidth, panelHeight);
    _contentStack.frame = (CGRect){CGPointZero, {_panelWidth, toolsHeight}};
    _panel.contentSize = _contentStack.bounds.size;
    if (self.didMoveTools)
        self.didMoveTools();
}

- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if (self.expanded && self.didMoveTools)
        self.didMoveTools();
}

- (void)drag:(UIPanGestureRecognizer *)pan {
    switch (pan.state) {
        case UIGestureRecognizerStateBegan:
            _dragOrigin = _handle.center;
            _dragging = YES;
            // fall through
        case UIGestureRecognizerStateChanged: {
            CGPoint delta = [pan translationInView:self];
            _dragCenter = CGPointMake(_dragOrigin.x + delta.x, _dragOrigin.y + delta.y);
            [self setNeedsLayout];
            break;
        }
        case UIGestureRecognizerStateEnded: {
            CGPoint delta = [pan translationInView:self];
            _dockedLeft = _dragOrigin.x + delta.x < CGRectGetMidX(self.bounds);
            CGFloat travel = CGRectGetHeight(self.bounds) - kHandleSize;
            if (travel > 0)
                _heightFraction = MAX(0, MIN(1, (_dragOrigin.y + delta.y - kHandleSize / 2) / travel));
            [NSUserDefaults.standardUserDefaults setObject:@{@"left": @(_dockedLeft), @"height": @(_heightFraction)}
                                                   forKey:kPositionKey];
            // fall through
        }
        case UIGestureRecognizerStateCancelled: {
            _dragging = NO;
            [self setNeedsLayout];
            [UIView animateWithDuration:UIAccessibilityIsReduceMotionEnabled() ? 0 : 0.18 animations:^{
                [self layoutIfNeeded];
            }];
            break;
        }
        default:
            break;
    }
}

@end
