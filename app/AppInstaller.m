//
//  AppInstaller.m
//  iSH
//
//  See AppInstaller.h. idevice's FFI calls block; an install runs on a queue
//  of its own, which the write waits for.
//

#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <dirent.h>
#import <fcntl.h>
#import <netinet/in.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <unistd.h>
#import "AppInstaller.h"
#import "BuiltinJIT.h"
#include "debug.h"
#include "kernel/errno.h"
#include "kernel/fs.h"
#include "fs/fix_path.h"
#include "fs/path.h"
#include "fs/proc/ish.h"
#include "fs/real.h"
#include "util/sync.h"
#include "idevice.h"

// An AFC error, as idevice's FFI codes it (IdeviceError::code), and AFC's
// "object not found" (AfcError::ObjectNotFound, its sub-code): a path that is
// not there
static const int32_t kAfcErrorCode = 106;
static const int32_t kAfcObjectNotFound = 8;
// Where installation_proxy installs an app from, in AFC's view of the device
static NSString *const kPublicStaging = @"PublicStaging";
// A file goes in pieces of this size, so that the upload's progress is told
// as a large one goes
static const size_t kUploadPiece = 16 << 20;
// The name this host gives the device as it verifies the pairing
static const char *const kHostName = "iSH";

// What failed, with what idevice said of it; frees the error
static NSString *Failure(NSString *what, IdeviceFfiError *error) {
    NSString *text = [NSString stringWithFormat:@"%@: %s (code %d, sub-code %d)", what,
                      error->message != NULL ? error->message : "no message", error->code, error->sub_code];
    idevice_error_free(error);
    return text;
}

@interface AppInstaller : NSObject
+ (instancetype)shared;
- (int)install:(NSString *)path;
- (NSString *)report;
- (void)setPercent:(uint64_t)percent;
@end

static void InstallProgress(uint64_t percent, void *context) {
    [(__bridge AppInstaller *) context setPercent:percent];
}

@implementation AppInstaller {
    dispatch_queue_t _queue;
    // Under @synchronized (self): what a read says, and whether an install
    // runs
    BOOL _busy;
    NSString *_state;
    NSString *_app;
    uint64_t _bytesDone, _bytesTotal;
    unsigned _filesDone, _filesTotal;
    uint64_t _percent;
    double _uploadSeconds, _installSeconds;
    NSString *_failure;
}

+ (void)load {
    do_app_install = app_install_action;
    get_app_install_report = app_install_report;
}

+ (instancetype)shared {
    static AppInstaller *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        shared = [AppInstaller new];
    });
    return shared;
}

- (instancetype)init {
    if (self = [super init]) {
        _queue = dispatch_queue_create("app.ish.AppInstaller", DISPATCH_QUEUE_SERIAL);
        _state = @"idle";
    }
    return self;
}

- (NSString *)report {
    @synchronized (self) {
        NSMutableString *text = [NSMutableString stringWithFormat:@"state: %@\n", _state];
        if (_app == nil)
            return text;
        [text appendFormat:@"app: %@\n", _app];
        [text appendFormat:@"uploaded: %llu of %llu bytes, %u of %u files\n",
         (unsigned long long) _bytesDone, (unsigned long long) _bytesTotal, _filesDone, _filesTotal];
        [text appendFormat:@"installed: %llu%%\n", (unsigned long long) _percent];
        if (_uploadSeconds != 0)
            [text appendFormat:@"upload took: %.1f s\n", _uploadSeconds];
        if (_installSeconds != 0)
            [text appendFormat:@"install took: %.1f s\n", _installSeconds];
        if (_failure != nil)
            [text appendFormat:@"why: %@\n", _failure];
        return text;
    }
}

- (void)setState:(NSString *)state {
    @synchronized (self) {
        _state = state;
    }
}

- (void)setPercent:(uint64_t)percent {
    @synchronized (self) {
        _percent = percent;
    }
}

#pragma mark The write

// The host directory the root keeps the guest directory `path` in, opened:
// under the directory of the mount it is on, where fakefs and realfs keep files
// by their paths (the app makes no fakefs bind mounts, which native offload's
// paths take). -1 and why if none.
static int OpenGuestDirectory(const char *path, NSString **why) {
    char trimmed[PATH_MAX];
    strlcpy(trimmed, path, sizeof(trimmed));
    struct mount *mount = find_mount_and_trim_path(trimmed);
    int directory = -1;
    if (mount->fs != &fakefs && mount->fs != &realfs)
        *why = [NSString stringWithFormat:@"%s is on a mount (%s) whose files the host does not keep by their paths",
                path, mount->point];
    else if ((directory = openat(mount->root_fd, fix_path(trimmed), O_RDONLY | O_DIRECTORY)) < 0)
        *why = [NSString stringWithFormat:@"%s not opened: %s", path, strerror(errno)];
    mount_release(mount);
    return directory;
}

