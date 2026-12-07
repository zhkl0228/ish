//
//  KeyboardMenuFix.m
//  iSH
//
//  A crash in UIKit (iOS 27.2.1, 872, 2026-12-03 16:54, a hardware keyboard
//  just connected): EXC_BAD_ACCESS in objc_retain, from -[UIKeyboardMenuView
//  supplementalVisibleFramesInView:], from -[UIKeyboardMenuView show], from
//  -[UIKeyboardMenuView showAsHUDFromLocation:withInputView:touchBegan:], from
//  the input switcher's delayed timer (UIInputSwitcher
//  showSwitcherShouldAutoHide:): the language HUD a hardware keyboard shows.
//
//  The menu is one shared view (UIInputSwitcherView sharedInstance) for the
//  popup over the software keyboard's globe key and the hardware keyboard's
//  HUD. showAsPopupForKey:inLayout: keeps the keyboard's layout and that key
//  in properties that do not retain them (_layout, _referenceKey: their
//  setters store and nothing more), and nothing clears them: not hide, not
//  the HUD. Once that keyboard's layout is freed, the two point at freed
//  objects; the HUD then shown asks for the key's frame (layout,
//  referenceKey, viewForKey:), and retaining them crashes.
//
//  Read from the iOS 27.2 simulator's UIKitCore (24B91016s); the phone's
//  is 24B91034. The simulator does not crash: its UIKeyboardMenuView has
//  no supplementalVisibleFramesInView: at run time, though the code is in
//  its UIKitCore, so nothing reads the two there.
//
//  The fix: the menu shown as a HUD while not up (no window) is over no key
//  of any keyboard, as it is when no popup came before, so the two are
//  cleared first. Up, it is a popup over a keyboard still there (it moves to
//  the HUD from there, deactivating the key in that layout): kept.
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "KeyboardMenuFix.h"
#include "debug.h"

// What the patch was written against: the method's types (a CGPoint, the
// input view, the touch's time) and the two properties' ivars
static const char *const kShowSelector = "showAsHUDFromLocation:withInputView:touchBegan:";
static const char *const kShowTypes = "v48@0:8{CGPoint=dd}16@32d40";
static const char *const kLayoutIvarTypes = "@\"UIKeyboardLayoutStar\"";
static const char *const kKeyIvarTypes = "@\"UIKBTree\"";

typedef void (*ShowAsHUDFunction)(id, SEL, CGPoint, UIView *, double);
static ShowAsHUDFunction originalShowAsHUD;
static ptrdiff_t layoutOffset;
static ptrdiff_t keyOffset;

static void ShowAsHUD(UIView *menu, SEL cmd, CGPoint location, UIView *inputView, double touchBegan) {
    if (menu.window == nil) {
        // Read and cleared as the raw pointers they are: loaded as objects,
        // ARC would retain what may be freed
        void **layout = (void **) ((char *) (__bridge void *) menu + layoutOffset);
        void **key = (void **) ((char *) (__bridge void *) menu + keyOffset);
        if (*layout != NULL || *key != NULL) {
            printk("keyboard menu: shown as a HUD, its last popup's layout %p and key %p cleared\n", *layout, *key);
            *layout = NULL;
            *key = NULL;
        }
    }
    originalShowAsHUD(menu, cmd, location, inputView, touchBegan);
}

// On iOS 27.2.1 (build 888), removing a keyboard in Settings left index 3
// in the two-row Caps Lock HUD after its item list shrank to three. UIKit
// rebuilds the items in shouldShow, but selects the input mode after show
// has already asked the table for the titles at the cached indices.
@protocol ISHFastSwitchMenu
- (BOOL)shouldShow;
- (BOOL)showingCapsLockSwitcher;
- (void)setShowingCapsLockSwitcher:(BOOL)showing;
- (NSString *)defaultInputMode;
- (NSUInteger)defaultSelectedIndex;
- (NSInteger)indexForSelectedFastSwitchMode;
- (NSInteger)indexForUnselectedFastSwitchMode;
- (UITableView *)table;
- (void)highlightRow:(NSUInteger)row;
- (NSInteger)_indexOfFastSwitchToggleModeForIdentifier:(NSString *)identifier;
- (void)setIndexForSelectedFastSwitchMode:(NSInteger)index;
- (void)setIndexForUnselectedFastSwitchMode:(NSInteger)index;
@end

static BOOL (*originalShouldShow)(id, SEL);
static void (*originalHighlightRow)(id, SEL, NSUInteger);
static Ivar switcherItems;

static NSUInteger SwitcherItemCount(id menu) {
    NSArray *items = object_getIvar(menu, switcherItems);
    return items.count;
}

