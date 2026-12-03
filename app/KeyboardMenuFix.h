//
//  KeyboardMenuFix.h
//  iSH
//
//  See KeyboardMenuFix.m: a UIKit crash the input switcher's menu has, shown
//  as a HUD after the keyboard it last popped up over is gone.
//

// Patches the menu, once, at launch. If UIKit's menu is not what it was
// written against, it says so in the kernel log and patches nothing.
void KeyboardMenuFixInstall(void);