- (int)install:(NSString *)path {
    const char *guest = path.UTF8String;
    if (guest[0] != '/' || !path_is_normalized(guest) || ![path.pathExtension isEqualToString:@"app"] ||
            strlen(guest) >= PATH_MAX)
        return _EINVAL;
    @synchronized (self) {
        if (_busy)
            return _EBUSY;
        _busy = YES;
        _state = @"connecting";
        _app = path.lastPathComponent;
        _bytesDone = _bytesTotal = 0;
        _filesDone = _filesTotal = 0;
        _percent = 0;
        _uploadSeconds = _installSeconds = 0;
        _failure = nil;
    }
    NSString *why = nil;
    int directory = OpenGuestDirectory(guest, &why);
    if (directory < 0)
        return [self finish:why];

    // On the queue, which the write waits for: a signal ends the wait, as the
    // write's error, and the install goes on
    static lock_t install_lock = LOCK_INITIALIZER;
    static cond_t install_cond = COND_INITIALIZER;
    __block int result = 0;
    __block BOOL done = NO;
    NSString *name = path.lastPathComponent;
    dispatch_async(_queue, ^{
        int outcome = [self finish:[self installDirectory:directory name:name]];
        close(directory);
        lock(&install_lock);
        result = outcome;
        done = YES;
        notify(&install_cond);
        unlock(&install_lock);
    });
    lock(&install_lock);
    while (!done) {
        int err = wait_for(&install_cond, &install_lock, NULL);
        if (err < 0) {
            unlock(&install_lock);
            return err;
        }
    }
    unlock(&install_lock);
    return result;
}

// The install over, as `failure` says (nil: installed): the write's result
- (int)finish:(nullable NSString *)failure {
    NSString *app;
    @synchronized (self) {
        _busy = NO;
        _state = failure == nil ? @"installed" : @"failed";
        _failure = failure;
        app = _app;
    }
    if (failure == nil)
        printk("app install: %s installed\n", app.UTF8String);
    else
        printk("app install: %s not installed: %s\n", app.UTF8String, failure.UTF8String);
    return failure == nil ? 0 : _EIO;
}

#pragma mark The device

// Why `path` could not be installed from `directory`, or nil
- (nullable NSString *)installDirectory:(int)directory name:(NSString *)name {
    uint64_t bytes = 0;
    unsigned files = 0;
    NSString *failure = Measure(directory, @"", &bytes, &files);
    if (failure != nil)
        return failure;
    @synchronized (self) {
        _bytesTotal = bytes;
        _filesTotal = files;
    }

    NSString *address;
    uint16_t port;
    if (![BuiltinJIT.shared programTunnelAddress:&address port:&port])
        return @"the tunnel to the device's services is not up: a program brings it up first (/proc/ish/tunnel)";
    RpPairingFileHandle *pairing = NULL;
    IdeviceFfiError *error = rp_pairing_file_read(BuiltinJIT.shared.pairingFileURL.path.UTF8String, &pairing);
    if (error != NULL)
        return Failure(@"the JIT's pairing file was not read", error);
    struct sockaddr_in device = {
        .sin_len = sizeof(device),
        .sin_family = AF_INET,
        .sin_port = htons(port),
    };
    inet_pton(AF_INET, address.UTF8String, &device.sin_addr);
    AdapterHandle *adapter = NULL;
    RsdHandshakeHandle *handshake = NULL;
    error = tunnel_create_rppairing((const idevice_sockaddr *) &device, sizeof(device), kHostName, pairing, NULL,
                                    NULL, &adapter, &handshake);
    rp_pairing_file_free(pairing);
    if (error != NULL)
        return Failure(@"the tunnel to the device's services was not made", error);
    failure = [self uploadAndInstall:directory name:name adapter:adapter handshake:handshake];
    rsd_handshake_free(handshake);
    adapter_free(adapter);
    return failure;
}

// Whether `path` is on the device, in AFC's view of it: AFC says "object not
// found" of one that is not
static NSString *AfcExists(AfcClientHandle *afc, NSString *path, BOOL *exists) {
    AfcFileInfo info = {0};
    IdeviceFfiError *error = afc_get_file_info(afc, path.UTF8String, &info);
    if (error == NULL) {
        afc_file_info_free(&info);
        *exists = YES;
        return nil;
    }
    if (error->code == kAfcErrorCode && error->sub_code == kAfcObjectNotFound) {
        idevice_error_free(error);
        *exists = NO;
        return nil;
    }
    return Failure([NSString stringWithFormat:@"%@ not looked up on the device", path], error);
}