static BOOL SwitcherShouldShow(id<ISHFastSwitchMenu> menu, SEL cmd) {
    BOOL show = originalShouldShow(menu, cmd);
    if (show && [menu showingCapsLockSwitcher]) {
        // At this point the item list is current and the table has not reloaded.
        NSUInteger count = SwitcherItemCount(menu);
        NSUInteger selected = [menu defaultSelectedIndex];
        NSInteger alternate = [menu _indexOfFastSwitchToggleModeForIdentifier:[menu defaultInputMode]];
        if (selected < count && (NSUInteger)alternate < count && selected != (NSUInteger)alternate) {
            [menu setIndexForSelectedFastSwitchMode:(NSInteger)selected];
            [menu setIndexForUnselectedFastSwitchMode:alternate];
        } else {
            // UIKit's identifier lookup returns the item count for a missing mode.
            // Present its full keyboard list for this invocation.
            [menu setShowingCapsLockSwitcher:NO];
        }
    }
    return show;
}

static void SwitcherHighlightRow(id<ISHFastSwitchMenu> menu, SEL cmd, NSUInteger row) {
    NSUInteger count = SwitcherItemCount(menu);
    if ([menu showingCapsLockSwitcher] &&
        ((NSUInteger)[menu indexForSelectedFastSwitchMode] >= count ||
         (NSUInteger)[menu indexForUnselectedFastSwitchMode] >= count)) {
        // selectRowForInputMode: can write a new pair after show. Change the
        // table's data source back to the full list before it reloads a section.
        [menu setShowingCapsLockSwitcher:NO];
        [[menu table] reloadData];
    }
    if (row < count)
        originalHighlightRow(menu, cmd, row);
}

static void InstallFastSwitchFix(void) {
    Class menuClass = NSClassFromString(@"UIInputSwitcherView");
    switcherItems = class_getInstanceVariable(menuClass, "m_inputSwitcherItems");
    if (switcherItems == NULL || strcmp(ivar_getTypeEncoding(switcherItems), "@\"NSArray\"") != 0) {
        printk("keyboard menu: fast switch fix skipped, unexpected m_inputSwitcherItems type\n");
        return;
    }

    unsigned count;
    struct objc_method_description *methods = protocol_copyMethodDescriptionList(@protocol(ISHFastSwitchMenu), YES, YES, &count);
    for (unsigned i = 0; i < count; i++) {
        Method method = class_getInstanceMethod(menuClass, methods[i].name);
        if (method == NULL || strcmp(method_getTypeEncoding(method), methods[i].types) != 0) {
            printk("keyboard menu: fast switch fix skipped, unexpected signature for %s\n", sel_getName(methods[i].name));
            free(methods);
            return;
        }
    }
    free(methods);
    SEL selector = @selector(shouldShow);
    Method method = class_getInstanceMethod(menuClass, selector);
    originalShouldShow = (BOOL (*)(id, SEL))method_getImplementation(method);
    class_replaceMethod(menuClass, selector, (IMP)SwitcherShouldShow, method_getTypeEncoding(method));

    // highlightRow: is inherited. Override it only on the input switcher.
    selector = @selector(highlightRow:);
    method = class_getInstanceMethod(menuClass, selector);
    originalHighlightRow = (void (*)(id, SEL, NSUInteger))method_getImplementation(method);
    class_replaceMethod(menuClass, selector, (IMP)SwitcherHighlightRow, method_getTypeEncoding(method));
}

void KeyboardMenuFixInstall(void) {
    InstallFastSwitchFix();

    Class menuClass = NSClassFromString(@"UIKeyboardMenuView");
    Method show = class_getInstanceMethod(menuClass, sel_registerName(kShowSelector));
    Ivar layout = class_getInstanceVariable(menuClass, "_layout");
    Ivar key = class_getInstanceVariable(menuClass, "_referenceKey");
    const char *showTypes = show != NULL ? method_getTypeEncoding(show) : "(none)";
    const char *layoutTypes = layout != NULL ? ivar_getTypeEncoding(layout) : "(none)";
    const char *keyTypes = key != NULL ? ivar_getTypeEncoding(key) : "(none)";
    if (strcmp(showTypes, kShowTypes) != 0 || strcmp(layoutTypes, kLayoutIvarTypes) != 0 || strcmp(keyTypes, kKeyIvarTypes) != 0) {
        printk("keyboard menu: not patched, UIKit's differs (iOS %s): class %s, -%s %s (patched for %s), _layout %s (%s), _referenceKey %s (%s)\n",
               UIDevice.currentDevice.systemVersion.UTF8String, menuClass != nil ? "found" : "not found",
               kShowSelector, showTypes, kShowTypes, layoutTypes, kLayoutIvarTypes, keyTypes, kKeyIvarTypes);
        return;
    }
    layoutOffset = ivar_getOffset(layout);
    keyOffset = ivar_getOffset(key);
    originalShowAsHUD = (ShowAsHUDFunction) method_setImplementation(show, (IMP) ShowAsHUD);
}
