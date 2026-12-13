#pragma once

#include <string.h>
#include "kernel/task.h"

// With pids_lock held. A shell can lead the session itself, or be
// BusyBox login's direct child in its own foreground process group.
// A script launched by the shell is a job even when named sh.
static inline bool TerminalIsSessionShell(struct task *leader, int session) {
    if (leader == NULL || leader->zombie || session == 0)
        return false;
    if (leader->pid != session) {
        struct task *parent = leader->parent;
        if (parent == NULL || parent->pid != session)
            return false;
        lock(&parent->general_lock);
        bool login = strcmp(parent->comm, "login") == 0;
        unlock(&parent->general_lock);
        if (!login)
            return false;
    }
    static const char *const shells[] = {"sh", "ash", "bash", "dash", "zsh", "fish", "ksh", "mksh", "busybox"};
    lock(&leader->general_lock);
    bool shell = false;
    for (size_t i = 0; i < sizeof(shells) / sizeof(shells[0]); i++) {
        if (strcmp(leader->comm, shells[i]) == 0) {
            shell = true;
            break;
        }
    }
    unlock(&leader->general_lock);
    return shell;
}
