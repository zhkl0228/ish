#import <Foundation/Foundation.h>

@class UsageSample;
struct task;

// Called by ios_handle_exit with pids_lock held, before the PID can be reused.
void UsageRecordExit(struct task *leader);
// On the history queue. Changing enabled starts a new accounting interval.
UsageSample *UsageSampleProcesses(BOOL enabled);
