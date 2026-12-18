//
//  Roots.m
//  iSH
//
//  Created by Theodore Dubois on 6/7/20.
//

#import <FileProvider/FileProvider.h>
#import "Roots.h"
#import "RootBackup.h"
#import "AppGroup.h"
#import "NSObject+SaneKVO.h"
#include "tools/fakefs.h"
#include <errno.h>
#include <stdio.h>

#if TARGET_OS_IOS
#include "debug.h"
#define BackupLog(...) printk("backup: " __VA_ARGS__)
#else
#define BackupLog(...) fprintf(stderr, "backup: " __VA_ARGS__)
#endif

static NSURL *RootsDir(void) {
    static NSURL *rootsDir;
    static dispatch_once_t token;
    dispatch_once(&token, ^{
        rootsDir = [ContainerURL() URLByAppendingPathComponent:@"roots"];
        NSFileManager *manager = [NSFileManager defaultManager];
        [manager createDirectoryAtURL:rootsDir
          withIntermediateDirectories:YES
                           attributes:@{}
                                error:nil];
    });
    return rootsDir;
}

static NSString *kDefaultRoot = @"Default Root";

// Files in a root's directory, next to data and meta.db: the version of the
// built-in filesystem the root was set up from, and the one the user chose to
// keep it over. Roots set up before these were kept have neither.
static NSString *kRootVersionFile = @"root-version";
static NSString *kKeptRootVersionFile = @"kept-root-version";

// The version of the built-in filesystem: the SHA-256 of root.tar.gz, which
// the Copy Root (or Download Root) build phase writes to root.version.
static NSString *BundledRootVersion(void) {
    static NSString *version;
    static dispatch_once_t token;
    dispatch_once(&token, ^{
        NSURL *url = [NSBundle.mainBundle URLForResource:@"root" withExtension:@"version"];
        if (url == nil) {
            NSLog(@"root.version is missing from the app bundle; not checking the default filesystem against the built-in one");
            return;
        }
        NSError *error = nil;
        NSString *contents = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:&error];
        if (contents == nil) {
            NSLog(@"Failed to read %@: %@; not checking the default filesystem against the built-in one", url.path, error);
            return;
        }
        version = [contents stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    });
    return version;
}

@interface Roots ()
@property NSMutableOrderedSet<NSString *> *roots;
@property BOOL updatingDomains;
@property BOOL domainsNeedUpdate;
@property BOOL wantsVersionFile;
@property NSError *recoveryError;
@end

@implementation Roots

- (instancetype)init {
    if (self = [super init]) {
        NSError *error = nil;
        NSArray<NSString *> *rootNames = [NSFileManager.defaultManager contentsOfDirectoryAtPath:RootsDir().path error:&error];
        NSAssert(error == nil, @"couldn't list roots: %@", error);
        self.roots = [rootNames mutableCopy];
        if (!self.roots.count) {
            // import default root
            NSError *error;
            if (![self importBundledRootNamed:@"default" error:&error]) {
                NSAssert(NO, @"failed to import default root, error %@", error);
            }
            _wantsVersionFile = YES;
        }
        if ((!self.defaultRoot || ![self.roots containsObject:self.defaultRoot]) && self.roots.count)
            self.defaultRoot = self.roots.firstObject;

        // Recover before either the kernel or Files can rebuild meta.db.
        for (NSString *name in self.roots) {
            NSError *recoveryError = nil;
            if (![self prepareRootNamed:name error:&recoveryError]) {
                NSLog(@"Failed to prepare filesystem %@: %@", name, recoveryError);
                if ([name isEqualToString:self.defaultRoot])
                    self.recoveryError = recoveryError;
            }
        }
        [self excludeProviderCopies];
        [self prepareInactiveRoots];
        [self observe:@[@"roots"] options:0 owner:self usingBlock:^(typeof(self) self) {
            if (self.defaultRoot == nil && self.roots.count)
                self.defaultRoot = self.roots[0];
            [self syncFileProviderDomains];
        }];
        [self syncFileProviderDomains];
    }
    return self;
}

