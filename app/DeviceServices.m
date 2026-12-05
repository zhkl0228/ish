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
#import <stdatomic.h>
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

// The longest the device's processes are sampled for, once a second
static const long kProcessesSecondsMax = 120;

// The last crash report fetched, the last system log taken and the last
// samples of the processes, for the reads that follow (under @synchronized
// ([DeviceServices class]))
static NSData *fetchedCrashReport;
static NSData *takenSyslog;
static NSData *takenProcesses;

// What failed for what, with what idevice said of it, in the kernel log; frees
// the error. The read's or write's error.
static int Failed(const char *what, const char *step, IdeviceFfiError *error) {
    printk("device services: %s: %s: %s (code %d, sub-code %d)\n", what, step,
           error->message != NULL ? error->message : "no message", error->code, error->sub_code);
    idevice_error_free(error);
    return _EIO;
}

// body on queue, which the caller waits for: what it returns, or the error of
// the signal that ended the wait, or _ETIMEDOUT once seconds have passed (0:
// no end) while body goes on
static int RunWaitingOn(dispatch_queue_t queue, long seconds, int (^body)(void)) {
    // static: a wait a signal or the time ended leaves, and the body still notifies
    static lock_t services_lock = LOCK_INITIALIZER;
    static cond_t services_cond = COND_INITIALIZER;
    __block int result = 0;
    __block BOOL done = NO;
    dispatch_async(queue, ^{
        int outcome = body();
        lock(&services_lock);
        result = outcome;
        done = YES;
        notify(&services_cond);   // every waiter: each looks at its own done
        unlock(&services_lock);
    });
    struct timespec end;
    clock_gettime(CLOCK_MONOTONIC, &end);
    end.tv_sec += seconds;
    lock(&services_lock);
    while (!done) {
        struct timespec left = {0, 0}, now;
        if (seconds != 0) {
            clock_gettime(CLOCK_MONOTONIC, &now);
            left.tv_sec = end.tv_sec - now.tv_sec;
            left.tv_nsec = end.tv_nsec - now.tv_nsec;
            if (left.tv_nsec < 0) {
                left.tv_sec--;
                left.tv_nsec += 1000000000;
            }
            if (left.tv_sec < 0) {
                unlock(&services_lock);
                return _ETIMEDOUT;
            }
        }
        int err = wait_for(&services_cond, &services_lock, seconds != 0 ? &left : NULL);
        if (err == _ETIMEDOUT)
            continue;   // the time checked above
        if (err < 0) {
            unlock(&services_lock);
            return err;
        }
    }
    unlock(&services_lock);
    return result;
}

// body on the services' queue, one at a time, waited for with no end
static int RunWaiting(int (^body)(void)) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("app.ish.DeviceServices", DISPATCH_QUEUE_SERIAL);
    });
    return RunWaitingOn(queue, 0, body);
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

