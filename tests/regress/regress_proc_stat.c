// Regression test for /proc/stat's cpu line and btime.
//
// iSH's cpu line had four of Linux's ten fields. procps-ng 4 refuses one with
// fewer than eight, and then ps fails: "Unable to get system boot time",
// with the first process half printed. On a Linux host three of the four
// were the host's in the wrong order (its idle time as nice). There were no
// per-CPU lines (htop and psutil count CPUs by them), and none of intr,
// ctxt, processes, procs_running, procs_blocked and softirq.
//
// Prints one line per case and "N passed, M failed". Natively passes.
//
// Build: aarch64-linux-musl-gcc -static -O0 -o regress_proc_stat regress_proc_stat.c

#include <signal.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <sys/sysinfo.h>
#include <sys/wait.h>
#include <unistd.h>

static long long processes_now(void) {
    FILE *f = fopen("/proc/stat", "r");
    char line[512];
    long long processes = -1;
    while (fgets(line, sizeof(line), f) != NULL)
        sscanf(line, "processes %lld", &processes);
    fclose(f);
    return processes;
}

static int passed, failed;

static void check(const char *name, int ok, const char *detail) {
    if (ok) {
        passed++;
        printf("PASS %s\n", name);
    } else {
        failed++;
        printf("FAIL %s: %s\n", name, detail);
    }
}

// In a fresh guest the only runnable task at the first sample is the
// spinning child. The second sample has none, even with the child alive.
static void check_load(void) {
    pid_t child = fork();
    if (child == 0)
        for (;;) {}
    if (child < 0) {
        check("fork load worker", 0, "fork failed");
        return;
    }
    sleep(6);
    kill(child, SIGSTOP);
    waitpid(child, NULL, WUNTRACED);
    struct sysinfo busy = {0}, idle = {0};
    int rc = sysinfo(&busy);
    char detail[256];
    snprintf(detail, sizeof(detail), "loads %lu %lu %lu", busy.loads[0], busy.loads[1], busy.loads[2]);
    // 65536 * (1 - exp(-5 / window_seconds)), rounded to the nearest unit.
    check("one runnable guest thread for one sample", rc == 0 &&
          busy.loads[0] == 5240 && busy.loads[1] == 1083 && busy.loads[2] == 363, detail);
    FILE *f = fopen("/proc/loadavg", "r");
    char line[128] = "";
    if (f != NULL) {
        fgets(line, sizeof(line), f);
        fclose(f);
    }
    const char expected[] = "0.08 0.02 0.01 1/2 ";
    check("loadavg matches sysinfo and excludes the stopped worker",
          strncmp(line, expected, sizeof(expected) - 1) == 0, line);
    sleep(6);
    rc = sysinfo(&idle);
    kill(child, SIGKILL);
    waitpid(child, NULL, 0);
    snprintf(detail, sizeof(detail), "loads %lu %lu %lu", idle.loads[0], idle.loads[1], idle.loads[2]);
    check("all three loads decay while idle", rc == 0 &&
          idle.loads[0] > 0 && idle.loads[0] < busy.loads[0] &&
          idle.loads[1] > 0 && idle.loads[1] < busy.loads[1] &&
          idle.loads[2] > 0 && idle.loads[2] < busy.loads[2], detail);
}

