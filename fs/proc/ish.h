#ifndef FS_PROC_ISH_H
#define FS_PROC_ISH_H

#include <stddef.h>
#include <stdbool.h>
#include <stdint.h>

struct user_default_key {
    char *name;
    char *underlying_name;
};

extern char **(*get_all_defaults_keys)(void);
extern char *(*get_friendly_name)(const char *name);
extern char *(*get_underlying_name)(const char *name);
extern bool (*get_user_default)(const char *name, char **buffer, size_t *size);
extern bool (*set_user_default)(const char *name, char *buffer, size_t size);
extern bool (*remove_user_default)(const char *name);
extern char *(*get_documents_directory)(void);
// A program's request to open a URL, the bytes written to /proc/ish/open_url:
// the app asks whether to, and opens it if allowed. Returns once that is
// answered: 0 if it was opened, else the error the write gives. NULL in the
// command line tool, which has no one to ask.
extern int (*open_url)(const char *url, size_t size);
// What the screen shows of the app now, a PNG (/proc/ish/screenshot): 0 with
// *png malloc'd for the caller to free, or the error the read gives, _EAGAIN
// while no window of the app is in front, where iOS draws none. NULL in the
// command line tool, which has no windows.
extern int (*take_screenshot)(void **png, size_t *size);
// An action in the app's window (/proc/ish/ui, ish-ui), the bytes written:
// done without animation, it returns once the window shows it, 0, or the
// error the write gives (UIActions.m). NULL in the command line tool.
extern int (*do_ui_action)(const char *action, size_t size);
// The image on the clipboard, a PNG (/proc/ish/clipboard_image): 0 with *png
// malloc'd for the caller to free, or the error the read gives, _ENODATA with
// none there, _EACCES if pasting it was not allowed. NULL in the command line
// tool.
extern int (*get_clipboard_image)(void **png, size_t *size);
// The device's network and power now (/proc/ish/network, /proc/ish/power),
// as text, malloc'd for the caller to free; the network's NULL until iOS has
// said what it is. NULL in the command line tool.
extern char *(*get_network_report)(void);
extern char *(*get_power_report)(void);
// The device and the window of the terminal in front (/proc/ish/device), as
// text in *report, malloc'd for the caller to free: 0, or the error the read
// gives, _EAGAIN while no terminal window is in front. NULL in the command
// line tool.
extern int (*get_device_report)(char **report);
// The tunnel to the device's services the built-in JIT uses (app/BuiltinJIT.m),
// for a program to reach them by (/proc/ish/tunnel, ipa-install): do_tunnel_action
// with the bytes written, "up" or "down", returns once it is done, 0 or the
// error the write gives; get_tunnel_report the text a read gives, malloc'd for
// the caller to free. NULL in the command line tool.
extern char *(*get_tunnel_report)(void);
extern int (*do_tunnel_action)(const char *action, size_t size);
// An app a program signed, installed on this device by the app, natively
// (/proc/ish/install, app/AppInstaller.m, ipa-install): do_app_install with the
// bytes written, the .app's guest path, returns once it is installed, 0, or the
// error the write gives; get_app_install_report the text a read gives,
// malloc'd for the caller to free. NULL in the command line tool.
extern int (*do_app_install)(const char *path, size_t size);
extern char *(*get_app_install_report)(void);
// The device's own services for a program (app/DeviceServices.m), through the
// tunnel it brings up first (/proc/ish/tunnel), which is made over Wi-Fi: each
// 0, or the error, _EACCES while iSH's settings do not let programs use them
// (Settings > Built-in JIT), _ENOTCONN while the tunnel is not up, _EIO if
// the service failed (why in the kernel log). NULL in the command line tool.
// Its whole screen, other apps' too, a PNG (/proc/ish/screen): *png malloc'd
// for the caller to free.
extern int (*take_device_screenshot)(void **png, size_t *size);
// Its crash reports' names, one a line (/proc/ish/crashlogs): *text malloc'd
// for the caller to free.
extern int (*list_crash_reports)(char **text, size_t *size);
// The crash report whose name is written (/proc/ish/crashlog): fetched as the
// write returns, its bytes what a read then gives, *data malloc'd for the
// caller to free (_ENODATA while none has been).
extern int (*fetch_crash_report)(const char *name, size_t size);
extern int (*get_crash_report)(void **data, size_t *size);
// The crash report whose name is written (/proc/ish/crashlog_remove): removed
// as the write returns.
extern int (*remove_crash_report)(const char *name, size_t size);
// Its system log for the seconds written (/proc/ish/syslog): taken as the
// write waits, its lines what a read then gives, *text malloc'd for the
// caller to free (_ENODATA while none has been).
extern int (*capture_syslog)(const char *seconds, size_t size);
extern int (*get_syslog)(void **text, size_t *size);
// Every process of the device, sampled once a second for the seconds written
// with the attributes named after them ("10 pid name cpuUsage"), by
// instruments' sysmontap (/proc/ish/processes): taken as the write waits, the
// samples what a read then gives, *text malloc'd for the caller to free
// (_ENODATA while none have been).
extern int (*capture_processes)(const char *request, size_t size);
extern int (*get_processes)(void **text, size_t *size);
// The processes the meters' details list, those taking the most of the CPUs
// (app/MonitorSampler.m). Each process (its leader) but init and the zombies:
// its pid, when it started (a pid used again is another process: start_ticks
// says which one the others take), its CPU time, all its threads', user and
// system, and its name. Fills up to max; returns how many there are.
struct ish_process {
    int pid;
    uint64_t start_ticks;
    uint64_t cpu_us;
    char comm[16 + 1];
};
size_t ish_processes(struct ish_process *out, size_t max);
// The memory of the process pid in use (resident, as /proc/<pid>/status's
// VmRSS) if it is the one started at start_ticks: bytes, 0 if it is gone
uint64_t ish_process_resident(int pid, uint64_t start_ticks);
// Asks the process pid to end, if it is the one started at start_ticks:
// SIGTERM, as kill does, or forced, SIGKILL. 0, or _ESRCH if it is gone.
int ish_process_end(int pid, uint64_t start_ticks, bool force);

// iOS's thermal state (ProcessInfo's), 0 nominal to 3 critical, which
// /proc/ish/thermal names: a long job can pause while the device is hot. NULL
// in the command line tool, which has none.
extern int (*get_thermal_state)(void);
// The built-in JIT's state as the app has it (app/BuiltinJIT.m), which
// /proc/ish/jit shows after the JIT's own: the device's pairing file, whether
// it is enabled as iSH starts, what it is doing or what came of its last
// attempt, and that attempt's steps. Lines, malloc'd. NULL in the command
// line tool, which has none.
extern char *(*get_builtin_jit_report)(void);

// The app's name and version ("iSH 2.1.0 (806)"), which it sets at its start
// (AppDelegate.m); "" in the command line tool
extern const char *proc_ish_version;

#endif