- (NSString *)defaultRoot {
    return [NSUserDefaults.standardUserDefaults stringForKey:kDefaultRoot];
}
- (void)setDefaultRoot:(NSString *)defaultRoot {
    [NSUserDefaults.standardUserDefaults setObject:defaultRoot forKey:kDefaultRoot];
}

- (NSURL *)rootUrl:(NSString *)name {
    return [RootsDir() URLByAppendingPathComponent:name];
}

- (void)syncFileProviderDomains {
#if TARGET_OS_IOS
    if (self.updatingDomains) {
        self.domainsNeedUpdate = YES;
        return;
    }
    self.updatingDomains = YES;
    self.domainsNeedUpdate = NO;

    [NSFileProviderManager getDomainsWithCompletionHandler:^(NSArray<NSFileProviderDomain *> *domains, NSError *error) {
        void (^onError)(NSError *error) = ^(NSError *error) {
            if (error != nil)
                NSLog(@"error adjusting domains: %@", error);
        };
        onError(error);
        NSMutableOrderedSet<NSString *> *missingRoots = [self.roots mutableCopy];
        for (NSFileProviderDomain *domain in domains) {
            if ([missingRoots containsObject:domain.identifier]) {
                [missingRoots removeObject:domain.identifier];
            } else {
                [NSFileManager.defaultManager removeItemAtURL:
                 [NSFileProviderManager.defaultManager.documentStorageURL
                  URLByAppendingPathComponent:domain.pathRelativeToDocumentStorage]
                                                        error:nil];
                [NSFileProviderManager removeDomain:domain completionHandler:onError];
            }
        }
        for (NSString *rootId in missingRoots) {
            [NSFileProviderManager addDomain:[[NSFileProviderDomain alloc] initWithIdentifier:rootId
                                                                                  displayName:rootId
                                                                pathRelativeToDocumentStorage:rootId]
                           completionHandler:onError];
        }
        if (self.domainsNeedUpdate)
            [self syncFileProviderDomains];
        self.updatingDomains = NO;
    }];
#endif
}

- (BOOL)accessInstanceVariablesDirectly {
    return YES;
}

void root_progress_callback(void *cookie, double progress, const char *message, bool *should_cancel) {
    id <ProgressReporter> reporter = (__bridge id<ProgressReporter>) cookie;
    [reporter updateProgress:progress message:[NSString stringWithUTF8String:message]];
    if ([reporter shouldCancel])
        *should_cancel = true;
}

// The error a fakefs tool failed with, nil if it was cancelled
static NSError *_Nullable FakefsError(struct fakefsify_error *fs_err) {
    NSError *error = nil;
    if (fs_err->type != ERR_CANCELLED) {
        NSString *domain = fs_err->type == ERR_SQLITE ? @"SQLite" : NSPOSIXErrorDomain;
        error = [NSError errorWithDomain:domain
                                    code:fs_err->code
                                userInfo:@{NSLocalizedDescriptionKey:
                                               [NSString stringWithFormat:@"%s, line %d", fs_err->message, fs_err->line]}];
    }
    free(fs_err->message);
    return error;
}

// A root made from archive at destination, which must not exist
- (BOOL)importArchive:(NSURL *)archive toURL:(NSURL *)destination error:(NSError **)error progressReporter:(id<ProgressReporter> _Nullable)progress {
    struct fakefsify_error fs_err;
    if (!fakefs_import(archive.fileSystemRepresentation,
                       destination.fileSystemRepresentation,
                       &fs_err, (struct progress) {(__bridge void *) progress, root_progress_callback})) {
        *error = FakefsError(&fs_err);
        [NSFileManager.defaultManager removeItemAtURL:destination error:nil];
        return NO;
    }
    return YES;
}

