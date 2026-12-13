//
//  CurrentRoot.m
//  iSH
//
//  Created by Theodore Dubois on 11/4/21.
//

#import "CurrentRoot.h"
#include <sys/stat.h>
#include "kernel/calls.h"
#include "fs/path.h"


int fs_ish_version;
int fs_ish_apk_version;

static ssize_t read_file(const char *path, char *buf, size_t size) {
    struct fd *fd = generic_open(path, O_RDONLY_, 0);
    if (IS_ERR(fd))
        return PTR_ERR(fd);
    ssize_t n = fd->ops->read(fd, buf, size);
    fd_close(fd);
    if (n == size)
        return _ENAMETOOLONG;
    return n;
}

static ssize_t write_file(const char *path, const char *buf, size_t size) {
    struct fd *fd = generic_open(path, O_WRONLY_|O_CREAT_|O_TRUNC_, 0644);
    if (IS_ERR(fd))
        return PTR_ERR(fd);
    ssize_t n = fd->ops->write(fd, buf, size);
    fd_close(fd);
    return n;
}
static int remove_directory(const char *path) {
    return generic_rmdirat(AT_PWD, path);
}

static NSString *const timeZonePreference = @"Guest Time Zone";

static NSString *guest_localtime_target(void) {
    char buf[MAX_PATH];
    ssize_t n = generic_readlinkat(AT_PWD, "/etc/localtime", buf, sizeof(buf));
    if (n <= 0)
        return nil;
    return [[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding];
}

static NSString *guest_time_zone_name(void) {
    char buf[MAX_PATH];
    ssize_t n = read_file("/etc/timezone", buf, sizeof(buf));
    if (n <= 0)
        return nil;
    NSString *name = [[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding];
    return [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// Replace the directory entry itself, including when it is a symlink.
static int replace_file(NSString *path, NSData *data) {
    NSString *temp = [path stringByAppendingPathExtension:NSUUID.UUID.UUIDString];
    struct fd *fd = generic_open(temp.UTF8String, O_WRONLY_|O_CREAT_|O_EXCL_|O_NOFOLLOW_, 0644);
    if (IS_ERR(fd))
        return (int)PTR_ERR(fd);
    ssize_t n = fd->ops->write(fd, data.bytes, data.length);
    fd_close(fd);
    int err;
    if (n == (ssize_t)data.length)
        err = generic_renameat(AT_PWD, temp.UTF8String, AT_PWD, path.UTF8String);
    else
        err = n < 0 ? (int)n : _EIO;
    if (err < 0)
        generic_unlinkat(AT_PWD, temp.UTF8String);
    return err;
}

static int ensure_zone_file(NSString *path, NSTimeZone *zone) {
    struct statbuf stat;
    int err = generic_statat(AT_PWD, path.UTF8String, &stat, true);
    if (err == 0)
        return S_ISREG(stat.mode) ? 0 : _EINVAL;
    if (err != _ENOENT)
        return err;

    // Minimal roots lack tzdata. Install only the chosen zone's TZif rules.
    NSData *data = zone.data;
    if (data.length < 4 || memcmp(data.bytes, "TZif", 4) != 0)
        return _EINVAL;
    NSString *dir = @"/";
    for (NSString *part in path.stringByDeletingLastPathComponent.pathComponents) {
        if ([part isEqualToString:@"/"])
            continue;
        dir = [dir stringByAppendingPathComponent:part];
        err = generic_mkdirat(AT_PWD, dir.UTF8String, 0755);
        if (err < 0 && err != _EEXIST)
            return err;
    }
    return replace_file(path, data);
}

static int apply_time_zone(NSString *name) {
    if (![NSTimeZone.knownTimeZoneNames containsObject:name] && ![name isEqualToString:@"UTC"])
        return _EINVAL;
    NSString *zonePath = [@"/usr/share/zoneinfo" stringByAppendingPathComponent:name];
    int err = ensure_zone_file(zonePath, [NSTimeZone timeZoneWithName:name]);
    if (err < 0)
        return err;

    BOOL sameLink = [zonePath isEqualToString:guest_localtime_target()];
    BOOL sameName = [name isEqualToString:guest_time_zone_name()];
    if (sameLink && sameName)
        return 0;
    NSData *nameData = [[name stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    if (sameLink)
        return replace_file(@"/etc/timezone", nameData);

    NSString *temp = [@"/etc/localtime" stringByAppendingPathExtension:NSUUID.UUID.UUIDString];
    err = generic_symlinkat(zonePath.UTF8String, AT_PWD, temp.UTF8String);
    if (err < 0)
        return err;

    // Publish localtime last. Keep the previous name until the link is in place.
    NSString *backup = [@"/etc/timezone" stringByAppendingPathExtension:NSUUID.UUID.UUIDString];
    BOOL hasBackup = NO;
    if (!sameName) {
        err = generic_linkat(AT_PWD, "/etc/timezone", AT_PWD, backup.UTF8String, false);
        hasBackup = err == 0;
        if (hasBackup || err == _ENOENT)
            err = replace_file(@"/etc/timezone", nameData);
    }
    if (err == 0) {
        err = generic_renameat(AT_PWD, temp.UTF8String, AT_PWD, "/etc/localtime");
        if (err < 0 && !sameName) {
            if (hasBackup) {
                int restore = generic_renameat(AT_PWD, backup.UTF8String, AT_PWD, "/etc/timezone");
                if (restore < 0)
                    NSLog(@"Could not restore /etc/timezone from %@: %d", backup, restore);
                hasBackup = NO;
            } else {
                generic_unlinkat(AT_PWD, "/etc/timezone");
            }
        }
    }
    if (err < 0)
        generic_unlinkat(AT_PWD, temp.UTF8String);
    if (hasBackup)
        generic_unlinkat(AT_PWD, backup.UTF8String);
    return err;
}

// App threads doing guest filesystem work have no task of their own.
static struct task *use_init_task(void) {
    struct task *saved = current;
    lock(&pids_lock);
    current = pid_get_task(1);
    unlock(&pids_lock);
    return saved;
}

NSString *FsResolveDirectory(NSString *directory) {
    struct task *saved = use_init_task();
    char path[MAX_PATH];
    struct statbuf stat;
    NSString *resolved = nil;
    if (current && path_normalize(AT_PWD, directory.UTF8String, path, N_SYMLINK_FOLLOW) == 0) {
        const char *absolute = *path ? path : "/";
        if (generic_statat(AT_PWD, absolute, &stat, true) == 0 && S_ISDIR(stat.mode))
            resolved = [NSString stringWithUTF8String:absolute];
    }
    current = saved;
    return resolved;
}

NSString *FsTimeZoneName(void) {
    struct task *saved = use_init_task();
    NSString *name;
    if (current) {
        NSString *link = guest_localtime_target();
        NSRange prefix = [link rangeOfString:@"/zoneinfo/"];
        name = link != nil && prefix.location != NSNotFound
                ? [link substringFromIndex:NSMaxRange(prefix)] : guest_time_zone_name();
    } else {
        name = [NSUserDefaults.standardUserDefaults stringForKey:timeZonePreference];
    }
    current = saved;
    return name;
}

int FsSetTimeZone(NSString *name) {
    struct task *saved = use_init_task();
    int err = current ? apply_time_zone(name) : _ESRCH;
    current = saved;
    if (err == 0)
        [NSUserDefaults.standardUserDefaults setObject:name forKey:timeZonePreference];
    return err;
}

void FsInitialize(void) {
    // /ish/version is the last ish version that opened this root. Used to migrate the filesystem.
    char buf[1000];
    ssize_t n = read_file("/ish/version", buf, sizeof(buf));
    if (n >= 0) {
        NSString *currentVersion = NSBundle.mainBundle.infoDictionary[(__bridge NSString *) kCFBundleVersionKey];
        NSString *currentVersionFile = [NSString stringWithFormat:@"%@\n", currentVersion];

        NSString *version = [[NSString alloc] initWithBytesNoCopy:buf length:n encoding:NSUTF8StringEncoding freeWhenDone:NO];
        version = [version stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        fs_ish_version = version.intValue;

        version = nil;

        n = read_file("/ish/apk-version", buf, sizeof(buf));
        if (n >= 0) {
            NSString *version = [[NSString alloc] initWithBytesNoCopy:buf length:n encoding:NSUTF8StringEncoding freeWhenDone:NO];
            version = [version stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            fs_ish_apk_version = version.intValue;
        }

        // If no newer value for CURRENT_APK_VERSION, do silent update.
        if (fs_ish_apk_version >= CURRENT_APK_VERSION)
            FsUpdateRepositories();

        if (currentVersion.intValue > fs_ish_version) {
            fs_ish_version = currentVersion.intValue;
            write_file("/ish/version", currentVersionFile.UTF8String, [currentVersionFile lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
        }
    }

    // Apply rootfs overlay patches (e.g. fetch-polyfill.js)
    FsApplyOverlay();
    NSString *name = [NSUserDefaults.standardUserDefaults stringForKey:timeZonePreference];
    if (name != nil) {
        int err = apply_time_zone(name);
        if (err < 0)
            NSLog(@"Could not apply guest time zone %@: %d", name, err);
    }
}

bool FsIsManaged(void) {
    return fs_ish_version != 0;
}

bool FsNeedsRepositoryUpdate(void) {
    return FsIsManaged() && fs_ish_apk_version < CURRENT_APK_VERSION;
}

void FsUpdateOnlyRepositoriesFile(void) {
    NSURL *repositories = [NSBundle.mainBundle URLForResource:@"repositories" withExtension:@"txt"];
    if (repositories != nil) {
        NSMutableData *repositoriesData = [@"# This file contains pinned repositories managed by iSH. If the /ish directory\n"
                                           @"# exists, iSH uses the metadata stored in it to keep this file up to date (by\n"
                                           @"# overwriting the contents on boot.)\n" dataUsingEncoding:NSUTF8StringEncoding].mutableCopy;
        [repositoriesData appendData:[NSData dataWithContentsOfURL:repositories]];
        write_file("/etc/apk/repositories", repositoriesData.bytes, repositoriesData.length);
    }
}

void FsUpdateRepositories(void) {
    FsUpdateOnlyRepositoriesFile();
    fs_ish_apk_version = CURRENT_APK_VERSION;
    NSString *currentVersionFile = [NSString stringWithFormat:@"%d\n", fs_ish_apk_version];
    write_file("/ish/apk-version", currentVersionFile.UTF8String, [currentVersionFile lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);
    remove_directory("/ish/apk");
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:FsUpdatedNotification object:nil];
    });
}

void FsApplyOverlay(void) {
    // Locate RootfsPatch.bundle inside the app bundle
    NSURL *patchBundleURL = [NSBundle.mainBundle URLForResource:@"RootfsPatch" withExtension:@"bundle"];
    if (patchBundleURL == nil) {
        NSLog(@"[RootfsPatch] bundle not found in app, skipping overlay");
        return;
    }
    NSBundle *patchBundle = [NSBundle bundleWithURL:patchBundleURL];
    if (patchBundle == nil) {
        NSLog(@"[RootfsPatch] failed to load bundle at %@", patchBundleURL);
        return;
    }

    // Read manifest
    NSURL *manifestURL = [patchBundle URLForResource:@"manifest" withExtension:@"plist"];
    if (manifestURL == nil) {
        NSLog(@"[RootfsPatch] manifest.plist not found in bundle");
        return;
    }
    NSDictionary *manifest = [NSDictionary dictionaryWithContentsOfURL:manifestURL];
    if (manifest == nil) {
        NSLog(@"[RootfsPatch] failed to parse manifest.plist");
        return;
    }

    int patchVersion = [manifest[@"version"] intValue];
    if (patchVersion <= 0)
        return;

    // Check installed overlay version in guest fs
    char buf[100];
    int installedVersion = 0;
    ssize_t n = read_file("/ish/overlay-version", buf, sizeof(buf));
    if (n > 0) {
        buf[n] = '\0';
        installedVersion = atoi(buf);
    }
    if (installedVersion >= patchVersion) {
        NSLog(@"[RootfsPatch] v%d already installed (bundle v%d), skipping", installedVersion, patchVersion);
        return;
    }

    NSLog(@"[RootfsPatch] applying v%d (installed v%d)", patchVersion, installedVersion);

    // Apply each file from the manifest
    NSArray *files = manifest[@"files"];
    if (files == nil)
        return;

    BOOL hasTimeZonePreference = [NSUserDefaults.standardUserDefaults stringForKey:timeZonePreference] != nil;
    int applied = 0, failed = 0;
    for (NSDictionary *entry in files) {
        NSString *src = entry[@"src"];
        NSString *dst = entry[@"dst"];
        NSString *link = entry[@"link"];

        // FsInitialize applies the selected zone after the overlay.
        if (hasTimeZonePreference && ([dst isEqualToString:@"/etc/localtime"] || [dst isEqualToString:@"/etc/timezone"]))
            continue;

        // Its directories, those missing (as /usr/share/zoneinfo/America)
        NSString *dir = @"";
        for (NSString *part in [dst stringByDeletingLastPathComponent].pathComponents) {
            if ([part isEqualToString:@"/"])
                continue;
            dir = [dir stringByAppendingFormat:@"/%@", part];
            generic_mkdirat(AT_PWD, dir.UTF8String, 0755);
        }

        // A symbolic link (/etc/localtime): what is at dst goes first, so
        // that a link there is replaced rather than written through
        if (link != nil) {
            int err = generic_unlinkat(AT_PWD, dst.UTF8String);
            if (err < 0 && err != _ENOENT) {
                NSLog(@"[RootfsPatch] FAIL %@: unlink (error %d)", dst, err);
                failed++;
                continue;
            }
            err = generic_symlinkat(link.UTF8String, AT_PWD, dst.UTF8String);
            if (err < 0) {
                NSLog(@"[RootfsPatch] FAIL %@ -> %@: symlink (error %d)", dst, link, err);
                failed++;
                continue;
            }
            NSLog(@"[RootfsPatch] OK %@ -> %@ (link)", dst, link);
            applied++;
            continue;
        }

        // Read file from patch bundle
        NSURL *srcURL = [patchBundle.bundleURL URLByAppendingPathComponent:src];
        NSData *data = [NSData dataWithContentsOfURL:srcURL];
        if (data == nil) {
            NSLog(@"[RootfsPatch] SKIP %@ (not found in bundle)", src);
            failed++;
            continue;
        }

        ssize_t written = write_file(dst.UTF8String, data.bytes, data.length);
        if (written < 0) {
            NSLog(@"[RootfsPatch] FAIL %@ -> %@ (error %zd)", src, dst, written);
            failed++;
            continue;
        }
        // write_file creates a file 0644; one to run (ish-install) gives its
        // mode in the manifest
        NSNumber *fileMode = entry[@"mode"];
        if (fileMode != nil) {
            int err = generic_setattrat(AT_PWD, dst.UTF8String, make_attr(mode, fileMode.unsignedIntValue), false);
            if (err < 0) {
                NSLog(@"[RootfsPatch] FAIL %@: mode %o (error %d)", dst, fileMode.unsignedIntValue, err);
                failed++;
                continue;
            }
        }
        NSLog(@"[RootfsPatch] OK %@ -> %@ (%lu bytes)", src, dst, (unsigned long)data.length);
        applied++;
    }

    // Record installed version
    generic_mkdirat(AT_PWD, "/ish", 0755);
    NSString *versionStr = [NSString stringWithFormat:@"%d\n", patchVersion];
    write_file("/ish/overlay-version", versionStr.UTF8String,
               [versionStr lengthOfBytesUsingEncoding:NSUTF8StringEncoding]);

    NSLog(@"[RootfsPatch] done: %d applied, %d failed, now at v%d", applied, failed, patchVersion);
}

NSString *const FsUpdatedNotification = @"FsUpdatedNotification";
