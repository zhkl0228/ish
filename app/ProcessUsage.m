#import "ProcessUsage.h"
#import "iSH-Swift.h"
#include <mach/mach.h>
#include <mach/mach_time.h>
#include "kernel/task.h"

// Each counter belongs to a process, including all its threads. The final
// count comes from the exit hook, even for processes shorter than one poll.
// All of this state is protected by pids_lock. Do not allocate, dispatch or
// touch the history files on the exit path.
static bool recording;
static struct usage_baseline {
    uint64_t start, cpu;
} previous[MAX_PID + 1];

#define USAGE_SLOTS 256
struct usage_entry {
    char name[sizeof(((struct task *)0)->comm) + 1];
    uint64_t cpu;
};
struct usage_counts {
    struct usage_entry entries[USAGE_SLOTS];
    uint64_t other;
};
static struct usage_counts pending;

static void add_cpu(struct task *task, struct rusage_ usage, bool final) {
    uint64_t cpu = (uint64_t) (usage.utime.sec + usage.stime.sec) * 1000000 +
            usage.utime.usec + usage.stime.usec;
    struct usage_baseline *last = &previous[task->pid];
    uint64_t before = last->start == task->start_ticks ? last->cpu : 0;
    // A live reading can drop if a thread is leaving or its Mach port
    // cannot be queried. Keep the high water mark until the process exits.
    if (!final)
        *last = (struct usage_baseline) {task->start_ticks, MAX(cpu, before)};
    else if (last->cpu)
        last->cpu = 0;
    if (cpu <= before)
        return;

    uint32_t hash = 0;
    for (size_t i = 0; i < sizeof(task->comm) && task->comm[i]; i++)
        hash = hash * 33 + (unsigned char) task->comm[i];
    for (size_t probe = 0; probe < USAGE_SLOTS; probe++) {
        struct usage_entry *entry = &pending.entries[(hash + probe) % USAGE_SLOTS];
        if (entry->cpu == 0)
            memcpy(entry->name, task->comm, sizeof(task->comm));
        if (strncmp(entry->name, task->comm, sizeof(task->comm)) == 0) {
            entry->cpu += cpu - before;
            return;
        }
    }
    pending.other += cpu - before;
}

void UsageRecordExit(struct task *leader) {
    if (recording)
        add_cpu(leader, leader->group->rusage, true);
}

UsageSample *UsageSampleProcesses(BOOL enabled) {
    struct usage_counts counts;
    lock(&pids_lock);
    // Include the running processes' final deltas when recording stops.
    if (enabled || recording) {
        for (int pid = 1; pid <= MAX_PID; pid++) {
            struct task *task = pid_get_task(pid);
            // A leader that called pthread_exit can still have live threads.
            if (task == NULL || task->tgid != pid || task->group == NULL)
                continue;
            struct rusage_ usage = rusage_of_group(task->group);
            lock(&task->general_lock);
            add_cpu(task, usage, false);
            unlock(&task->general_lock);
        }
    }
    if (recording && !enabled)
        memset(previous, 0, sizeof(previous));
    recording = enabled;
    counts = pending;
    memset(&pending, 0, sizeof(pending));
    unlock(&pids_lock);

    // The app-wide Mach energy counter is in nJ. The two CPU counters
    // are in timebase ticks, unlike the guest's rusage microseconds.
    task_power_info_v2_data_t info = {};
    mach_msg_type_number_t size = TASK_POWER_INFO_V2_COUNT;
    uint64_t cpu = 0, energy = 0;
    if (task_info(mach_task_self(), TASK_POWER_INFO_V2, (task_info_t) &info, &size) == KERN_SUCCESS) {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb);
        uint64_t ticks = info.cpu_energy.total_user + info.cpu_energy.total_system;
        cpu = (__uint128_t) ticks * tb.numer / tb.denom / 1000;
        energy = info.task_energy;
    }
    NSMutableDictionary<NSString *, NSNumber *> *times = [NSMutableDictionary new];
    for (size_t i = 0; i < USAGE_SLOTS; i++) {
        struct usage_entry *entry = &counts.entries[i];
        if (entry->cpu == 0)
            continue;
        // Linux comm can end partway through a UTF-8 character.
        NSString *name = [NSString stringWithUTF8String:entry->name];
        if (name.length > 0)
            times[name] = @(times[name].unsignedLongLongValue + entry->cpu);
        else
            counts.other += entry->cpu;
    }
    if (counts.other)
        times[@""] = @(counts.other);
    return [[UsageSample alloc] initWithCPU:cpu energy:energy processes:times];
}