- (BOOL)importRootFromArchive:(NSURL *)archive name:(NSString *)name error:(NSError **)error progressReporter:(id<ProgressReporter> _Nullable)progress {
    NSAssert(![self.roots containsObject:name], @"root already exists: %@", name);
    NSURL *destination = [self rootUrl:name];
    NSURL *tempDestination = [NSFileManager.defaultManager.temporaryDirectory
                              URLByAppendingPathComponent:[NSProcessInfo.processInfo globallyUniqueString]];
    if (tempDestination == nil)
        return NO;
    if (![self importArchive:archive toURL:tempDestination error:error progressReporter:progress])
        return NO;
    if (![NSFileManager.defaultManager moveItemAtURL:tempDestination toURL:destination error:error])
        return NO;

    void (^addRoot)(void) = ^{
        [[self mutableOrderedSetValueForKey:@"roots"] addObject:name];
    };
    if (!NSThread.isMainThread)
        dispatch_sync(dispatch_get_main_queue(), addRoot);
    else
        addRoot();
    return YES;
}

- (BOOL)importBundledRootNamed:(NSString *)name error:(NSError **)error {
    if (![self importRootFromArchive:[NSBundle.mainBundle URLForResource:@"root" withExtension:@"tar.gz"]
                                name:name
                               error:error
                    progressReporter:nil])
        return NO;
    NSString *version = BundledRootVersion();
    if (version == nil)
        return YES;
    return [version writeToURL:[[self rootUrl:name] URLByAppendingPathComponent:kRootVersionFile]
                    atomically:YES
                      encoding:NSUTF8StringEncoding
                         error:error];
}

