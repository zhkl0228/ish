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

// Some file operations reset this resource value. Read it back from disk
// after a change, without reusing the directory enumeration's cached value.
static inline BOOL SetBackupExclusion(NSURL *url, BOOL exclude, NSError **error) {
    NSNumber *excluded;
    if (![url getResourceValue:&excluded forKey:NSURLIsExcludedFromBackupKey error:error])
        return NO;
    if (excluded && excluded.boolValue == exclude)
        return YES;
    if (![url setResourceValue:@(exclude) forKey:NSURLIsExcludedFromBackupKey error:error])
        return NO;
    [url removeCachedResourceValueForKey:NSURLIsExcludedFromBackupKey];
    if (![url getResourceValue:&excluded forKey:NSURLIsExcludedFromBackupKey error:error])
        return NO;
    if (excluded && excluded.boolValue == exclude)
        return YES;
    if (error) {
        NSString *message = [NSString stringWithFormat:@"Expected backup exclusion %d, read %@", exclude, excluded];
        *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileWriteUnknownError
                                 userInfo:@{NSURLErrorKey: url, NSLocalizedDescriptionKey: message}];
    }
    return NO;
}

// The provider materializes copies, including entire directories. Set the
// flag on their parent so it never travels back to the original on save.
static inline BOOL ExcludeProviderCopies(NSURL *storage) {
    NSError *error = nil;
    // The manager can reuse this URL even after Files recreated the directory.
    [storage removeAllCachedResourceValues];
    NSNumber *link = nil;
    if (![storage getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:&error] || link.boolValue ||
        !SetBackupExclusion(storage, YES, &error)) {
        NSLog(@"Cannot exclude File Provider copies at %@ (symlink %@): %@", storage.path, link, error);
        return NO;
    }
    return YES;
}
