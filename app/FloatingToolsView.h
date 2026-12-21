#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// The handle and its scrollable tools share the terminal's safe area. Touches
// anywhere outside those two controls pass through to the terminal.
@interface FloatingToolsView : UIView
- (instancetype)initWithPanelWidth:(CGFloat)width;
@property (readonly) UIStackView *contentStack;
@property (nonatomic, getter=isExpanded) BOOL expanded;
@property (readonly) BOOL onLeft;
// Space occupied by the meters in the upper right of the terminal.
@property (nonatomic) CGSize meterSize;
@property (nonatomic, copy) void (^didToggle)(void);
@property (nonatomic, copy) void (^didMoveTools)(void);
@end

NS_ASSUME_NONNULL_END