// The contents of one of a root's version files, nil if it has none.
- (nullable NSString *)versionFile:(NSString *)file ofRoot:(NSString *)name {
    NSURL *url = [[self rootUrl:name] URLByAppendingPathComponent:file];
    NSString *contents = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil];
    return [contents stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

- (BOOL)defaultRootIsOutdated {
    NSString *bundled = BundledRootVersion();
    if (bundled == nil)
        return NO;
    NSString *name = self.defaultRoot;
    return ![bundled isEqualToString:[self versionFile:kRootVersionFile ofRoot:name]] &&
        ![bundled isEqualToString:[self versionFile:kKeptRootVersionFile ofRoot:name]];
}

- (void)keepOutdatedDefaultRoot {
    NSURL *url = [[self rootUrl:self.defaultRoot] URLByAppendingPathComponent:kKeptRootVersionFile];
    NSError *error = nil;
    if (![BundledRootVersion() writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:&error])
        NSLog(@"Failed to write %@: %@", url.path, error);
}

// Back up exactly the trees a reset carries over. Keep meta.db (including
// its WAL) beside data: it holds file types, ownership and permissions.
static const char *const kResetKeeps[] = {"/root", "/home", NULL};

static BOOL IsHome(NSString *name) {
    for (int i = 0; kResetKeeps[i]; i++)
        if ([name isEqualToString:@(kResetKeeps[i] + 1)])
            return YES;
    return NO;
}

static void ApplyBackupExclusions(NSURL *root) {
    NSFileManager *manager = NSFileManager.defaultManager;
    // Imported and unversioned roots cannot be recreated from the bundle.
    if (![manager fileExistsAtPath:[root URLByAppendingPathComponent:kRootVersionFile].path])
        return;
    NSError *error = nil;
    NSURL *data = [root URLByAppendingPathComponent:@"data"];
    NSArray<NSURL *> *entries = [manager contentsOfDirectoryAtURL:data
                                      includingPropertiesForKeys:@[NSURLIsExcludedFromBackupKey, NSURLIsSymbolicLinkKey]
                                                         options:0 error:&error];
    if (!entries) {
        NSLog(@"Cannot list %@ for backup: %@", data.path, error);
        return;
    }
    // A local marker outside the guest distinguishes a partial restore
    // from a running system where the user removed a system directory.
    NSURL *local = [root URLByAppendingPathComponent:kLocalSystem];
    if ((![manager fileExistsAtPath:local.path] && ![NSData.data writeToURL:local options:NSDataWritingAtomic error:&error]) ||
        !SetBackupExclusion(local, YES, &error)) {
        NSLog(@"Cannot mark the local filesystem at %@: %@", root.path, error);
        return;
    }
    // This second marker is backed up. No legacy or imported root has it.
    NSURL *marker = [root URLByAppendingPathComponent:kHomeBackup];
    if (![manager fileExistsAtPath:marker.path] && ![NSData.data writeToURL:marker options:NSDataWritingAtomic error:&error]) {
        NSLog(@"Cannot mark %@ for home backup: %@", root.path, error);
        return;
    }
    NSUInteger kept = 0, excluded = 0, failures = 0;
    for (NSURL *url in entries) {
        // Host symlinks can point outside the root (bind mounts).
        NSNumber *link;
        BOOL home = IsHome(url.lastPathComponent);
        if (![url getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:&error] ||
            (!link.boolValue && !SetBackupExclusion(url, !home, &error))) {
            failures++;
            BackupLog("Cannot set backup exclusion on %s: %s\n", url.path.UTF8String, error.description.UTF8String);
        } else if (!link.boolValue) {
            if (home)
                kept++;
            else
                excluded++;
        }
    }
    BackupLog("%s: %lu homes included, %lu system entries excluded, %lu errors\n",
              root.path.UTF8String, (unsigned long)kept, (unsigned long)excluded, (unsigned long)failures);
}

- (NSURL *)applicationSupportURL {
    return [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
}

- (void)excludeProviderCopies {
    // The documented documentStorageURL in the shared group. The extension
    // may have been stripped when signing an update, leaving its copies.
    NSURL *container = ContainerURL();
    if ([container.path isEqualToString:self.applicationSupportURL.path])
        return;
    NSURL *storage = [container URLByAppendingPathComponent:@"File Provider Storage" isDirectory:YES];
    if (![NSFileManager.defaultManager fileExistsAtPath:storage.path])
        return;
    BOOL excluded = ExcludeProviderCopies(storage);
    BackupLog("File Provider Storage exclusion %s\n", excluded ? "verified" : "failed");
}

// An earlier signing configuration without an app group may have kept
// independent roots in Application Support. Preserve their own homes and
// databases. Never mount, reset or finish an interrupted restore here.
- (void)prepareInactiveRoots {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *directory = [self.applicationSupportURL URLByAppendingPathComponent:@"roots"];
    if ([directory.path isEqualToString:RootsDir().path] || ![manager fileExistsAtPath:directory.path])
        return;
    NSError *error = nil;
    NSNumber *link;
    if (![directory getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:&error] || link.boolValue)
        return;
    NSArray<NSURL *> *roots = [manager contentsOfDirectoryAtURL:directory
                                     includingPropertiesForKeys:@[NSURLIsSymbolicLinkKey] options:0 error:&error];
    if (!roots)
        NSLog(@"Cannot list inactive roots at %@: %@", directory.path, error);
    for (NSURL *root in roots) {
        if (![root getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:&error] || link.boolValue)
            continue;
        NSArray *files = [manager contentsOfDirectoryAtPath:root.path error:nil];
        if (![files containsObject:kRootVersionFile] || ![files containsObject:@"meta.db"] ||
            [files containsObject:kPendingReset] || IsHomeBackup(files))
            continue;
        NSURL *data = [root URLByAppendingPathComponent:@"data"];
        if (![data getResourceValue:&link forKey:NSURLIsSymbolicLinkKey error:&error] || link.boolValue)
            continue;
        ApplyBackupExclusions(root);
    }
}

// A package or a user may have created or replaced a top-level directory
// since launch. Descendants inherit the directory's exclusion.
- (void)refreshBackupExclusions {
    [self excludeProviderCopies];
    if (!self.recoveryError && self.defaultRoot)
        ApplyBackupExclusions([self rootUrl:self.defaultRoot]);
}

static NSURL *ReplacementURL(NSString *name) {
    return [[ContainerURL() URLByAppendingPathComponent:@"replacements"] URLByAppendingPathComponent:name];
}

// Until the atomic swap, the old root still has its original database.
// Its journal lists only the homes that existed before the first move.
// Rollback is itself restartable, even if only one home made it across.
static BOOL RollBackHomes(NSURL *root, NSURL *fresh, NSError **error) {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *journal = [root URLByAppendingPathComponent:kPendingReset];
    NSArray *homes = [NSArray arrayWithContentsOfURL:journal error:error];
    if (!homes)
        return NO;
    NSURL *data = [root URLByAppendingPathComponent:@"data"];
    NSArray *entries = [manager contentsOfDirectoryAtPath:data.path error:error];
    if (!entries)
        return NO;
    for (int i = 0; kResetKeeps[i]; i++) {
        NSString *home = @(kResetKeeps[i] + 1);
        if (![homes containsObject:home] || [entries containsObject:home])
            continue;
        NSURL *source = [[fresh URLByAppendingPathComponent:@"data"] URLByAppendingPathComponent:home];
        if (![manager moveItemAtURL:source toURL:[data URLByAppendingPathComponent:home] error:error])
            return NO;
    }
    return [manager removeItemAtURL:journal error:error];
}

static BOOL CleanUpReplacement(NSURL *root, NSURL *fresh, NSArray *files, NSError **error) {
    NSFileManager *manager = NSFileManager.defaultManager;
    if ([files containsObject:kPendingReset] && !RollBackHomes(root, fresh, error))
        return NO;
    // Interrupted import, or the old root left after a successful swap.
    return ![manager fileExistsAtPath:fresh.path] || [manager removeItemAtURL:fresh error:error];
}

- (BOOL)prepareRootNamed:(NSString *)name error:(NSError **)error {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *root = [self rootUrl:name];
    NSArray *files = [manager contentsOfDirectoryAtPath:root.path error:error];
    if (!files || !CleanUpReplacement(root, ReplacementURL(name), files, error))
        return NO;
    if (IsHomeBackup(files)) {
        NSArray *entries = [manager contentsOfDirectoryAtPath:[root URLByAppendingPathComponent:@"data"].path error:error];
        if (!entries)
            return NO;
        if (SystemWasOmitted(entries))
            return [self resetRootNamed:name error:error];
    }
    ApplyBackupExclusions(root);
    return YES;
}

- (BOOL)resetDefaultRoot:(NSError **)error {
    NSString *name = self.defaultRoot;
    NSURL *root = [self rootUrl:name];
    NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:root.path error:error];
    if (!files || !CleanUpReplacement(root, ReplacementURL(name), files, error))
        return NO;
    return [self resetRootNamed:name error:error];
}

static BOOL CarryHomesAndSwap(NSURL *old, NSURL *fresh, NSArray *homes, NSError **error) {
    struct fakefsify_error fs_err;
    if (!fakefs_carry_over(old.fileSystemRepresentation, fresh.fileSystemRepresentation, kResetKeeps, &fs_err)) {
        *error = FakefsError(&fs_err);
        return NO;
    }
    // A home missing from meta.db is skipped by fakefs_carry_over.
    // Never discard an untracked directory along with the old system.
    NSURL *data = [old URLByAppendingPathComponent:@"data"];
    NSArray *remaining = [NSFileManager.defaultManager contentsOfDirectoryAtPath:data.path error:error];
    if (!remaining)
        return NO;
    if ([remaining firstObjectCommonWithArray:homes]) {
        *error = [NSError errorWithDomain:@"iSH" code:0 userInfo:@{
            NSLocalizedDescriptionKey: @"Cannot restore home directories with missing metadata."}];
        return NO;
    }
    if (renamex_np(old.fileSystemRepresentation, fresh.fileSystemRepresentation, RENAME_SWAP) < 0) {
        *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil];
        return NO;
    }
    return YES;
}

