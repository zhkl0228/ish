// Exercise the real import, backup flags and reset against a temporary container.
#import "app/Roots.h"
#import "app/RootBackup.h"
#import "app/AppGroup.h"
#include "tools/fakefs.h"
#include <sqlite3.h>
#include <assert.h>

NSURL *ContainerURL(void) {
    return [NSURL fileURLWithPath:NSFileManager.defaultManager.currentDirectoryPath isDirectory:YES];
}

@interface TestRoots : Roots
@end
@implementation TestRoots
- (NSString *)defaultRoot { return @"default"; }
- (NSURL *)applicationSupportURL { return [ContainerURL() URLByAppendingPathComponent:@"Application Support"]; }
@end

static BOOL excluded(NSURL *url) {
    NSNumber *flag;
    [url removeAllCachedResourceValues];
    assert([url getResourceValue:&flag forKey:NSURLIsExcludedFromBackupKey error:nil]);
    return flag.boolValue;
}

static NSString *readFile(NSString *path) {
    return [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
}

static void checkHomes(void) {
    assert([readFile(@"roots/default/data/root/.cache/file") isEqual:@"personal\n"]);
    assert([readFile(@"roots/default/data/home/user/file") isEqual:@"user\n"]);
    sqlite3 *db;
    assert(sqlite3_open_v2("roots/default/meta.db", &db, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK);
    sqlite3_stmt *query;
    assert(sqlite3_prepare_v2(db, "select stat from stats join paths using(inode) "
        "where path = cast('/root/link' as blob) and inode = "
        "(select inode from paths where path = cast('/root/.cache/file' as blob))", -1, &query, NULL) == SQLITE_OK);
    assert(sqlite3_step(query) == SQLITE_ROW);
    assert((*(const uint32_t *)sqlite3_column_blob(query, 0) & 0777) == 0600);
    sqlite3_finalize(query);
    sqlite3_close(db);
}

int main(void) {
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        assert([fm createDirectoryAtPath:@"roots" withIntermediateDirectories:NO attributes:nil error:nil]);
        struct fakefsify_error error;
        assert(fakefs_import("old.tar.gz", "roots/default", &error, (struct progress){}));
        assert(fakefs_import("old.tar.gz", "roots/imported", &error, (struct progress){}));
        assert([@"old" writeToFile:@"roots/default/root-version" atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        // An earlier installation used Application Support instead of the app group.
        assert([fm createDirectoryAtPath:@"Application Support" withIntermediateDirectories:NO attributes:nil error:nil]);
        assert([fm copyItemAtPath:@"roots" toPath:@"Application Support/roots" error:nil]);
        NSURL *storage = [ContainerURL() URLByAppendingPathComponent:@"File Provider Storage" isDirectory:YES];
        NSString *copy = @"File Provider Storage/default/123/root";
        assert([fm createDirectoryAtPath:copy withIntermediateDirectories:YES attributes:nil error:nil]);
        NSString *saved = [copy stringByAppendingPathComponent:@"file"];
        assert([@"copy" writeToFile:saved atomically:YES encoding:NSUTF8StringEncoding error:nil]);

        TestRoots *roots = [TestRoots new];
        assert(excluded(storage));
        // Simulate saving from Files. The parent exclusion must stay behind.
        assert([fm copyItemAtPath:copy toPath:@"saved-home" error:nil]);
        assert(!excluded([NSURL fileURLWithPath:@"saved-home"]));
        assert(!excluded([NSURL fileURLWithPath:@"saved-home/file"]));
        assert([storage setResourceValue:@NO forKey:NSURLIsExcludedFromBackupKey error:nil]);
        assert(!excluded(storage));
        [roots refreshBackupExclusions];
        assert(excluded(storage));
        assert([readFile(saved) isEqual:@"copy"]);

        // Reuse the same URL after Files recreates its storage without the app.
        assert([fm moveItemAtPath:storage.path toPath:@"old-copies" error:nil]);
        assert([fm createDirectoryAtPath:copy withIntermediateDirectories:YES attributes:nil error:nil]);
        assert(!excluded([NSURL fileURLWithPath:storage.path]));
        assert(ExcludeProviderCopies(storage));
        assert(excluded(storage));

        NSURL *inactive = [roots.applicationSupportURL URLByAppendingPathComponent:@"roots/default"];
        assert(excluded([inactive URLByAppendingPathComponent:@"data/opt"]));
        assert(!excluded([inactive URLByAppendingPathComponent:@"data/root"]));
        assert(!excluded([inactive URLByAppendingPathComponent:@"data/home"]));
        assert(!excluded([inactive URLByAppendingPathComponent:@"meta.db"]));
        assert(!excluded([roots.applicationSupportURL URLByAppendingPathComponent:@"roots/imported/data/opt"]));
        // A restored inactive root must keep its recovery signal until activated.
        NSURL *inactiveLocal = [inactive URLByAppendingPathComponent:kLocalSystem];
        assert([fm removeItemAtURL:inactiveLocal error:nil]);
        assert(!roots.recoveryError);
        NSURL *root = [roots rootUrl:@"default"];
        NSURL *data = [root URLByAppendingPathComponent:@"data"];
        assert(!excluded([root URLByAppendingPathComponent:@"meta.db"]));
        assert(!excluded([[roots rootUrl:@"imported"] URLByAppendingPathComponent:@"data/opt"]));
        assert([fm fileExistsAtPath:@"roots/default/data/opt/package"]);
        assert([fm createDirectoryAtPath:@"roots/default/data/extra" withIntermediateDirectories:NO attributes:nil error:nil]);
        [roots refreshBackupExclusions];

        // Simulate a backup that omitted exactly the excluded top-level items.
        for (NSURL *entry in [fm contentsOfDirectoryAtURL:data includingPropertiesForKeys:nil options:0 error:nil]) {
            BOOL home = [@[@"root", @"home"] containsObject:entry.lastPathComponent];
            assert(excluded(entry) == !home);
            if (!home)
                assert([fm removeItemAtURL:entry error:nil]);
        }
        NSURL *local = [root URLByAppendingPathComponent:kLocalSystem];
        assert(excluded(local));
        assert(!excluded([root URLByAppendingPathComponent:kHomeBackup]));
        assert(!IsHomeBackup([fm contentsOfDirectoryAtPath:root.path error:nil]));
        assert([fm removeItemAtURL:local error:nil]);
        assert(IsHomeBackup([fm contentsOfDirectoryAtPath:root.path error:nil]));
        assert(SystemWasOmitted([fm contentsOfDirectoryAtPath:data.path error:nil]));
        // A missing database must not be recreated or the homes discarded.
        assert([fm moveItemAtPath:@"roots/default/meta.db" toPath:@"saved.db" error:nil]);
        roots = [TestRoots new];
        assert(roots.recoveryError);
        assert(![fm fileExistsAtPath:@"roots/default/meta.db"]);
        assert([fm moveItemAtPath:@"saved.db" toPath:@"roots/default/meta.db" error:nil]);
        checkHomes();

        // An untracked home must not disappear with the old system.
        assert([fm copyItemAtPath:@"roots/default/meta.db" toPath:@"saved.db" error:nil]);
        sqlite3 *db;
        assert(sqlite3_open("roots/default/meta.db", &db) == SQLITE_OK);
        assert(sqlite3_exec(db, "delete from paths where path=cast('/home' as blob)", NULL, NULL, NULL) == SQLITE_OK);
        sqlite3_close(db);
        roots = [TestRoots new];
        assert(roots.recoveryError);
        checkHomes();
        assert([fm removeItemAtPath:@"roots/default/meta.db" error:nil]);
        assert([fm moveItemAtPath:@"saved.db" toPath:@"roots/default/meta.db" error:nil]);

        // Simulate termination halfway through moving the two homes.
        if ([fm fileExistsAtPath:@"replacements/default"])
            assert([fm removeItemAtPath:@"replacements/default" error:nil]);
        assert([fm createDirectoryAtPath:@"replacements/default/data" withIntermediateDirectories:YES attributes:nil error:nil]);
        NSArray *homes = @[@"root", @"home"];
        assert([homes writeToURL:[root URLByAppendingPathComponent:kPendingReset] error:nil]);
        assert([fm moveItemAtPath:@"roots/default/data/root" toPath:@"replacements/default/data/root" error:nil]);
        roots = [TestRoots new];
        assert(!roots.recoveryError);
        checkHomes();
        assert([readFile(@"roots/default/data/bin/system") isEqual:@"new\n"]);
        assert(![fm fileExistsAtPath:@"roots/default/data/opt/package"]);
        assert([fm fileExistsAtPath:@"roots/imported/data/opt/package"]);
        assert(![fm fileExistsAtPath:@"replacements/default"]);
        assert(excluded([data URLByAppendingPathComponent:@"usr"]));
        assert(!roots.defaultRootIsOutdated);
        assert([@"local" writeToFile:@"roots/default/data/bin/system" atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        roots = [TestRoots new];
        assert(!roots.recoveryError);
        assert([readFile(@"roots/default/data/bin/system") isEqual:@"local"]);
        checkHomes();
        NSError *resetError = nil;
        assert([roots resetDefaultRoot:&resetError]);
        assert([readFile(@"roots/default/data/bin/system") isEqual:@"new\n"]);
        assert(excluded([data URLByAppendingPathComponent:@"bin"]));
        checkHomes();
        assert(IsHomeBackup([fm contentsOfDirectoryAtPath:inactive.path error:nil]));
        assert([readFile(@"Application Support/roots/default/data/bin/system") isEqual:@"old\n"]);
        assert([readFile(@"Application Support/roots/default/data/root/.cache/file") isEqual:@"personal\n"]);
        puts("Root backup tests passed");
    }
}
