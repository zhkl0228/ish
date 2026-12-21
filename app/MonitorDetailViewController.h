//
//  MonitorDetailViewController.h
//  iSH
//
//  Live CPU, memory, JIT and thermal readings in a floating panel on
//  the right of the terminal. With the keyboard down the panel also
//  lists the busiest processes and lets the user end them.
//

#import <UIKit/UIKit.h>
#import "MonitorSampler.h"

NS_ASSUME_NONNULL_BEGIN

@interface MonitorDetailViewController : UIViewController

- (instancetype)initWithSampler:(MonitorSampler *)sampler;
- (void)showInViewController:(UIViewController *)parent;

// The on-screen keyboard up (the terminal's view controller says so as it
// moves): the CPUs and the memory only, the JIT and the heat left out, as the
// column has them then, where the panel has limited height
@property (nonatomic) BOOL keyboardUp;

@end

NS_ASSUME_NONNULL_END