- (BOOL)resetRootNamed:(NSString *)name error:(NSError **)error {
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *old = [self rootUrl:name];
    NSURL *fresh = ReplacementURL(name);
    NSURL *journal = [old URLByAppendingPathComponent:kPendingReset];
    // SQLite ATTACH would otherwise create an empty database in the backup.
    if (![[old URLByAppendingPathComponent:@"meta.db"] checkResourceIsReachableAndReturnError:error])
        return NO;
    if (![manager createDirectoryAtURL:fresh.URLByDeletingLastPathComponent withIntermediateDirectories:YES
                            attributes:nil error:error])
        return NO;

    NSURL *bundled = [NSBundle.mainBundle URLForResource:@"root" withExtension:@"tar.gz"];
    if (![self importArchive:bundled toURL:fresh error:error progressReporter:nil])
        return NO;
    NSString *version = BundledRootVersion();
    if (version != nil && ![version writeToURL:[fresh URLByAppendingPathComponent:kRootVersionFile]
                                    atomically:YES encoding:NSUTF8StringEncoding error:error])
        return NO;

    NSURL *data = [old URLByAppendingPathComponent:@"data"];
    NSArray *entries = [manager contentsOfDirectoryAtPath:data.path error:error];
    if (!entries)
        return NO;
    NSMutableArray *homes = [NSMutableArray array];
    for (NSString *entry in entries)
        if (IsHome(entry))
            [homes addObject:entry];
    if (![homes writeToURL:journal error:error])
        return NO;

    if (!CarryHomesAndSwap(old, fresh, homes, error)) {
        NSError *rollbackError = nil;
        if (!RollBackHomes(old, fresh, &rollbackError))
            NSLog(@"Cannot put the home directories back in %@: %@", old.path, rollbackError);
        return NO;
    }
    // The journal went with the old root. The new one is complete.
    ApplyBackupExclusions(old);
    NSError *removeError = nil;
    if (![manager removeItemAtURL:fresh error:&removeError])
        NSLog(@"Cannot remove previous filesystem at %@: %@", fresh.path, removeError);
    return YES;
}