- (nullable NSString *)uploadAndInstall:(int)directory name:(NSString *)name adapter:(AdapterHandle *)adapter
                              handshake:(RsdHandshakeHandle *)handshake {
    AfcClientHandle *afc = NULL;
    IdeviceFfiError *error = afc_client_connect_rsd(adapter, handshake, &afc);
    if (error != NULL)
        return Failure(@"the device's file service (AFC) was not reached", error);
    // In place of an earlier upload of the same name, whose files would
    // otherwise stay in the bundle
    NSString *remote = [kPublicStaging stringByAppendingPathComponent:name];
    BOOL exists = NO;
    NSString *failure = AfcExists(afc, kPublicStaging, &exists);
    if (failure == nil && !exists && (error = afc_make_directory(afc, kPublicStaging.UTF8String)) != NULL)
        failure = Failure([NSString stringWithFormat:@"%@ not made on the device", kPublicStaging], error);
    if (failure == nil && exists && (failure = AfcExists(afc, remote, &exists)) == nil && exists &&
            (error = afc_remove_path_and_contents(afc, remote.UTF8String)) != NULL)
        failure = Failure([NSString stringWithFormat:@"the earlier upload %@ not removed", remote], error);
    NSDate *start = [NSDate date];
    if (failure == nil) {
        [self setState:@"uploading"];
        failure = [self upload:directory to:remote afc:afc];
    }
    afc_client_free(afc);
    if (failure != nil)
        return failure;
    @synchronized (self) {
        _uploadSeconds = -start.timeIntervalSinceNow;
    }
    printk("app install: %s uploaded, %llu bytes in %.1f s\n", name.UTF8String,
           (unsigned long long) _bytesTotal, -start.timeIntervalSinceNow);

    [self setState:@"installing"];
    start = [NSDate date];
    InstallationProxyClientHandle *proxy = NULL;
    error = installation_proxy_connect_rsd(adapter, handshake, &proxy);
    if (error != NULL)
        return Failure(@"the device's installer (installation_proxy) was not reached", error);
    plist_t options = plist_new_dict();
    plist_dict_set_item(options, "PackageType", plist_new_string("Developer"));
    error = installation_proxy_upgrade_with_callback(proxy, remote.UTF8String, options, InstallProgress,
                                                     (__bridge void *) self);
    plist_free(options);
    installation_proxy_client_free(proxy);
    if (error != NULL)
        return Failure(@"the app was not installed", error);
    @synchronized (self) {
        _installSeconds = -start.timeIntervalSinceNow;
    }
    return nil;
}

#pragma mark The files

// The names in `directory`, sorted; nil and why if it was not read
static NSArray<NSString *> *DirectoryNames(int directory, NSString **why) {
    int copy = dup(directory);
    DIR *dir = copy < 0 ? NULL : fdopendir(copy);
    if (dir == NULL) {
        *why = [NSString stringWithFormat:@"a directory not read: %s", strerror(errno)];
        if (copy >= 0)
            close(copy);
        return nil;
    }
    // From its start: a directory read before (measured) was read to its end
    rewinddir(dir);
    NSMutableArray<NSString *> *names = [NSMutableArray new];
    struct dirent *entry;
    while ((entry = readdir(dir)) != NULL) {
        if (strcmp(entry->d_name, ".") != 0 && strcmp(entry->d_name, "..") != 0)
            [names addObject:@(entry->d_name)];
    }
    closedir(dir);
    return [names sortedArrayUsingSelector:@selector(compare:)];
}

// What there is to upload of `directory` (at `path` in the app): its files and
// their bytes; why not, if not
static NSString *Measure(int directory, NSString *path, uint64_t *bytes, unsigned *files) {
    NSString *why = nil;
    NSArray<NSString *> *names = DirectoryNames(directory, &why);
    if (names == nil)
        return [NSString stringWithFormat:@"%@: %@", path, why];
    for (NSString *name in names) {
        NSString *child = [path stringByAppendingPathComponent:name];
        struct stat st;
        if (fstatat(directory, name.UTF8String, &st, AT_SYMLINK_NOFOLLOW) < 0)
            return [NSString stringWithFormat:@"%@ not read: %s", child, strerror(errno)];
        if (S_ISDIR(st.st_mode)) {
            int subdirectory = openat(directory, name.UTF8String, O_RDONLY | O_DIRECTORY);
            if (subdirectory < 0)
                return [NSString stringWithFormat:@"%@ not opened: %s", child, strerror(errno)];
            why = Measure(subdirectory, child, bytes, files);
            close(subdirectory);
            if (why != nil)
                return why;
        } else if (S_ISREG(st.st_mode)) {
            *bytes += st.st_size;
            *files += 1;
        } else {
            return [NSString stringWithFormat:@"%@ is neither a file nor a directory (mode %o)", child, st.st_mode];
        }
    }
    return nil;
}