static int RemoveCrashReport(const char *bytes, size_t size) {
    if (!DeviceServices.programsAllowed)
        return _EACCES;
    NSString *name = WrittenText(bytes, size);
    if (name.length == 0)
        return _EINVAL;
    return RunWaiting(^int {
        AdapterHandle *adapter = NULL;
        RsdHandshakeHandle *handshake = NULL;
        CrashReportCopyMobileHandle *client = NULL;
        int result = ConnectCrashReports("a crash report", &adapter, &handshake, &client);
        if (result < 0)
            return result;
        IdeviceFfiError *error = crash_report_client_remove(client, name.UTF8String);
        if (error != NULL)
            result = Failed(name.UTF8String, "not removed", error);
        crash_report_client_free(client);
        rsd_handshake_free(handshake);
        adapter_free(adapter);
        return result;
    });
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

#pragma mark The device's processes

// The most of an unknown value's bytes the kernel log is given, as hex
static const uint32_t kSampledHexMax = 2048;

// A sampled attribute's value as a line has it: a number as it is, a name
// with no tab or newline to cut the line, none as "-". None is NSNull, which
// ns-keyed-archive leaves as the object's own dictionary, its $class (a UID)
// alone: every process's cpuUsage in a capture's first sample, there being
// no sample before it to count from (2026-12-01, {"$class": UID(633)}).
// A value of another kind stands as <type N>, and the first of each
// attribute in a capture is said in the kernel log, whole, as a binary plist
// in hex. Not as XML: plist_ffi's plist_to_xml unwraps the plist writer's
// result in an extern "C" function, and the XML writer refuses a UID, as in
// an object of a class ns-keyed-archive doesn't know; the panic aborted the
// app (2026-12-01, twice). The binary writer takes every kind.
static void AppendSampled(NSMutableString *line, plist_t value, const char *attribute,
                          NSMutableSet<NSString *> *unknownSaid) {
    plist_type type = plist_get_node_type(value);
    switch (type) {
        case PLIST_INT: {
            int64_t number = 0;
            plist_get_int_val(value, &number);
            [line appendFormat:@"%lld", (long long) number];
            return;
        }
        case PLIST_REAL: {
            double number = 0;
            plist_get_real_val(value, &number);
            [line appendFormat:@"%.6g", number];
            return;
        }
        case PLIST_BOOLEAN: {
            uint8_t flag = 0;
            plist_get_bool_val(value, &flag);
            [line appendString:flag ? @"1" : @"0"];
            return;
        }
        case PLIST_STRING: {
            char *text = NULL;
            plist_get_string_val(value, &text);
            NSString *name = text != NULL ? @(text) : @"";
            plist_mem_free(text);
            name = [name stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
            [line appendString:[name stringByReplacingOccurrencesOfString:@"\n" withString:@" "]];
            return;
        }
        case PLIST_DICT: {
            plist_t classRef = plist_dict_get_item(value, "$class");
            if (plist_dict_get_size(value) == 1 && classRef != NULL && plist_get_node_type(classRef) == PLIST_UID) {
                [line appendString:@"-"];
                return;
            }
            break;
        }
        default:
            break;
    }
    [line appendFormat:@"<type %d>", (int) type];
    NSString *said = [NSString stringWithFormat:@"%s %d", attribute, (int) type];
    if ([unknownSaid containsObject:said])
        return;
    [unknownSaid addObject:said];
    char *bin = NULL;
    uint32_t length = 0;
    plist_to_bin(value, &bin, &length);
    NSMutableString *hex = [NSMutableString new];
    for (uint32_t i = 0; i < MIN(length, kSampledHexMax); i++)
        [hex appendFormat:@"%02x", (uint8_t) bin[i]];
    plist_mem_free(bin);
    printk("device services: the processes: %s is of type %d, %u bytes as a binary plist%s: %s\n", attribute,
           (int) type, length, length > kSampledHexMax ? " (the first 2048 here)" : "", hex.UTF8String);
}

// Where a capture of the processes is, for the kernel log when it takes too
// long: the step it waits in
static const char *_Atomic processesStep = "none";

// "SECONDS ATTRIBUTE...": the processes sampled by sysmontap once a second for
// so many seconds, each attribute named one the device has
// (device_info_sysmon_process_attributes; a name it has not is said in the
// kernel log with those it has). sysmontap is asked for all the attributes it
// has of the processes and of the system, as pymobiledevice3 asks it: with
// three of the processes' and none of the system's it sent no sample, the
// capture waiting till the app was ended (2026-12-01). What a read gives: a
// line of the attributes, then each sample's line ("sample N") and a line a
// process, its pid and the attributes' values in their order, a tab between
// each two. One capture at a time: another written meanwhile is _EBUSY (two
// at once, the second's tunnel waited on its handshake for good, 2026-12-01).
// Given SECONDS and 20 more, on a thread of its own: one that waits on past
// that is left to itself, and holds back neither the next capture nor the
// other services.
static int CaptureProcesses(const char *bytes, size_t size) {
    static atomic_bool capturing;
    if (!DeviceServices.programsAllowed)
        return _EACCES;
    NSArray<NSString *> *words = [[WrittenText(bytes, size) componentsSeparatedByCharactersInSet:
                                   NSCharacterSet.whitespaceCharacterSet]
                                  filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
    if (words.count < 2)
        return _EINVAL;
    NSScanner *scanner = [NSScanner scannerWithString:words[0]];
    long seconds = 0;
    if (![scanner scanInteger:&seconds] || !scanner.atEnd || seconds < 1 || seconds > kProcessesSecondsMax)
        return _EINVAL;
    NSArray<NSString *> *attributes = [words subarrayWithRange:NSMakeRange(1, words.count - 1)];
    if (atomic_exchange(&capturing, true))
        return _EBUSY;
    __block NSMutableString *samples = [NSMutableString new];
    int err = RunWaitingOn(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), seconds + 20, ^int {
        AdapterHandle *adapter = NULL;
        RsdHandshakeHandle *handshake = NULL;
        processesStep = "the tunnel";
        int result = Connect("the processes", &adapter, &handshake);
        if (result < 0)
            return result;
        RemoteServerHandle *server = NULL;
        DeviceInfoHandle *info = NULL;
        SysmontapHandle *tap = NULL;
        char **processNames = NULL, **systemNames = NULL;
        uintptr_t processCount = 0, systemCount = 0;
        processesStep = "instruments' device info";
        IdeviceFfiError *error = remote_server_connect_rsd(adapter, handshake, &server);
        if (error != NULL) {
            result = Failed("the processes", "instruments' remote server not reached", error);
        } else if ((error = device_info_new(server, &info)) != NULL) {
            result = Failed("the processes", "instruments' device info not reached", error);
        } else if ((error = device_info_sysmon_process_attributes(info, &processNames, &processCount)) != NULL) {
            result = Failed("the processes", "the attributes it samples of a process not told", error);
        } else if ((error = device_info_sysmon_system_attributes(info, &systemNames, &systemCount)) != NULL) {
            result = Failed("the processes", "the attributes it samples of the system not told", error);
        }
        // Each attribute asked for: its place among all of them
        NSMutableArray<NSString *> *known = [NSMutableArray new];
        for (uintptr_t i = 0; i < processCount; i++)
            [known addObject:@(processNames[i])];
        NSUInteger places[attributes.count];
        for (NSUInteger a = 0; result == 0 && a < attributes.count; a++) {
            places[a] = [known indexOfObject:attributes[a]];
            if (places[a] == NSNotFound) {
                printk("device services: the processes: no attribute %s; the device samples: %s\n",
                       attributes[a].UTF8String, [known componentsJoinedByString:@" "].UTF8String);
                result = _EINVAL;
            }
        }
        IdeviceSysmontapConfig config = {
            .interval_ms = 1000,
            .process_attributes = (const char *const *) processNames,
            .process_attributes_count = processCount,
            .system_attributes = (const char *const *) systemNames,
            .system_attributes_count = systemCount,
        };
        if (result == 0) {
            processesStep = "sysmontap's start";
            if ((error = sysmontap_new(server, &tap)) != NULL)
                result = Failed("the processes", "sysmontap not reached", error);
            else if ((error = sysmontap_set_config(tap, &config)) != NULL)
                result = Failed("the processes", "sysmontap not configured", error);
            else if ((error = sysmontap_start(tap)) != NULL)
                result = Failed("the processes", "sysmontap not started", error);
        }
        if (result == 0)
            [samples appendFormat:@"pid\t%@\n", [attributes componentsJoinedByString:@"\t"]];
        // A sample with the processes each second; one of the system's alone,
        // if any, passed over, but not without end
        long read = 0;
        NSMutableSet<NSString *> *unknownSaid = [NSMutableSet new];
        for (long n = 1; result == 0 && n <= seconds;) {
            plist_t processes = NULL;
            processesStep = "a sample";
            if ((error = sysmontap_next_sample(tap, &processes, NULL, NULL)) != NULL) {
                result = Failed("the processes", "a sample not read", error);
                break;
            }
            if (++read > 3 * seconds) {
                printk("device services: the processes: %ld samples read, %ld with the processes\n", read, n - 1);
                plist_free(processes);
                result = _EIO;
                break;
            }
            if (processes == NULL)
                continue;
            [samples appendFormat:@"sample %ld\n", n++];
            // idevice's plist (plist_ffi 0.1.6, dict.rs): the iterator a node
            // of its own, freed as one (it has no plist_dict_free_iter); the
            // end an item of NULL, the key then left as it was
            plist_dict_iter iter = NULL;
            plist_dict_new_iter(processes, &iter);
            for (;;) {
                char *pid = NULL;
                plist_t values = NULL;
                plist_dict_next_item(processes, iter, &pid, &values);
                if (values == NULL)
                    break;
                NSMutableString *line = [NSMutableString stringWithUTF8String:pid];
                plist_mem_free(pid);
                uint32_t count = plist_array_get_size(values);
                if (count != processCount)
                    printk("device services: the processes: %s's sample has %u values of %lu attributes\n",
                           line.UTF8String, count, (unsigned long) processCount);
                for (NSUInteger a = 0; a < attributes.count; a++) {
                    [line appendString:@"\t"];
                    if (places[a] < count)
                        AppendSampled(line, plist_array_get_item(values, (uint32_t) places[a]),
                                      attributes[a].UTF8String, unknownSaid);
                }
                [line appendString:@"\n"];
                [samples appendString:line];
            }
            plist_free((plist_t) iter);
            plist_free(processes);
        }
        processesStep = "sysmontap's stop";
        if (tap != NULL && result == 0 && (error = sysmontap_stop(tap)) != NULL)
            result = Failed("the processes", "sysmontap not stopped", error);
        sysmontap_free(tap);
        if (processNames != NULL)
            device_info_string_array_free(processNames, processCount);
        if (systemNames != NULL)
            device_info_string_array_free(systemNames, systemCount);
        device_info_free(info);
        remote_server_free(server);
        rsd_handshake_free(handshake);
        adapter_free(adapter);
        processesStep = "none";
        return result;
    });
    atomic_store(&capturing, false);
    if (err == _ETIMEDOUT)
        printk("device services: the processes: no end after %ld seconds, waiting in %s\n", seconds + 20,
               processesStep);
    if (err < 0)
        return err;
    @synchronized ([DeviceServices class]) {
        takenProcesses = [samples dataUsingEncoding:NSUTF8StringEncoding];
    }
    return 0;
}

static int GetProcesses(void **text, size_t *size) {
    if (!DeviceServices.programsAllowed)
        return _EACCES;
    @synchronized ([DeviceServices class]) {
        if (takenProcesses == nil)
            return _ENODATA;
        CopyOut(takenProcesses, text, size);
    }
    return 0;
}

@implementation DeviceServices

+ (void)load {
    take_device_screenshot = TakeDeviceScreenshot;
    list_crash_reports = ListCrashReports;
    fetch_crash_report = FetchCrashReport;
    get_crash_report = GetCrashReport;
    remove_crash_report = RemoveCrashReport;
    capture_syslog = CaptureSyslog;
    get_syslog = GetSyslog;
    capture_processes = CaptureProcesses;
    get_processes = GetProcesses;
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
