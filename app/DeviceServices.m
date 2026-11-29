//
//  DeviceServices.m
//  iSH
//
//  See DeviceServices.h. Each read or write is a connection of its own to the
//  device's service, through the tunnel (RSD over its TCP stack), as an
//  install's are (AppInstaller.m). idevice's FFI calls block: they run on a
//  queue of their own, which the read or write waits for; a signal ends the
//  wait, as its error, and the call goes on, its result dropped.
//

#import <Foundation/Foundation.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import "BuiltinJIT.h"
#import "DeviceServices.h"
#include "debug.h"
#include "kernel/errno.h"
#include "fs/proc/ish.h"
#include "util/sync.h"
#include "idevice.h"

static NSString *const kSuiteName = @"app.ish.iSH.device-services";
static NSString *const kProgramsAllowedKey = @"Programs Use Device Services";
// The name this host gives the device as it verifies the pairing
static const char *const kHostName = "iSH";
// The longest the system log is taken for, and the most of it kept: it says
// some hundreds of lines a second
static const long kSyslogSecondsMax = 600;
static const NSUInteger kSyslogBytesMax = 16 << 20;

// The last crash report fetched and the last system log taken, for the reads
// that follow (under @synchronized ([DeviceServices class]))
static NSData *fetchedCrashReport;
static NSData *takenSyslog;

// What failed for what, with what idevice said of it, in the kernel log; frees
// the error. The read's or write's error.
static int Failed(const char *what, const char *step, IdeviceFfiError *error) {
    printk("device services: %s: %s: %s (code %d, sub-code %d)\n", what, step,
           error->message != NULL ? error->message : "no message", error->code, error->sub_code);
    idevice_error_free(error);
    return _EIO;
}

// body on the services' queue, which the caller waits for: what it returns,
// or the error of the signal that ended the wait
static int RunWaiting(int (^body)(void)) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("app.ish.DeviceServices", DISPATCH_QUEUE_SERIAL);
    });
    // static: a wait a signal ended leaves, and the body still notifies
    static lock_t services_lock = LOCK_INITIALIZER;
    static cond_t services_cond = COND_INITIALIZER;
    __block int result = 0;
    __block BOOL done = NO;
    dispatch_async(queue, ^{
        int outcome = body();
        lock(&services_lock);
        result = outcome;
        done = YES;
        notify(&services_cond);
        unlock(&services_lock);
    });
    lock(&services_lock);
    while (!done) {
        int err = wait_for(&services_cond, &services_lock, NULL);
        if (err < 0) {
            unlock(&services_lock);
            return err;
        }
    }
    unlock(&services_lock);
    return result;
}

// The tunnel to the device's services and its RSD handshake, for one
// connection to `what`: 0, _ENOTCONN while no program has brought the tunnel
// up, or _EIO
static int Connect(const char *what, AdapterHandle **adapter, RsdHandshakeHandle **handshake) {
    NSString *address;
    uint16_t port;
    if (![BuiltinJIT.shared programTunnelAddress:&address port:&port])
        return _ENOTCONN;
    RpPairingFileHandle *pairing = NULL;
    IdeviceFfiError *error = rp_pairing_file_read(BuiltinJIT.shared.pairingFileURL.path.UTF8String, &pairing);
    if (error != NULL)
        return Failed(what, "the JIT's pairing file was not read", error);
    struct sockaddr_in device = {
        .sin_len = sizeof(device),
        .sin_family = AF_INET,
        .sin_port = htons(port),
    };
    inet_pton(AF_INET, address.UTF8String, &device.sin_addr);
    error = tunnel_create_rppairing((const idevice_sockaddr *) &device, sizeof(device), kHostName, pairing, NULL,
                                    NULL, adapter, handshake);
    rp_pairing_file_free(pairing);
    if (error != NULL)
        return Failed(what, "the tunnel to the device's services was not made", error);
    return 0;
}

// Bytes the app keeps, malloc'd for the reader to free
static void CopyOut(NSData *data, void **bytes, size_t *size) {
    *size = data.length;
    *bytes = malloc(data.length);
    memcpy(*bytes, data.bytes, data.length);
}

// What a write gives, as `echo` writes it: its newline taken off
static NSString *WrittenText(const char *bytes, size_t size) {
    NSString *text = [[NSString alloc] initWithBytes:bytes length:size encoding:NSUTF8StringEncoding];
    if ([text hasSuffix:@"\n"])
        text = [text substringToIndex:text.length - 1];
    return text;
}

#pragma mark The screen

