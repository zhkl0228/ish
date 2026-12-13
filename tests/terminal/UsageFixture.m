#import "TTYFixture.h"
#import "iSH-Swift.h"
#import "ProcessUsage.h"
#import <QuartzCore/QuartzCore.h>
#include <mach/mach.h>
#include "kernel/task.h"

// Exercise the real PID sweep and exit accounting without booting Linux.
lock_t pids_lock = LOCK_INITIALIZER;
static struct tgroup group;
static struct task leader = {.pid = 42, .tgid = 42, .general_lock = LOCK_INITIALIZER, .group = &group};
static bool running;
static int threads;

struct task *pid_get_task(dword_t id) {
    return id == leader.pid && running ? &leader : NULL;
}

struct rusage_ rusage_of_group(struct tgroup *process) {
    if (threads == 0)
        return process->rusage;
    struct rusage_ usage = {};
    for (int i = 0; i < threads; i++) {
        thread_basic_info_data_t info;
        mach_msg_type_number_t size = THREAD_BASIC_INFO_COUNT;
        kern_return_t err = thread_info(pthread_mach_thread_np(pthread_self()), THREAD_BASIC_INFO,
                                        (thread_info_t) &info, &size);
        if (err != KERN_SUCCESS)
            [NSException raise:NSInternalInconsistencyException format:@"Cannot read thread CPU time: %d", err];
        usage.utime.usec += info.user_time.microseconds + info.system_time.microseconds;
        usage.utime.sec += info.user_time.seconds + info.system_time.seconds;
    }
    return usage;
}

@implementation UsageFixture

+ (void)process:(NSString *)name started:(uint64_t)ticks cpu:(uint64_t)cpu exiting:(BOOL)exiting {
    lock(&pids_lock);
    running = !exiting;
    snprintf(leader.comm, sizeof(leader.comm), "%s", name.UTF8String);
    leader.start_ticks = ticks;
    group.rusage.utime.sec = cpu / 1000000;
    group.rusage.utime.usec = cpu % 1000000;
    if (exiting)
        UsageRecordExit(&leader);
    unlock(&pids_lock);
}

+ (NSDictionary<NSString *, NSNumber *> *)sample:(BOOL)enabled {
    return UsageSampleProcesses(enabled).processes;
}

+ (void)benchmark {
    [self process:@"codex" started:1 cpu:0 exiting:NO];
    threads = 32;
    [self sample:YES];
    double start = CACurrentMediaTime();
    for (int i = 0; i < 500; i++) {
        @autoreleasepool {
            UsageSampleProcesses(YES);
        }
    }
    double scan = (CACurrentMediaTime() - start) * 1e6 / 500;
    threads = 0;
    group.rusage.utime.usec = 10;
    lock(&pids_lock);
    start = CACurrentMediaTime();
    for (int i = 0; i < 100000; i++)
        UsageRecordExit(&leader);
    double exit = (CACurrentMediaTime() - start) * 1e9 / 100000;
    unlock(&pids_lock);
    running = false;
    [self sample:NO];
    NSLog(@"USAGEBENCH scan_32_thread_queries_us=%.2f exit_ns=%.2f", scan, exit);
}

@end
