// Shared with the file provider, which can open the database before the app.
#import <Foundation/Foundation.h>

static NSString *const kHomeBackup = @"home-backup";
static NSString *const kLocalSystem = @"local-system";
static NSString *const kPendingReset = @"pending-reset";

// Check both markers and the actual system. Backup exclusions are advisory:
// some system directories may have survived, or the whole system may be intact.
static inline BOOL IsHomeBackup(NSArray<NSString *> *files) {
    return [files containsObject:kHomeBackup] && ![files containsObject:kLocalSystem];
}

static inline BOOL SystemWasOmitted(NSArray<NSString *> *entries) {
    return ![entries containsObject:@"bin"] || ![entries containsObject:@"usr"] || ![entries containsObject:@"etc"];
}