// Uploads `directory` to `remote`, which is not there yet, each file mapped
- (nullable NSString *)upload:(int)directory to:(NSString *)remote afc:(AfcClientHandle *)afc {
    IdeviceFfiError *error = afc_make_directory(afc, remote.UTF8String);
    if (error != NULL)
        return Failure([NSString stringWithFormat:@"%@ not made on the device", remote], error);
    NSString *why = nil;
    NSArray<NSString *> *names = DirectoryNames(directory, &why);
    if (names == nil)
        return [NSString stringWithFormat:@"%@: %@", remote, why];
    for (NSString *name in names) {
        NSString *child = [remote stringByAppendingPathComponent:name];
        struct stat st;
        if (fstatat(directory, name.UTF8String, &st, AT_SYMLINK_NOFOLLOW) < 0)
            return [NSString stringWithFormat:@"%@ not read: %s", child, strerror(errno)];
        if (S_ISDIR(st.st_mode)) {
            int subdirectory = openat(directory, name.UTF8String, O_RDONLY | O_DIRECTORY);
            if (subdirectory < 0)
                return [NSString stringWithFormat:@"%@ not opened: %s", child, strerror(errno)];
            why = [self upload:subdirectory to:child afc:afc];
            close(subdirectory);
        } else if (S_ISREG(st.st_mode)) {
            why = [self uploadFile:name in:directory size:(size_t) st.st_size to:child afc:afc];
        } else {
            why = [NSString stringWithFormat:@"%@ is neither a file nor a directory (mode %o)", child, st.st_mode];
        }
        if (why != nil)
            return why;
    }
    return nil;
}

- (nullable NSString *)uploadFile:(NSString *)name in:(int)directory size:(size_t)size to:(NSString *)remote
                              afc:(AfcClientHandle *)afc {
    int fd = openat(directory, name.UTF8String, O_RDONLY);
    if (fd < 0)
        return [NSString stringWithFormat:@"%@ not opened: %s", remote, strerror(errno)];
    // An empty file has nothing to map (mmap takes no length 0)
    const uint8_t *data = NULL;
    if (size != 0) {
        void *mapped = mmap(NULL, size, PROT_READ, MAP_PRIVATE, fd, 0);
        if (mapped == MAP_FAILED) {
            close(fd);
            return [NSString stringWithFormat:@"%@ not mapped: %s", remote, strerror(errno)];
        }
        data = mapped;
    }
    close(fd);
    AfcFileHandle *file = NULL;
    IdeviceFfiError *error = afc_file_open(afc, remote.UTF8String, AfcWrOnly, &file);
    NSString *failure = error == NULL ? nil : Failure([NSString stringWithFormat:@"%@ not made on the device", remote],
                                                      error);
    for (size_t offset = 0; failure == nil && offset < size; offset += kUploadPiece) {
        size_t piece = MIN(kUploadPiece, size - offset);
        if ((error = afc_file_write(file, data + offset, piece)) != NULL)
            failure = Failure([NSString stringWithFormat:@"%@ not written", remote], error);
        else {
            @synchronized (self) {
                _bytesDone += piece;
            }
        }
    }
    // Closed even when a write failed, or the device keeps the file open
    if (file != NULL && (error = afc_file_close(file)) != NULL) {
        NSString *closed = Failure([NSString stringWithFormat:@"%@ not closed", remote], error);
        if (failure == nil)
            failure = closed;
    }
    if (data != NULL)
        munmap((void *) data, size);
    if (failure == nil) {
        @synchronized (self) {
            _filesDone += 1;
        }
    }
    return failure;
}

@end

int app_install_action(const char *bytes, size_t size) {
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:bytes length:size encoding:NSUTF8StringEncoding];
        if (path == nil)
            return _EINVAL;
        // echo's newline taken off
        if ([path hasSuffix:@"\n"])
            path = [path substringToIndex:path.length - 1];
        return [AppInstaller.shared install:path];
    }
}

char *app_install_report(void) {
    @autoreleasepool {
        return strdup(AppInstaller.shared.report.UTF8String);
    }
}