int main(int argc, char **argv) {
    char detail[600];
    long long processes_before = processes_now();
    pid_t child = fork();
    if (child == 0)
        _exit(0);
    waitpid(child, NULL, 0);

    FILE *f = fopen("/proc/stat", "r");
    char line[512];
    int fields = 0, cpu_lines = 0, cpu_lines_short = 0;
    char cpu_line[sizeof(line)] = "";
    unsigned long long idle = 0, idle_sum = 0;
    long long btime = -1, processes = -1, running = -1, blocked = -1, ctxt = -1, intr = -1, softirq = -1;
    while (fgets(line, sizeof(line), f) != NULL) {
        unsigned long long v[11];
        unsigned cpu;
        if (strncmp(line, "cpu ", 4) == 0) {
            fields = sscanf(line, "cpu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu",
                            &v[0], &v[1], &v[2], &v[3], &v[4], &v[5], &v[6], &v[7], &v[8], &v[9], &v[10]);
            idle = v[3];
            strcpy(cpu_line, line);
        } else if (strncmp(line, "cpu", 3) == 0) {
            cpu_lines++;
            if (sscanf(line, "cpu%u %llu %llu %llu %llu %llu %llu %llu %llu %llu %llu", &cpu,
                       &v[0], &v[1], &v[2], &v[3], &v[4], &v[5], &v[6], &v[7], &v[8], &v[9]) != 11)
                cpu_lines_short++;
            idle_sum += v[3];
        }
        sscanf(line, "btime %lld", &btime);
        sscanf(line, "processes %lld", &processes);
        sscanf(line, "procs_running %lld", &running);
        sscanf(line, "procs_blocked %lld", &blocked);
        sscanf(line, "ctxt %lld", &ctxt);
        sscanf(line, "intr %lld", &intr);
        sscanf(line, "softirq %lld", &softirq);
    }
    fclose(f);
    snprintf(detail, sizeof(detail), "%d fields: %s", fields, cpu_line);
    check("cpu line: Linux's ten fields", fields == 10, detail);

    long online = sysconf(_SC_NPROCESSORS_ONLN);
    snprintf(detail, sizeof(detail), "%d cpuN lines (%d short), %ld CPUs online", cpu_lines, cpu_lines_short, online);
    check("a cpuN line per CPU, ten fields each", cpu_lines == online && cpu_lines_short == 0, detail);

    // read moments apart: a few ticks per CPU
    unsigned long long slack = 10 * cpu_lines + idle / 100;
    snprintf(detail, sizeof(detail), "cpu idle %llu, sum of cpuN idle %llu", idle, idle_sum);
    check("cpu line's idle is the CPUs' idle (fields in order)",
          idle + slack >= idle_sum && idle_sum + slack >= idle, detail);

    snprintf(detail, sizeof(detail), "intr %lld ctxt %lld processes %lld procs_running %lld procs_blocked %lld softirq %lld",
             intr, ctxt, processes, running, blocked, softirq);
    check("intr, ctxt, processes, procs_running, procs_blocked, softirq",
          intr >= 0 && ctxt > 0 && processes >= 0 && running >= 1 && blocked >= 0 && softirq >= 0, detail);
    snprintf(detail, sizeof(detail), "processes %lld before a fork, %lld after", processes_before, processes);
    check("processes counts forks", processes > processes_before, detail);

    FILE *uptime_file = fopen("/proc/uptime", "r");
    double uptime = -1;
    if (uptime_file != NULL) {
        fscanf(uptime_file, "%lf", &uptime);
        fclose(uptime_file);
    }
    long long now = time(NULL);
    snprintf(detail, sizeof(detail), "btime %lld, uptime %.2f, now %lld", btime, uptime, now);
    check("btime plus /proc/uptime reaches the current time",
          btime > 0 && uptime >= 0 && btime + uptime >= now - 2 && btime + uptime <= now + 2, detail);

    struct sysinfo info = {0};
    int rc = sysinfo(&info);
    snprintf(detail, sizeof(detail), "sysinfo uptime %ld, /proc/uptime %.2f", info.uptime, uptime);
    check("sysinfo and /proc/uptime agree",
          rc == 0 && uptime >= 0 && info.uptime >= uptime - 1 && info.uptime <= uptime + 2, detail);
    if (argc > 1 && strcmp(argv[1], "--fresh-boot") == 0) {
        snprintf(detail, sizeof(detail), "/proc/uptime %.2f", uptime);
        check("a new iSH instance has a recent boot time", uptime >= 0 && uptime < 30, detail);
        check_load();
    }

    printf("%d passed, %d failed\n", passed, failed);
    return failed != 0;
}
