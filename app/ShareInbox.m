//
//  ShareInbox.m
//  iSH
//

#import <UIKit/UIKit.h>
#import "ShareInbox.h"
#import "AppGroup.h"
#include "debug.h"

// The staging folders of every app group the app is signed with, by group,
// set as it starts. The extension leaves what is shared in its first
// group's, which need not be the app's first (ContainerURL()): 2026-11-28, a
// signer gave the app two, group.app.ish.iSH.arm64.<team> and the same with
// .<team> once more, and the extension said "Saved to ~/Documents/inbox",
// and the app, which looked in its first group's only, found nothing there.
static NSDictionary<NSString *, NSURL *> *stagings;

static NSDictionary<NSString *, NSURL *> *Stagings(void) {
    NSMutableDictionary<NSString *, NSURL *> *found = [NSMutableDictionary new];
    for (NSString *group in CurrentAppGroups()) {
        NSURL *container = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
        if (container == nil) {
            printk("share inbox: no container for the app group %s\n", group.UTF8String);
            continue;
        }
        found[group] = [container URLByAppendingPathComponent:SHARE_INBOX_STAGING isDirectory:YES];
    }
    return found;
}

// What the extension left in a group's staging folder, moved into
// Documents/inbox
static void MoveStagedFrom(NSString *group, NSURL *staging) {
    NSFileManager *files = NSFileManager.defaultManager;
    NSError *error;
    NSArray<NSURL *> *items = [files contentsOfDirectoryAtURL:staging includingPropertiesForKeys:nil
                                                      options:NSDirectoryEnumerationSkipsHiddenFiles error:&error];
    // The extension makes the folder as it first saves something
    if (items == nil && [error.domain isEqualToString:NSCocoaErrorDomain] && error.code == NSFileReadNoSuchFileError)
        return;
    if (items == nil) {
        printk("share inbox: %s not read: %s\n", staging.path.UTF8String, error.description.UTF8String);
        return;
    }
    if (items.count == 0)
        return;
    NSURL *documents = [files URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *inbox = [documents URLByAppendingPathComponent:@"inbox" isDirectory:YES];
    if (![files createDirectoryAtURL:inbox withIntermediateDirectories:YES attributes:nil error:&error]) {
        printk("share inbox: %s not made: %s\n", inbox.path.UTF8String, error.description.UTF8String);
        return;
    }
    for (NSURL *item in items) {
        NSURL *to = ShareInboxFreeURL(inbox, item.lastPathComponent);
        if ([files moveItemAtURL:item toURL:to error:&error])
            printk("share inbox: %s moved in, from the app group %s\n", to.lastPathComponent.UTF8String,
                   group.UTF8String);
        else
            printk("share inbox: %s not moved to %s: %s\n", item.path.UTF8String, to.path.UTF8String,
                   error.description.UTF8String);
    }
}

// The main thread's: what the extension left, in any group's, moved in
static void MoveStaged(void) {
    [stagings enumerateKeysAndObjectsUsingBlock:^(NSString *group, NSURL *staging, BOOL *_) {
        MoveStagedFrom(group, staging);
    }];
}

static void Notified(CFNotificationCenterRef center, void *observer, CFNotificationName name,
                     const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        MoveStaged();
    });
}

void ShareInboxStart(void) {
    stagings = Stagings();
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, Notified,
                                    CFSTR(SHARE_INBOX_NOTIFIED), NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *_) {
        MoveStaged();
    }];
    MoveStaged();
}