- (BOOL)exportRootNamed:(NSString *)name toArchive:(NSURL *)archive error:(NSError **)error progressReporter:(id<ProgressReporter> _Nullable)progress {
    NSAssert([self.roots containsObject:name], @"trying to export a root that doesn't exist: %@", name);
    struct fakefsify_error fs_err;
    if (!fakefs_export([self rootUrl:name].fileSystemRepresentation,
                       archive.fileSystemRepresentation,
                       &fs_err, (struct progress) {(__bridge void *) progress, root_progress_callback})) {
        *error = FakefsError(&fs_err);
        return NO;
    }
    return YES;
}

- (BOOL)destroyRootNamed:(NSString *)name error:(NSError **)error {
    if ([name isEqualToString:self.defaultRoot]) {
        *error = [NSError errorWithDomain:@"iSH" code:0 userInfo:@{NSLocalizedDescriptionKey: @"Cannot delete the default filesystem"}];
        return NO;
    }
    NSAssert([self.roots containsObject:name], @"root does not exist: %@", name);
    if (![NSFileManager.defaultManager removeItemAtURL:[self rootUrl:name] error:error])
        return NO;
    [[self mutableOrderedSetValueForKey:@"roots"] removeObject:name];
    return YES;
}

- (BOOL)renameRoot:(NSString *)name toName:(NSString *)newName error:(NSError **)error {
    if (name.length == 0) {
        *error = [NSError errorWithDomain:@"iSH" code:0 userInfo:@{NSLocalizedDescriptionKey: @"Filesystem name can't be empty"}];
        return NO;
    }
    if ([name containsString:@"/"]) {
        *error = [NSError errorWithDomain:@"iSH" code:0 userInfo:@{NSLocalizedDescriptionKey: @"Filesystem name can't contain /"}];
        return NO;
    }
    if ([name isEqualToString:@"."] || [name isEqualToString:@".."]) {
        *error = [NSError errorWithDomain:@"iSH" code:0 userInfo:@{NSLocalizedDescriptionKey: @"Filesystem name can't be . or .."}];
        return NO;
    }
    if ([name isEqualToString:self.defaultRoot]) {
        *error = [NSError errorWithDomain:@"iSH" code:0 userInfo:@{NSLocalizedDescriptionKey: @"Cannot rename the default filesystem"}];
        return NO;
    }
    NSAssert([self.roots containsObject:name], @"root does not exist: %@", name);
    
    if (![NSFileManager.defaultManager moveItemAtURL:[self rootUrl:name] toURL:[self rootUrl:newName] error:error])
        return NO;
    NSUInteger index = [self.roots indexOfObject:name];
    [[self mutableOrderedSetValueForKey:@"roots"] replaceObjectAtIndex:index withObject:newName];
    return YES;
}

+ (instancetype)instance {
    static Roots *instance;
    static dispatch_once_t token;
    dispatch_once(&token, ^{
        instance = [Roots new];
    });
    return instance;
}

@end
