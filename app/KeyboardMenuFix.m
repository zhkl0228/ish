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

void KeyboardMenuFixInstall(void) {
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