static int TakeDeviceScreenshot(void **png, size_t *size) {
    if (!DeviceServices.programsAllowed)
        return _EACCES;
    __block NSData *taken = nil;
    int err = RunWaiting(^int {
        AdapterHandle *adapter = NULL;
        RsdHandshakeHandle *handshake = NULL;
        int result = Connect("the screen", &adapter, &handshake);
        if (result < 0)
            return result;
        // instruments' screenshot service (DVT), as idevice's own screenshot
        // tool takes it through RSD: the device has no screenshotr there
        // (com.apple.screenshotr.shim.remote: ServiceNotFound, 2026-11-29)
        RemoteServerHandle *server = NULL;
        ScreenshotClientHandle *client = NULL;
        uint8_t *bytes = NULL;
        size_t length = 0;
        IdeviceFfiError *error = remote_server_connect_rsd(adapter, handshake, &server);
        if (error != NULL) {
            result = Failed("the screen", "instruments' remote server not reached", error);
        } else if ((error = screenshot_client_new(server, &client)) != NULL) {
            result = Failed("the screen", "instruments' screenshot service not reached", error);
        } else if ((error = screenshot_client_take_screenshot(client, &bytes, &length)) != NULL) {
            result = Failed("the screen", "instruments' screenshot service took none", error);
        } else {
            NSData *data = [NSData dataWithBytes:bytes length:length];
            idevice_data_free(bytes, length);
            // A PNG, as idevice says the service gives (Claude Code's Read
            // takes PNG); anything else, its start in the kernel log
            static const uint8_t kPNGSignature[] = {0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n'};
            if (data.length >= sizeof(kPNGSignature) && memcmp(data.bytes, kPNGSignature, sizeof(kPNGSignature)) == 0) {
                taken = data;
            } else {
                NSData *head = [data subdataWithRange:NSMakeRange(0, MIN(data.length, (NSUInteger) 32))];
                printk("device services: the screen: instruments' %lu bytes are no PNG; they start %s\n",
                       (unsigned long) data.length, head.description.UTF8String);
                result = _EIO;
            }
        }
        screenshot_client_free(client);
        remote_server_free(server);
        rsd_handshake_free(handshake);
        adapter_free(adapter);
        return result;
    });
    if (err < 0)
        return err;
    CopyOut(taken, png, size);
    return 0;
}

#pragma mark Crash reports

// A connection to the crash reports' service, for `what`
static int ConnectCrashReports(const char *what, AdapterHandle **adapter, RsdHandshakeHandle **handshake,
                               CrashReportCopyMobileHandle **client) {
    int result = Connect(what, adapter, handshake);
    if (result < 0)
        return result;
    IdeviceFfiError *error = crash_report_client_connect_rsd(*adapter, *handshake, client);
    if (error != NULL) {
        rsd_handshake_free(*handshake);
        adapter_free(*adapter);
        return Failed(what, "crashreportcopymobile not reached", error);
    }
    return 0;
}

static int ListCrashReports(char **text, size_t *size) {
    if (!DeviceServices.programsAllowed)
        return _EACCES;
    __block NSMutableData *list = [NSMutableData data];
    int err = RunWaiting(^int {
        AdapterHandle *adapter = NULL;
        RsdHandshakeHandle *handshake = NULL;
        CrashReportCopyMobileHandle *client = NULL;
        int result = ConnectCrashReports("the crash reports", &adapter, &handshake, &client);
        if (result < 0)
            return result;
        char **entries = NULL;
        size_t count = 0;
        IdeviceFfiError *error = crash_report_client_ls(client, NULL, &entries, &count);
        if (error != NULL) {
            result = Failed("the crash reports", "not listed", error);
        } else {
            for (size_t i = 0; i < count; i++) {
                // AFC's listing has the directory and its parent among them
                if (strcmp(entries[i], ".") != 0 && strcmp(entries[i], "..") != 0) {
                    [list appendBytes:entries[i] length:strlen(entries[i])];
                    [list appendBytes:"\n" length:1];
                }
                idevice_string_free(entries[i]);
            }
            // the array the FFI made with Rust's allocator, which on Apple's
            // systems is malloc (no crate sets another), and gives no free of
            free(entries);
        }
        crash_report_client_free(client);
        rsd_handshake_free(handshake);
        adapter_free(adapter);
        return result;
    });
    if (err < 0)
        return err;
    CopyOut(list, (void **) text, size);
    return 0;
}

static int FetchCrashReport(const char *bytes, size_t size) {
    if (!DeviceServices.programsAllowed)
        return _EACCES;
    NSString *name = WrittenText(bytes, size);
    if (name.length == 0)
        return _EINVAL;
    __block NSData *report = nil;
    int err = RunWaiting(^int {
        AdapterHandle *adapter = NULL;
        RsdHandshakeHandle *handshake = NULL;
        CrashReportCopyMobileHandle *client = NULL;
        int result = ConnectCrashReports("a crash report", &adapter, &handshake, &client);
        if (result < 0)
            return result;
        uint8_t *data = NULL;
        size_t length = 0;
        IdeviceFfiError *error = crash_report_client_pull(client, name.UTF8String, &data, &length);
        if (error != NULL) {
            result = Failed(name.UTF8String, "not fetched", error);
        } else {
            report = [NSData dataWithBytes:data length:length];
            idevice_data_free(data, length);
        }
        crash_report_client_free(client);
        rsd_handshake_free(handshake);
        adapter_free(adapter);
        return result;
    });
    if (err < 0)
        return err;
    @synchronized ([DeviceServices class]) {
        fetchedCrashReport = report;
    }
    return 0;
}

static int GetCrashReport(void **data, size_t *size) {
    if (!DeviceServices.programsAllowed)
        return _EACCES;
    @synchronized ([DeviceServices class]) {
        if (fetchedCrashReport == nil)
            return _ENODATA;
        CopyOut(fetchedCrashReport, data, size);
    }
    return 0;
}

#pragma mark The system log

static int CaptureSyslog(const char *bytes, size_t size) {
    if (!DeviceServices.programsAllowed)
        return _EACCES;
    NSString *written = WrittenText(bytes, size);
    NSScanner *scanner = [NSScanner scannerWithString:written];
    long seconds = 0;
    if (![scanner scanInteger:&seconds] || !scanner.atEnd || seconds < 1 || seconds > kSyslogSecondsMax)
        return _EINVAL;
    __block NSMutableData *log = [NSMutableData data];
    int err = RunWaiting(^int {
        AdapterHandle *adapter = NULL;
        RsdHandshakeHandle *handshake = NULL;
        int result = Connect("the system log", &adapter, &handshake);
        if (result < 0)
            return result;
        SyslogRelayClientHandle *client = NULL;
        IdeviceFfiError *error = syslog_relay_connect_rsd(adapter, handshake, &client);
        if (error != NULL) {
            result = Failed("the system log", "syslog_relay not reached", error);
        } else {
            // A line at a time till the time is up: the log goes on all the
            // while, so the wait for the next one past it is short
            NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
            while (end.timeIntervalSinceNow > 0 && log.length < kSyslogBytesMax) {
                char *line = NULL;
                if ((error = syslog_relay_next(client, &line)) != NULL) {
                    result = Failed("the system log", "its next line not read", error);
                    break;
                }
                // each line once, ended by one newline, whatever ends it
                NSString *text = [@(line) stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
                idevice_string_free(line);
                [log appendData:[text dataUsingEncoding:NSUTF8StringEncoding]];
                [log appendBytes:"\n" length:1];
            }
        }
        syslog_relay_client_free(client);
        rsd_handshake_free(handshake);
        adapter_free(adapter);
        return result;
    });
    if (err < 0)
        return err;
    @synchronized ([DeviceServices class]) {
        takenSyslog = log;
    }
    return 0;
}

static int GetSyslog(void **text, size_t *size) {
    if (!DeviceServices.programsAllowed)
        return _EACCES;
    @synchronized ([DeviceServices class]) {
        if (takenSyslog == nil)
            return _ENODATA;
        CopyOut(takenSyslog, text, size);
    }
    return 0;
}

@implementation DeviceServices

+ (void)load {
    take_device_screenshot = TakeDeviceScreenshot;
    list_crash_reports = ListCrashReports;
    fetch_crash_report = FetchCrashReport;
    get_crash_report = GetCrashReport;
    capture_syslog = CaptureSyslog;
    get_syslog = GetSyslog;
}

+ (NSUserDefaults *)defaults {
    static NSUserDefaults *defaults;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        defaults = [[NSUserDefaults alloc] initWithSuiteName:kSuiteName];
    });
    return defaults;
}

+ (BOOL)programsAllowed {
    return [self.defaults boolForKey:kProgramsAllowedKey];
}

+ (void)setProgramsAllowed:(BOOL)programsAllowed {
    [self.defaults setBool:programsAllowed forKey:kProgramsAllowedKey];
}

@end
