// Native JIT for the ARM64 guest -- see jit.h. Built only with -Djit=true.

#if !defined(__aarch64__) || !(defined(__APPLE__) || defined(__linux__))
#error "the ARM64 JIT needs an arm64 host, Apple or Linux"
#endif

#ifdef __APPLE__
#include <TargetConditionals.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#include <mach/mach_error.h>
#include <sys/sysctl.h>
#if !TARGET_OS_OSX
#include <os/proc.h>
#endif
#else
// Linux maps the code region twice from one memfd, writable and executable
// (map_dual), as iOS does with vm_remap: no MAP_JIT, no debugger to ask.
#define _GNU_SOURCE
#include <sys/auxv.h>
#define TARGET_OS_OSX 0
#endif
#include <errno.h>
#include <stdarg.h>
#include <unistd.h>
#include <dlfcn.h>
#include <fnmatch.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/ucontext.h>
#include <time.h>
#include "asbestos/guest-arm64/jit.h"
#include "asbestos/guest-arm64/aot.h"
#include "asbestos/guest-arm64/fpcr.h"
#include "simd-native.h"
#include "simd-structure.h"
#include "asbestos/asbestos.h"
#include "asbestos/frame.h"
#include "emu/arch/arm64/decode.h"
#include "emu/cpu.h"
#include "emu/mmu.h"
#include "emu/tlb.h"
#include "kernel/fs.h"
#include "kernel/memory.h"
#include "kernel/mm.h"
#include "cpu-offsets.h"

// A signal context's registers (as host_fault.c reads them)
#ifdef __APPLE__
#define UC_X(uc, n) ((uc)->uc_mcontext->__ss.__x[n])
#define UC_PC(uc) ((uc)->uc_mcontext->__ss.__pc)
#define UC_SP(uc) ((uc)->uc_mcontext->__ss.__sp)
#else
#define UC_X(uc, n) ((uc)->uc_mcontext.regs[n])
#define UC_PC(uc) ((uc)->uc_mcontext.pc)
#define UC_SP(uc) ((uc)->uc_mcontext.sp)
static void sys_icache_invalidate(void *start, size_t len) {
    __builtin___clear_cache((char *) start, (char *) start + len);
}
#endif

extern void jit_fiber_ret(void) __asm("fiber_ret");
extern void jit_fiber_ret_chain(void) __asm("fiber_ret_chain");

// ---------------------------------------------------------------- options

static bool jit_on;       // ISH_JIT=0 turns the translator off
static bool link_off;     // ISH_JIT_LINK=0: no direct links between blocks
static bool loop_off;     // ISH_JIT_LOOP=0: no register promotion in self-loops
static bool ss_off;       // ISH_JIT_SS=0: calls and returns without the frame's shadow stack (emit_ss_call())
static unsigned simd_features;
static bool simd_on;      // ISH_JIT_SIMD=0: leave SIMD/FP instructions to the gadgets
static bool pin_on;       // ISH_JIT_PIN=0: no guest registers pinned in host registers
static bool pic_on;       // ISH_JIT_PIC=1: position-independent code (see "PIC" below)
static bool cm_on;        // collect a native code map
static bool aot_only;     // ISH_JIT_AOT_ONLY=1: install AOT translations, translate nothing
                          // (what a build without the JIT would run)
static bool aot_only_forced;   // by ISH_JIT_AOT_ONLY=1, not by having no code region
// New blocks snapshot the threshold. The counting gadget only decrements.
static _Atomic uint32_t jit_hot_runs = 8;
static _Atomic uint32_t jit_rehot_runs;
// jit_on and aot_only change once after the start, when a code region comes
// (jit_region_now()): read with acquire, they say the region and its stubs
// are there
static inline bool flag(const bool *f) {
    return __atomic_load_n(f, __ATOMIC_ACQUIRE);
}

static bool env_off(const char *name) {
    const char *v = getenv(name);
    return v && (!strcmp(v, "0") || !strcmp(v, "off"));
}

static uint32_t env_runs(const char *name, uint32_t initial) {
    const char *value = getenv(name);
    if (!value)
        return initial;
    char *end;
    unsigned long runs = strtoul(value, &end, 10);
    if (*value && !*end && runs <= UINT32_MAX)
        return (uint32_t) runs;
    fprintf(stderr, "JIT: invalid run count %s=%s, using %u\n", name, value, initial);
    return initial;
}

// ---------------------------------------------------------------- stats

static _Atomic uint64_t st_blocks, st_segments, st_units, st_bytes, st_ticks;
// What the meters' share is of (jit_block_counts): the blocks decided, native
// code or gadgets for good, as they were compiled or when hot, and of them
// those with native code. One left till it is hot is decided then, or never
// (code that runs once or twice).
static _Atomic uint64_t st_decided, st_native_blocks;
// Hot translation: the blocks left till they are hot, and of them those
// translated when hot (and with native code)
static _Atomic uint64_t st_later, st_hot, st_hot_native, st_hot_reused;
static _Atomic uint64_t st_reheat, st_reheat_native;

static double jit_ticks_ms(uint64_t ticks) {
    uint64_t hz;
    __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(hz));
    return hz ? (double) ticks * 1e3 / (double) hz : 0;
}
static _Atomic uint64_t st_unsupported_insns, st_fail_regs;
static _Atomic uint64_t st_block_ends, st_block_end_fail, st_links, st_loops;
static _Atomic uint64_t st_shared, st_aot, st_aot_moved, st_aot_busy, st_aot_fixed;
static _Atomic uint64_t st_find_ticks;   // jit_ticks() spent in aot_lookup()
static _Atomic uint64_t st_tlb_reused;   // accesses whose TLB check reuses the last one's entry
static _Atomic uint64_t st_tlb_sp;       // sp accesses whose TLB check takes the frame's sp_entry
static _Atomic uint64_t st_ss_calls, st_ss_rets;   // calls made with a host bl, rets with a host ret

// ---------------------------------------------------------------- code region
//
// One region, bump-allocated and never freed. Every write goes through
// install_code() / patch_insn(), so the code is only ever written through
// `region + rw_delta`:
// - MAP_JIT (macOS): rw_delta = 0 and the thread toggles the region between
//   writable and executable (pthread_jit_write_protect_np).
// - Dual mapping (iOS, or ISH_JIT_DUALMAP=1 on macOS): a second, writable
//   view of the same pages; the executable view is never writable.
//
// Its size is set before it is made (jit_set_region_mb(), the app's setting;
// ISH_JIT_REGION_MB): on iOS 26 with TXM the debugger allocates it once, as
// iSH starts, and none comes after. A `b` reaches +-128MB, so the region is
// cut into arenas of 128MB at most (normally 8MB, see region_config),
// each beginning with its own copy of the shared stubs (arena_floor bytes):
// code placed in an arena branches to its stubs only, and is placed whole in
// one, never across two. The native dispatch's test of whether a code-stream
// word is native code takes a dispatch base (dispatch_base_of()), which the
// code is given as it is placed; its window is 128MB from there.
//
// The arenas are used in turn, as a ring. With more than one, the oldest is
// evicted as the one in use nears its end (EVICT_AHEAD of it left), so that
// the next is empty when it is reached: only the blocks with native code in
// it are invalidated (fiber_block's jit_arenas), and only the translations in
// it leave the registry (jit_flush_end()). Should it not be evicted by then,
// the region is flushed whole, as with one arena.

#define REGION_MB_DEFAULT 128u
#define REGION_MB_MAX 4096u
#define ARENA_MB_DEFAULT 8u
#define ARENA_MB_MAX 128u
#define DISPATCH_WINDOW ((size_t) 128 << 20) // emit_native_dispatch_ex: lsr #27
#define EVICT_AHEAD(arena) ((arena) / 8)
static uint8_t *region;   // executable view
static intptr_t rw_delta; // writable view - executable view
static bool dual_map;
static size_t region_size = (size_t) REGION_MB_DEFAULT << 20;   // set as it is made (region_config())
static size_t arena_size = (size_t) ARENA_MB_MAX << 20;
static unsigned n_arenas = 1;
static size_t arena_floor;          // what the stubs take at the start of each arena
static unsigned region_mb_wanted;   // jit_set_region_mb()'s: 0 for REGION_MB_DEFAULT
// Where the next allocation goes, from the region's start: in the arena it is
// in, the one at region_used - 1 (an allocation can end at an arena's end),
// or the next one's after its stubs
static _Atomic size_t region_used;
static _Atomic bool region_full;   // an allocation failed: what came after runs as gadgets
// Whether an arena may have code: it was allocated in since it was last
// evicted, or since the region was flushed (the first one then)
static _Atomic bool arena_held[JIT_MAX_ARENAS];
// The arena to evict, -1 none: the one after the arena in use, asked for by
// region_alloc() as that one nears its end, done by asbestos_jit_flush()
static _Atomic int evict_wanted = -1;
static uint64_t eviction_started;   // exclusive to the thread that claimed this eviction
static _Atomic uint64_t st_evictions;
struct eviction_time {
    _Atomic uint64_t total, longest;
};
static struct eviction_time eviction, grace_wait, reclaim, registry;
static _Atomic uint64_t st_evict_buckets, st_evict_entries, st_evict_links;

// Only the thread holding the eviction claim updates these counters.
static void note_time(struct eviction_time *stat, uint64_t ticks) {
    atomic_fetch_add_explicit(&stat->total, ticks, memory_order_relaxed);
    if (ticks > atomic_load_explicit(&stat->longest, memory_order_relaxed))
        atomic_store_explicit(&stat->longest, ticks, memory_order_relaxed);
}
// make_arena_stubs(): allocations in the arena stub_arena (-1: none) from its
// start, at stub_used
static int stub_arena = -1;
static size_t stub_used;
// A full region is flushed (jit_flush_*: asbestos.c's asbestos_jit_flush) and
// taken from its start again, the stubs of every arena kept (region_floor:
// where the first arena's stubs end): every block is invalidated, translated again
// when it is hot again. It filled for good before: compiling ish with clang
// (libLLVM's code, no image of it) filled 120MB, and every block hot since ran
// as gadgets till the app ended.
static size_t region_floor;
static _Atomic bool flush_wanted;   // the region is full: a flush is asked for
static _Atomic bool flushing;       // till the region is taken from its start: no translation made or reused
static _Atomic uint64_t st_flushes;
static const char *rec_file, *rec_mod;   // recording an AOT image (below)
static unsigned rec_part, rec_parts = 1;   // which 64 KiB stripes of the module to record
// Where the region came from, or why there is none: /proc/ish/jit says it
static char region_how[512];

static void region_none(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void region_none(const char *fmt, ...) {
    va_list args;
    va_start(args, fmt);
    vsnprintf(region_how, sizeof(region_how), fmt, args);
    va_end(args);
    fprintf(stderr, "⚠️  JIT: no code region: %s\n", region_how);
}

#ifndef ISH_JIT_NO_EMIT   // AOT-only builds never map executable memory
// Native dispatch recognizes a 128 MiB window. For a smaller region
// reserve the tail so no gadget can be mistaken for translated code.
static size_t region_window(void) {
    return region_size < DISPATCH_WINDOW ? DISPATCH_WINDOW : region_size;
}

#if defined(__APPLE__) && !TARGET_OS_OSX
// <sys/codesign.h>'s, which the iOS SDK leaves out
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);
#define CS_OPS_STATUS 0
#define CS_DEBUGGED 0x10000000

// Whether iOS lets the process run code it writes: only while a debugger
// has it (CS_DEBUGGED, which stays once one attached). Without one, mapping
// the region and making it executable succeed, but running a page of it is
// a code signing violation the kernel kills the process for at once
// (SIGKILL, "Invalid Page"), no handler called: launched from the home
// screen, iOS 27.2.1.
static bool may_run_written_code(void) {
    uint32_t flags = 0;
    if (csops(getpid(), CS_OPS_STATUS, &flags, sizeof(flags)) != 0) {
        region_none("csops: %s, taken for no debugger", strerror(errno));
        return false;
    }
    if (!(flags & CS_DEBUGGED)) {
        region_none("no debugger has had iSH (CS_DEBUGGED): iOS runs no code written at run time");
        return false;
    }
    return true;
}

// Whether a debugger has the process now (P_TRACED), where CS_DEBUGGED says
// one had it: it stays once the debugger detached
static bool debugger_attached(void) {
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int mib[] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    if (sysctl(mib, 4, &info, &size, NULL, 0) != 0) {
        fprintf(stderr, "⚠️  JIT: sysctl kern.proc.pid: %s, taken for no debugger attached\n", strerror(errno));
        return false;
    }
    return (info.kp_proc.p_flag & P_TRACED) != 0;
}

// The protection all of [addr, addr + size) has, as vm_region reads it back:
// what an mprotect left, which TXM (iOS 26 and later, on A15 and M2 and
// later) does not make executable however it answers. VM_PROT_NONE where
// some of the range is not mapped.
static vm_prot_t range_protection(vm_address_t addr, vm_size_t size) {
    vm_prot_t prot = VM_PROT_ALL;
    vm_address_t at = addr;
    while (at < addr + size) {
        vm_address_t start = at;
        vm_size_t len = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object;
        if (vm_region_64(mach_task_self(), &start, &len, VM_REGION_BASIC_INFO_64, (vm_region_info_t) &info, &count,
                         &object) != KERN_SUCCESS || start > at)
            return VM_PROT_NONE;
        prot &= info.protection;
        at = start + len;
    }
    return prot;
}

// iOS 26's JIT protocol, which the debugger iSH is launched under answers
// (StikDebug's scripts, universal.js; StikJIT): brk #0xf00d, the command in
// x16, its arguments in x0 and x1, the answer in x0; the debugger goes on
// past the brk. If the debugger disconnects, the app's SIGTRAP handler
// returns UINT64_MAX from this instruction (host_fault.c).
#define JIT26_DETACH 0
#define JIT26_PREPARE_REGION 1
__attribute__((noinline)) static uint64_t jit26(uint64_t command, uint64_t arg0, uint64_t arg1) {
    register uint64_t x0 __asm__("x0") = arg0;
    register uint64_t x1 __asm__("x1") = arg1;
    register uint64_t x16 __asm__("x16") = command;
    __asm__ volatile(".private_extern _ish_jit26_breakpoint\n"
                     "_ish_jit26_breakpoint: brk #0xf00d" : "+r"(x0) : "r"(x1), "r"(x16) : "memory");
    return x0;
}

// The region the debugger answered PrepareRegion with, executable, and a
// writable view of it mapped here
static bool map_prepared(uint64_t answer) {
    vm_address_t rx = (vm_address_t) answer;
    vm_prot_t prot = rx != 0 && rx % vm_page_size == 0 ? range_protection(rx, region_size) : VM_PROT_NONE;
    if (!(prot & VM_PROT_EXECUTE)) {
        region_none("the debugger answered JIT26 PrepareRegion (%u MB) with %#llx: not an executable region "
                    "(vm_region: %#x)", (unsigned) (region_size >> 20), (unsigned long long) answer, prot);
        return false;
    }
    vm_address_t rw = 0;
    vm_prot_t cur, max;
    kern_return_t kr = vm_remap(mach_task_self(), &rw, region_size, 0, VM_FLAGS_ANYWHERE, mach_task_self(), rx,
                                false, &cur, &max, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) {
        vm_deallocate(mach_task_self(), rx, region_size);
        region_none("vm_remap of the debugger's region at %#llx: %s", (unsigned long long) answer,
                    mach_error_string(kr));
        return false;
    }
    kr = vm_protect(mach_task_self(), rw, region_size, false, VM_PROT_READ | VM_PROT_WRITE);
    if (kr != KERN_SUCCESS) {
        vm_deallocate(mach_task_self(), rw, region_size);
        vm_deallocate(mach_task_self(), rx, region_size);
        region_none("vm_protect read-write of a view of the debugger's region: %s (its most: %#x)",
                    mach_error_string(kr), max);
        return false;
    }
    region = (uint8_t *) rx;
    rw_delta = (intptr_t) rw - (intptr_t) rx;
    dual_map = true;
    snprintf(region_how, sizeof(region_how), "allocated by the debugger iSH was launched under (JIT26), "
             "a writable view of it mapped by iSH");
    // Reserve any unused tail of a small region (ISH_JIT_REGION_MB).
    size_t tail = region_window() - region_size;
    if (tail != 0) {
        vm_address_t at = rx + region_size;
        kr = vm_allocate(mach_task_self(), &at, tail, VM_FLAGS_FIXED);
        if (kr == KERN_SUCCESS)
            kr = vm_protect(mach_task_self(), at, tail, true, VM_PROT_NONE);
        size_t len = strlen(region_how);
        if (kr == KERN_SUCCESS)
            snprintf(region_how + len, sizeof(region_how) - len, ", the %zu MB after it reserved", tail >> 20);
        else
            snprintf(region_how + len, sizeof(region_how) - len, ", the %zu MB after it not reserved: %s",
                     tail >> 20, mach_error_string(kr));
    }
    return true;
}

// Under TXM no process makes a page executable itself: the debugger allocates
// the region (asked with no address; given one the process mapped, it
// answers that address back and leaves it unusable: Play--CodeGen #34) and
// writes a byte in each of its 16 KB pages, which lets them run. Then it
// detaches, success or not: the pages run for the life of the process, and
// the host faults iSH takes are its own again, not the debugger's.
//
// A byte written in each page makes every page of it dirty: the app's
// footprint, which jetsam and the kernel's memory governor go by
// (AppDelegate's ish_set_memory_status feed), and the memory left to it are
// read before and after, with the time the debugger took, for /proc/ish/jit.
static uint64_t footprint_mb(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t) &info, &count) != KERN_SUCCESS)
        return 0;
    return info.phys_footprint >> 20;
}

static bool map_from_debugger(void) {
    uint64_t footprint_before = footprint_mb(), avail_before = os_proc_available_memory() >> 20;
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    uint64_t answer = jit26(JIT26_PREPARE_REGION, 0, region_size);
    if (answer == UINT64_MAX) {
        region_none("the debugger disconnected before answering JIT26 PrepareRegion");
        return false;
    }
    clock_gettime(CLOCK_MONOTONIC, &t1);
    bool mapped = map_prepared(answer);
    // A prepared region stays valid if the helper has already detached.
    if (jit26(JIT26_DETACH, 0, 0) == UINT64_MAX)
        fprintf(stderr, "JIT: the debugger disconnected before answering JIT26 Detach\n");
    if (mapped) {
        double s = (double) (t1.tv_sec - t0.tv_sec) + (double) (t1.tv_nsec - t0.tv_nsec) * 1e-9;
        size_t len = strlen(region_how);
        snprintf(region_how + len, sizeof(region_how) - len,
                 "; %zu MB asked for in %.1f s, the app's footprint %llu MB before and %llu MB after, "
                 "the memory left to it %llu MB before and %llu MB after",
                 region_size >> 20, s, (unsigned long long) footprint_before, (unsigned long long) footprint_mb(),
                 (unsigned long long) avail_before, (unsigned long long) (os_proc_available_memory() >> 20));
    }
    return mapped;
}
#endif

// Where the code region is to come from: as at a start (iOS 26 asks a
// debugger attached then), from the debugger that has iSH now (JIT26, iOS),
// or mapped here
enum region_from { REGION_AS_AT_START, REGION_FROM_DEBUGGER, REGION_MAPPED_HERE };

static bool map_dual(enum region_from from) {
#ifndef __APPLE__
    if (from == REGION_FROM_DEBUGGER) {
        region_none("only iOS asks a debugger for the code region");
        return false;
    }
    int fd = memfd_create("ish-jit", MFD_CLOEXEC);
    if (fd < 0) {
        region_none("memfd_create: %s", strerror(errno));
        return false;
    }
    if (ftruncate(fd, region_size) < 0) {
        region_none("ftruncate of the memfd: %s", strerror(errno));
        close(fd);
        return false;
    }
    // The executable view at the start of the dispatch's window, the rest of
    // it reserved (region_window())
    size_t window = region_window();
    void *rw = mmap(NULL, region_size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    void *rx = mmap(NULL, window, PROT_NONE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
    if (rx != MAP_FAILED && mmap(rx, region_size, PROT_READ | PROT_EXEC, MAP_SHARED | MAP_FIXED, fd, 0) == MAP_FAILED) {
        int err = errno;
        munmap(rx, window);
        rx = MAP_FAILED;
        errno = err;
    }
    close(fd);
    if (rw == MAP_FAILED || rx == MAP_FAILED) {
        region_none("mmap of the memfd: %s", strerror(errno));
        if (rw != MAP_FAILED)
            munmap(rw, region_size);
        if (rx != MAP_FAILED)
            munmap(rx, window);
        return false;
    }
    region = rx;
    rw_delta = (intptr_t) rw - (intptr_t) rx;
    dual_map = true;
    snprintf(region_how, sizeof(region_how), "mapped by iSH: a writable and an executable view of a memfd");
    return true;
#else
#if !TARGET_OS_OSX
    if (!may_run_written_code())
        return false;
    if (from == REGION_FROM_DEBUGGER)
        return map_from_debugger();
    // A debugger has iSH as it starts: on iOS 26 it is one that answers JIT26
    // (it waits for the requests, and holds the process's faults until the
    // detach). ISH_JIT_ASK_DEBUGGER=0 is for lldb, which does not: Xcode's
    // scheme sets it.
    if (from == REGION_AS_AT_START) {
        if (__builtin_available(iOS 26.0, *)) {
            if (debugger_attached() && !env_off("ISH_JIT_ASK_DEBUGGER"))
                return map_from_debugger();
        }
    }
#else
    if (from == REGION_FROM_DEBUGGER) {
        region_none("only iOS asks a debugger for the code region");
        return false;
    }
#endif
    void *rw = mmap(NULL, region_size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (rw == MAP_FAILED) {
        region_none("mmap: %s", strerror(errno));
        return false;
    }
    // The executable view at the start of the dispatch's window, the rest of
    // it reserved (region_window())
    size_t window = region_window();
    void *reserved = mmap(NULL, window, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (reserved == MAP_FAILED) {
        region_none("mmap of %zu MB reserved: %s", window >> 20, strerror(errno));
        munmap(rw, region_size);
        return false;
    }
    vm_address_t rx = (vm_address_t) reserved;
    vm_prot_t cur, max;
    kern_return_t kr = vm_remap(mach_task_self(), &rx, region_size, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                                mach_task_self(), (vm_address_t) rw, false, &cur, &max, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS) {
        region_none("vm_remap: %s", mach_error_string(kr));
        munmap(reserved, window);
        munmap(rw, region_size);
        return false;
    }
    if (mprotect((void *) rx, region_size, PROT_READ | PROT_EXEC) != 0) {
        region_none("mprotect read-execute: %s", strerror(errno));
        munmap(reserved, window);
        munmap(rw, region_size);
        return false;
    }
#if !TARGET_OS_OSX
    vm_prot_t prot = range_protection(rx, region_size);
    if (!(prot & VM_PROT_EXECUTE)) {
        region_none("iOS left the region iSH made executable without execute (vm_region: %#x), as TXM does "
                    "(iOS 26 and later, on A15 and M2 and later): there only a debugger that answers JIT26 as iSH "
                    "starts gives one (StikDebug, its universal.js)", prot);
        munmap(reserved, window);
        munmap(rw, region_size);
        return false;
    }
#endif
    region = (uint8_t *) rx;
    rw_delta = (intptr_t) rw - (intptr_t) rx;
    dual_map = true;
    snprintf(region_how, sizeof(region_how), "mapped by iSH: a writable and an executable view (vm_remap)");
    return true;
#endif
}

static bool map_jit(void) {
#if TARGET_OS_OSX
    // MAP_JIT memory is placed by the kernel (hints are ignored): the whole
    // dispatch's window (region_window()) is mapped, the code region at its
    // start, the rest never touched.
    void *p = mmap(NULL, region_window(), PROT_READ | PROT_WRITE | PROT_EXEC,
                   MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    if (p == MAP_FAILED) {
        region_none("mmap MAP_JIT: %s", strerror(errno));
        return false;
    }
    region = p;
    snprintf(region_how, sizeof(region_how), "MAP_JIT");
    return true;
#else
    return false;
#endif
}
#endif

// The arena code at p (in the region) is placed in
static unsigned arena_of(const void *p) {
    return (unsigned) (((uintptr_t) p - (uintptr_t) region) / arena_size);
}

// Slide the last windows back into the mapped region. Each still covers
// its entire arena. Smaller arenas must not require extra address space
// past an iOS debugger allocation.
static uintptr_t dispatch_base_of(const void *p) {
    size_t start = (size_t) arena_of(p) * arena_size;
    size_t last = region_size > DISPATCH_WINDOW ? region_size - DISPATCH_WINDOW : 0;
    return (uintptr_t) region + (start < last ? start : last);
}

// The arena (from 0) region_used is in: its allocations end at it
static unsigned arena_at(size_t used) {
    return (unsigned) ((used - 1) / arena_size);
}

static size_t arena_end(unsigned k) {
    size_t end = ((size_t) k + 1) * arena_size;
    return end < region_size ? end : region_size;
}

static __thread struct tlb *cm_tlb; // the compiling thread's TLB (jit_units_begin)

static void request_eviction(unsigned k) {
    int none = -1;
    atomic_compare_exchange_strong(&evict_wanted, &none, (int) k);
    // Return each allocating thread to the between-pass check, even when
    // another requested eviction first. If that thread gets descheduled,
    // the others can fill the arena and force a full flush before it runs.
    cpu_poke(cm_tlb->cpu);
}

// Room for `bytes` in the arena in use, or else after the stubs of the next
// one, the first after the last: an allocation never straddles two arenas, so
// all of it reaches its arena's stubs. The next arena is used only once it is
// empty (evicted). An allocation that leaves less than EVICT_AHEAD of its
// arena asks for the next one's eviction. NULL when there is no room: the
// next arena not evicted yet, or the only arena full: the region is flushed
// whole then (flush_wanted).
static uint8_t *region_alloc(size_t bytes) {
    size_t need = (bytes + 15) & ~(size_t) 15;
    if (stub_arena >= 0) {
        uint8_t *p = region + (size_t) stub_arena * arena_size + stub_used;
        stub_used += need;
        return p;
    }
    size_t off = atomic_load(&region_used);
    for (;;) {
        unsigned k = arena_at(off);
        size_t at = off;
        bool moved = false;
        if (at + need > arena_end(k)) {
            k = (k + 1) % n_arenas;
            if (n_arenas == 1 || atomic_load(&arena_held[k])) {
                region_full = true;
                // a recording keeps what it has: a flush would lose it
                if (!rec_file)
                    atomic_store(&flush_wanted, true);
                return NULL;
            }
            at = (size_t) k * arena_size + arena_floor;
            if (at + need > arena_end(k))
                return NULL;   // more than an arena holds
            moved = true;
        }
        if (!atomic_compare_exchange_weak(&region_used, &off, at + need))
            continue;
        if (moved)
            atomic_store(&arena_held[k], true);
        unsigned next = (k + 1) % n_arenas;
        if (n_arenas > 1 && arena_end(k) - (at + need) < EVICT_AHEAD(arena_size) && atomic_load(&arena_held[next])) {
            request_eviction(next);
        }
        return region + at;
    }
}

// The arena (from 1) the next allocation goes in, for /proc/ish/jit
static unsigned arena_now(void) {
    return arena_at(atomic_load(&region_used)) + 1;
}

// Arenas that may have code, for /proc/ish/jit and the meters
static unsigned arenas_held(void) {
    unsigned n = 0;
    for (unsigned k = 0; k < n_arenas; k++)
        n += atomic_load(&arena_held[k]);
    return n;
}

// The region's code: the arenas in use before the one in use now (each of
// them filled to near its end), and of that one what is allocated
static size_t region_taken(void) {
    if (atomic_load(&region_full))
        return region_size;
    size_t used = atomic_load(&region_used);
    unsigned held = arenas_held();
    return (size_t) (held ? held - 1 : 0) * arena_size + used - (size_t) arena_at(used) * arena_size;
}

// MAP_JIT W^X is per thread and only this thread's fiber runs its native
// code, so a thread stays writable across the compiles and links of one
// run-loop pass and turns executable again in jit_exec_ready(), right before
// fiber_enter.
#if TARGET_OS_OSX
static __thread bool jit_writable;
#endif

static void jit_write_begin(void) {
#if TARGET_OS_OSX
    if (dual_map || jit_writable)
        return;
    pthread_jit_write_protect_np(0);
    jit_writable = true;
#endif
}

void jit_exec_ready(void) {
#if TARGET_OS_OSX
    if (!jit_writable)
        return;
    pthread_jit_write_protect_np(1);
    jit_writable = false;
#endif
}

static void install_code(uint8_t *dst, const uint32_t *src, size_t n) {
    jit_write_begin();
    memcpy(dst + rw_delta, src, n * 4);
    sys_icache_invalidate(dst, n * 4);
    atomic_fetch_add_explicit(&st_bytes, n * 4, memory_order_relaxed);
}

// Unlinks also happen while the thread is running guest code (a guest store
// into a code page invalidates its blocks from inside a gadget's C call), so
// a patch leaves the thread's W^X state as it found it.
// native_entry relative to the code: the hot entry, or in PIC code the
// cross-module entry just before it.
static uintptr_t entry_off(void);

static void patch_insn(uint32_t *site, uint32_t insn) {
#if TARGET_OS_OSX
    bool was_writable = jit_writable;
#endif
    jit_write_begin();
    __atomic_store_n((uint32_t *) ((uint8_t *) site + rw_delta), insn, __ATOMIC_RELEASE);
    sys_icache_invalidate(site, 4);
#if TARGET_OS_OSX
    if (!was_writable)
        jit_exec_ready();
#endif
}

// ---------------------------------------------------------------- encoders

static inline int64_t sext(uint64_t v, int bits) { return (int64_t) (v << (64 - bits)) >> (64 - bits); }
static inline bool fits(int64_t v, int bits) { return v >= -(1LL << (bits - 1)) && v < (1LL << (bits - 1)); }

#define ENC_B(off) (0x14000000u | ((uint32_t) ((off) >> 2) & 0x3ffffff))
#define NOP 0xD503201Fu

static void jit_segment_installed(struct fiber_block *b, const struct jit_units *U, unsigned first,
                                  unsigned end, const uint8_t *code, unsigned words);

// ================================================================ native

#define G_SP 32
// The hottest guest registers live in fixed host registers across all native
// code (ISH_JIT_PIN=0 turns this off). Native code is entered "cold" from the
// gadget world (a prologue loads them) or "hot" from other native code (they
// are already in place at the hot entry); every exit to gadgets or the run
// loop stores them back first. Other guest registers are loaded on first use
// into the lazy pool and written through. x8-x12 are scratch, x28 = stream
// pointer at exits, x1 = cpu, x2 = tlb, x18 platform, x29/x30/sp untouched.
// In cpu_state order so adjacent slots can share a load or store.
static const int8_t pin_guest[] = { 0,  1,  2,  3,  4,  5,  6, 19, 20, 21, 22, 23, 24, 29, 30, G_SP};
static const int8_t pin_host[]  = {19, 21, 22, 24, 25, 14, 13, 23, 27, 26,  3,  4,  7,  6,  5,   20};
static const uint8_t lazy_pool[] = {16, 17, 0};
#define H_CYC 15   // pinned mode: cpu->cycle lives in w15 between cold entry and exit
static const uint8_t pool_nopin[] = {0, 3, 4, 5, 6, 7, 13, 14, 15, 16, 17, 19, 20, 21, 22, 23, 24, 25, 26, 27};
static int n_pinned;               // 0 when pinning is off
static int prologue_words;          // cold-entry prologue length (hot entry offset)
// Shared stubs in the code region, reached with a plain `b` (an AOT image has
// its own copies, from the recording's header): what every block end would
// otherwise carry inline although it rarely runs (make_stubs()).
enum {
    STUB_EXIT,      // store the pinned registers; br x8
    STUB_GENERIC,   // x9 = &code[0] of a chained successor not linked to: enter it
    STUB_POKE,      // x9 = the same, the cycle count wrapped: through the run loop
    STUB_UNCH,      // x9 = an unchained slot, w10 = idx << 2 | jump_ip slot (2: none)
    NSTUBS
};
// Each arena has its own copies, at its start; code branches to those of the
// arena it is placed in. stubs[] are the first arena's: whether there are
// any (emit_chain_ex()), and what a recording's header has (it uses that
// arena alone).
static uintptr_t arena_stubs[JIT_MAX_ARENAS][NSTUBS];
// What STUB_GENERIC loads from when the successor x9 names is not the one the
// running translation expects (make_stubs()): no page of the host's (iOS
// keeps the low 4 GB unmapped), so the load faults with x8 and the address
// both this, which fault_ctx_report() takes for the check's
#define CHAIN_BAD 0xC4A10000ul
static uintptr_t stubs[NSTUBS];
static struct rec_seg *stub_rec[NSTUBS];
#define exit_stub stubs[STUB_EXIT]
static unsigned exit_stub_words;
static int8_t pin_of[33];          // guest -> host register, -1 if not pinned

static uint32_t pinned_loads[sizeof(pin_guest) + 1];   // GPRs and cycle
static unsigned n_pinned_loads;

static unsigned greg_off(int g) {
    return g == G_SP ? offsetof(struct cpu_state, sp) : offsetof(struct cpu_state, regs) + 8 * g;
}

static void pin_init(bool on) {
    n_pinned = on ? (int) sizeof(pin_guest) : 0;
    memset(pin_of, -1, sizeof(pin_of));
    for (int i = 0; i < n_pinned; i++)
        pin_of[pin_guest[i]] = pin_host[i];

    n_pinned_loads = 0;
    for (int i = 0; i < n_pinned; i++) {
        unsigned offset = greg_off(pin_guest[i]);
        uint32_t rt = pin_host[i];
        if (i + 1 < n_pinned && greg_off(pin_guest[i + 1]) == offset + 8 && offset / 8 <= 63) {
            uint32_t rt2 = pin_host[++i];
            pinned_loads[n_pinned_loads++] = 0xA9400000u | ((offset / 8) << 15) | (rt2 << 10) | (1u << 5) | rt;
        } else {
            pinned_loads[n_pinned_loads++] = 0xF9400000u | ((offset / 8) << 10) | (1u << 5) | rt;
        }
    }
    if (n_pinned)
        pinned_loads[n_pinned_loads++] = 0xB9400000u | ((CPU_cycle / 4) << 10) | (1u << 5) | H_CYC;
    // PIC adds two words for &code[0] and one for the cross-module entry.
    prologue_words = n_pinned_loads + (pic_on ? 3 : 0);
}
enum { T_P = 8, T_A = 9, T_I = 10, T_E = 11, T_Q = 12 };

enum { REL_SYM, REL_EXIT };

// A recorded segment (ISH_JIT_RECORD): the code as emitted, before links are
// patched in, and what an exporter needs to place it elsewhere.
struct rec_seg {
    unsigned nwords, nrel;
    uint32_t *words;
    struct rel *rel;
    int link_at[2];        // direct-link branch per jump_ip slot, -1 none
    bool loop;             // self-loop block: promoted registers in [loop_head, body_end)
    int loop_head, body_end;
    uint8_t npromo;
    int8_t promo_g[8], donor_g[8], promo_h[8];
};

struct em {
    struct fiber_block *b; // block being translated
    unsigned idx;          // PIC: the translation's index in its module context
    uint64_t base;         // PIC: guest address the module's constants are relative to
    uint32_t buf[8192];
    unsigned n;
    int8_t host[33];
    uint8_t npool;
    int8_t owner[32];      // host register -> guest register (lazy pool), -1 free
    uint32_t locked;       // host registers used by the instruction being emitted
    uint8_t victim;        // round-robin eviction cursor
    // bailout / exit sites: branch at buf[at] must go to the stub for stream position spos
    struct { unsigned at; unsigned spos; uint8_t kind, stub; } fix[1024];
    unsigned nfix;
    bool fail;
    bool hflags;   // host NZCV currently equals the guest flags
    int link_at[2];        // buffer index of the patchable direct-link nop per jump_ip slot
    // Relocations of the segment being emitted (PIC): host symbols
    // materialized with movz/movk, and the branch to the exit stub.
    struct rel { unsigned at; uint8_t kind; uintptr_t val; } rel[512];
    unsigned nrel;
    bool record;           // keep a copy of every installed segment (ISH_JIT_RECORD)
    struct rec_seg *last_rec;
    // segments of the current block installed so far (translation registry)
    unsigned ninst;
    struct { unsigned pos; uint8_t *code; struct rec_seg *rec; } inst[256];
    bool chain_fwd;        // the block-end edge being emitted goes to a higher address
    int8_t pin[33];        // guest -> host for this segment: pin_of plus loop promotions
    uint16_t uses[33];     // hreg() requests per guest register (loop planning)
    // Self-loop block: guest registers the loop body uses but that are not
    // pinned borrow the host registers of pinned ones it does not use. The hot
    // entry swaps them in (store donor, load promoted); the back edge branches
    // to loop_head with them still in place; every exit swaps them back.
    bool loop;
    uint8_t npromo;
    int8_t promo_g[8], donor_g[8], promo_h[8];
    int loop_head, body_end;
    // The guest register whose access left its TLB entry in x10, -1 none
    // (tlb_lookup()), and the full lookups of the checks that reused one,
    // out of line: the b.hi at `at`, for an access of `bytes` at spos (sp:
    // through sp, its entry then kept in the frame's sp_entry)
    int8_t tc_g;
    struct { unsigned at, spos; uint8_t bytes; bool write, sp; } slow[256];
    unsigned nslow;
    // Guest V registers held in host V registers (vsrc()), and the ones the
    // instruction being emitted uses
    struct vcache { int8_t host[32], owner[32]; uint8_t victim; uint32_t dirty; } vc;
    uint32_t vlocked;
};

static void put(struct em *e, uint32_t x) {
    if (e->n >= sizeof(e->buf) / 4) { e->fail = true; return; }
    e->buf[e->n++] = x;
}

// Map g (0..30 or G_SP) to a host register. A complete overwrite only
// needs a register. The write-through pool keeps cpu_state valid across
// eviction and on a fault before the instruction writes its result.
static int map_gpr(struct em *e, int g, bool read) {
    if (e->uses[g] < 0xffff) e->uses[g]++;
    if (e->pin[g] >= 0)
        return e->pin[g];
    if (e->host[g] >= 0) {
        e->locked |= 1u << e->host[g];
        return e->host[g];
    }
    const uint8_t *pool = n_pinned ? lazy_pool : pool_nopin;
    unsigned npool = n_pinned ? sizeof(lazy_pool) : sizeof(pool_nopin);
    int h = -1;
    if (e->npool < npool) {
        h = pool[e->npool++];
    } else {
        for (unsigned tries = 0; tries < npool; tries++) {
            int cand = pool[e->victim++ % npool];
            if (!(e->locked & (1u << cand))) { h = cand; break; }
        }
        if (h < 0) {
            e->fail = true;
            atomic_fetch_add_explicit(&st_fail_regs, 1, memory_order_relaxed);
            return 0;
        }
        if (e->owner[h] >= 0)
            e->host[e->owner[h]] = -1;
    }
    e->host[g] = (int8_t) h;
    e->owner[h] = (int8_t) g;
    e->locked |= 1u << h;
    if (read)
        put(e, 0xF9400000u | ((greg_off(g) / 8) << 10) | (1u << 5) | (uint32_t) h);  // ldr xh, [x1, #off]
    return h;
}

static int hreg(struct em *e, int g) {
    return map_gpr(e, g, true);
}

static int hdst(struct em *e, int g) {
    return map_gpr(e, g, false);
}

static void writeback(struct em *e, int g) {
    if (e->pin[g] >= 0)
        return;   // pinned: stored at exits
    put(e, 0xF9000000u | ((greg_off(g) / 8) << 10) | (1u << 5) | (uint32_t) e->host[g]);  // str xh, [x1, #off]
}

static void load_pinned(struct em *e) {
    for (unsigned i = 0; i < n_pinned_loads; i++)
        put(e, pinned_loads[i]);
}

// loop block: promoted registers <-> canonical pinned state
static void emit_promote(struct em *e) {
    for (unsigned i = 0; i < e->npromo; i++) {
        put(e, 0xF9000000u | ((greg_off(e->donor_g[i]) / 8) << 10) | (1u << 5) | (uint32_t) e->promo_h[i]);
        put(e, 0xF9400000u | ((greg_off(e->promo_g[i]) / 8) << 10) | (1u << 5) | (uint32_t) e->promo_h[i]);
    }
}

static void emit_canon(struct em *e) {
    for (unsigned i = 0; i < e->npromo; i++) {
        put(e, 0xF9000000u | ((greg_off(e->promo_g[i]) / 8) << 10) | (1u << 5) | (uint32_t) e->promo_h[i]);
        put(e, 0xF9400000u | ((greg_off(e->donor_g[i]) / 8) << 10) | (1u << 5) | (uint32_t) e->promo_h[i]);
    }
}

static void mov_imm64(struct em *e, int rd, uint64_t v);

static uintptr_t entry_off(void) {
    return 4 * (uintptr_t) (prologue_words - (pic_on ? 1 : 0));
}

// Every host address baked into native code (blocks, code-stream slots, the
// code region, gadgets and fiber_ret) is emitted here, never as a plain
// immediate: this is the relocation point for exporting translations.
static void add_rel(struct em *e, uint8_t kind, uintptr_t val) {
    if (e->nrel == sizeof(e->rel) / sizeof(e->rel[0])) { e->fail = true; return; }
    e->rel[e->nrel].at = e->n;
    e->rel[e->nrel].kind = kind;
    e->rel[e->nrel].val = val;
    e->nrel++;
}

static void mov_host_ptr(struct em *e, int rd, const void *p) {
    uint64_t v = (uint64_t) (uintptr_t) p;
    if (!pic_on) {
        mov_imm64(e, rd, v);
        return;
    }
    // Always movz + 3 movk, so an exporter can put adrp/add in their place.
    add_rel(e, REL_SYM, (uintptr_t) p);
    put(e, 0xD2800000u | (uint32_t) (v & 0xffff) << 5 | (uint32_t) rd);
    for (int hw = 1; hw < 4; hw++)
        put(e, 0xF2800000u | (uint32_t) hw << 21 | (uint32_t) ((v >> (16 * hw)) & 0xffff) << 5 | (uint32_t) rd);
}

static void put_mov64_at(uint32_t *w, int rd, uint64_t v) {
    w[0] = 0xD2800000u | (uint32_t) (v & 0xffff) << 5 | (uint32_t) rd;
    for (int hw = 1; hw < 4; hw++)
        w[hw] = 0xF2800000u | (uint32_t) hw << 21 | (uint32_t) ((v >> (16 * hw)) & 0xffff) << 5 | (uint32_t) rd;
}

// x<rd> = the dispatch base for this arena: movz and three movk of
// the region's start with a REL_SYM of it, as mov_host_ptr() emits a host
// address in PIC code (a recording's "@region", which an image takes for its
// own text start), and so without PIC too: the relocation marks the words
// that place_arena_base() gives the dispatch base once the code is placed.
static void mov_arena_base(struct em *e, int rd) {
    add_rel(e, REL_SYM, (uintptr_t) region);
    if (e->n + 4 > sizeof(e->buf) / 4) { e->fail = true; return; }
    put_mov64_at(&e->buf[e->n], rd, (uint64_t) (uintptr_t) region);
    e->n += 4;
}

// Every mov_arena_base() of the code in e->buf, placed at dst: its dispatch base
static void place_arena_base(struct em *e, const uint8_t *dst) {
    for (unsigned j = 0; j < e->nrel; j++)
        if (e->rel[j].kind == REL_SYM && e->rel[j].val == (uintptr_t) region)
            put_mov64_at(&e->buf[e->rel[j].at], (int) (e->buf[e->rel[j].at] & 31), dispatch_base_of(dst));
}

// ---- PIC (ISH_JIT_PIC=1)
//
// Native code that another process can run as is (AOT, or a translation
// reused by the registry below): nothing in it depends on where the guest
// module is mapped or where its fiber_blocks live, and nothing is patched
// after it is installed except direct links, whose target is also recorded as
// data next to the branch.
// - x29 holds the module context of this address space: the guest address the
//   module's constants are relative to, and per translation (ctx->slot[idx])
//   the fiber_block currently holding it, the guest address its constants
//   are relative to and a copy of the block's chain slots (jump_ip[], what
//   its block ends test). It stays the same while
//   control moves between blocks of one module; a block pointer is loaded
//   from the context only where needed, so block transitions carry no chain
//   of dependent loads.
// - Every block has a cold entry (from the gadgets; prologue: x9 = &code[0],
//   load the pinned registers, then the cross-module entry
//   x29 = block->jit_ctx) and a hot entry right after it. native_entry is the
//   cross-module entry; code switching blocks with x9 = &code[0] enters there,
//   or at the hot entry when the successor's context is already in x29.
// - Guest addresses are the slot's base plus a constant: a module is mapped
//   at a page-aligned base, so pc, adr and adrp values differ from it by the
//   same amount in every process. The base is per translation so that an AOT
//   translation also serves a block whose bytes moved in another version of
//   the module: identical bytes keep every pc-relative distance, so the code
//   is right with base + the distance the block moved (aot_find_moved()).
// - Direct links need a check that the successor still runs the code the
//   branch goes to; jit_chain_ok() does it when the slot is chained, so the
//   branch itself is unconditional.
// What is left are link-time symbols (gadgets, fiber_ret, fiber_ret_chain,
// the exit stub and the code region), all emitted through mov_host_ptr() or
// the exit-stub branch.

#define FP 29
#define LINK_UNSET 1u   // literal of an unlinked direct link
static unsigned code_off(unsigned k) { return FIBER_BLOCK_code + 8 * k; }

// Per translation: what its code loads on the way (above x29, small offsets
// for the first indices)...
struct jit_slot {
    struct fiber_block *blk;    // the block holding the translation
    uint64_t base;              // guest address its constants are relative to
    unsigned long chain[2];     // a copy of blk's jump_ip slots (jit_chain_written()), which its
                                // block ends test: one load from x29, not blk's then the slot's.
                                // Chained only once the chain is decided for native code
                                // (jit_chain_ok()): slot_set() copies none chained
};
// ... and what it rarely needs, below x29 (far[idx] at x29 - CTX_FAR * (idx + 1)).
struct jit_far {
    uint64_t dbase;             // what base is for the targets of its adr / adrp
    uintptr_t alt[2];           // per jump_ip slot: &code[0] of a successor the direct link
                                // cannot go to (jit_chain_refused()), 0 if none
};
struct jit_ctx {
    uint64_t base;              // the module mapping's (for the C side)
    struct jit_slot slot[];
};
#define CTX_BLK 8               // offsetof(struct jit_ctx, slot)
#define CTX_SLOT_LOG2 5
#define CTX_SLOT (1 << CTX_SLOT_LOG2)   // sizeof(struct jit_slot)
#define CTX_CHAIN 16            // offsetof(struct jit_slot, chain)
#define CTX_FAR 24              // sizeof(struct jit_far)
_Static_assert(sizeof(struct jit_slot) == CTX_SLOT && offsetof(struct jit_slot, chain) == CTX_CHAIN &&
                   offsetof(struct jit_ctx, slot) == CTX_BLK && sizeof(struct jit_far) == CTX_FAR,
               "the context's layout, as the emitted code has it");

static inline struct jit_far *ctx_far(struct jit_ctx *ctx, unsigned idx) {
    return (struct jit_far *) ((char *) ctx - CTX_FAR * ((size_t) idx + 1));
}
#define CTX_MAX (1u << 19)      // translations per module (reserved address space)

// xd = xn +/- magnitude (any size; large values go through `scratch`)
static void add_imm(struct em *e, int rd, int rn, int64_t d, int scratch) {
    uint64_t m = d < 0 ? (uint64_t) -d : (uint64_t) d;
    uint32_t op = d < 0 ? 0xD1000000u : 0x91000000u;   // sub / add (immediate)
    if (m >= (1u << 24)) {
        mov_imm64(e, scratch, (uint64_t) d);
        put(e, 0x8B000000u | ((uint32_t) scratch << 16) | ((uint32_t) rn << 5) | (uint32_t) rd);   // add xd, xn, xs
        return;
    }
    if (m >> 12) {
        put(e, op | (1u << 22) | (uint32_t) (m >> 12) << 10 | ((uint32_t) rn << 5) | (uint32_t) rd);
        rn = rd;
    }
    if ((m & 0xfff) || rn != rd)
        put(e, op | (uint32_t) (m & 0xfff) << 10 | ((uint32_t) rn << 5) | (uint32_t) rd);
}

// xd = [x29 - off] (off a multiple of 8, < 2^24): a field of ctx_far()
static void ldr_far(struct em *e, int rd, unsigned off) {
    if (off <= 256) {
        put(e, 0xF8400000u | ((uint32_t) (-(int) off) & 0x1ff) << 12 | (FP << 5) | (uint32_t) rd);   // ldur xd, [x29, #-off]
        return;
    }
    unsigned r = (off + 4095) & ~4095u;
    put(e, 0xD1400000u | (r >> 12) << 10 | (FP << 5) | (uint32_t) rd);                          // sub xd, x29, #r, lsl #12
    put(e, 0xF9400000u | ((r - off) / 8) << 10 | ((uint32_t) rd << 5) | (uint32_t) rd);          // ldr xd, [xd, #r - off]
}
static unsigned far_off(unsigned idx, unsigned field) { return CTX_FAR * (idx + 1) - field; }

// xd = [xn + off] (off a multiple of 8, at most 2^24: a context slot's last
// field at CTX_MAX - 1)
static void ldr_off(struct em *e, int rd, int rn, unsigned off) {
    if (off >> 15) {
        unsigned hi = off >> 12 < 4095 ? off >> 12 : 4095;
        put(e, 0x91400000u | hi << 10 | ((uint32_t) rn << 5) | (uint32_t) rd);   // add xd, xn, #hi, lsl #12
        rn = rd;
        off -= hi << 12;
    }
    put(e, 0xF9400000u | (off / 8) << 10 | ((uint32_t) rn << 5) | (uint32_t) rd);      // ldr xd, [xn, #off]
}

// PIC: xd = the block (ctx->slot[idx].blk)
static void ldr_ctx_block(struct em *e, int rd) {
    ldr_off(e, rd, FP, CTX_BLK + CTX_SLOT * e->idx);
}

// PIC: xd = the block's jump_ip[link] slot, as its copy in the context slot has
// it (ctx->slot[idx].chain[link])
static void ldr_ctx_chain(struct em *e, int rd, int link) {
    ldr_off(e, rd, FP, CTX_BLK + CTX_SLOT * e->idx + CTX_CHAIN + 8 * (unsigned) link);
}

// xd = (uintptr_t) b + off
static void mov_block_addr(struct em *e, int rd, unsigned off) {
    if (pic_on) {
        ldr_ctx_block(e, rd);
        add_imm(e, rd, rd, off, rd);
    } else {
        mov_imm64(e, rd, (uint64_t) (uintptr_t) e->b + off);
    }
}

// xd = *(uint64_t *) ((char *) b + off)
static void ldr_block(struct em *e, int rd, unsigned off) {
    if (pic_on) {
        ldr_ctx_block(e, rd);
        ldr_off(e, rd, rd, off);
        return;
    }
    mov_block_addr(e, rd, off);
    put(e, 0xF9400000u | ((uint32_t) rd << 5) | (uint32_t) rd);             // ldr xd, [xd]
}

// xd = guest address v
static void mov_guest(struct em *e, int rd, uint64_t v, int scratch) {
    if (!pic_on) {
        mov_imm64(e, rd, v);
        return;
    }
    ldr_off(e, rd, FP, CTX_BLK + CTX_SLOT * e->idx + 8);                    // ldr xd, [slot.base]
    add_imm(e, rd, rd, (int64_t) (v - e->base), scratch);
}

// xd = guest address v, the target of an adr / adrp. Relative to the slot's
// dbase: in another version of the module the data a block refers to may
// have moved by another distance than the block (aot_find_moved()).
static void mov_guest_ref(struct em *e, int rd, uint64_t v, int scratch) {
    if (!pic_on) {
        mov_imm64(e, rd, v);
        return;
    }
    ldr_far(e, rd, far_off(e->idx, offsetof(struct jit_far, dbase)));      // xd = far.dbase
    add_imm(e, rd, rd, (int64_t) (v - e->base), scratch);
}

// PIC: continue in another block's native code. x9 = its &code[0], x8 = its
// native_entry (cross-module entry). Within the module x29 stays as it is and
// the hot entry is used, so nothing after the branch waits for a load.
static void enter_native(struct em *e) {
    int co = (int) offsetof(struct fiber_block, jit_ctx) - FIBER_BLOCK_code;
    put(e, 0xF8400000u | ((uint32_t) (co & 0x1ff) << 12) | (9u << 5) | 10);  // ldur x10, [x9, #jit_ctx-code]
    put(e, 0xEB1D015Fu);                                                     // cmp x10, x29
    put(e, 0x54000041u);                                                     // b.ne 1f
    put(e, 0x91001108u);                                                     // add x8, x8, #4 (hot entry)
    put(e, 0xD61F0100u);                                                     // 1: br x8
}

// Arena k's shared exit stub, at its start (make_arena_stubs()): store the
// pinned guest registers, then br x8.
static void make_exit_stub(unsigned k) {
    uint32_t stub[sizeof(pinned_loads) / sizeof(pinned_loads[0]) + 1];
    unsigned n = 0;
    // LDR/LDP and STR/STP differ only in the load bit.
    for (unsigned i = 0; i < n_pinned_loads; i++)
        stub[n++] = pinned_loads[i] & ~(1u << 22);
    stub[n++] = 0xD61F0100u;   // br x8
    uint8_t *dst = region_alloc(n * 4);
    install_code(dst, stub, n);
    arena_stubs[k][STUB_EXIT] = (uintptr_t) dst;
    if (k == 0) {
        exit_stub = (uintptr_t) dst;
        exit_stub_words = n;
    }
}

// Leave native code for `target` (gadget, fiber_ret, ...): x8 = target, then
// the shared exit stub stores the pinned registers and branches to x8. The
// branch goes to the stub of the arena the code is placed in, which is known
// only then (finish_native(), install_stub()).
static void emit_to_stub(struct em *e, int id) {
    if (e->nfix == 1024) { e->fail = true; return; }
    e->fix[e->nfix].at = e->n; e->fix[e->nfix].spos = 0; e->fix[e->nfix].kind = 4;
    e->fix[e->nfix].stub = (uint8_t) id;
    e->nfix++;
    put(e, 0x14000000u);                                           // b stub (patched)
}

static void emit_exit_x8(struct em *e) {
    emit_to_stub(e, STUB_EXIT);
}

static void set_last_block(struct em *e, struct fiber_block *b) {
    if (pic_on)
        ldr_ctx_block(e, 8);
    else
        mov_imm64(e, 8, (uint64_t) (uintptr_t) b);
    put(e, 0xF9000000u | ((LOCAL_last_block / 8) << 10) | (1u << 5) | 8);        // str x8, [x1, #last_block]
}

static void set_pc_const(struct em *e, uint64_t pc) {
    mov_guest(e, 11, pc, 12);
    put(e, 0xF9000000u | ((CPU_pc / 8) << 10) | (1u << 5) | 11);                 // str x11, [x1, #pc]
}

static void emit_exit(struct em *e, uintptr_t target) {
    mov_host_ptr(e, 8, (const void *) target);
    emit_exit_x8(e);
}

static void load_flags(struct em *e) {
    e->hflags = true;
    put(e, 0xB9400000u | ((offsetof(struct cpu_state, nzcv) / 4) << 10) | (1u << 5) | T_P);  // ldr w8, [x1, #nzcv]
    put(e, 0xD51B4200u | T_P);                                                               // msr nzcv, x8
}

static void store_flags(struct em *e) {
    put(e, 0xD53B4200u | T_P);                                                               // mrs x8, nzcv
    put(e, 0xB9000000u | ((offsetof(struct cpu_state, nzcv) / 4) << 10) | (1u << 5) | T_P);  // str w8, [x1, #nzcv]
}

static void mov_imm64(struct em *e, int rd, uint64_t v) {
    put(e, 0xD2800000u | (uint32_t) (v & 0xffff) << 5 | (uint32_t) rd);
    for (int hw = 1; hw < 4; hw++)
        if ((v >> (16 * hw)) & 0xffff)
            put(e, 0xF2800000u | (uint32_t) hw << 21 | (uint32_t) ((v >> (16 * hw)) & 0xffff) << 5 | (uint32_t) rd);
}

// Branch (kind 0 = b, 1 = b.ne, 2 = b.hi) to the stub that resumes the gadget
// stream at position spos.
static void branch_stub(struct em *e, unsigned spos, int kind) {
    if (e->nfix == 1024) { e->fail = true; return; }
    e->fix[e->nfix].at = e->n;
    e->fix[e->nfix].spos = spos;
    e->fix[e->nfix].kind = (uint8_t) kind;
    e->nfix++;
    put(e, 0);
}

// Field kinds for register remapping.
enum { F_NONE, F_ZR, F_SP };

// Remap the rd/rn/rm/ra fields of an instruction. rd_write: rd is written.
// rd_read: rd is also read (movk, bfm). Returns the host encoding.
//
// An instruction of more guest registers than the pool has room for (a
// multiply-add's four, none pinned, with the lazy pool's three: it failed
// to translate) reads the sources beyond it into scratch registers, x11 and
// x12, for itself only: they are no pool's (tlb_lookup's, which no
// remapped instruction comes with). One in the pool is copied, and its
// register left unlocked for the destination (the pool is written
// through: cpu_state has its value).
static uint32_t remap(struct em *e, uint32_t x, int kd, int kn, int km, int ka, bool rd_read, int *wrote) {
    static const int shift[4] = {0, 5, 16, 10};
    const int kinds[4] = {kd, kn, km, ka};
    *wrote = -1;
    uint32_t out = x;
    int distinct[4], ndistinct = 0;
    for (int f = 0; f < 4; f++) {
        int r = (x >> shift[f]) & 31;
        if (kinds[f] == F_NONE || (r == 31 && kinds[f] == F_ZR))
            continue;
        int g = r == 31 ? G_SP : r;
        if (e->pin[g] >= 0)
            continue;
        bool seen = false;
        for (int i = 0; i < ndistinct; i++)
            seen |= distinct[i] == g;
        if (!seen)
            distinct[ndistinct++] = g;
    }
    unsigned npool = n_pinned ? sizeof(lazy_pool) : sizeof(pool_nopin);
    int spare = ndistinct - (int) npool;   // sources to read into scratch
    int scratch_g[2] = {-1, -1}, nscratch = 0;
    int rd_g = (x & 31) == 31 ? (kd == F_SP ? G_SP : -1) : (int) (x & 31);
    for (int f = 3; f >= 1 && nscratch < spare; f--) {
        int r = (x >> shift[f]) & 31;
        if (kinds[f] == F_NONE || (r == 31 && kinds[f] == F_ZR))
            continue;
        int g = r == 31 ? G_SP : r;
        if (e->pin[g] >= 0 || g == scratch_g[0] || (rd_read && g == rd_g))
            continue;
        scratch_g[nscratch++] = g;
    }
    bool scratch_loaded[2] = {false, false};
    for (int f = 3; f >= 0; f--) {   // sources first, destination last
        if (kinds[f] == F_NONE)
            continue;
        int r = (x >> shift[f]) & 31;
        int g;
        if (r == 31) {
            if (kinds[f] == F_ZR)
                continue;   // xzr stays xzr
            g = G_SP;
        } else {
            g = r;
        }
        if (f != 0 && (g == scratch_g[0] || g == scratch_g[1])) {
            int s = g == scratch_g[0] ? 0 : 1;
            int hs = s == 0 ? T_E : T_Q;
            if (!scratch_loaded[s]) {
                scratch_loaded[s] = true;
                if (e->uses[g] < 0xffff) e->uses[g]++;
                if (e->host[g] >= 0)
                    put(e, 0xAA0003E0u | ((uint32_t) e->host[g] << 16) | (uint32_t) hs);   // mov xS, xh
                else
                    put(e, 0xF9400000u | ((greg_off(g) / 8) << 10) | (1u << 5) | (uint32_t) hs);   // ldr xS, [x1, #off]
            }
            out = (out & ~(31u << shift[f])) | ((uint32_t) hs << shift[f]);
            continue;
        }
        bool read = f != 0 || rd_read;
        // Keep the loop planner's extra weight for an input operand.
        if (read && e->uses[g] < 0xffff) e->uses[g]++;
        int h = map_gpr(e, g, read);
        out = (out & ~(31u << shift[f])) | ((uint32_t) h << shift[f]);
        if (f == 0)
            *wrote = g;
    }
    return out;
}

// The TLB lookup's first word (access_exit() knows a full lookup by it) and
// the words of tlb_check() before its b.hi
#define TLB_LOOKUP_FIRST (0xCA400000u | (T_A << 16) | (13u << 10) | (T_A << 5) | T_I)  // eor x10, x9, x9, lsr #13
#define TLB_CHECK_WORDS 6
#define TLB_RANGE_SUB (0xCB000000u | (T_P << 16) | (T_A << 5) | T_P)   // sub x8, x9, x8

_Static_assert(PAGE_BITS == 12 && TLB_BITS == 13 && offsetof(struct tlb_entry, page) == 0 && offsetof(struct tlb_entry, data_minus_addr) == 8 &&
               offsetof(struct tlb_entry, page_if_writable) == 16 && sizeof(struct tlb_entry) == 32,
               "ARM64 TLB pair layout");

static uint32_t tlb_pair(bool write) {
    // Read: ldp x8, x11, [x10]. Write: ldp x11, x8, [x10, #8].
    return 0xA9400000u | (T_I << 5) | (write ? (1u << 15) | (T_P << 10) | T_E : (T_E << 10) | T_P);
}

static void tlb_range(struct em *e, unsigned bytes, bool write) {
    put(e, tlb_pair(write));
    put(e, TLB_RANGE_SUB);
    put(e, 0xF100001Fu | ((0x1000 - bytes) << 10) | (T_P << 5));   // cmp x8, #(0x1000-bytes)
}

// x10 = the TLB entry of guest address x9, and the check of x9 against its
// page (page_if_writable for a write): hi when the access is not all in it.
static void tlb_check(struct em *e, unsigned bytes, bool write) {
    // No mask to 48 bits first (an and on the way to every access, 4-6% of
    // sqlite's, python's and node's time): an address with any of bits 48..63
    // set (a tag) fails the page check below and goes to the stub, whose
    // gadget takes it, and one that passes has none, so the add gives the
    // host address the masked one did. The index uses bits 12 and up.
    put(e, TLB_LOOKUP_FIRST);
    put(e, 0xD34C6000u | (T_I << 5) | T_I);                    // ubfx x10, x10, #12, #13
    put(e, 0x8B000000u | (T_I << 16) | (5u << 10) | (2u << 5) | T_I);    // add x10, x2, x10, lsl #5
    // One check for "this page" and "does not cross it": x9 - page <=
    // 0x1000 - bytes. An empty entry's page (TLB_PAGE_EMPTY) is above every
    // 48-bit address, so it never passes. An entry of a page whose mapping
    // another thread changed is gone (mmu_tlbs_invalidate): nothing else is
    // checked, where a stale flag ORed into the address was (2 instructions,
    // 5-8% of sqlite's, python's and node's time).
    tlb_range(e, bytes, write);
}

// Look up guest address T_A, leaving data_minus_addr in T_E. Branch to
// the unit's stub on a miss or a crossing.
//
// g: the guest register the address is based on (-1: none, or the lookup is
// not on every path through the instruction). An access through the same
// register as the last in the segment, which has not moved it far since
// (tc_after()), is likely on the same page: x10 still holds that page's
// entry, and its page is checked first, without the hash (4 words: the
// hash and the page load the hash waits for, emitted twice, took 15-31% more
// time). If the access is not on it, the check goes to the full lookup,
// placed out of line after the segment (finish_native()), which returns with
// the host offset or goes to the stub. The entry's page and dma are loaded
// at the access as the full lookup's are, so an entry another thread took
// out since fails the check alike.
//
// An access through sp that cannot reuse x10 (the segment's first, or after
// another register's) checks the page of the entry the last stack access
// left, across segments: the frame's sp_entry, its offset from the TLB's
// entries (x2), which every full lookup of an sp access stores. The stack
// stays on a page for long, and that entry's load waits for nothing: the
// inline full lookups of sp accesses, emitted twice, took up to 7.8% more
// time. The offset always names an entry (a new frame's 0 the first), so the
// check only ever reads one; and a page's entry can only be at its hash's
// index, so an entry whose page is the access's is the one the full lookup
// would find.
static void tlb_lookup_offset(struct em *e, unsigned bytes, bool write, unsigned spos, int g) {
    e->hflags = false;   // the checks below use cmp
    unsigned slow_max = sizeof(e->slow) / sizeof(e->slow[0]);
    bool reuse = g >= 0 && g == e->tc_g, sp = g == G_SP;
    if ((reuse || sp) && e->nslow < slow_max) {
        if (!reuse) {
            put(e, 0xF9400000u | ((LOCAL_sp_entry / 8) << 10) | (1u << 5) | T_I);    // ldr x10, [x1, #sp_entry]
            put(e, 0x8B000000u | (T_I << 16) | (2u << 5) | T_I);                     // add x10, x2, x10
        }
        tlb_range(e, bytes, write);
        e->slow[e->nslow].at = e->n;
        e->slow[e->nslow].spos = spos;
        e->slow[e->nslow].bytes = (uint8_t) bytes;
        e->slow[e->nslow].write = write;
        e->slow[e->nslow].sp = sp;
        e->nslow++;
        put(e, 0x54000008u);                                                  // b.hi <the full lookup>
        atomic_fetch_add_explicit(reuse ? &st_tlb_reused : &st_tlb_sp, 1, memory_order_relaxed);
    } else {
        tlb_check(e, bytes, write);
        branch_stub(e, spos, 2);                               // b.hi stub
    }
    e->tc_g = (int8_t) g;
}

// Pair, exclusive and structure accesses need the host address in one register.
static void tlb_lookup(struct em *e, unsigned bytes, bool write, unsigned spos, int g) {
    tlb_lookup_offset(e, bytes, write, spos, g);
    put(e, 0x8B000000u | (T_A << 16) | (T_E << 5) | T_A);      // add x9, x11, x9
}

// Load/store [x11, x9]. The access supplies size, opc, V and Rt.
#define LDST_INDEXED (0x38206800u | (T_A << 16) | (T_E << 5))
#define LDST_SIMD (1u << 26)
#define LDST_SIZE_OPC 0xC0C00000u

// Load/store translation. Returns false if the form is unsupported.
// ---- SIMD & FP: guest V registers live in cpu->fp. An instruction runs the
// same operation on host registers holding them: within a segment a guest
// register, once loaded, stays in one of the cache's host registers (vpool,
// caller-saved, unused by the gadgets: they have v0..v3). Repeated writes
// need only one store, on eviction or before an access or exit that can
// expose cpu->fp. A segment starts with none held (a loop block's
// head too: the back edge comes in with them in any state). Forms that need
// consecutive registers (tbl's table, ld2-4/st2-4, ld1's lane) use the
// scratch registers v16..v22, copied from the held ones.
static unsigned fp_off(int v) { return (unsigned) offsetof(struct cpu_state, fp) + 16u * (unsigned) v; }
static void vload(struct em *e, int h, int v) {
    put(e, 0x3DC00000u | ((fp_off(v) / 16) << 10) | (1u << 5) | (uint32_t) h);  // ldr qh, [x1, #fp[v]]
}
static void vstore(struct em *e, int h, int v) {
    put(e, 0x3D800000u | ((fp_off(v) / 16) << 10) | (1u << 5) | (uint32_t) h);  // str qh, [x1, #fp[v]]
}
enum { V_N = 16, V_M = 17, V_D = 18, V_T = 19 };   // scratch; table registers: v19..v22
static const uint8_t vpool[] = {23, 24, 25, 26, 27, 28, 29, 30, 31, 4, 5, 6, 7};

static void vcache_reset(struct em *e) {
    memset(e->vc.host, -1, sizeof(e->vc.host));
    memset(e->vc.owner, -1, sizeof(e->vc.owner));
    e->vc.victim = 0;
    e->vc.dirty = 0;
}

// Keep the fault path independent of host vector registers. Emit these
// before any TLB check, including paths that skip the access altogether.
static void vflush(struct em *e) {
    uint32_t dirty = e->vc.dirty;
    while (dirty) {
        int v = __builtin_ctz(dirty);
        dirty &= dirty - 1;
        unsigned off = fp_off(v) / 16;
        if ((dirty & (2u << v)) && off < 64) {
            put(e, 0xAD000000u | (off << 15) | ((uint32_t) e->vc.host[v + 1] << 10) |
                    (1u << 5) | (uint32_t) e->vc.host[v]);   // stp qh, qh2, [x1, #fp[v]]
            dirty &= dirty - 1;
        } else {
            vstore(e, e->vc.host[v], v);
        }
    }
    e->vc.dirty = 0;
}

// A free host register, else one not used by this instruction.
static int vreg_take(struct em *e, int v) {
    int h = -1;
    for (unsigned i = 0; i < sizeof(vpool) && h < 0; i++)
        if (e->vc.owner[vpool[i]] < 0)
            h = vpool[i];
    for (unsigned tries = 0; tries < sizeof(vpool) && h < 0; tries++) {
        int cand = vpool[e->vc.victim++ % sizeof(vpool)];
        if (!(e->vlocked & (1u << cand)))
            h = cand;
    }
    if (h < 0) {   // more than the pool in one instruction: none has
        e->fail = true;
        return V_N;
    }
    int old = e->vc.owner[h];
    if (old >= 0) {
        if (e->vc.dirty & (1u << old)) {
            vstore(e, h, old);
            e->vc.dirty &= ~(1u << old);
        }
        e->vc.host[old] = -1;
    }
    e->vc.host[v] = (int8_t) h;
    e->vc.owner[h] = (int8_t) v;
    return h;
}

// The host register holding guest register v's value (loaded if not held)
static int vsrc(struct em *e, int v) {
    int h = e->vc.host[v];
    if (h < 0) {
        h = vreg_take(e, v);
        vload(e, h, v);
    }
    e->vlocked |= 1u << h;
    return h;
}

// The host register to write guest register v's new value to, for an
// instruction that writes all of it (its old value not loaded); vdone() after
static int vdst(struct em *e, int v) {
    int h = e->vc.host[v];
    if (h < 0)
        h = vreg_take(e, v);
    e->vlocked |= 1u << h;
    return h;
}

static void vdone(struct em *e, int v) {
    e->vc.dirty |= 1u << v;
}

// Scratch register s = guest register v
static void vcopy(struct em *e, int s, int v) {
    int h = e->vc.host[v];
    if (h >= 0)
        put(e, 0x4EA01C00u | ((uint32_t) h << 16) | ((uint32_t) h << 5) | (uint32_t) s);   // mov vs.16b, vh.16b
    else
        vload(e, s, v);
}

// Guest register v's new value, in scratch register s: through to cpu->fp,
// and no longer held where it was
static void vdone_scratch(struct em *e, int s, int v) {
    vstore(e, s, v);
    e->vc.dirty &= ~(1u << v);
    int h = e->vc.host[v];
    if (h >= 0) {
        e->vc.owner[h] = -1;
        e->vc.host[v] = -1;
    }
}

// Vector data processing without memory access or flags. Returns false for
// anything not handled (the gadget runs it).
static bool emit_simd(struct em *e, uint32_t x) {
    int rd = x & 31, rn = (x >> 5) & 31, rm = (x >> 16) & 31;
    uint32_t base = x & ~0x001F03FFu;   // opcode with rd/rn/rm cleared
    if ((x & 0xBFE0FC00u) == 0x0E000C00u) {                                   // dup (general)
        if ((x & 0x000F0000u) == 0 || (((x >> 16) & 0xF) == 8 && !(x & 0x40000000u))) return false;
        int hn = rn == 31 ? 31 : hreg(e, rn);
        int vd = vdst(e, rd);
        put(e, (x & ~0x3FFu) | ((uint32_t) hn << 5) | (uint32_t) vd);
        vdone(e, rd);
        return true;
    }
    if ((x & 0xBFE0FC00u) == 0x0E003C00u) {                                   // umov / mov (to general)
        if (rd == 31) return true;
        int vn = vsrc(e, rn);
        int hd = hdst(e, rd);
        put(e, (x & ~0x3FFu) | ((uint32_t) vn << 5) | (uint32_t) hd);
        writeback(e, rd);
        return true;
    }
    if ((x & 0xFFE0FC00u) == 0x4E001C00u) {                                   // ins (general)
        int vd = vsrc(e, rd);
        int hn = rn == 31 ? 31 : hreg(e, rn);
        put(e, (x & ~0x3FFu) | ((uint32_t) hn << 5) | (uint32_t) vd);
        vdone(e, rd);
        return true;
    }
    if ((x & 0xFFE08400u) == 0x6E000400u) {                                   // ins (element)
        int vd = vsrc(e, rd), vn = vsrc(e, rn);
        put(e, (x & ~0x3FFu) | ((uint32_t) vn << 5) | (uint32_t) vd);
        vdone(e, rd);
        return true;
    }
    uint32_t fm = x & 0xFFFFFC00u;
    if (fm == 0x9E670000u || fm == 0x1E270000u) {                              // fmov d, x / s, w
        int hn = rn == 31 ? 31 : hreg(e, rn);
        int vd = vdst(e, rd);
        put(e, fm | ((uint32_t) hn << 5) | (uint32_t) vd);
        vdone(e, rd);
        return true;
    }
    if (fm == 0x9E660000u || fm == 0x1E260000u) {                              // fmov x, d / w, s
        if (rd == 31) return true;
        int vn = vsrc(e, rn);
        int hd = hdst(e, rd);
        put(e, fm | ((uint32_t) vn << 5) | (uint32_t) hd);
        writeback(e, rd);
        return true;
    }
    // Build half constants with baseline MOVZ and FMOV or DUP. No
    // FP16 arithmetic instruction can leak into a portable recording.
    bool scalar_half = (x & 0xFFE01FE0u) == 0x1EE01000u;
    if (scalar_half || (x & 0xBFF8FC00u) == 0x0F00FC00u) {
        uint8_t imm = scalar_half ? (x >> 13) & 255 : simd_imm8(x);
        unsigned vd = vdst(e, rd);
        put(e, 0x52800000u | ((uint32_t)fp_imm_bits(imm, 16) << 5) | T_P);
        uint32_t op = scalar_half ? 0x1E270000u : 0x0E020C00u | (x & 0x40000000u);
        put(e, op | (T_P << 5) | vd);
        vdone(e, rd);
        return true;
    }
    bool three = false;
    if ((x & 0x9FF80C00u) == 0x0F000400u) {                                   // modified immediate (movi/mvni/orr/bic/fmov)
        if ((x & 0x6000F000u) == 0x2000F000u) return false;                    // reserved .1d
        int vd = vsrc(e, rd);
        put(e, (x & ~0x1Fu) | (uint32_t) vd);
        vdone(e, rd);
        return true;
    } else if ((x & 0x9F200400u) == 0x0E200400u) {                            // three same (integer)
        unsigned op = (x >> 11) & 31;
        if (op >= 0x18 || op == 0x01 || op == 0x05 || op == 0x09 || op == 0x0B || op == 0x16) return false;
        three = true;
    } else if ((x & 0x9F3E0C00u) == 0x0E200800u) {                            // two-register misc (integer subset)
        unsigned op = (x >> 12) & 31, U = (x >> 29) & 1;
        if (!(op <= 0x02 || op == 0x05 || op == 0x06 || (op >= 0x08 && op <= 0x0B) || (op == 0x12 && !U))) return false;
        if (op == 0x05 && U && ((x >> 22) & 3) >= 2) return false;
    } else if ((x & 0x9F3E0C00u) == 0x0E300800u) {                            // across lanes (integer)
        unsigned op = (x >> 12) & 31;
        if (op != 0x03 && op != 0x0A && op != 0x1A && op != 0x1B) return false;
    } else if ((x & 0x9F800400u) == 0x0F000400u && (x & 0x00780000u)) {       // shift by immediate
        unsigned op = (x >> 11) & 31, U = (x >> 29) & 1;
        if (!(op == 0x00 || op == 0x02 || op == 0x04 || op == 0x06 || op == 0x08 || op == 0x0A || op == 0x14 ||
              ((op == 0x10 || op == 0x11) && !U)))
            return false;
    } else if ((x & 0xBF208C00u) == 0x0E000800u) {                            // zip / uzp / trn
        three = true;
    } else if ((x & 0xBFE08400u) == 0x2E000000u) {                            // ext
        three = true;
    } else if ((x & 0xBF209C00u) == 0x0E000000u) {                            // tbl / tbx
        unsigned len = ((x >> 13) & 3) + 1;
        for (unsigned i = 0; i < len; i++)
            vcopy(e, V_T + (int) i, (rn + (int) i) & 31);   // consecutive registers
        int vm = vsrc(e, rm), vd = vsrc(e, rd);   // tbx keeps out-of-range lanes
        put(e, base | ((uint32_t) vm << 16) | ((uint32_t) V_T << 5) | (uint32_t) vd);
        vdone(e, rd);
        return true;
    } else {
        return false;
    }
    int vn = vsrc(e, rn);
    int vm = three ? vsrc(e, rm) : 0;
    int vd = vsrc(e, rd);   // accumulating forms (bsl, sra, sadalp, ...) read it
    put(e, base | (three ? (uint32_t) vm << 16 : (x & 0x001F0000u)) | ((uint32_t) vn << 5) | (uint32_t) vd);
    vdone(e, rd);
    return true;
}

// More of AdvSIMD, as the programs' hot blocks had it (claude.exe, node,
// sqlite, gzip): the host's own instruction on v16..v18, as emit_simd.
// Returns false for anything not handled.
static bool emit_simd_more(struct em *e, uint32_t x) {
    int rd = x & 31, rn = (x >> 5) & 31, rm = (x >> 16) & 31;
    uint32_t imm5 = (x >> 16) & 31;
    bool m = false, d_in = false;
    struct simd_native_op native = simd_native_decode(x);
    if (native.gadget) {
        // A recorded translation can be installed on an older CPU.
        if (native.feature && (e->record || !(simd_features & native.feature)))
            return false;
        d_in = native.reads_rd;
        if (native.rm_mask == 15) {
            // H lanes use bit 20 for the index. Copy Rm into v2 outside
            // the register cache so a high host register cannot change it.
            vcopy(e, 2, rm & 15);
            x = (x & ~0x000f0000u) | (2u << 16);
        } else {
            m = native.rm_mask != 0;
        }
    } else if ((x & 0xFFFFFC00u) == 0x5EF1B800u) {                                   // addp dd, vn.2d
    } else if (((x & 0x9F20FC00u) == 0x0E201000u || (x & 0x9F20FC00u) == 0x0E203000u) &&
               ((x >> 22) & 3) != 3) {                                         // saddw/uaddw(2), ssubw/usubw(2)
        m = true;
    } else if ((x & 0xBF20FC00u) == 0x0E20E000u) {                            // pmull(2): 8b to 8h, 1d to 1q
        unsigned size = (x >> 22) & 3;
        if (size != 0 && size != 3) return false;
        m = true;
    } else if ((x & 0x9F200400u) == 0x0E200400u && ((x >> 11) & 31) >= 0x18) {   // three same (FP)
        // those the gadgets have (gen.c's table); .1d is reserved
        unsigned op = (x >> 11) & 31, U = (x >> 29) & 1, a = (x >> 23) & 1;
        if ((x & 0x00400000u) && !(x & 0x40000000u)) return false;
        bool ok = (op == 0x18 && !U) || (op == 0x19 && !U) || op == 0x1A || (op == 0x1B && !a) ||
                  (op == 0x1C && (U || !a)) || (op == 0x1D && U) || op == 0x1E || (op == 0x1F && (!U || !a));
        if (!ok) return false;
        m = true;
        d_in = op == 0x19;                                                     // fmla, fmls
    } else if ((x & 0xDF20FC00u) == 0x5E20E400u) {                            // scalar fcmeq, fcmge, fcmgt
        if (!(x & (1u << 29)) && (x & (1u << 23))) return false;
        m = true;
    } else if ((x & 0x9F80FC00u) == 0x0F00E400u || (x & 0x9F80FC00u) == 0x0F00FC00u) {
        // Vector fixed-point scvtf/ucvtf and fcvtzs/fcvtzu: .2s, .4s or .2d.
        unsigned immh = (x >> 19) & 15;
        if (immh < 4 || (immh >= 8 && !(x & (1u << 30)))) return false;
    } else if ((x & 0x9F000400u) == 0x0F000000u || (x & 0xDF000400u) == 0x5F000000u) {
        // Vector or scalar x indexed element.
        // S and D elements (Rm is M:Rm, any register): mul, mla, mls,
        // [su]mull, [su]mlal, [su]mlsl (S); fmul, fmulx, fmla, fmls (S, D)
        unsigned op = (x >> 12) & 15, U = (x >> 29) & 1, size = (x >> 22) & 3;
        bool integer = (!U && op == 0x8) || (U && (op == 0x0 || op == 0x4)) || op == 0xA || op == 0x2 || op == 0x6;
        if (integer && (x & (1u << 28))) return false;
        bool fp = op == 0x9 || (!U && (op == 0x1 || op == 0x5));
        if (integer ? size != 2 : !fp || size < 2) return false;
        if (size == 3 && ((x & 0x00200000u) || !(x & 0x40000000u))) return false;   // d: L=1 or .1d reserved
        m = true;
        d_in = op != 0x8 && op != 0xA && op != 0x9;                            // the accumulating forms
    } else if ((x & 0xBFE0FC00u) == 0x0E000400u) {                            // dup vd.t, vn.t[i]
        if (!(imm5 & 15) || ((imm5 & 15) == 8 && !(x & 0x40000000u))) return false;
    } else if ((x & 0xFFE0FC00u) == 0x5E000400u) {                            // dup (mov) scalar, vn.t[i]
        if (!(imm5 & 15)) return false;
    } else if ((x & 0xDF800400u) == 0x5F000400u) {                            // scalar shift by immediate
        unsigned op = (x >> 11) & 31, U = (x >> 29) & 1, immh = (x >> 19) & 15;
        // sshr, ushr, ssra, usra (accumulating: Dd read), shl: of d
        bool shift = immh >= 8 && (op == 0 || op == 2 || (op == 0x0A && !U));
        bool fixed = immh >= 4 && (op == 0x1C || op == 0x1F);
        if (!shift && !fixed) return false;
        d_in = op == 2;
    } else if ((x & 0xFFE0FC00u) == 0x5EE08400u) {                            // add dd, dn, dm
        m = true;
    } else if ((x & 0xDF20FC00u) == 0x5E200C00u || (x & 0xDF20FC00u) == 0x5E202C00u) {   // sqadd/uqadd/sqsub/uqsub (scalar)
        m = true;
    } else if ((x & 0xFFFFFC00u) == 0x4E284800u) {                            // aese
        d_in = true;
    } else if ((x & 0xFFFFFC00u) == 0x4E286800u) {                            // aesmc
    } else if ((x & 0xFFE08C00u) == 0x5E000000u && ((x >> 12) & 7) != 7) {   // sha1c/p/m/su0, sha256h/h2/su1
        // (HWCAP's SHA2: OpenSSL's SHA-256; opcode 7 is unallocated)
        m = true;
        d_in = true;
    } else if ((x & 0xFFFFCC00u) == 0x5E280800u && ((x >> 12) & 3) != 3) {   // sha1h, sha1su1, sha256su0
        d_in = ((x >> 12) & 3) != 0;                                           // sha1h does not read Sd
    } else if ((x & 0xBFE0FC00u) == 0x0E002C00u) {                            // smov
        bool ok = (imm5 & 1) || (imm5 & 3) == 2 || ((x & 0x40000000u) && (imm5 & 7) == 4);
        if (!ok) return false;
        if (rd == 31) return true;
        int vn = vsrc(e, rn);
        int hd = hdst(e, rd);
        put(e, (x & ~0x3FFu) | ((uint32_t) vn << 5) | (uint32_t) hd);
        writeback(e, rd);
        return true;
    } else {
        return false;
    }
    int vn = vsrc(e, rn);
    int vm = m ? vsrc(e, rm) : 0;
    int vd = d_in ? vsrc(e, rd) : vdst(e, rd);
    put(e, (x & ~(m ? 0x001F03FFu : 0x3FFu)) | (m ? (uint32_t) vm << 16 : 0) | ((uint32_t) vn << 5) | (uint32_t) vd);
    vdone(e, rd);
    return true;
}

// ---- Scalar floating point, single and double precision. The guest's FPCR
// is the host's while guest code runs (fiber_enter) and its FPSR collects in
// the host's (cpu_step_to_interrupt), as for the gadgets, which run the
// host's own instruction too: the same instruction here, on the guest's
// registers loaded into v16..v19, gives their result and their flags.
// emit_simd_more handles FRINT32/64. Never emit unallocated encodings:
// those would raise SIGILL on the host.
static bool emit_fp(struct em *e, uint32_t x) {
    int rd = x & 31, rn = (x >> 5) & 31, rm = (x >> 16) & 31;
    unsigned type = (x >> 22) & 3;
    if ((x & 0xFFFFFFE0u) == 0xD51B4400u) {                                   // msr fpcr
        // as the gadget: the bits the guest may set, into cpu->fpcr and the host's
        int ht = rd == 31 ? 31 : hreg(e, rd);
        put(e, 0x52A00000u | ((FPCR_GUEST_BITS >> 16) << 5) | T_P);                      // movz w8, #bits, lsl #16
        put(e, 0x0A000000u | ((uint32_t) T_P << 16) | ((uint32_t) ht << 5) | T_P);       // and w8, wt, w8
        put(e, 0xB9000000u | ((offsetof(struct cpu_state, fpcr) / 4) << 10) | (1u << 5) | T_P);   // str w8, [x1, #fpcr]
        put(e, 0xD51B4400u | T_P);                                                       // msr fpcr, x8
        return true;
    }
    if ((x & 0xFFFFFFE0u) == 0xD53B4400u || (x & 0xFFFFFFE0u) == 0xD53B4420u) {   // mrs fpcr / fpsr
        if (rd == 31) return true;
        int hd = hdst(e, rd);
        put(e, (x & ~0x1Fu) | (uint32_t) hd);
        writeback(e, rd);
        return true;
    }
    if ((x & 0xFF000000u) == 0x1F000000u) {                                   // fmadd fmsub fnmadd fnmsub
        if (type > 1) return false;
        int vn = vsrc(e, rn), vm = vsrc(e, rm), va = vsrc(e, (x >> 10) & 31), vd = vdst(e, rd);
        put(e, (x & ~0x001F7FFFu) | ((uint32_t) vm << 16) | ((uint32_t) va << 10) | ((uint32_t) vn << 5) |
                   (uint32_t) vd);
        vdone(e, rd);
        return true;
    }
    if ((x & 0xFFFFFC00u) == 0x9EAF0000u) {                                   // fmov v.d[1], x
        int vd = vsrc(e, rd);
        int hn = rn == 31 ? 31 : hreg(e, rn);
        put(e, 0x9EAF0000u | ((uint32_t) hn << 5) | (uint32_t) vd);
        vdone(e, rd);
        return true;
    }
    if ((x & 0xFFFFFC00u) == 0x9EAE0000u) {                                   // fmov x, v.d[1]
        if (rd == 31) return true;
        int vn = vsrc(e, rn);
        int hd = hdst(e, rd);
        put(e, 0x9EAE0000u | ((uint32_t) vn << 5) | (uint32_t) hd);
        writeback(e, rd);
        return true;
    }
    // AdvSIMD's scalar fcvtzs/fcvtzu and scvtf/ucvtf, the forms of it the
    // gadgets have (gen.c; the others are their SIGILL)
    if ((x & 0xDFBFFC00u) == 0x5EA1B800u || (x & 0xDFBFFC00u) == 0x5E21D800u) {
        int vn = vsrc(e, rn), vd = vdst(e, rd);
        put(e, (x & ~0x3FFu) | ((uint32_t) vn << 5) | (uint32_t) vd);
        vdone(e, rd);
        return true;
    }
    if ((x & 0x7F200000u) == 0x1E000000u && type <= 1) {                     // fixed-point to and from integer
        unsigned rmode = (x >> 19) & 3, op = (x >> 16) & 7, scale = (x >> 10) & 63;
        if (!(x & 0x80000000u) && scale < 32) return false;                   // a 32-bit one's fbits: 1..32
        if (rmode == 3 && op <= 1) {                                          // fcvtzs / fcvtzu: to a register
            int vn = vsrc(e, rn);
            int hd = rd == 31 ? 31 : hdst(e, rd);
            put(e, (x & ~0x3FFu) | ((uint32_t) vn << 5) | (uint32_t) hd);
            if (rd != 31) writeback(e, rd);
            return true;
        }
        if (rmode == 0 && (op == 2 || op == 3)) {                             // scvtf / ucvtf: from a register
            int hn = rn == 31 ? 31 : hreg(e, rn);
            int vd = vdst(e, rd);
            put(e, (x & ~0x3FFu) | ((uint32_t) hn << 5) | (uint32_t) vd);
            vdone(e, rd);
            return true;
        }
        return false;
    }
    if ((x & 0xFFFFFC00u) == 0x1E7E0000u) {                                // fjcvtzs wd, dn
        if (e->record || !(simd_features & SIMD_JSCVT)) return false;
        int vn = vsrc(e, rn);
        int hd = rd == 31 ? 31 : hdst(e, rd);
        put(e, (x & ~0x3FFu) | ((uint32_t) vn << 5) | (uint32_t) hd);
        store_flags(e);
        e->hflags = true;
        if (rd != 31) writeback(e, rd);
        return true;
    }
    // FCVT from half is the only one-source operation with type 3.
    bool one_source = (x & 0xFF207C00u) == 0x1E204000u;
    if ((x & 0x7F000000u) != 0x1E000000u || (type > 1 && !one_source))
        return false;
    if ((x & 0x7F20FC00u) == 0x1E200000u) {                                   // conversion to and from integer
        unsigned rmode = (x >> 19) & 3, op = (x >> 16) & 7;
        if (op <= 1 || ((op == 4 || op == 5) && rmode == 0)) {                // fcvt[npmz]s/u, fcvtas/u: to a register
            int vn = vsrc(e, rn);
            int hd = rd == 31 ? 31 : hdst(e, rd);
            put(e, (x & ~0x3FFu) | ((uint32_t) vn << 5) | (uint32_t) hd);
            if (rd != 31) writeback(e, rd);
            return true;
        }
        if ((op == 2 || op == 3) && rmode == 0) {                             // scvtf / ucvtf: from a register
            int hn = rn == 31 ? 31 : hreg(e, rn);
            int vd = vdst(e, rd);
            put(e, (x & ~0x3FFu) | ((uint32_t) hn << 5) | (uint32_t) vd);
            vdone(e, rd);
            return true;
        }
        return false;   // fmov: emit_simd's, for the forms it has
    }
    if (x & 0x80000000u)
        return false;
    bool rflags = false, wflags = false, src_m = true, dst = true;
    if ((x & 0xFF200C00u) == 0x1E200800u) {                                   // 2 source
        if (((x >> 12) & 15) > 8) return false;                                // fmul .. fnmul
    } else if (one_source) {
        unsigned op = (x >> 15) & 63;
        if (!fp_one_source_valid(type, op)) return false;
        src_m = false;
    } else if ((x & 0xFF201FE0u) == 0x1E201000u) {                            // fmov (immediate)
        int vd = vdst(e, rd);
        put(e, (x & ~0x1Fu) | (uint32_t) vd);
        vdone(e, rd);
        return true;
    } else if ((x & 0xFF20FC07u) == 0x1E202000u) {                            // fcmp / fcmpe (#0.0: no m)
        src_m = !(x & 8);
        wflags = true;
        dst = false;
    } else if ((x & 0xFF200C00u) == 0x1E200400u) {                            // fccmp / fccmpe
        rflags = wflags = true;
        dst = false;
    } else if ((x & 0xFF200C00u) == 0x1E200C00u) {                            // fcsel
        rflags = true;
    } else {
        return false;
    }
    if (rflags && !e->hflags) load_flags(e);
    int vn = vsrc(e, rn);
    int vm = src_m ? vsrc(e, rm) : 0;
    int vd = dst ? vdst(e, rd) : (int) (x & 0x1Fu);   // fcmp's opc bits otherwise
    put(e, (x & ~(src_m ? 0x001F03FFu : 0x3FFu)) | (src_m ? (uint32_t) vm << 16 : 0) | ((uint32_t) vn << 5) |
               (uint32_t) vd);
    if (wflags) {
        store_flags(e);
        e->hflags = true;
    }
    if (dst) vdone(e, rd);
    return true;
}

// base (+ offset) -> x9 for a load/store; returns the host register of the base
static int ldst_addr(struct em *e, int gn, int64_t imm, bool post) {
    int hn = hreg(e, gn);
    if (post) put(e, 0xAA0003E0u | ((uint32_t) hn << 16) | T_A);                 // mov x9, xn
    else if (imm > 4095) { mov_imm64(e, T_A, (uint64_t) imm); put(e, 0x8B000000u | ((uint32_t) hn << 16) | (T_A << 5) | T_A); }
    else if (imm >= 0) put(e, 0x91000000u | ((uint32_t) imm << 10) | ((uint32_t) hn << 5) | T_A);
    else put(e, 0xD1000000u | ((uint32_t) -imm << 10) | ((uint32_t) hn << 5) | T_A);
    return hn;
}

static void ldst_wb(struct em *e, int gn, int hn, int64_t imm) {
    if (imm >= 0) put(e, 0x91000000u | ((uint32_t) imm << 10) | ((uint32_t) hn << 5) | (uint32_t) hn);
    else put(e, 0xD1000000u | ((uint32_t) -imm << 10) | ((uint32_t) hn << 5) | (uint32_t) hn);
    writeback(e, gn);
}

static bool emit_ldst_structure(struct em *e, uint32_t x, unsigned spos);

// SIMD & FP loads and stores (single, pair and AdvSIMD structures).
static bool emit_ldst_fp(struct em *e, uint32_t x, unsigned spos) {
    if ((x & 0xBE000000u) == 0x0C000000u)
        return emit_ldst_structure(e, x, spos);
    if ((x & 0x3A000000u) == 0x28000000u) {                                   // pair
        unsigned opc = x >> 30, L = (x >> 22) & 1, idx = (x >> 23) & 3;
        if (opc == 3 || idx == 0) return false;                               // no-allocate pair: rare
        unsigned scale = 2 + opc;
        int64_t imm = sext((x >> 15) & 0x7f, 7) << scale;
        int rt = x & 31, rt2 = (x >> 10) & 31, rn = (x >> 5) & 31;
        if (imm < -4095 || imm > 4095) return false;
        int gn = rn == 31 ? G_SP : rn;
        int hn = ldst_addr(e, gn, imm, idx == 1);
        tlb_lookup(e, 2u << scale, !L, spos, gn);
        // A store's registers: loaded between the lookup and the access if
        // not held (access_exit() knows those loads); a load's: written there
        // (ldp of one register twice, its value unpredictable: the scratch
        // registers, as before, rt2's last)
        int vt, vt2;
        if (!L) {
            vt = vsrc(e, rt);
            vt2 = vsrc(e, rt2);
        } else if (rt == rt2) {
            vt = V_N;
            vt2 = V_M;
        } else {
            vt = vdst(e, rt);
            vt2 = vdst(e, rt2);
        }
        put(e, (x & 0xC0400000u) | 0x2D000000u | ((uint32_t) vt2 << 10) | (T_A << 5) | (uint32_t) vt);   // ldp/stp
        if (L && rt == rt2) {
            vdone_scratch(e, V_N, rt);
            vdone_scratch(e, V_M, rt2);
        } else if (L) {
            vdone(e, rt);
            vdone(e, rt2);
        }
        if (idx == 1 || idx == 3) ldst_wb(e, gn, hn, imm);
        return true;
    }
    unsigned size = x >> 30, opc = (x >> 22) & 3;
    int rt = x & 31, rn = (x >> 5) & 31;
    bool q = opc >= 2;
    if (q && size) return false;
    unsigned scale = q ? 4 : size;
    int64_t imm = 0;
    int wbmode = 0;
    bool load = opc & 1;
    int gn = rn == 31 ? G_SP : rn;
    int hn;
    if ((x & 0x3B000000u) == 0x39000000u) {                                   // unsigned offset
        imm = (int64_t) ((x >> 10) & 0xfff) << scale;
        hn = ldst_addr(e, gn, imm, false);
    } else if ((x & 0x3B200000u) == 0x38000000u) {                            // imm9 forms
        unsigned k = (x >> 10) & 3;
        if (k == 2) return false;
        imm = sext((x >> 12) & 0x1ff, 9);
        wbmode = k == 1 ? 1 : k == 3 ? 2 : 0;
        hn = ldst_addr(e, gn, imm, wbmode == 1);
    } else if ((x & 0x3B200C00u) == 0x38200800u) {                            // register offset
        unsigned option = (x >> 13) & 7, S = (x >> 12) & 1;
        if (!(option & 2)) return false;                                      // 32-bit index with option<2 undefined
        int rm = (x >> 16) & 31;
        int hm = rm == 31 ? 31 : hreg(e, rm);
        hn = hreg(e, gn);
        put(e, 0x8B200000u | ((uint32_t) hm << 16) | (option << 13) | ((S ? scale : 0) << 10) | ((uint32_t) hn << 5) | T_A);
    } else {
        return false;
    }
    tlb_lookup_offset(e, 1u << scale, !load, spos, (x & 0x3B200C00u) == 0x38200800u ? -1 : gn);
    int vt = load ? vdst(e, rt) : vsrc(e, rt);   // a store's: loaded here if not held, as a pair's
    put(e, (x & LDST_SIZE_OPC) | LDST_SIMD | LDST_INDEXED | (uint32_t) vt);
    if (load) vdone(e, rt);   // the host load zeroed the rest of the register
    if (wbmode) ldst_wb(e, gn, hn, imm);
    return true;
}

// Use consecutive scratch registers even when the guest list wraps at v31.
// Strip post-indexing from the host instruction and write back only on success.
static bool emit_ldst_structure(struct em *e, uint32_t x, unsigned spos) {
    struct simd_structure op;
    if (!simd_structure_decode(x, &op)) return false;
    bool load = (x >> 22) & 1, post = (x >> 23) & 1;
    unsigned bytes = op.regs * op.bytes_per_reg;
    int rt = x & 31, rn = (x >> 5) & 31, rm = (x >> 16) & 31;
    int gn = rn == 31 ? G_SP : rn;
    int hn = hreg(e, gn);
    int hm = post && rm != 31 ? hreg(e, rm) : -1;
    // A lane load keeps the rest of every destination register.
    if (!load || op.kind == SIMD_LANE)
        for (unsigned i = 0; i < op.regs; i++) vcopy(e, V_N + i, (rt + i) & 31);
    put(e, 0xAA0003E0u | ((uint32_t) hn << 16) | T_A);                       // mov x9, xn
    tlb_lookup(e, bytes, !load, spos, gn);
    put(e, (x & 0xFF60FC00u) | (T_A << 5) | V_N);
    if (load)
        for (unsigned i = 0; i < op.regs; i++) vdone_scratch(e, V_N + i, (rt + i) & 31);
    if (post) {
        if (rm == 31) put(e, 0x91000000u | (bytes << 10) | ((uint32_t) hn << 5) | (uint32_t) hn);
        else put(e, 0x8B000000u | ((uint32_t) hm << 16) | ((uint32_t) hn << 5) | (uint32_t) hn);
        writeback(e, gn);
    }
    return true;
}

// Let the gadget deliver SIGBUS at the guest PC before an ordered
// access crosses a 16-byte boundary. The following TLB lookup sets NZCV.
static void check_ordered(struct em *e, unsigned size, unsigned spos) {
    if (size == 0) return;
    put(e, 0x12000C00u | (T_A << 5) | T_P);                         // and w8, w9, #15
    put(e, 0x7100001Fu | ((16 - (1u << size)) << 10) | (T_P << 5)); // cmp w8, #limit
    branch_stub(e, spos, 2);                                        // b.hi stub
}

static void clear_exclusive(struct em *e) {
    unsigned off = (unsigned) offsetof(struct cpu_state, excl_addr);
    put(e, 0x92800000u | T_P);                                          // movn x8, #0
    put(e, 0xF9000000u | ((off / 8) << 10) | (1u << 5) | T_P);         // str x8, [x1, #excl_addr]
}

// Exclusives, load-acquire and store-release, compare and swap: as the
// gadgets do them (gen.c), with their exclusive monitor, cpu->excl_addr and
// cpu->excl_val. The registers are read before the TLB lookup, so that the
// access follows its add (access_exit()).
static bool emit_excl(struct em *e, uint32_t x, unsigned spos) {
    unsigned size = x >> 30;
    int rt = x & 31, rn = (x >> 5) & 31, rs = (x >> 16) & 31;
    int gn = rn == 31 ? G_SP : rn;
    unsigned excl_addr = (unsigned) offsetof(struct cpu_state, excl_addr);
    unsigned excl_val = (unsigned) offsetof(struct cpu_state, excl_val);
    if ((x & 0x3FBFFC00u) == 0x089FFC00u) {                                   // ldar / stlr (b, h, w, x)
        bool load = (x >> 22) & 1;
        int ht = rt == 31 ? 31 : hreg(e, rt);
        put(e, 0xAA0003E0u | ((uint32_t) hreg(e, gn) << 16) | T_A);         // mov x9, xn
        check_ordered(e, size, spos);
        tlb_lookup(e, 1u << size, !load, spos, gn);
        put(e, (x & ~0x3FFu) | (T_A << 5) | (uint32_t) ht);                // ldar/stlr wt, [x9]
        if (load && rt != 31) writeback(e, rt);
        return true;
    }
    if ((x & 0x3FFF7C00u) == 0x085F7C00u) {                                   // ldxr / ldaxr (b, h, w, x)
        bool acquire = (x >> 15) & 1;
        int ht = rt == 31 ? 31 : hreg(e, rt);
        put(e, 0xAA0003E0u | ((uint32_t) hreg(e, gn) << 16) | T_A);         // mov x9, xn
        put(e, 0xF9000000u | ((excl_addr / 8) << 10) | (1u << 5) | T_A);     // str x9, [x1, #excl_addr]
        tlb_lookup(e, 1u << size, false, spos, gn);
        // ldar (ldaxr's acquire) or ldr, of its size, into x8
        put(e, (acquire ? 0x08DFFC00u : 0x39400000u) | size << 30 | (T_A << 5) | T_P);
        put(e, 0xF9000000u | ((excl_val / 8) << 10) | (1u << 5) | T_P);      // str x8, [x1, #excl_val]
        if (rt != 31) {
            put(e, 0xAA0003E0u | (T_P << 16) | (uint32_t) ht);                // mov xt, x8
            writeback(e, rt);
        }
        return true;
    }
    if ((x & 0x3FE07C00u) == 0x08007C00u) {                                   // stxr / stlxr (b, h, w, x)
        if (rs == rt || rs == rn) return false;                               // constrained unpredictable: the gadget's
        int ht = rt == 31 ? 31 : hreg(e, rt);
        int hs = rs == 31 ? 31 : hreg(e, rs);
        put(e, 0xAA0003E0u | ((uint32_t) hreg(e, gn) << 16) | T_A);         // mov x9, xn
        // the monitor's address this one, else failed
        put(e, 0xF9400000u | ((excl_addr / 8) << 10) | (1u << 5) | T_P);     // ldr x8, [x1, #excl_addr]
        put(e, 0xEB00001Fu | (T_A << 16) | (T_P << 5));                      // cmp x8, x9
        e->hflags = false;
        unsigned bne = e->n;
        put(e, 0);                                                            // b.ne failed
        tlb_lookup(e, 1u << size, true, spos, -1);   // not on the failed path
        // stored if memory still holds what ldxr loaded, at its size (the
        // gadget's c_stxr_cas, a compare and swap): casal's old value in x8
        put(e, 0xF9400000u | ((excl_val / 8) << 10) | (1u << 5) | T_P);      // ldr x8, [x1, #excl_val]
        put(e, 0xF9400000u | ((excl_val / 8) << 10) | (1u << 5) | T_Q);      // ldr x12, [x1, #excl_val]
        put(e, 0x08E0FC00u | size << 30 | (T_P << 16) | (T_A << 5) | (uint32_t) ht);   // casal w8, wt, [x9]
        put(e, (size == 3 ? 0xEB20001Fu : 0x6B20001Fu) | (T_Q << 16) | (size << 13) | (T_P << 5));   // cmp w8, w12, uxt?
        if (rs != 31) put(e, 0x1A9F07E0u | (uint32_t) hs);                  // cset ws, ne: 0 stored, 1 not
        unsigned b = e->n;
        put(e, 0);                                                            // b done
        if (e->fail)
            return true;   // the buffer full: nothing to patch, the translation goes
        e->buf[bne] = 0x54000001u | ((uint32_t) (e->n - bne) & 0x7ffff) << 5;
        if (rs != 31) put(e, 0x52800020u | (uint32_t) hs);                  // failed: mov ws, #1
        e->buf[b] = 0x14000000u | ((e->n - b) & 0x3ffffff);
        clear_exclusive(e);
        if (rs != 31) writeback(e, rs);
        return true;
    }
    if ((x & 0x3FA07C00u) == 0x08A07C00u) {                                   // cas, casa, casl, casal (b, h, w, x)
        int ht = rt == 31 ? 31 : hreg(e, rt);
        int hs = rs == 31 ? 31 : hreg(e, rs);
        put(e, 0xAA0003E0u | ((uint32_t) hreg(e, gn) << 16) | T_A);         // mov x9, xn
        check_ordered(e, size, spos);
        tlb_lookup(e, 1u << size, true, spos, gn);
        put(e, (x & ~0x001F03FFu) | ((uint32_t) hs << 16) | (T_A << 5) | (uint32_t) ht);   // cas ws, wt, [x9]
        if (rs != 31) writeback(e, rs);
        return true;
    }
    return false;
}

static bool emit_ldst(struct em *e, uint32_t x, unsigned spos) {
    if (x & (1u << 26))
        return simd_on && emit_ldst_fp(e, x, spos);
    if ((x & 0x3F200C00u) == 0x38200000u) {                     // LSE atomics (b, h, w, x; acquire, release)
        // LDADD through LDUMIN (0..7) and SWP (8).
        unsigned op = (x >> 12) & 15;
        if (op > 8) return false;
        unsigned size = x >> 30;
        int rt = x & 31, rn = (x >> 5) & 31, rs = (x >> 16) & 31;
        int ht = rt == 31 ? 31 : hreg(e, rt);
        int hs = rs == 31 ? 31 : hreg(e, rs);
        put(e, 0xAA0003E0u | ((uint32_t) hreg(e, rn == 31 ? G_SP : rn) << 16) | T_A);   // mov x9, xn
        check_ordered(e, size, spos);
        tlb_lookup(e, 1u << size, true, spos, rn == 31 ? G_SP : rn);
        put(e, (x & ~0x001F03FFu) | ((uint32_t) hs << 16) | (T_A << 5) | (uint32_t) ht);   // ldadd ws, wt, [x9]
        if (rt != 31) writeback(e, rt);
        return true;
    }
    // --- load/store pair ---
    if ((x & 0x3A000000u) == 0x28000000u) {
        unsigned opc = x >> 30, L = (x >> 22) & 1, idx = (x >> 23) & 3;
        if (opc == 3 || (opc == 1 && !L)) return false;
        unsigned scale = opc == 2 ? 3 : 2;
        int64_t imm = sext((x >> 15) & 0x7f, 7) << scale;
        int rt = x & 31, rt2 = (x >> 10) & 31, rn = (x >> 5) & 31;
        bool wb = idx == 1 || idx == 3;
        if (wb && ((rn == rt && rt != 31) || (rn == rt2 && rt2 != 31))) return false;
        if (L && rt == rt2) return false;
        int gn = rn == 31 ? G_SP : rn;
        int hn = hreg(e, gn);
        if (idx == 1) put(e, 0xAA0003E0u | ((uint32_t) hn << 16) | T_A);       // mov x9, xn (post-index)
        else if (imm >= 0) put(e, 0x91000000u | ((uint32_t) imm << 10) | ((uint32_t) hn << 5) | T_A);
        else put(e, 0xD1000000u | ((uint32_t) -imm << 10) | ((uint32_t) hn << 5) | T_A);
        tlb_lookup(e, 2u << scale, !L, spos, gn);
        int ht = rt == 31 ? 31 : map_gpr(e, rt, !L);
        int ht2 = rt2 == 31 ? 31 : map_gpr(e, rt2, !L);
        // host pair access, signed-offset form, offset 0
        put(e, (x & 0xC0400000u) | 0x29000000u | ((uint32_t) ht2 << 10) | (T_A << 5) | (uint32_t) ht);
        if (L) {
            if (rt != 31) writeback(e, rt);
            if (rt2 != 31) writeback(e, rt2);
        }
        if (wb) {
            if (imm >= 0) put(e, 0x91000000u | ((uint32_t) imm << 10) | ((uint32_t) hn << 5) | (uint32_t) hn);
            else put(e, 0xD1000000u | ((uint32_t) -imm << 10) | ((uint32_t) hn << 5) | (uint32_t) hn);
            writeback(e, gn);
        }
        return true;
    }
    // --- single register ---
    unsigned size = x >> 30, opc = (x >> 22) & 3;
    int rt = x & 31, rn = (x >> 5) & 31;
    int64_t imm = 0;
    int wbmode = 0;   // 0 none, 1 post, 2 pre
    bool regoff = false;
    bool ordered = arm64_is_rcpc_unscaled(x);
    if (ordered) {
        imm = sext((x >> 12) & 0x1ff, 9);
    } else if ((x & 0x3B000000u) == 0x39000000u) {                // unsigned offset
        imm = (int64_t) ((x >> 10) & 0xfff) << size;
    } else if ((x & 0x3B200000u) == 0x38000000u) {                // imm9 forms
        unsigned k = (x >> 10) & 3;
        // LDTR/STTR (k=2) use ordinary guest memory without writeback.
        if (size == 3 && opc == 2 && k != 0) return false;          // only PRFUM
        imm = sext((x >> 12) & 0x1ff, 9);
        wbmode = k == 1 ? 1 : k == 3 ? 2 : 0;
    } else if ((x & 0x3B200C00u) == 0x38200800u) {                // register offset
        regoff = true;
    } else {
        return false;
    }
    bool prfm = size == 3 && opc == 2;
    if (opc == 3 && size >= 2) return false;
    if (wbmode && rn == rt && rt != 31) return false;
    bool load = opc != 0;
    int gn = rn == 31 ? G_SP : rn;
    int hn = hreg(e, gn);
    if (regoff) {
        int rm = (x >> 16) & 31;
        int hm = rm == 31 ? 31 : hreg(e, rm);
        unsigned option = (x >> 13) & 7, S = (x >> 12) & 1;
        if (!(option & 2)) return false;                          // 32-bit index with option<2 undefined
        put(e, 0x8B200000u | ((uint32_t) hm << 16) | (option << 13) | ((S ? size : 0) << 10) | ((uint32_t) hn << 5) | T_A);
    } else if (wbmode == 1) {
        put(e, 0xAA0003E0u | ((uint32_t) hn << 16) | T_A);
    } else if (imm >= 0) {
        if (imm > 4095) { mov_imm64(e, T_A, (uint64_t) imm); put(e, 0x8B000000u | ((uint32_t) hn << 16) | (T_A << 5) | T_A); }
        else put(e, 0x91000000u | ((uint32_t) imm << 10) | ((uint32_t) hn << 5) | T_A);
    } else {
        put(e, 0xD1000000u | ((uint32_t) -imm << 10) | ((uint32_t) hn << 5) | T_A);
    }
    if (prfm)
        goto writeback_base;
    if (ordered) {
        check_ordered(e, size, spos);
        // Keep the access next to the TLB check for access_exit().
        if (!load) put(e, 0xD5033BBFu);                          // dmb ish
    }
    tlb_lookup_offset(e, 1u << size, !load, spos, regoff ? -1 : gn);
    {
        int ht = rt == 31 ? 31 : map_gpr(e, rt, !load);
        put(e, (x & LDST_SIZE_OPC) | LDST_INDEXED | (uint32_t) ht);
        if (ordered && load) put(e, 0xD5033BBFu);                // dmb ish
        if (load && rt != 31)
            writeback(e, rt);
    }
writeback_base:
    if (wbmode) {
        if (imm >= 0) put(e, 0x91000000u | ((uint32_t) imm << 10) | ((uint32_t) hn << 5) | (uint32_t) hn);
        else put(e, 0xD1000000u | ((uint32_t) -imm << 10) | ((uint32_t) hn << 5) | (uint32_t) hn);
        writeback(e, gn);
    }
    return true;
}

// LDR (literal): w, x, sw; s, d, q. The address is pc's plus the offset, as
// a guest pc value is (mov_guest: in PIC relative to the slot's base, so it
// moves with the code as the literal does), then the TLB's as any load's
static bool emit_ldr_literal(struct em *e, uint32_t x, uint64_t pc, unsigned spos) {
    unsigned opc = x >> 30;
    bool v = (x >> 26) & 1;
    int rt = x & 31;
    if (opc == 3 || (v && !simd_on)) return false;                            // prfm (literal); reserved
    int64_t off = sext((x >> 5) & 0x7ffff, 19) * 4;
    mov_guest(e, T_A, pc + (uint64_t) off, T_Q);
    if (v) {
        static const uint32_t ldr_v[3] = {0x80400000u, 0xC0400000u, 0x00C00000u};   // size/opc of ldr s/d/q
        tlb_lookup_offset(e, 4u << opc, false, spos, -1);
        int vt = vdst(e, rt);
        put(e, ldr_v[opc] | LDST_SIMD | LDST_INDEXED | (uint32_t) vt);
        vdone(e, rt);   // the host load zeroed the rest of the register
        return true;
    }
    static const uint32_t ldr_x[3] = {0x80400000u, 0xC0400000u, 0x80800000u};   // size/opc of ldr w/x, ldrsw
    tlb_lookup_offset(e, opc == 1 ? 8 : 4, false, spos, -1);
    int ht = rt == 31 ? 31 : hdst(e, rt);
    put(e, ldr_x[opc] | LDST_INDEXED | (uint32_t) ht);
    if (rt != 31)
        writeback(e, rt);
    return true;
}

// Whether a logical immediate's N:imms names a bitmask (DecodeBitMasks): N is
// for a 64-bit element only, an element is 2 to 64 bits, and not all ones
static bool bitmask_imm_defined(unsigned sf, unsigned n, unsigned imms) {
    if (!sf && n)
        return false;
    unsigned combined = (n << 6) | (~imms & 0x3f);
    if (combined < 2)
        return false;
    unsigned levels = (1u << (31 - __builtin_clz(combined))) - 1;
    return (imms & levels) != levels;
}

// After instruction x: forget the TLB entry x10 holds (tlb_lookup()) if x
// gave the register its access was based on a value that need not be near
// it: any write to it but a load or store's writeback or an add or sub of
// an immediate to itself. Whether an access is on the entry's page is
// checked as it runs; this keeps the check from failing often.
static void tc_after(struct em *e, uint32_t x) {
    int g = e->tc_g;
    if (g < 0)
        return;
    unsigned r = g == G_SP ? 31 : (unsigned) g, rd = x & 31, rn = (x >> 5) & 31;
    if ((x & 0x1F800000u) == 0x11000000u && rd == rn && !((x >> 22) & 1))       // add/sub xg, xg, #imm
        return;
    bool moved;
    if ((x & 0x0A000000u) == 0x08000000u) {                                     // loads and stores
        if ((x & 0x3F000000u) == 0x08000000u)                                   // exclusives, cas: Rt, Rt2, Rs
            moved = g != G_SP && (rd == r || ((x >> 10) & 31) == r || ((x >> 16) & 31) == r);
        else if ((x >> 26) & 1)                                                 // into V registers
            moved = false;
        else                                                                    // Rt, a pair's Rt2
            moved = g != G_SP && (rd == r || ((x & 0x3A000000u) == 0x28000000u && ((x >> 10) & 31) == r));
    } else if (g == G_SP) {
        // what can write sp: add/sub (immediate, extended register) and the
        // logical immediates, but the flag-setting ones (whose 31 is xzr)
        moved = rd == 31 && (((x & 0x1F800000u) == 0x11000000u && !((x >> 29) & 1)) ||
                             ((x & 0x1FE00000u) == 0x0B200000u && !((x >> 29) & 1)) ||
                             ((x & 0x1F800000u) == 0x12000000u && ((x >> 29) & 3) != 3));
    } else {
        moved = rd == r;   // any other's Rd (a V register's number too: only more lookups)
    }
    if (moved)
        e->tc_g = -1;
}

// Lower CSSC to baseline instructions so the same translation works in
// portable AOT images. CMP only changes host flags; reload guest NZCV on demand.
static bool emit_cssc(struct em *e, uint32_t x, enum arm64_cssc_op op) {
    unsigned rd = ARM64_RD(x), rn = ARM64_RN(x), rm = ARM64_RM(x);
    if (rd == 31) return true;
    unsigned n = rn == 31 ? 31 : hreg(e, rn);
    // Read both sources before allocating an aliased destination.
    unsigned m = 31;
    if (op >= CSSC_SMAX && !arm64_cssc_immediate(x) && rm != 31)
        m = hreg(e, rm);
    unsigned d = hdst(e, rd);
    uint32_t sf = x & 0x80000000u;
    if (op == CSSC_CTZ) {
        put(e, sf | 0x5AC00000u | (n << 5) | d);          // rbit
        put(e, sf | 0x5AC01000u | (d << 5) | d);          // clz
    } else if (op == CSSC_CNT) {
        put(e, (sf ? 0x9E670010u : 0x1E270010u) | (n << 5)); // fmov d16, xn / s16, wn
        put(e, 0x0E205A10u);                               // cnt v16.8b, v16.8b
        put(e, 0x0E31BA10u);                               // addv b16, v16.8b
        put(e, 0x1E260200u | d);                           // fmov wd, s16
    } else if (op == CSSC_ABS) {
        put(e, sf | 0x6B1F001Fu | (n << 5));              // cmp rn, zr
        put(e, sf | 0x5A805400u | (n << 16) | (n << 5) | d); // cneg rd, rn, mi
        e->hflags = false;
    } else {
        static const unsigned cond[] = {
            [CSSC_SMAX] = COND_GE, [CSSC_UMAX] = COND_CS,
            [CSSC_SMIN] = COND_LT, [CSSC_UMIN] = COND_CC,
        };
        if (arm64_cssc_immediate(x)) {
            unsigned imm = (x >> 10) & 255;
            bool neg = (op == CSSC_SMAX || op == CSSC_SMIN) && imm >= 128;
            // MOVN for negative signed bytes, MOVZ otherwise.
            put(e, sf | (neg ? 0x12800000u : 0x52800000u) | ((neg ? 255 - imm : imm) << 5) | T_P);
            m = T_P;
        }
        put(e, sf | 0x6B00001Fu | (m << 16) | (n << 5));  // cmp rn, rm
        put(e, sf | 0x1A800000u | (m << 16) | (cond[op] << 12) | (n << 5) | d);
        e->hflags = false;
    }
    writeback(e, rd);
    return !e->fail;
}

// Translate one guest instruction. has_mem: set if it may bail out.
static bool emit_insn1(struct em *e, uint32_t x, uint64_t pc, unsigned spos, bool *has_mem);
static bool emit_insn(struct em *e, uint32_t x, uint64_t pc, unsigned spos, bool *has_mem) {
    bool ok = emit_insn1(e, x, pc, spos, has_mem);
    tc_after(e, x);
    return ok;
}

static bool emit_insn1(struct em *e, uint32_t x, uint64_t pc, unsigned spos, bool *has_mem) {
    int wrote = -1;
    e->locked = 0;
    e->vlocked = 0;
    *has_mem = false;
    if (x == NOP || (x & 0xFFFFF01Fu) == 0xD503201Fu)     // hints
        return true;
    if ((x & 0xFFFFF0FFu) == 0xD50330BFu || (x & 0xFFFFF0FFu) == 0xD503309Fu ||
        (x & 0xFFFFF0FFu) == 0xD50330DFu) {                // dmb, dsb, isb: same barrier on the host
        put(e, x);
        return true;
    }
    if ((x & 0xFFFFF0FFu) == 0xD503305Fu) {                // clrex
        clear_exclusive(e);
        return true;
    }
    if ((x & 0xFFFFFFE0u) == 0xD53B4200u) {                // mrs xt, nzcv
        int rt = x & 31;
        if (rt == 31) return true;
        if (!e->hflags) load_flags(e);
        int h = hdst(e, rt);
        put(e, 0xD53B4200u | (uint32_t) h);
        writeback(e, rt);
        return true;
    }
    if ((x & 0xFFFFFFE0u) == 0xD51B4200u) {                // msr nzcv, xt
        int rt = x & 31;
        int h = rt == 31 ? 31 : hreg(e, rt);
        put(e, 0xD51B4200u | (uint32_t) h);
        store_flags(e);
        e->hflags = true;
        return true;
    }
    if (simd_on && emit_fp(e, x)) return !e->fail;                         // scalar FP
    if (simd_on && emit_simd_more(e, x)) return !e->fail;
    if ((x & 0xFFFFFFE0u) == 0xD53BE000u) {                // mrs cntfrq_el0: the host's, as the gadget reads it
        int rt = x & 31;
        if (rt == 31) return true;
        int h = hdst(e, rt);
        put(e, 0xD53BE000u | (uint32_t) h);
        writeback(e, rt);
        return true;
    }
    if ((x & 0xFFFFFFE0u) == 0xD53B00E0u) {                // mrs dczid_el0: the gadgets' 4 (64-byte blocks)
        int rt = x & 31;
        if (rt == 31) return true;
        int h = hdst(e, rt);
        put(e, 0xD2800080u | (uint32_t) h);                // movz xt, #4
        writeback(e, rt);
        return true;
    }
    if ((x & 0xFFFFFFE0u) == 0xD50B7420u && (x & 31) != 31 && simd_on) {   // dc zva: the gadget's 64 zeroes
        *has_mem = true;
        vflush(e);
        for (int v = 0; v < 4; v++)
            put(e, 0x6F00E400u | (uint32_t) (V_N + v));    // movi v16+v.2d, #0
        put(e, 0x927AE400u | ((uint32_t) hreg(e, x & 31) << 5) | T_A);   // and x9, xt, #~63
        tlb_lookup(e, 64, true, spos, -1);
        put(e, 0x4C002000u | (T_A << 5) | V_N);            // st1 {v16.16b-v19.16b}, [x9]: one access
        return true;
    }
    if ((x & 0x0E000000u) == 0x0E000000u && (x & 0x1F000000u) != 0x1F000000u && simd_on) {   // SIMD data processing
        if (emit_simd(e, x)) return !e->fail;
    }
    if ((x & 0x9F000000u) == 0x10000000u || (x & 0x9F000000u) == 0x90000000u) {   // adr / adrp
        int rd = x & 31;
        int64_t imm = sext(((x >> 5) & 0x7ffff) << 2 | ((x >> 29) & 3), 21);
        uint64_t v = (x & 0x80000000u) ? (pc & ~0xfffULL) + ((uint64_t) imm << 12) : pc + (uint64_t) imm;
        if (rd == 31) return true;
        int h = hdst(e, rd);
        mov_guest_ref(e, h, v, T_Q);
        writeback(e, rd);
        return true;
    }
    if ((x & 0xFFFFFFE0u) == 0xD53BD040u || (x & 0xFFFFFFE0u) == 0xD51BD040u) {   // mrs/msr tpidr_el0
        int rt = x & 31;
        bool read = (x & 0x00200000u) != 0;
        int h = rt == 31 ? 31 : map_gpr(e, rt, !read);
        put(e, (read ? 0xF9400000u : 0xF9000000u) | ((CPU_tls_ptr / 8) << 10) | (1u << 5) | (uint32_t) h);
        if (read && rt != 31) writeback(e, rt);
        return true;
    }
    enum arm64_cssc_op cssc = arm64_cssc_decode(x);
    if (cssc != CSSC_NONE)
        return emit_cssc(e, x, cssc);
    uint32_t out;
    bool rflags = false, wflags = false;
    if ((x & 0x1F800000u) == 0x11000000u) {                // add/sub immediate
        bool S = (x >> 29) & 1;
        out = remap(e, x, S ? F_ZR : F_SP, F_SP, F_NONE, F_NONE, false, &wrote);
        wflags = S;
    } else if ((x & 0x1F800000u) == 0x12000000u) {         // logical immediate
        // An undefined form would be undefined on the host too, a SIGILL in
        // the JIT code: its gadget raises the guest's
        if (!bitmask_imm_defined(x >> 31, (x >> 22) & 1, (x >> 10) & 0x3f))
            return false;
        bool S = ((x >> 29) & 3) == 3;
        out = remap(e, x, S ? F_ZR : F_SP, F_ZR, F_NONE, F_NONE, false, &wrote);
        wflags = S;
    } else if ((x & 0x1F800000u) == 0x12800000u) {         // move wide
        unsigned opc = (x >> 29) & 3;
        if (opc == 1 || (!(x >> 31) && (x & (1u << 22)))) return false;
        out = remap(e, x, F_ZR, F_NONE, F_NONE, F_NONE, opc == 3, &wrote);
    } else if ((x & 0x1F800000u) == 0x13000000u) {         // bitfield
        unsigned opc = (x >> 29) & 3;
        if (opc == 3) return false;
        // N not sf, or a 6-bit immr or imms in a 32-bit form: undefined, its
        // gadget raises SIGILL
        unsigned sf = x >> 31, N = (x >> 22) & 1;
        if (N != sf || (!sf && ((x >> 10) & 0x820) != 0))
            return false;
        out = remap(e, x, F_ZR, F_ZR, F_NONE, F_NONE, opc == 1, &wrote);
    } else if ((x & 0xFFE00000u) == 0x93C00000u || (x & 0xFFE08000u) == 0x13800000u) { // extr
        out = remap(e, x, F_ZR, F_ZR, F_ZR, F_NONE, false, &wrote);
    } else if ((x & 0x1F000000u) == 0x0A000000u) {         // logical shifted register
        if (!(x >> 31) && (x & 0x8000u)) return false;
        bool S = ((x >> 29) & 3) == 3;
        out = remap(e, x, F_ZR, F_ZR, F_ZR, F_NONE, false, &wrote);
        wflags = S;
    } else if ((x & 0x1F200000u) == 0x0B000000u) {         // add/sub shifted register
        if (!(x >> 31) && (x & 0x8000u)) return false;
        if (((x >> 22) & 3) == 3) return false;
        bool S = (x >> 29) & 1;
        out = remap(e, x, F_ZR, F_ZR, F_ZR, F_NONE, false, &wrote);
        wflags = S;
    } else if ((x & 0x1FE00000u) == 0x0B200000u) {         // add/sub extended register
        if (((x >> 10) & 7) > 4) return false;
        bool S = (x >> 29) & 1;
        out = remap(e, x, S ? F_ZR : F_SP, F_SP, F_ZR, F_NONE, false, &wrote);
        wflags = S;
    } else if ((x & 0x1FE0FC00u) == 0x1A000000u) {         // adc/sbc
        bool S = (x >> 29) & 1;
        rflags = true;
        wflags = S;
        out = remap(e, x, F_ZR, F_ZR, F_ZR, F_NONE, false, &wrote);
    } else if ((x & 0x3FE00800u) == 0x1A800000u) {         // conditional select
        rflags = true;
        out = remap(e, x, F_ZR, F_ZR, F_ZR, F_NONE, false, &wrote);
    } else if ((x & 0x3FE00410u) == 0x3A400000u) {         // conditional compare (reg / imm)
        rflags = wflags = true;
        bool immf = (x >> 11) & 1;
        out = remap(e, x, F_NONE, F_ZR, immf ? F_NONE : F_ZR, F_NONE, false, &wrote);
    } else if ((x & 0x7FE00000u) == 0x1AC00000u) {         // dp 2 source (32 and 64 bit)
        unsigned op = (x >> 10) & 0x3f;
        if ((op & 0x38) == 0x10 && (x >> 31) != ((op & 3) == 3)) return false;
        // udiv sdiv lslv lsrv asrv rorv crc32*; not pacga/subp/etc.
        if (!((op >= 2 && op <= 3) || (op >= 8 && op <= 11) || (op >= 16 && op <= 23))) return false;
        out = remap(e, x, F_ZR, F_ZR, F_ZR, F_NONE, false, &wrote);
    } else if ((x & 0x7FFF0000u) == 0x5AC00000u) {         // dp 1 source (opcode2 = 0: rbit/rev/clz/cls)
        unsigned op = (x >> 10) & 0x3f;
        if (op > 5 || (op == 3 && !(x >> 31))) return false;
        out = remap(e, x, F_ZR, F_ZR, F_NONE, F_NONE, false, &wrote);
    } else if ((x & 0x1F000000u) == 0x1B000000u) {         // data-processing 3 source
        unsigned op = (x >> 21) & 7;
        if ((x >> 29) & 3) return false;
        if (op != 0 && (!(x >> 31) || (op != 1 && op != 2 && op != 5 && op != 6))) return false;
        if ((op & 3) == 2 && (x & 0x8000u)) return false;   // smulh/umulh
        out = remap(e, x, F_ZR, F_ZR, F_ZR, F_ZR, false, &wrote);
    } else if ((x & 0x0A000000u) == 0x08000000u) {         // loads and stores
        *has_mem = true;
        vflush(e);
        x = arm64_strengthen_acquire(x);
        if ((x & 0x3F000000u) == 0x08000000u)                 // exclusives, acquire/release, compare and swap
            return emit_excl(e, x, spos);
        if ((x & 0x3B000000u) == 0x18000000u)                 // ldr (literal)
            return emit_ldr_literal(e, x, pc, spos);
        return emit_ldst(e, x, spos);
    } else {
        return false;
    }
    if (rflags && !e->hflags) load_flags(e);
    put(e, out);
    if (wflags) {
        store_flags(e);
        e->hflags = true;
    }
    if (wrote >= 0) writeback(e, wrote);
    return true;
}

// Loop blocks, for sync_pinned(): inside [lo, hi) guest register promo_g[i]
// lives in host register promo_h[i] and donor_g[i] is in cpu_state.
struct loopmap { uintptr_t lo, hi; uint8_t n; int8_t g[8], d[8], h[8]; };
static struct loopmap *loopmaps;
static unsigned nloopmaps, cap_loopmaps;
static pthread_mutex_t loopmap_lock = PTHREAD_MUTEX_INITIALIZER;

static void loopmap_add(uintptr_t lo, uintptr_t hi, const struct em *e) {
    pthread_mutex_lock(&loopmap_lock);
    if (nloopmaps == cap_loopmaps) {
        unsigned cap = cap_loopmaps ? 2 * cap_loopmaps : 1024;
        struct loopmap *m = realloc(loopmaps, cap * sizeof(*m));
        if (!m) { pthread_mutex_unlock(&loopmap_lock); return; }
        loopmaps = m;
        cap_loopmaps = cap;
    }
    struct loopmap *m = &loopmaps[nloopmaps++];
    m->lo = lo; m->hi = hi; m->n = e->npromo;
    memcpy(m->g, e->promo_g, 8); memcpy(m->d, e->donor_g, 8); memcpy(m->h, e->promo_h, 8);
    pthread_mutex_unlock(&loopmap_lock);
}

static struct rec_seg *record_segment(const struct em *e) {
    struct rec_seg *r = calloc(1, sizeof(*r));
    if (!r)
        return NULL;
    r->words = malloc(4 * e->n);
    r->rel = malloc(sizeof(*r->rel) * (e->nrel + 1));
    if (!r->words || !r->rel) {
        free(r->words);
        free(r->rel);
        free(r);
        return NULL;
    }
    r->nwords = e->n;
    memcpy(r->words, e->buf, 4 * e->n);
    r->nrel = e->nrel;
    memcpy(r->rel, e->rel, sizeof(*r->rel) * e->nrel);
    r->link_at[0] = e->link_at[0];
    r->link_at[1] = e->link_at[1];
    r->loop = e->loop;
    r->loop_head = e->loop_head;
    r->body_end = e->body_end;
    r->npromo = e->npromo;
    memcpy(r->promo_g, e->promo_g, 8);
    memcpy(r->donor_g, e->donor_g, 8);
    memcpy(r->promo_h, e->promo_h, 8);
    return r;
}

static void patch_here(struct em *e, unsigned at);

// Resolve stub branches and append stubs: x28 = &code[spos + 1]; b code[spos].
// Returns the installed code, NULL if the segment could not be installed.
static uint8_t *finish_native(struct em *e, struct fiber_block *b, uintptr_t orig_first, unsigned first_pos) {
    // The full lookups of the checks that reused an entry (tlb_lookup()):
    // a miss there goes to the stub, a hit back to the access after the
    // check, an sp access's with its entry kept in sp_entry first
    for (unsigned i = 0; i < e->nslow; i++) {
        patch_here(e, e->slow[i].at);
        tlb_check(e, e->slow[i].bytes, e->slow[i].write);
        branch_stub(e, e->slow[i].spos, 2);                                   // b.hi stub
        if (e->slow[i].sp) {
            put(e, 0xCB000000u | (2u << 16) | (T_I << 5) | T_P);                       // sub x8, x10, x2
            put(e, 0xF9000000u | ((LOCAL_sp_entry / 8) << 10) | (1u << 5) | T_P);      // str x8, [x1, #sp_entry]
        }
        put(e, ENC_B(4 * ((int64_t) e->slow[i].at + 1 - (int64_t) e->n)));   // b <the access>
    }
    // one stub per distinct stream position
    unsigned stub_pos[256], stub_at[256], ns = 0;
    for (unsigned i = 0; i < e->nfix; i++) {
        if (e->fix[i].kind == 4)
            continue;
        unsigned s;
        for (s = 0; s < ns && stub_pos[s] != e->fix[i].spos; s++) {}
        if (s == ns) {
            if (ns == 256) return NULL;
            stub_pos[ns++] = e->fix[i].spos;
        }
    }
    for (unsigned s = 0; s < ns; s++) {
        stub_at[s] = e->n;
        if (e->loop) emit_canon(e);
        if (n_pinned) set_last_block(e, b);
        set_pc_const(e, b->addr);   // linked entries skip the pc store
        mov_block_addr(e, 28, code_off(stub_pos[s] + 1));
        // x8 is free at a gadget boundary. The first unit's gadget is now
        // replaced by this code; every other one is still in the stream.
        if (pic_on && stub_pos[s] != first_pos) {
            ldr_block(e, 8, code_off(stub_pos[s]));
            emit_exit_x8(e);
        } else {
            emit_exit(e, stub_pos[s] == first_pos ? orig_first : b->code[stub_pos[s]]);
        }
    }
    uint8_t *dst = e->fail ? NULL : region_alloc(e->n * 4);
    if (!dst)
        return NULL;
    place_arena_base(e, dst);
    b->jit_arenas |= UINT64_C(1) << arena_of(dst);
    for (unsigned i = 0; i < e->nfix; i++) {
        if (e->fix[i].kind == 4) {   // a shared stub, its arena's
            uintptr_t stub = arena_stubs[arena_of(dst)][e->fix[i].stub];
            int64_t d = (int64_t) stub - (int64_t) ((uintptr_t) dst + 4 * e->fix[i].at);
            if (!stub || !fits(d >> 2, 26)) return NULL;
            e->buf[e->fix[i].at] = ENC_B(d);
            if (e->record) {
                unsigned n = e->n;
                e->n = e->fix[i].at;
                add_rel(e, REL_EXIT, e->fix[i].stub);
                e->n = n;
                if (e->fail) return NULL;
            }
            continue;
        }
        unsigned s;
        for (s = 0; stub_pos[s] != e->fix[i].spos; s++) {}
        int64_t d = 4 * ((int64_t) stub_at[s] - (int64_t) e->fix[i].at);
        uint32_t enc;
        if (e->fix[i].kind == 0) enc = ENC_B(d);
        else {
            if (!fits(d >> 2, 19)) return NULL;
            enc = 0x54000000u | ((uint32_t) (d >> 2) & 0x7ffff) << 5 | (e->fix[i].kind == 1 ? 1u : 8u);  // ne / hi
        }
        e->buf[e->fix[i].at] = enc;
    }
    install_code(dst, e->buf, e->n);
    if (e->loop) {
        b->native_loop = (uint32_t *) (dst + 4 * e->loop_head);
        loopmap_add((uintptr_t) b->native_loop, (uintptr_t) dst + 4 * e->body_end, e);
        atomic_fetch_add_explicit(&st_loops, 1, memory_order_relaxed);
    }
    for (int i = 0; i < 2; i++)
        if (e->link_at[i] >= 0) {
            b->native_link[i] = (uint32_t *) (dst + 4 * e->link_at[i]);
            b->native_link_orig[i] = e->buf[e->link_at[i]];
        }
    if (e->record)
        e->last_rec = record_segment(e);
    b->code[first_pos] = (unsigned long) dst;
    if (first_pos == 0 && n_pinned)
        __atomic_store_n(&b->native_entry, (uintptr_t) dst + entry_off(), __ATOMIC_RELEASE);
    return dst;
}



// *site: expected -> v, atomically; false if it held something else.
static bool claim_u64(uint64_t *site, uint64_t expected, uint64_t v) {
    if (__atomic_load_n(site, __ATOMIC_ACQUIRE) != expected)
        return false;
#if TARGET_OS_OSX
    bool was_writable = jit_writable;
#endif
    jit_write_begin();
    bool ok = __atomic_compare_exchange_n((uint64_t *) ((uint8_t *) site + rw_delta), &expected, v, false,
                                          __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
#if TARGET_OS_OSX
    if (!was_writable)
        jit_exec_ready();
#endif
    return ok;
}

// Where a direct link from `from` to `to` goes: the hot entry within one
// module context, else the cross-module entry (which loads x29; x9 holds the
// slot, i.e. to's &code[0]). 0: `to` has no native code.

static uintptr_t link_target(struct fiber_block *from, struct fiber_block *to) {
    uintptr_t entry = __atomic_load_n(&to->native_entry, __ATOMIC_ACQUIRE);
    if (!entry)
        return 0;
    return to->jit_ctx == from->jit_ctx ? entry + 4 : entry;
}

static void index_direct_link(const struct fiber_block *from, uintptr_t target);

// PIC code is shared: every block with the same translation (in this and
// other address spaces) has the same direct-link site. So deciding a chain
// and claiming the site are one step: a successor may be chained only once
// the site's literal names its code, since any block that claims the site
// later would take the branch in every chain made while it was unlinked.
bool jit_chain_ok(struct fiber_block *from, int i, struct fiber_block *to) {
    if (!pic_on || !from->native_link[i])
        return true;
    uint32_t *site = from->native_link[i];
    bool writable = (uintptr_t) site >= (uintptr_t) region && (uintptr_t) site < (uintptr_t) region + region_size;
    uint64_t lit = __atomic_load_n((uint64_t *) (site + 1), __ATOMIC_ACQUIRE);
    // If registration ran out of memory there is no entry to restore this
    // site's original instruction when its target arena is reclaimed.
    if (lit == LINK_UNSET && (!writable || link_off || !from->jit_registered))
        return true;   // the branch always falls through
    uintptr_t target = link_target(from, to);
    if (!target)
        return false;
    int64_t d = (int64_t) target - (int64_t) (uintptr_t) site;
    if (lit == LINK_UNSET) {
        if (fits(d >> 2, 26) && claim_u64((uint64_t *) (site + 1), LINK_UNSET, (uint64_t) d)) {
            if (n_arenas > 1)
                index_direct_link(from, target);
            patch_insn(site, ENC_B(d));
            atomic_fetch_add_explicit(&st_links, 1, memory_order_relaxed);
            return true;
        }
        lit = __atomic_load_n((uint64_t *) (site + 1), __ATOMIC_ACQUIRE);
    }
    return lit == (uint64_t) d;
}

bool jit_chain_refused(struct fiber_block *from, int i, struct fiber_block *to) {
    // The slot stays unchained (bit 63, the guest address below: the gadgets
    // and the run loop read it as before); bit 62 tells from's native code to
    // enter the successor recorded in from's context slot instead.
    struct jit_ctx *ctx = from->jit_ctx;
    if (!pic_on || !ctx || !from->native_link[i] || !from->jump_ip[i] ||
        __atomic_load_n(&ctx->slot[from->jit_idx].blk, __ATOMIC_ACQUIRE) != from)
        return false;
    __atomic_store_n(&ctx_far(ctx, from->jit_idx)->alt[i], (uintptr_t) to->code, __ATOMIC_RELEASE);
    __atomic_store_n(from->jump_ip[i], *from->jump_ip[i] | 1UL << 62, __ATOMIC_RELEASE);
    jit_chain_written(from, i);
    return true;
}

void jit_chain_written(struct fiber_block *from, int i) {
    // from keeps its slot meanwhile: it is not jetsam (asbestos lock held),
    // and only a jetsam block's slot goes to another block
    struct jit_ctx *ctx = from->jit_ctx;
    if (!pic_on || !ctx || !from->jump_ip[i] ||
        __atomic_load_n(&ctx->slot[from->jit_idx].blk, __ATOMIC_ACQUIRE) != from)
        return;
    __atomic_store_n(&ctx->slot[from->jit_idx].chain[i], *from->jump_ip[i], __ATOMIC_RELEASE);
}

void jit_link(struct fiber_block *from, int i, struct fiber_block *to) {
    if (!from->native_link[i] || link_off)
        return;
    if (pic_on)
        return;   // jit_chain_ok() claimed the site, if it could, as it allowed the chain
    uintptr_t entry = to->code[0], target = entry + 4 * (uintptr_t) prologue_words;
    if (from->native_loop && i == 0) {
        // back edge of a loop block: only into its own loop head (registers
        // promoted); a replacement block for the same address gets the slow path
        if (to != from)
            return;
        target = (uintptr_t) from->native_loop;
    } else if (entry < (uintptr_t) region || entry >= (uintptr_t) region + region_size) {
        return;   // successor starts in the gadget world
    }
    int64_t d = (int64_t) target - (int64_t) (uintptr_t) from->native_link[i];
    if (!fits(d >> 2, 26))
        return;
    patch_insn(from->native_link[i], ENC_B(d));
    atomic_fetch_add_explicit(&st_links, 1, memory_order_relaxed);
}

void jit_unlink(struct fiber_block *from, int i) {
    if (pic_on) {
        // PIC links are guarded, never undone; a refused successor goes away
        struct jit_ctx *ctx = from->jit_ctx;
        if (ctx && __atomic_load_n(&ctx->slot[from->jit_idx].blk, __ATOMIC_ACQUIRE) == from)
            __atomic_store_n(&ctx_far(ctx, from->jit_idx)->alt[i], 0, __ATOMIC_RELEASE);
        return;
    }
    if (!from->native_link[i])
        return;
    patch_insn(from->native_link[i], from->native_link_orig[i]);
}

// ---- block ends ----

// Patch the branch at `at` (b.cond / cbz / tbz / b) to jump to the current end.
static void patch_here(struct em *e, unsigned at) {
    // A full buffer makes put() fail and leaves `at` == n: buf[n] is past the
    // end (it is e->n itself), so never patch then; the segment is dropped.
    if (e->fail || at >= e->n) {
        e->fail = true;
        return;
    }
    int64_t d = (int64_t) e->n - (int64_t) at;   // words
    uint32_t x = e->buf[at];
    if ((x & 0x7E000000u) == 0x36000000u) {                                     // tbz/tbnz
        if (!fits(d, 14)) { e->fail = true; return; }
        e->buf[at] = (x & ~(0x3fffu << 5)) | ((uint32_t) d & 0x3fff) << 5;
    } else if ((x & 0x7C000000u) == 0x14000000u) {                              // b
        e->buf[at] = (x & 0xFC000000u) | ((uint32_t) d & 0x3ffffff);
    } else {                                                                    // b.cond, cbz
        if (!fits(d, 19)) { e->fail = true; return; }
        e->buf[at] = (x & ~(0x7ffffu << 5)) | ((uint32_t) d & 0x7ffff) << 5;
    }
}

// x28 = successor's code stream (block->code or a mid-block slot). Dispatch
// into it: native entries are entered hot (skipping the pinned-register
// prologue), anything else gets the pinned registers stored first.
static void emit_native_dispatch_ex(struct em *e, bool block_start);
static void emit_native_dispatch(struct em *e) { emit_native_dispatch_ex(e, false); }

// block_start: x28 points at a successor's code[0]; if that block is not
// native, record it as last_block for the run loop (native blocks set
// last_block themselves on the way out).
static void emit_native_dispatch_ex(struct em *e, bool block_start) {
    put(e, 0xF8408788u);                                         // ldr x8, [x28], #8
    if (n_pinned == 0) {
        put(e, 0xD61F0100u);                                     // br x8
        return;
    }
    mov_arena_base(e, 10);
    put(e, 0xCB0A010Au);                                         // sub x10, x8, x10
    put(e, 0xD35BFD4Au);                                         // lsr x10, x10, #27  (an arena: 128MB at most)
    unsigned cold = e->n; put(e, 0xB500000Au);                   // cbnz x10, cold
    if (pic_on && block_start) {
        put(e, 0x91000108u | ((uint32_t) (4 * (prologue_words - 1)) << 10));   // add x8, x8, #cross-module entry
        put(e, 0xD1002389u);                                     // sub x9, x28, #8
        enter_native(e);
    } else {
        put(e, 0x91000108u | ((uint32_t) (4 * prologue_words) << 10));   // add x8, x8, #hot entry
        put(e, 0xD61F0100u);                                     // br x8
    }
    patch_here(e, cold);
    if (block_start) {
        put(e, 0xD1000000u | ((FIBER_BLOCK_code + 8) << 10) | (28u << 5) | 10);   // sub x10, x28, #code+8
        if (n_pinned)
            put(e, 0xF9000000u | ((LOCAL_last_block / 8) << 10) | (1u << 5) | 10);   // str x10, [x1, #last_block]
        put(e, 0xF9400000u | ((FIBER_BLOCK_addr / 8) << 10) | (10u << 5) | 11);  // ldr x11, [x10, #addr]
        put(e, 0xF9000000u | ((CPU_pc / 8) << 10) | (1u << 5) | 11);             // str x11, [x1, #pc]
    }
    emit_exit_x8(e);                                             // not native: store, br x8
}

// Leave the block through code-stream slot `slot` exactly like inline_chain:
// chained -> count the cycle, check poke, set last_block, dispatch into the
// successor; unchained -> hand the guest PC back to the run loop.
// self_loop: the taken back edge of a loop block (e->loop). Linked, it goes to
// the loop head with the promoted registers in place; every other way out
// swaps them back first.
static void emit_refused_edge(struct em *e, unsigned generic, int link);

// Install the stub in e as arena k's stubs[id] (its branches to the arena's
// other stubs resolved), and for the first arena keep its words and
// relocations for the recording's header.
static void install_stub(struct em *e, int id, unsigned k) {
    uint8_t *dst = e->fail ? NULL : region_alloc(e->n * 4);
    if (!dst)
        return;
    place_arena_base(e, dst);
    for (unsigned i = 0; i < e->nfix; i++) {
        uintptr_t stub = e->fix[i].kind == 4 ? arena_stubs[k][e->fix[i].stub] : 0;
        int64_t d = (int64_t) stub - (int64_t) ((uintptr_t) dst + 4 * e->fix[i].at);
        if (!stub || !fits(d >> 2, 26))
            return;
        e->buf[e->fix[i].at] = ENC_B(d);
        unsigned n = e->n;
        e->n = e->fix[i].at;
        add_rel(e, REL_EXIT, e->fix[i].stub);
        e->n = n;
    }
    if (e->fail)
        return;
    install_code(dst, e->buf, e->n);
    arena_stubs[k][id] = (uintptr_t) dst;
    if (k == 0) {
        stub_rec[id] = record_segment(e);
        stubs[id] = (uintptr_t) dst;
    }
}

// PIC with pinned registers: the slow paths of a block end (see
// emit_chain_outlined()), as emit_chain_ex() has them inline. Arena k's.
static void make_stubs(unsigned k) {
    struct em *e = calloc(1, sizeof(*e));
    if (!e)
        return;
    int ne = (int) offsetof(struct fiber_block, native_entry) - FIBER_BLOCK_code;
    int boff = FIBER_BLOCK_addr - FIBER_BLOCK_code;
    for (int id = STUB_GENERIC; id < NSTUBS; id++) {
        memset(e, 0, sizeof(*e));
        e->link_at[0] = e->link_at[1] = -1;
        if (id == STUB_GENERIC) {
            // First the successor x9 names against the one the running
            // translation's block expects there (w10 = idx << 2 | link, from
            // both ways in): the slot's block's jump_ip[link] before it was
            // chained, the guest address it goes to (gen.c's fake ip, bit 63
            // set), which a chain only ever points at a block of (the run
            // loop's, fiber_block_hot()). Claude Code was killed by a JIT
            // fault here, x9 0 (858, twice), and once (859) its GC thread's
            // bl to __aarch64_ldadd4_acq_rel ran DFG's SpeculativeJIT::allocate
            // instead, x0 the call's -1: the chain took it elsewhere, and
            // nothing told till the code it ran there faulted. Any other: a
            // fault at the ldr of CHAIN_BAD, which fault_ctx_report() tells
            // of (the slot, its block, what it expects, what x9 names).
            int jo = (int) offsetof(struct fiber_block, old_jump_ip);
            put(e, 0x1200054Bu);                                                         // and w11, w10, #3
            put(e, 0x7100097Fu);                                                         // cmp w11, #2
            unsigned go = e->n; put(e, 0x54000000u);                                     // b.eq go (no jump_ip slot)
            unsigned bad1 = e->n; put(e, 0xB4000009u);                                   // cbz x9, bad
            put(e, 0x53027D4Cu);                                                         // lsr w12, w10, #2
            put(e, 0x8B0C03ACu | CTX_SLOT_LOG2 << 10);                                   // add x12, x29, x12, lsl #5
            put(e, 0xF9400000u | ((CTX_BLK / 8) << 10) | (12u << 5) | 12);               // ldr x12, [x12, #CTX_BLK]
            unsigned bad2 = e->n; put(e, 0xB400000Cu);                                   // cbz x12, bad
            put(e, 0x8B0B0D8Cu);                                                         // add x12, x12, x11, lsl #3
            put(e, 0xF9400000u | ((uint32_t) (jo / 8) << 10) | (12u << 5) | 12);         // ldr x12, [x12, #old_jump_ip]
            put(e, 0xF8400000u | ((uint32_t) (boff & 0x1ff) << 12) | (9u << 5) | 11);    // ldur x11, [x9, #addr-code]
            put(e, 0xCA0B018Cu);                                                         // eor x12, x12, x11
            put(e, 0xD370BD8Cu);                                                         // lsl x12, x12, #16 (bit 63 out)
            unsigned bad3 = e->n; put(e, 0xB500000Cu);                                   // cbnz x12, bad
            patch_here(e, go);
            put(e, 0xF8400000u | ((uint32_t) (ne & 0x1ff) << 12) | (9u << 5) | 8);       // ldur x8, [x9, #native_entry-code]
            unsigned slow = e->n; put(e, 0xB4000008u);                                   // cbz x8, slow
            enter_native(e);
            patch_here(e, slow);
            put(e, 0xF8400000u | ((uint32_t) (boff & 0x1ff) << 12) | (9u << 5) | 11);    // ldur x11, [x9, #addr-code]
            put(e, 0xF9000000u | ((CPU_pc / 8) << 10) | (1u << 5) | 11);                 // str x11, [x1, #pc]
            put(e, 0xAA0903FCu);                                                         // mov x28, x9
            emit_native_dispatch_ex(e, true);
            patch_here(e, bad1);
            patch_here(e, bad2);
            patch_here(e, bad3);
            put(e, 0xD2A00008u | (uint32_t) (CHAIN_BAD >> 16) << 5);                     // movz x8, #CHAIN_BAD >> 16, lsl #16
            put(e, 0xF9400108u);                                                         // ldr x8, [x8]
        } else if (id == STUB_POKE) {
            put(e, 0xF8400000u | ((uint32_t) (boff & 0x1ff) << 12) | (9u << 5) | 11);    // ldur x11, [x9, #addr-code]
            put(e, 0xF9000000u | ((CPU_pc / 8) << 10) | (1u << 5) | 11);                 // str x11, [x1, #pc]
            put(e, 0xD1000000u | (FIBER_BLOCK_code << 10) | (9u << 5) | 8);              // sub x8, x9, #code
            put(e, 0xF9000000u | ((LOCAL_last_block / 8) << 10) | (1u << 5) | 8);        // str x8, [x1, #last_block]
            put(e, 0xAA0903FCu);                                                         // mov x28, x9
            emit_exit(e, (uintptr_t) jit_fiber_ret);
        } else {
            // refused (emit_refused_edge()): x9 = far[idx].alt[link] if set, enter it
            put(e, 0x1200054Bu);                                                         // and w11, w10, #3
            put(e, 0x7100097Fu);                                                         // cmp w11, #2
            unsigned plain1 = e->n; put(e, 0x54000000u);                                 // b.eq plain
            unsigned plain2 = e->n; put(e, 0xB6F00009u);                                 // tbz x9, #62, plain
            put(e, 0x53027D4Cu);                                                         // lsr w12, w10, #2
            put(e, 0x8B0C058Cu);                                                         // add x12, x12, x12, lsl #1
            put(e, 0xCB0C0FACu);                                                         // sub x12, x29, x12, lsl #3
            put(e, 0x8B0B0D8Cu);                                                         // add x12, x12, x11, lsl #3
            put(e, 0xF8400000u | ((uint32_t) ((int) offsetof(struct jit_far, alt) - CTX_FAR) & 0x1ff) << 12
                   | (12u << 5) | 12);                                                   // ldur x12, [x12, #alt-CTX_FAR]
            unsigned plain3 = e->n; put(e, 0xB400000Cu);                                 // cbz x12, plain
            put(e, 0xAA0C03E9u);                                                         // mov x9, x12
            emit_to_stub(e, STUB_GENERIC);
            patch_here(e, plain1); patch_here(e, plain2); patch_here(e, plain3);
            // the run loop chains the slot on its way back (set_last_block())
            put(e, 0x53027D4Cu);                                                         // lsr w12, w10, #2
            put(e, 0x8B0C03ACu | CTX_SLOT_LOG2 << 10);                                   // add x12, x29, x12, lsl #5
            put(e, 0xF9400000u | ((CTX_BLK / 8) << 10) | (12u << 5) | 8);                // ldr x8, [x12, #CTX_BLK]
            put(e, 0xF9000000u | ((LOCAL_last_block / 8) << 10) | (1u << 5) | 8);        // str x8, [x1, #last_block]
            put(e, 0x9240BC00u | (9u << 5) | 11);                                        // and x11, x9, #0xffffffffffff
            put(e, 0xF9000000u | ((CPU_pc / 8) << 10) | (1u << 5) | 11);                 // str x11, [x1, #pc]
            put(e, 0xAA0903FCu);                                                         // mov x28, x9
            emit_exit(e, (uintptr_t) jit_fiber_ret_chain);
        }
        install_stub(e, id, k);
        if (!arena_stubs[k][id])
            break;   // block ends stay inline (emit_chain_ex() checks stubs[STUB_UNCH])
    }
    free(e);
}

// x9 = block b's chain slot `slot`, its jump_ip[link]. PIC: the copy in the
// context slot, one load from x29 (jit_chain_written() keeps it the slot's).
static void ldr_chain_slot(struct em *e, struct fiber_block *b, unsigned long *slot, int link) {
    if (pic_on && link >= 0 && link < 2 && slot == b->jump_ip[link])
        ldr_ctx_chain(e, 9, link);
    else
        ldr_block(e, 9, (unsigned) ((char *) slot - (char *) b));
}

// PIC block end, outlined (stubs made): only what the common case runs stays
// inline. Chained slot -> count the cycle -> the direct link, or, not linked
// yet, STUB_GENERIC; the cycle count wrapping and an unchained slot go to
// their stubs. The slot is loaded before the count, so the stubs all start
// from it in x9.
static void emit_chain_outlined(struct em *e, struct fiber_block *b, unsigned long *slot, int link) {
    ldr_chain_slot(e, b, slot, link);
    unsigned to_unch = e->n; put(e, 0xB7F80009u);                     // tbnz x9, #63, unchained
    unsigned to_poke = ~0u;
    if (!e->chain_fwd) {   // forward edges do not count (see emit_chain_ex)
        put(e, 0x110005EFu);                                           // add w15, w15, #1
        put(e, 0x720025FFu);                                           // tst w15, #0x3ff
        to_poke = e->n; put(e, 0x54000000u);                           // b.eq poke
    }
    if (!(e->n & 1))
        put(e, NOP);   // keep the literal 8-byte aligned (segments start 16-aligned)
    unsigned site = e->n; put(e, 0x14000000u);                         // b <link entry> (patched)
    if (link >= 0 && link < 2) e->link_at[link] = (int) site;
    put(e, LINK_UNSET); put(e, 0);                                     // literal: target - branch
    patch_here(e, site);
    // the slot and the link, which STUB_GENERIC checks its successor by, and a
    // fault there tells of (fault_ctx_report()), as the unchained path has
    uint32_t p = e->idx << 2 | (link >= 0 && link < 2 ? (uint32_t) link : 2u);
    put(e, 0x5280000Au | (p & 0xffff) << 5);                          // movz w10, #p
    if (p >> 16)
        put(e, 0x72A0000Au | (p >> 16) << 5);                          // movk w10, #p >> 16, lsl #16
    emit_to_stub(e, STUB_GENERIC);
    if (to_poke != ~0u) {
        patch_here(e, to_poke);
        emit_to_stub(e, STUB_POKE);
    }
    patch_here(e, to_unch);
    put(e, 0x5280000Au | (p & 0xffff) << 5);                          // movz w10, #p
    if (p >> 16)
        put(e, 0x72A0000Au | (p >> 16) << 5);                          // movk w10, #p >> 16, lsl #16
    emit_to_stub(e, STUB_UNCH);
}

static void emit_chain_ex(struct em *e, struct fiber_block *b, unsigned long *slot, int link, bool self_loop) {
    if (pic_on && n_pinned && !self_loop && stubs[STUB_UNCH]) {
        emit_chain_outlined(e, b, slot, link);
        return;
    }
    bool reg_cycle = n_pinned > 0;
    unsigned generic = 0;   // PIC: chained successor in x9, entered natively or through its gadgets
    int boff = FIBER_BLOCK_addr - FIBER_BLOCK_code;
    unsigned to_poke1, to_poke2 = 0;
    if (reg_cycle) {
        // Cycle counter lives in w15; poke is checked when it wraps. The
        // count comes first so a direct link needs nothing but the branch:
        // jit_link() turns the nop into `b <successor hot entry>`, skipping
        // the slot load and the pc store (every native exit stores pc).
        // Forward edges do not count: a cycle of blocks always has an edge
        // to a lower or equal address (or a ret, which counts too), so poke
        // and the timer are still seen within bounded time.
        if (e->chain_fwd && !self_loop) {
            to_poke1 = ~0u;
        } else {
            put(e, 0x110005EFu);                                                 // add w15, w15, #1
            put(e, 0x720025FFu);                                                 // tst w15, #0x3ff
            to_poke1 = e->n; put(e, 0x54000000u);                                // b.eq poke
        }
        if (!pic_on) {
            if (link >= 0 && link < 2) e->link_at[link] = (int) e->n;
            put(e, NOP);
        } else if (self_loop) {
            // Still chained to itself (an invalidation restores the slot):
            // straight back to the loop head, promoted registers in place.
            ldr_chain_slot(e, b, slot, link);
            ldr_ctx_block(e, 10);
            put(e, 0x91000000u | (FIBER_BLOCK_code << 10) | (10u << 5) | 10);  // add x10, x10, #code
            put(e, 0xEB0A013Fu);                                                 // cmp x9, x10
            put(e, 0x54000000u | ((uint32_t) (e->loop_head - (int) e->n) & 0x7ffff) << 5);   // b.eq loop_head
        }
        if (self_loop) emit_canon(e);
    }
    ldr_chain_slot(e, b, slot, link);
    unsigned to_unch = e->n; put(e, 0xB7F80009u);                 // tbnz x9, #63, unchained
    if (pic_on && reg_cycle) {
        // Direct link: jit_link() turns this branch into `b <successor's hot
        // entry>` (an AOT image has it from the start) and records the target,
        // relative to the branch, in the literal after it. jit_chain_ok() only
        // lets the slot chain to a block entered there, so the branch needs no
        // check of its own; a successor it refuses marks the slot instead
        // (jit_chain_refused(), handled at `unchained` below).
        if (!(e->n & 1))
            put(e, NOP);   // keep the literal 8-byte aligned (segments start 16-aligned)
        unsigned site = e->n; put(e, 0x14000000u);                               // b <link entry> (patched)
        if (link >= 0 && link < 2) e->link_at[link] = (int) site;
        put(e, LINK_UNSET); put(e, 0);                                           // literal: target - branch
        patch_here(e, site);                                                     // unlinked: fall to the next line
        generic = e->n;
        // Not linked yet: the successor's native code, if it has some.
        int ne = (int) offsetof(struct fiber_block, native_entry) - FIBER_BLOCK_code;
        put(e, 0xF8400000u | ((uint32_t) (ne & 0x1ff) << 12) | (9u << 5) | 8);  // ldur x8, [x9, #native_entry-code]
        unsigned slow = e->n; put(e, 0xB4000008u);                               // cbz x8, slow
        enter_native(e);
        patch_here(e, slow);
    }
    put(e, 0xF8400000u | ((uint32_t) (boff & 0x1ff) << 12) | (9u << 5) | 11);   // ldur x11, [x9, #addr-code]
    put(e, 0xF9000000u | ((CPU_pc / 8) << 10) | (1u << 5) | 11);                 // str x11, [x1, #pc]
    if (!reg_cycle) {
        put(e, 0xB9400000u | ((CPU_cycle / 4) << 10) | (1u << 5) | 8);           // ldr w8, [x1, #cycle]
        put(e, 0x11000508u);                                                     // add w8, w8, #1
        put(e, 0xB9000000u | ((CPU_cycle / 4) << 10) | (1u << 5) | 8);           // str w8, [x1, #cycle]
        put(e, 0x7200251Fu);                                                     // tst w8, #0x3ff
        to_poke1 = e->n; put(e, 0x54000000u);                                    // b.eq poke
        put(e, 0xF9400000u | ((CPU_poked_ptr / 8) << 10) | (1u << 5) | 8);       // ldr x8, [x1, #poked_ptr]
        put(e, 0x39400108u);                                                     // ldrb w8, [x8]
        to_poke2 = e->n; put(e, 0x35000008u);                                    // cbnz w8, poke
        put(e, 0xD1000000u | (FIBER_BLOCK_code << 10) | (9u << 5) | 8);          // sub x8, x9, #code
        put(e, 0xF9000000u | ((LOCAL_last_block / 8) << 10) | (1u << 5) | 8);    // str x8, [x1, #last_block]
        // Direct link: jit_link() turns this nop into `b <successor hot entry>`.
        if (!pic_on) {
            if (link >= 0 && link < 2) e->link_at[link] = (int) e->n;
            put(e, NOP);
        }
    }
    put(e, 0xAA0903FCu);                                                         // mov x28, x9
    emit_native_dispatch_ex(e, true);
    if (to_poke1 != ~0u) patch_here(e, to_poke1);
    if (!reg_cycle) patch_here(e, to_poke2);
    // timer / poke: enter the successor through the run loop
    if (reg_cycle) {
        if (self_loop) emit_canon(e);
        ldr_chain_slot(e, b, slot, link);
        unsigned unch2 = e->n; put(e, 0xB7F80009u);                              // tbnz x9, #63, unchained
        put(e, 0xF8400000u | ((uint32_t) (boff & 0x1ff) << 12) | (9u << 5) | 11);   // ldur x11, [x9, #addr-code]
        put(e, 0xF9000000u | ((CPU_pc / 8) << 10) | (1u << 5) | 11);             // str x11, [x1, #pc]
        put(e, 0xD1000000u | (FIBER_BLOCK_code << 10) | (9u << 5) | 8);          // sub x8, x9, #code
        put(e, 0xF9000000u | ((LOCAL_last_block / 8) << 10) | (1u << 5) | 8);    // str x8, [x1, #last_block]
        put(e, 0xAA0903FCu);                                                     // mov x28, x9
        emit_exit(e, (uintptr_t) jit_fiber_ret);
        patch_here(e, to_unch);
        if (pic_on)
            emit_refused_edge(e, generic, link);   // not after a poke: that goes to the run loop
        patch_here(e, unch2);
    } else {
        put(e, 0xD1000000u | (FIBER_BLOCK_code << 10) | (9u << 5) | 8);          // sub x8, x9, #code
        put(e, 0xF9000000u | ((LOCAL_last_block / 8) << 10) | (1u << 5) | 8);    // str x8, [x1, #last_block]
        put(e, 0xAA0903FCu);                                                     // mov x28, x9
        emit_exit(e, (uintptr_t) jit_fiber_ret);
        patch_here(e, to_unch);
    }
    set_last_block(e, b);   // the run loop chains our slot on its way back
    put(e, 0x9240BC00u | (9u << 5) | 11);                                        // and x11, x9, #0xffffffffffff
    put(e, 0xF9000000u | ((CPU_pc / 8) << 10) | (1u << 5) | 11);                 // str x11, [x1, #pc]
    put(e, 0xAA0903FCu);                                                         // mov x28, x9
    emit_exit(e, (uintptr_t) jit_fiber_ret_chain);
}

static void emit_chain(struct em *e, struct fiber_block *b, unsigned long *slot, int link) {
    emit_chain_ex(e, b, slot, link, false);
}

// A guest call (bl, blr) whose return continuation is jump_ip[0], the guest
// return address in host register h: a host bl, so that the return is a
// host ret, which the CPU predicts from its own stack of the bls it ran
// (an indirect branch at each ret site, from the targets it saw there,
// missed often: ret, blr and br block ends were a fifth of python's
// samples). The frame's shadow stack (struct fiber_frame) gets an entry: the
// return address inverted, the host address the bl returns to, x29. The bl
// goes to the code entering the callee, which the caller emits after the
// return's (the trampoline: emit_ss_tramp()); the return comes back right
// after the bl, to the block end for jump_ip[0], which the caller emits
// next. Returns the bl's index, -1 for none (no shadow stack).
static int emit_ss_call(struct em *e, int h) {
    if (ss_off)
        return -1;
    put(e, 0xB9400000u | ((LOCAL_ss_top / 4) << 10) | (1u << 5) | 12);         // ldr w12, [x1, #ss_top]
    put(e, 0x1100058Cu);                                                       // add w12, w12, #1
    put(e, 0x1200158Cu);                                                       // and w12, w12, #63
    put(e, 0xB9000000u | ((LOCAL_ss_top / 4) << 10) | (1u << 5) | 12);         // str w12, [x1, #ss_top]
    put(e, 0x91000000u | (LOCAL_ss << 10) | (1u << 5) | 11);                   // add x11, x1, #ss
    put(e, 0x8B0C156Bu);                                                       // add x11, x11, x12, lsl #5
    put(e, 0xAA2003E8u | ((uint32_t) h << 16));                                // mvn x8, xh
    put(e, 0x10000009u | (4u << 5));                                           // adr x9, <after the bl>: 4 words on
    put(e, 0xA9002568u);                                                       // stp x8, x9, [x11]
    put(e, 0xF900097Du);                                                       // str x29, [x11, #16]
    int at = (int) e->n;
    put(e, 0x94000000u);                                                       // bl <trampoline> (patched)
    atomic_fetch_add_explicit(&st_ss_calls, 1, memory_order_relaxed);
    return at;
}

// The trampoline of emit_ss_call()'s bl at `at` begins here
static void emit_ss_tramp(struct em *e, int at) {
    if (at < 0 || (unsigned) at >= e->n) {
        if (at >= 0) e->fail = true;
        return;
    }
    e->buf[at] = 0x94000000u | ((uint32_t) (e->n - (unsigned) at) & 0x3ffffff);
}

// ret: same as the RET gadget, but with its own dispatch branch per site.
// First the frame's shadow stack: its last entry the call this returns from
// (the address its bl returned to inverted is the target's), a host ret to
// where its bl returned, x29 back as it was there.
static void emit_ret(struct em *e, struct fiber_block *b, int rn) {
    int h = rn == 31 ? 31 : hreg(e, rn);
    put(e, 0x9240BC00u | ((uint32_t) h << 5) | 10);                              // and x10, xh, #0xffffffffffff
    put(e, 0xF9000000u | ((CPU_pc / 8) << 10) | (1u << 5) | 10);                 // str x10, [x1, #pc]
    unsigned miss0 = ~0u;
    if (n_pinned) {
        // ret counts a cycle: with forward edges uncounted, a loop closed by
        // a ret to a cached return address would otherwise never see poke
        put(e, 0x110005EFu);                                                     // add w15, w15, #1
        put(e, 0x720025FFu);                                                     // tst w15, #0x3ff
        miss0 = e->n; put(e, 0x54000000u);                                       // b.eq miss (timer/poke)
    }
    if (!ss_off) {
        put(e, 0xB9400000u | ((LOCAL_ss_top / 4) << 10) | (1u << 5) | 12);     // ldr w12, [x1, #ss_top]
        put(e, 0x91000000u | (LOCAL_ss << 10) | (1u << 5) | 11);               // add x11, x1, #ss
        put(e, 0x8B0C156Bu);                                                   // add x11, x11, x12, lsl #5
        put(e, 0xA9402169u);                                                   // ldp x9, x8, [x11]
        put(e, 0xCA2A0129u);                                                   // eon x9, x9, x10: 0 if it is ~x10
        unsigned other = e->n; put(e, 0xB5000009u);                            // cbnz x9, other
        put(e, 0x5100058Cu);                                                   // sub w12, w12, #1
        put(e, 0x1200158Cu);                                                   // and w12, w12, #63
        put(e, 0xB9000000u | ((LOCAL_ss_top / 4) << 10) | (1u << 5) | 12);     // str w12, [x1, #ss_top]
        put(e, 0xF940097Du);                                                   // ldr x29, [x11, #16]
        put(e, 0xD65F0100u);                                                   // ret x8
        patch_here(e, other);
        atomic_fetch_add_explicit(&st_ss_rets, 1, memory_order_relaxed);
    }
    put(e, 0xD3443D4Bu);                                                         // ubfx x11, x10, #4, #12
    put(e, 0x91000000u | (LOCAL_ret_cache << 10) | (1u << 5) | 12);              // add x12, x1, #ret_cache
    put(e, 0xF86B798Cu);                                                         // ldr x12, [x12, x11, lsl #3]
    unsigned miss1 = e->n; put(e, 0xB400000Cu);                                  // cbz x12, miss
    put(e, 0xF9400589u);                                                         // ldr x9, [x12, #8]
    put(e, 0xEB09015Fu);                                                         // cmp x10, x9
    unsigned miss2 = e->n; put(e, 0x54000001u);                                  // b.ne miss
    put(e, 0xF940099Cu);                                                         // ldr x28, [x12, #16]
    unsigned unch = e->n; put(e, 0xB7F8001Cu);                                   // tbnz x28, #63, unchained
    if (n_pinned) {
        // successor native: straight into its hot entry
        int ne = (int) offsetof(struct fiber_block, native_entry) - (int) offsetof(struct fiber_block, code);
        put(e, 0xF8400000u | ((uint32_t) (ne & 0x1ff) << 12) | (28u << 5) | 8);  // ldur x8, [x28, #native_entry-code]
        unsigned slow = e->n; put(e, 0xB4000008u);                               // cbz x8, slow
        if (pic_on) {
            put(e, 0xAA1C03E9u);                                                 // mov x9, x28
            enter_native(e);
        } else {
            put(e, 0xD61F0100u);                                                 // br x8
        }
        patch_here(e, slow);
    }
    if (!n_pinned) {
        put(e, 0xD1000000u | (FIBER_BLOCK_code << 10) | (28u << 5) | 8);         // sub x8, x28, #code
        put(e, 0xF9000000u | ((LOCAL_last_block / 8) << 10) | (1u << 5) | 8);    // str x8, [x1, #last_block]
    }
    emit_native_dispatch_ex(e, true);
    patch_here(e, unch);
    put(e, 0xF9400188u);                                                         // ldr x8, [x12]
    put(e, 0xF9000000u | ((LOCAL_last_block / 8) << 10) | (1u << 5) | 8);        // str x8, [x1, #last_block]
    emit_exit(e, (uintptr_t) jit_fiber_ret);
    patch_here(e, miss1);
    patch_here(e, miss2);
    if (miss0 != ~0u) patch_here(e, miss0);
    set_last_block(e, b);
    emit_exit(e, (uintptr_t) jit_fiber_ret);
}

// br / blr: look the target up in the per-thread block cache like the run
// loop does (same hash, same staleness check) and dispatch straight into the
// block on a hit; otherwise hand the guest PC back to the run loop.
// xd = x2 + off
static void emit_add_x2(struct em *e, int rd, size_t off) {
    if (off < (1u << 24) && !(off & 0xfff)) {
        put(e, 0x91400000u | (uint32_t) (off >> 12) << 10 | (2u << 5) | (uint32_t) rd);   // add xd, x2, #off>>12, lsl #12
        return;
    }
    mov_imm64(e, rd, off);
    put(e, 0x8B020000u | ((uint32_t) rd << 5) | (uint32_t) rd);                // add xd, xd, x2
}

// ret_cache[(ret >> 4) & 0xfff] = x9 (xbase = &ret_cache, xh = ret). PIC code
// cannot bake the index: it depends on where the module is mapped.
static void store_ret_cache(struct em *e, int h, uint64_t ret, int base) {
    if (!pic_on) {
        put(e, 0xF9000000u | ((uint32_t) ((ret >> 4) & 0xfff) << 10) | ((uint32_t) base << 5) | 9);  // str x9, [xbase, #idx*8]
        return;
    }
    put(e, 0xD3443C00u | ((uint32_t) h << 5) | 11);                                  // ubfx x11, xh, #4, #12
    put(e, 0xF82B7809u | ((uint32_t) base << 5));                                    // str x9, [xbase, x11, lsl #3]
}

// x9 = the block cached for guest address x10 (tlb->block_cache, as
// fiber_ret's lookup keeps it); the four branches go to a miss. An entry may
// be a block invalidated since (is_jetsam): a miss. A stale generation is one
// too, so that the run loop empties the ret_cache.
static void emit_block_cache_lookup(struct em *e, unsigned *miss1, unsigned *miss2, unsigned *miss3,
                                    unsigned *miss4) {
    // stale cache? tlb->block_cache_gen != mmu->asbestos->invalidate_gen
    int mmu_off = (int) offsetof(struct tlb, mmu) - (int) offsetof(struct tlb, entries);
    put(e, 0xF8400000u | ((uint32_t) (mmu_off & 0x1ff) << 12) | (2u << 5) | 12);  // ldur x12, [x2, #mmu]
    put(e, 0xF9400000u | ((offsetof(struct mmu, asbestos) / 8) << 10) | (12u << 5) | 12);  // ldr x12, [x12, #asbestos]
    put(e, 0xB9400000u | ((offsetof(struct asbestos, invalidate_gen) / 4) << 10) | (12u << 5) | 12);  // ldr w12, [x12, #gen]
    emit_add_x2(e, 11, offsetof(struct tlb, block_cache_gen) - offsetof(struct tlb, entries));
    put(e, 0xB9400000u | (11u << 5) | 11);                                       // ldr w11, [x11]
    put(e, 0x6B0C017Fu);                                                         // cmp w11, w12
    *miss1 = e->n; put(e, 0x54000001u);                                  // b.ne miss
    // x9 = block_cache[(ip ^ (ip >> 12)) & 4095]
    put(e, 0xCA4A314Bu);                                                         // eor x11, x10, x10, lsr #12
    put(e, 0x92402D6Bu);                                                         // and x11, x11, #0xfff
    emit_add_x2(e, 12, offsetof(struct tlb, block_cache) - offsetof(struct tlb, entries));
    put(e, 0xF86B7989u);                                                         // ldr x9, [x12, x11, lsl #3]
    *miss2 = e->n; put(e, 0xB4000009u);                                  // cbz x9, miss
    put(e, 0xF9400000u | ((FIBER_BLOCK_addr / 8) << 10) | (9u << 5) | 12);       // ldr x12, [x9, #addr]
    put(e, 0xEB0A019Fu);                                                         // cmp x12, x10
    *miss3 = e->n; put(e, 0x54000001u);                                  // b.ne miss
    put(e, 0x39400000u | ((uint32_t) offsetof(struct fiber_block, is_jetsam) << 10) | (9u << 5) | 12);  // ldrb w12, [x9, #is_jetsam]
    *miss4 = e->n; put(e, 0x3500000Cu);                                  // cbnz w12, miss
}

// PIC, at a block end's `unchained` exit with the slot in x9: a slot
// jit_chain_refused() marked (bit 62) has a successor whose native code is
// not the one the direct link goes to, recorded in this translation's
// context slot (alt[link]). Enter it (natively or through its gadgets, at
// `generic`); without one, fall through to the exit.
static void emit_refused_edge(struct em *e, unsigned generic, int link) {
    if (link < 0 || link > 1)
        return;
    unsigned plain = e->n; put(e, 0xB6F00009u);                              // tbz x9, #62, plain
    ldr_far(e, 10, far_off(e->idx, offsetof(struct jit_far, alt) + 8 * (unsigned) link));   // x10 = far.alt[link]
    unsigned none = e->n; put(e, 0xB400000Au);                               // cbz x10, plain
    put(e, 0xAA0A03E9u);                                                     // mov x9, x10
    put(e, ENC_B(4 * ((int64_t) generic - (int64_t) e->n)));                  // b generic
    patch_here(e, plain); patch_here(e, none);
}

static void emit_indirect(struct em *e, struct fiber_block *b, const struct jit_unit *u, int rn, bool link, uint64_t ret) {
    int h = rn == 31 ? 31 : hreg(e, rn);
    put(e, 0x9240BC00u | ((uint32_t) h << 5) | 10);                              // and x10, xh, #0xffffffffffff
    if (link) {
        int h30 = hdst(e, 30);
        mov_guest(e, h30, ret, 11);
        writeback(e, 30);
        mov_block_addr(e, 9, code_off(u->start + 1));      // BLR params: [self][ret][cont][rn]
        put(e, 0x91000000u | (LOCAL_ret_cache << 10) | (1u << 5) | 12);          // add x12, x1, #ret_cache
        store_ret_cache(e, h30, ret, 12);
        int call = b->jump_ip[0] ? emit_ss_call(e, h30) : -1;   // x10, the target, kept
        if (call >= 0) {
            e->chain_fwd = true;
            emit_chain(e, b, b->jump_ip[0], 0);   // the return: on to the block after the blr
            emit_ss_tramp(e, call);
        }
    }
    put(e, 0xF9000000u | ((CPU_pc / 8) << 10) | (1u << 5) | 10);                 // str x10, [x1, #pc]
    unsigned miss1, miss2, miss3, miss_jetsam;
    emit_block_cache_lookup(e, &miss1, &miss2, &miss3, &miss_jetsam);
    // hit: same bookkeeping as a chained branch
    unsigned miss4, miss5;
    if (n_pinned) {
        put(e, 0x110005EFu);                                                     // add w15, w15, #1
        put(e, 0x720025FFu);                                                     // tst w15, #0x3ff
        miss4 = e->n; put(e, 0x54000000u);                                       // b.eq miss (timer/poke)
        miss5 = miss4;
    } else {
        put(e, 0xB9400000u | ((CPU_cycle / 4) << 10) | (1u << 5) | 8);           // ldr w8, [x1, #cycle]
        put(e, 0x11000508u);                                                     // add w8, w8, #1
        put(e, 0xB9000000u | ((CPU_cycle / 4) << 10) | (1u << 5) | 8);           // str w8, [x1, #cycle]
        put(e, 0x7200251Fu);                                                     // tst w8, #0x3ff
        miss4 = e->n; put(e, 0x54000000u);                                       // b.eq miss (timer)
        put(e, 0xF9400000u | ((CPU_poked_ptr / 8) << 10) | (1u << 5) | 8);       // ldr x8, [x1, #poked_ptr]
        put(e, 0x39400108u);                                                     // ldrb w8, [x8]
        miss5 = e->n; put(e, 0x35000008u);                                       // cbnz w8, miss
    }
    if (!n_pinned)
        put(e, 0xF9000000u | ((LOCAL_last_block / 8) << 10) | (1u << 5) | 9);    // str x9, [x1, #last_block]
    if (n_pinned) {
        put(e, 0xF9400000u | ((offsetof(struct fiber_block, native_entry) / 8) << 10) | (9u << 5) | 8);  // ldr x8, [x9, #native_entry]
        unsigned slow = e->n; put(e, 0xB4000008u);                               // cbz x8, slow
        if (pic_on) {
            put(e, 0x91000000u | (FIBER_BLOCK_code << 10) | (9u << 5) | 9);      // add x9, x9, #code
            enter_native(e);
        } else {
            put(e, 0xD61F0100u);                                                 // br x8
        }
        patch_here(e, slow);
    }
    put(e, 0x91000000u | (FIBER_BLOCK_code << 10) | (9u << 5) | 28);             // add x28, x9, #code
    emit_native_dispatch_ex(e, true);
    patch_here(e, miss1); patch_here(e, miss2); patch_here(e, miss3); patch_here(e, miss_jetsam);
    patch_here(e, miss4);
    if (miss5 != miss4) patch_here(e, miss5);
    set_last_block(e, b);
    emit_exit(e, (uintptr_t) jit_fiber_ret);
}

static bool is_pure_const(uint32_t x) {
    return (x & 0x1F000000u) == 0x10000000u ||                       // adr/adrp
           ((x & 0x1F800000u) == 0x12800000u && ((x >> 29) & 3) != 3 && ((x >> 29) & 3) != 1);  // movn/movz
}

// Emit the test for either an ordinary block exit or a forward guard.
// The caller patches its displacement once the fall-through is known.
static unsigned emit_cond_test(struct em *e, uint32_t x) {
    e->locked = 0;
    if ((x & 0xff000010) == 0x54000000) {
        if (!e->hflags)
            load_flags(e);
        put(e, 0x54000000u | (x & 15));
    } else {
        int h = hreg(e, x & 31);
        uint32_t mask = (x & 0x7e000000) == 0x36000000 ? 0xfff80000u : 0xff000000u;
        put(e, (x & mask) | (uint32_t) h);
    }
    return e->n - 1;
}

static bool emit_block_end(struct em *e, struct fiber_block *b, const struct jit_unit *u) {
    if (u->n == 0 || u->follow)
        return false;
    e->locked = 0;
    for (unsigned k = 0; k + 1 < u->n; k++) {
        bool has_mem;
        if (!emit_insn(e, u->w[k], u->pc + 4 * k, u->start, &has_mem) || has_mem || e->fail)
            return false;
    }
    vflush(e);
    uint32_t x = u->w[u->n - 1];
    uint64_t pc = u->pc + 4 * (u->n - 1);
    e->locked = 0;
    if (e->loop && ((x & 0xFFFFFC1Fu) == 0xD65F0000u || (x & 0xFFFFFC1Fu) == 0xD61F0000u || (x & 0xFFFFFC1Fu) == 0xD63F0000u))
        return false;
    if ((x & 0xFFFFFC1Fu) == 0xD65F0000u) {                                 // ret
        emit_ret(e, b, (x >> 5) & 31);
        return !e->fail;
    }
    if ((x & 0xFFFFFC1Fu) == 0xD61F0000u || (x & 0xFFFFFC1Fu) == 0xD63F0000u) {   // br / blr
        emit_indirect(e, b, u, (x >> 5) & 31, (x & 0x00200000u) != 0, pc + 4);
        return !e->fail;
    }
    // Does the taken edge go forward (above this branch)? See emit_chain_ex.
    int64_t toff = 0;
    if ((x & 0x7C000000u) == 0x14000000u) toff = sext(x & 0x3ffffff, 26);                       // b, bl
    else if ((x & 0xFF000010u) == 0x54000000u || (x & 0x7E000000u) == 0x34000000u)
        toff = sext((x >> 5) & 0x7ffff, 19);                                                   // b.cond, cbz
    else if ((x & 0x7E000000u) == 0x36000000u) toff = sext((x >> 5) & 0x3fff, 14);            // tbz
    bool taken_fwd = toff > 0;
    if ((x & 0xFC000000u) == 0x14000000u) {                                 // b
        if (!b->jump_ip[0]) return false;
        e->chain_fwd = taken_fwd;
        emit_chain_ex(e, b, b->jump_ip[0], 0, e->loop);
        return !e->fail;
    }
    if ((x & 0xFC000000u) == 0x94000000u) {                                 // bl
        if (!b->jump_ip[1] || e->loop) return false;
        uint64_t ret = pc + 4;
        int h = hdst(e, 30);
        mov_guest(e, h, ret, 11);
        writeback(e, 30);
        // ret_cache[(ret >> 4) & 0xfff] = &BL params (what the RET gadget expects)
        mov_block_addr(e, 9, code_off(u->start + 1));
        put(e, 0x91000000u | (LOCAL_ret_cache << 10) | (1u << 5) | 10);          // add x10, x1, #ret_cache
        store_ret_cache(e, h, ret, 10);
        int call = b->jump_ip[0] ? emit_ss_call(e, h) : -1;
        if (call >= 0) {
            e->chain_fwd = true;
            emit_chain(e, b, b->jump_ip[0], 0);   // the return: on to the block after the bl
            emit_ss_tramp(e, call);
        }
        e->chain_fwd = taken_fwd;
        emit_chain(e, b, b->jump_ip[1], 1);
        return !e->fail;
    }
    bool is_bcond = (x & 0xFF000010u) == 0x54000000u;
    bool is_cbz = (x & 0x7E000000u) == 0x34000000u;
    bool is_tbz = (x & 0x7E000000u) == 0x36000000u;
    if (!is_bcond && !is_cbz && !is_tbz)
        return false;
    if (!b->jump_ip[0] || !b->jump_ip[1])
        return false;
    if (is_bcond && (x & 15) >= 14) {
        e->chain_fwd = taken_fwd;
        emit_chain_ex(e, b, b->jump_ip[0], 0, e->loop);
        return !e->fail;
    }
    if (!is_bcond && (x & 31) == 31)
        return false;
    unsigned to_taken = emit_cond_test(e, x);
    if (e->loop) emit_canon(e);
    e->chain_fwd = true;
    emit_chain(e, b, b->jump_ip[1], 1);    // not taken: fall through
    patch_here(e, to_taken);
    e->chain_fwd = taken_fwd;
    emit_chain_ex(e, b, b->jump_ip[0], 0, e->loop);    // taken
    return !e->fail;
}

// Emit one segment starting at unit ui (not installed). Returns the next unit.
static unsigned emit_segment(struct em *e, struct fiber_block *b, const struct jit_units *U, unsigned ui,
                             bool *ended_out, unsigned *covered_out, unsigned *real_out) {
    memset(e->host, -1, sizeof(e->host));
    memset(e->owner, -1, sizeof(e->owner));
    memset(e->uses, 0, sizeof(e->uses));
    memcpy(e->pin, pin_of, sizeof(e->pin));
    for (unsigned i = 0; e->loop && i < e->npromo; i++) {
        e->pin[e->donor_g[i]] = -1;
        e->pin[e->promo_g[i]] = e->promo_h[i];
    }
    e->npool = 0;
    e->victim = 0;
    e->n = 0;
    e->nfix = 0;
    e->nrel = 0;
    e->link_at[0] = e->link_at[1] = -1;
    e->fail = false;
    e->hflags = false;
    e->body_end = -1;
    e->chain_fwd = false;
    e->tc_g = -1;
    e->nslow = 0;
    vcache_reset(e);
    unsigned covered = 0, real = 0;   // real: units that emitted code
    bool ended = false;
    e->b = b;
    // Cold entry: load pinned; hot entry = +prologue_words. PIC: x9 = &code[0]
    // from x28 (= &code[first + 1] here) first, and the cross-module entry --
    // the last prologue word -- loads x29 from the block.
    if (pic_on) {
        unsigned k = 8 * (U->u[ui].start + 1);
        put(e, 0xD1400000u | (k >> 12) << 10 | (28u << 5) | 9);                // sub x9, x28, #k>>12, lsl #12
        put(e, 0xD1000000u | (k & 0xfff) << 10 | (9u << 5) | 9);                // sub x9, x9, #k&0xfff
    }
    load_pinned(e);
    if (pic_on) {
        int co = (int) offsetof(struct fiber_block, jit_ctx) - FIBER_BLOCK_code;
        put(e, 0xF8400000u | ((uint32_t) (co & 0x1ff) << 12) | (9u << 5) | FP);   // ldur x29, [x9, #jit_ctx-code]
    }
    if (e->loop) {
        emit_promote(e);
        e->loop_head = (int) e->n;
    }
    while (ui < U->n) {
        const struct jit_unit *u = &U->u[ui];
        if (u->last) {
            unsigned n0 = e->n, nfix0 = e->nfix, nrel0 = e->nrel, nslow0 = e->nslow;
            uint8_t npool0 = e->npool, victim0 = e->victim;
            int8_t tc0 = e->tc_g;
            struct vcache vc0 = e->vc;
            bool hf0 = e->hflags;
            int8_t host0[33], owner0[32];
            memcpy(host0, e->host, sizeof(host0));
            memcpy(owner0, e->owner, sizeof(owner0));
            e->body_end = (int) e->n;
            if (emit_block_end(e, b, u) && !e->fail) {
                covered++;
                real++;
                ui++;
                ended = true;
            } else {
                e->link_at[0] = e->link_at[1] = -1;   // only the block end sets them
                e->n = n0; e->nfix = nfix0; e->nrel = nrel0; e->npool = npool0; e->fail = false; e->hflags = hf0;
                e->nslow = nslow0; e->tc_g = tc0; e->vc = vc0;
                e->victim = victim0;
                memcpy(e->host, host0, sizeof(host0));
                memcpy(e->owner, owner0, sizeof(owner0));
            }
            break;
        }
        if (!u->follow && (u->n == 0 || u->start == u->end))
            break;
        // snapshot for rollback
        unsigned n0 = e->n, nfix0 = e->nfix, nrel0 = e->nrel, nslow0 = e->nslow;
        uint8_t npool0 = e->npool, victim0 = e->victim;
        int8_t tc0 = e->tc_g;
        struct vcache vc0 = e->vc;
        bool hf0 = e->hflags;
        int8_t host0[33], owner0[32];
        memcpy(host0, e->host, sizeof(host0));
        memcpy(owner0, e->owner, sizeof(owner0));
        bool ok = true, pure = true;
        // gen_guard only pairs a branch with a non-faulting operation
        // that preserves flags. Pinned registers and the write-through
        // state agree at the join. Lazy mappings made on one arm do not.
        bool guarded = u->n == 2 && arm64_classify_insn(u->w[0]) == INSN_BRANCH;
        unsigned skip = guarded ? emit_cond_test(e, u->w[0]) : 0;
        for (unsigned k = guarded; ok && k < u->n && !u->follow; k++) {
            bool has_mem;
            ok = emit_insn(e, u->w[k], u->pc + 4 * k, u->start, &has_mem) && !e->fail;
            // A bailout re-runs the whole unit's gadget, so everything the
            // unit did before the access must be safe to redo.
            if (has_mem && k > 0 && !pure) ok = false;
            pure &= is_pure_const(u->w[k]);
            if (!ok && !has_mem)
                atomic_fetch_add_explicit(&st_unsupported_insns, 1, memory_order_relaxed);
        }
        if (guarded && ok) {
            patch_here(e, skip);
            memset(e->host, -1, sizeof(e->host));
            memset(e->owner, -1, sizeof(e->owner));
            e->npool = 0;
            ok = !e->fail;
        }
        if (!ok) {
            e->n = n0; e->nfix = nfix0; e->nrel = nrel0; e->npool = npool0; e->fail = false; e->hflags = hf0;
            e->nslow = nslow0; e->tc_g = tc0; e->vc = vc0;
            e->victim = victim0;
            memcpy(e->host, host0, sizeof(host0));
            memcpy(e->owner, owner0, sizeof(owner0));
            break;
        }
        covered++;
        if (!u->follow)
            real++;
        ui++;
    }
    *ended_out = ended;
    *covered_out = covered;
    *real_out = real;
    return ui;
}

// A block whose taken branch goes back to its own start, translated whole:
// pick the promotions from the register use counts of that translation.
static bool plan_loop(struct em *e, struct fiber_block *b, const struct jit_units *U) {
    if (loop_off || !n_pinned || !U->n)
        return false;
    const struct jit_unit *u = &U->u[U->n - 1];
    if (!u->last || !u->n)
        return false;
    uint32_t x = u->w[u->n - 1];
    uint64_t pc = u->pc + 4 * (u->n - 1);
    int64_t off;
    if ((x & 0xFC000000u) == 0x14000000u) off = sext(x & 0x3ffffff, 26);                          // b
    else if ((x & 0xFF000010u) == 0x54000000u || (x & 0x7E000000u) == 0x34000000u)
        off = sext((x >> 5) & 0x7ffff, 19);                                                     // b.cond, cbz
    else if ((x & 0x7E000000u) == 0x36000000u) off = sext((x >> 5) & 0x3fff, 14);              // tbz
    else return false;
    if (pc + 4 * off != b->addr)
        return false;
    // candidates: unpinned registers by use count; donors: unused pinned ones
    int8_t cand[33], donor[33];
    unsigned nc = 0, nd = 0;
    for (int g = 0; g <= G_SP; g++) {
        if (!e->uses[g] && pin_of[g] >= 0) donor[nd++] = (int8_t) g;
        if (e->uses[g] && pin_of[g] < 0) cand[nc++] = (int8_t) g;
    }
    for (unsigned i = 1; i < nc; i++)
        for (unsigned j = i; j > 0 && e->uses[cand[j]] > e->uses[cand[j - 1]]; j--) {
            int8_t t = cand[j]; cand[j] = cand[j - 1]; cand[j - 1] = t;
        }
    unsigned n = nc < nd ? nc : nd;
    if (n > 8) n = 8;
    if (!n)
        return false;
    e->npromo = (uint8_t) n;
    for (unsigned i = 0; i < n; i++) {
        e->promo_g[i] = cand[i];
        e->donor_g[i] = donor[i];
        e->promo_h[i] = pin_of[donor[i]];
    }
    return true;
}

static void jit_native(struct fiber_block *b, const struct jit_units *U, struct em *e) {
    unsigned ui = 0;
    e->ninst = 0;
    while (ui < U->n) {
        unsigned first = ui, covered, real;
        bool ended;
        e->loop = false;
        e->npromo = 0;
        ui = emit_segment(e, b, U, first, &ended, &covered, &real);
        if (first == 0 && ended && ui == U->n && plan_loop(e, b, U)) {
            e->loop = true;
            ui = emit_segment(e, b, U, first, &ended, &covered, &real);
            if (!ended || ui != U->n) {
                e->loop = false;
                e->npromo = 0;
                ui = emit_segment(e, b, U, first, &ended, &covered, &real);
            }
        }
        if (ended)
            atomic_fetch_add_explicit(&st_block_ends, 1, memory_order_relaxed);
        else if (ui < U->n && U->u[ui].last)
            atomic_fetch_add_explicit(&st_block_end_fail, 1, memory_order_relaxed);
        // A segment of nothing but followed `b` units would be installed in
        // the slot of the unit after them (they own no words) and fall
        // through into that same slot: never install it.
        if (real >= 1) {
            // fall through into the gadget of the next unit
            // ...or into gen_exit when the block was cut short at a page limit
            if (!ended) {
                vflush(e);
                // Resume at whatever the next slot holds when we get there:
                // the next native segment (installed after this one) or the
                // unit's gadget.
                unsigned next = ui < U->n ? U->u[ui].start : U->u[U->n - 1].end;
                if (n_pinned) set_last_block(e, b);
                set_pc_const(e, b->addr);
                mov_block_addr(e, 28, code_off(next));
                emit_native_dispatch(e);
            }
            uintptr_t orig_first = b->code[U->u[first].start];
            e->last_rec = NULL;
            uint8_t *code = e->fail ? NULL : finish_native(e, b, orig_first, U->u[first].start);
            if (code) {
                jit_segment_installed(b, U, first, ui, code, e->n);
                if (e->ninst < sizeof(e->inst) / sizeof(e->inst[0])) {
                    e->inst[e->ninst].pos = U->u[first].start;
                    e->inst[e->ninst].code = code;
                    e->inst[e->ninst].rec = e->last_rec;
                }
                e->ninst++;
            }
        }
        if (covered == 0)
            ui++;
    }
}


// ---- translation registry (PIC)
//
// PIC code depends only on what goes into the key below, so a block with the
// same key -- in another process, at another base, with another fiber_block
// -- runs the code already generated instead of translating again. This is
// the lookup an AOT image needs, with the image kept in memory; it also stops
// short-lived processes from filling the region with copies of the same
// library code. The key names the module and the block's offset in it, which
// also gives each translation its own index in the module contexts.

// A translation is known by its key's two hashes (reg_hash()) and length:
// the key itself, 7 + 9 words a unit, was most of an entry (314 of about 360
// bytes; 369K entries held 134MB of a Claude Code's 456MB in malloc on bltx,
// 2026-11-30), and is kept only while images are recorded (e->record), whose
// source it goes into (rec_flush()). Its module and offset stay apart.
struct reg_entry {
    struct reg_entry *next;
    uint64_t hash, hash2;
    uint64_t off;
    int mod;
    unsigned nkey;
    uint16_t nseg, arena;   // JIT_MAX_ARENAS for entries without one unique owner
    unsigned idx;
    uint32_t *link[2];
    uint32_t link_orig[2];   // what a link replaces at link[i]: an evicted target's is undone (evict_arena())
    struct { unsigned pos; uint8_t *code; struct rec_seg *rec; } *seg;
    uint32_t key[];          // nkey words while recording, else none
};
#define REG_BUCKETS (1u << 16)
static struct reg_entry **reg_table;
static pthread_mutex_t reg_lock = PTHREAD_MUTEX_INITIALIZER;

// A bounded hint under reg_lock. The first hash picks a slot, the second
// fingerprints the full translation key (including the guest instructions).
// A collision can only change the countdown. Never retain executable pointers
// or bypass fresh decoding, image lookup or registry validation.
#define REHEAT_SLOTS (1u << 17)
// Allocated at the first eviction, never for an AOT-only or recording run.
static uint64_t *evicted;

static void remember_eviction(const struct reg_entry *r) {
    if (evicted && r->nseg)
        evicted[r->hash & (REHEAT_SLOTS - 1)] = r->hash2;
}

void jit_retry_hot(struct fiber_block *b) {
    uint32_t runs = jit_hot_runs;
    uint32_t rehot = jit_rehot_runs;
    if (b->jit_reheat && rehot && runs)
        runs = rehot;
    b->jit_remaining = runs ? runs : 1;
}

// reg_lock protects membership. PIC branches are claimed later, under
// different address-space locks. Only the winner indexes the source
// bucket, before publishing the branch. The eviction grace periods drain
// those writers before taking the target arena's incoming bits.
#define REG_BUCKET_WORDS (REG_BUCKETS / 64)
_Static_assert(REG_BUCKETS <= UINT16_MAX + 1u, "jit_bucket must hold a registry bucket");
static uint64_t arena_buckets[JIT_MAX_ARENAS][REG_BUCKET_WORDS];
static _Atomic uint64_t incoming[JIT_MAX_ARENAS][REG_BUCKET_WORDS];

static void index_direct_link(const struct fiber_block *from, uintptr_t target) {
    if (target - (uintptr_t) region >= region_size)
        return; // AOT targets are permanent
    unsigned k = arena_of((const void *) target);
    if (from->jit_arenas & (UINT64_C(1) << k))
        return; // all users of this translation leave with the target
    unsigned bucket = from->jit_bucket;
    atomic_fetch_or_explicit(&incoming[k][bucket / 64], UINT64_C(1) << (bucket % 64), memory_order_relaxed);
}

// Everything the generated code depends on: the module and offset, page
// offset of the block (adrp), stream layout, each unit's words, pc relative
// to the block, and the gadget at each unit start (a segment's first gadget
// is baked into its stubs).
static unsigned reg_key(const struct fiber_block *b, const struct jit_units *U, int mod, uint64_t off,
                        uint32_t *k) {
    unsigned n = 0;
    k[n++] = (uint32_t) mod;
    k[n++] = (uint32_t) off;
    k[n++] = (uint32_t) (off >> 32);
    k[n++] = (uint32_t) (b->addr & 0xfff);
    k[n++] = U->n;
    for (int i = 0; i < 2; i++)
        k[n++] = b->jump_ip[i] ? (uint32_t) (b->jump_ip[i] - b->code) : ~0u;
    for (unsigned i = 0; i < U->n; i++) {
        const struct jit_unit *u = &U->u[i];
        uint64_t dpc = u->pc - b->addr;
        uint64_t g = u->start < b->used ? b->code[u->start] : 0;
        k[n++] = u->start;
        k[n++] = u->end;
        k[n++] = u->n | (uint32_t) u->follow << 8 | (uint32_t) u->last << 16;
        k[n++] = (uint32_t) dpc;
        k[n++] = (uint32_t) (dpc >> 32);
        k[n++] = u->w[0];
        k[n++] = u->w[1];
        k[n++] = (uint32_t) g;
        k[n++] = (uint32_t) (g >> 32);
    }
    return n;
}
#define REG_KEY_MAX (7 + 9 * JIT_MAX_UNITS)

// MurmurHash3's finalizer: every bit of k into every bit of the result. The
// chains below only multiply, which carries a bit up and never down.
static uint64_t fmix64(uint64_t k) {
    k ^= k >> 33;
    k *= 0xff51afd7ed558ccdull;
    k ^= k >> 33;
    k *= 0xc4ceb9fe1a85ec53ull;
    k ^= k >> 33;
    return k;
}

// Two independent hashes of a key in one pass: what the registry and the AOT
// memo know a translation by, its key's words not kept (struct reg_entry)
static uint64_t reg_hash(const uint32_t *k, unsigned n, uint64_t *h2_out) {
    uint64_t h = 0xcbf29ce484222325ull, h2 = 0x84222325cbf29ce4ull;
    for (unsigned i = 0; i < n; i++) {
        h = (h ^ k[i]) * 0x100000001b3ull;
        h2 = (h2 ^ (k[i] + 0x9e3779b9u)) * 0xff51afd7ed558ccdull;
    }
    *h2_out = fmix64(h2 ^ n);
    return fmix64(h + n);
}

// ---- module contexts: one per (address space, module, base)

// One per (module mapping, owner): translations made here share one index
// space, and so does each AOT image -- its indices are baked into its code,
// so two images of one module (two versions of the file) need two contexts.
struct ctx_node {
    struct ctx_node *next;
    struct ctx_node *all_next;   // every address space's (all_ctxs), for a fault's report
    struct asbestos *asbestos;
    int mod;
    uint64_t base;
    const void *owner;      // the AOT image, NULL for this process's own translations
    size_t bytes;
    void *map;              // the mapping: ctx_far() of every index, then ctx
    struct jit_ctx *ctx;
};
static pthread_mutex_t ctx_lock = PTHREAD_MUTEX_INITIALIZER;
static struct ctx_node *all_ctxs;   // ctx_lock

// The list only grows while a caller holds a reference to the address space.
static struct ctx_node *ctx_find(struct asbestos *a, int mod, uint64_t base, const struct aot_module *owner) {
    struct ctx_node *head = atomic_load_explicit(&a->jit_ctxs, memory_order_acquire);
    for (struct ctx_node *n = head; n; n = n->next)
        if (n->mod == mod && n->base == base && n->owner == owner)
            return n;
    return NULL;
}

static struct jit_ctx *ctx_get(struct asbestos *a, int mod, uint64_t base, const struct aot_module *owner) {
    struct ctx_node *n = ctx_find(a, mod, base, owner);
    if (n)
        return n->ctx;
    pthread_mutex_lock(&ctx_lock);
    n = ctx_find(a, mod, base, owner);
    if (!n && (n = malloc(sizeof(*n)))) {
        // Address space only: pages are touched as translations get indices.
        // An image knows how many it uses.
        size_t nidx = owner ? owner->nidx : CTX_MAX;
        size_t far = CTX_FAR * nidx, bytes = far + CTX_BLK + CTX_SLOT * nidx;
        void *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) {
            free(n);
            n = NULL;
        } else {
            n->mod = mod;
            n->base = base;
            n->owner = owner;
            n->bytes = bytes;
            n->map = p;
            n->ctx = (struct jit_ctx *) ((char *) p + far);
            n->ctx->base = base;
            n->next = atomic_load_explicit(&a->jit_ctxs, memory_order_relaxed);
            n->asbestos = a;
            n->all_next = all_ctxs;
            all_ctxs = n;
            atomic_store_explicit(&a->jit_ctxs, n, memory_order_release);
        }
    }
    pthread_mutex_unlock(&ctx_lock);
    return n ? n->ctx : NULL;
}

void jit_asbestos_free(struct asbestos *a) {
    pthread_mutex_lock(&ctx_lock);
    struct ctx_node *n = atomic_exchange_explicit(&a->jit_ctxs, NULL, memory_order_relaxed);
    for (struct ctx_node **p = &all_ctxs; *p != NULL;) {
        if ((*p)->asbestos == a)
            *p = (*p)->all_next;
        else
            p = &(*p)->all_next;
    }
    pthread_mutex_unlock(&ctx_lock);
    while (n) {
        struct ctx_node *next = n->next;
        munmap(n->map, n->bytes);
        free(n);
        n = next;
    }
}

// Module, offset and base of the guest code at pc; anonymous code is its own
// module per address, at base 0. -1 if pc is not mapped.
static int jit_locate(addr_t pc, uint64_t *off, uint64_t *base);

// Every unit must come from the same mapping as the block start: constants
// are relative to one base.
static bool one_mapping(const struct jit_units *U, int mod, uint64_t base) {
    addr_t page = PAGE(U->u[0].pc);
    for (unsigned i = 1; i < U->n; i++) {
        if (PAGE(U->u[i].pc) == page)
            continue;
        page = PAGE(U->u[i].pc);
        uint64_t off, b2;
        if (jit_locate(U->u[i].pc, &off, &b2) != mod || b2 != base)
            return false;
    }
    return true;
}

// The slots' last claims and releases (slot_set, jit_block_free), for a
// fault in native code not at a guest access: native code that found a slot
// empty or another's tells from them which block had it, and when it let it
// go (jit_take_unknown_fault)
enum { SLOT_CLAIMED, SLOT_RELEASED, SLOT_NOT_OWNED };
struct slot_event {
    uint64_t ticks;
    const struct jit_ctx *ctx;
    const struct fiber_block *b;
    uint64_t addr;
    uint32_t idx, kind;
};
#define SLOT_EVENTS (1u << 16)
static struct slot_event slot_events[SLOT_EVENTS];
static _Atomic uint64_t slot_events_n;

static unsigned long long slot_age_ms(uint64_t now, uint64_t then) {
    return now > then ? (unsigned long long) jit_ticks_ms(now - then) : 0;
}

static void slot_note(const struct jit_ctx *ctx, unsigned idx, const struct fiber_block *b, unsigned kind) {
    uint64_t i = atomic_fetch_add_explicit(&slot_events_n, 1, memory_order_relaxed);
    slot_events[i % SLOT_EVENTS] = (struct slot_event) {jit_ticks(), ctx, b, b->addr, idx, kind};
}

void jit_block_free(struct fiber_block *b) {
    struct jit_ctx *ctx = b->jit_ctx;
    if (!ctx || !pic_on)
        return;
    struct fiber_block *expected = b;
    bool owned = __atomic_compare_exchange_n(&ctx->slot[b->jit_idx].blk, &expected, NULL, false,
                                             __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
    slot_note(ctx, b->jit_idx, b, owned ? SLOT_RELEASED : SLOT_NOT_OWNED);
}

// Point a slot at block b, whose translation's constants are relative to base.
// The slot must be free or b's (slot_claim()).
//
// A jump_ip slot chained while b ran as gadgets is copied unchained (its fake
// ip): that chain was made for the gadgets. A shared translation's direct
// links are made by whichever address space chains first (jit_chain_ok()),
// so in another one the branch can go to a successor's translation that the
// successor there does not run yet, its slot there unclaimed. A chained copy
// took it as soon as the code was in, and the successor's code read that
// slot: 0, or an earlier owner's chains to freed blocks (bltx, 2026-11-29,
// four Claude Codes in one ish: their GC threads faulted at STUB_GENERIC
// with x9 0 as on the device, or ran other code, each time in a block whose
// shared translation had just been installed in its address space again,
// as every eviction makes them be). fiber_block_hot() decides which chains
// stay and writes those (jit_chain_written()).
static void slot_set(struct jit_ctx *ctx, unsigned idx, struct fiber_block *b, uint64_t base, uint64_t dbase) {
    b->jit_idx = idx;
    ctx_far(ctx, idx)->alt[0] = ctx_far(ctx, idx)->alt[1] = 0;
    ctx_far(ctx, idx)->dbase = dbase;
    ctx->slot[idx].base = base;
    for (int i = 0; i < 2; i++) {
        unsigned long v = b->jump_ip[i] ? *b->jump_ip[i] : 1UL << 63;
        ctx->slot[idx].chain[i] = v & 1UL << 63 ? v : b->old_jump_ip[i];
    }
    __atomic_store_n(&ctx->slot[idx].blk, b, __ATOMIC_RELEASE);
    slot_note(ctx, idx, b, SLOT_CLAIMED);
}

// Take slot idx for b if it is free (or b's already): a slot has one owner,
// whose native code its translation's direct links were made to reach.
static bool slot_claim(struct jit_ctx *ctx, unsigned idx, struct fiber_block *b, uint64_t base, uint64_t dbase) {
    pthread_mutex_lock(&ctx_lock);
    struct fiber_block *owner = ctx->slot[idx].blk;
    bool ok = !owner || owner == b;
    if (ok)
        slot_set(ctx, idx, b, base, dbase);
    pthread_mutex_unlock(&ctx_lock);
    return ok;
}

// Whether b got native code: none while another block of the address space
// holds the translation, or a translation of no segment
static bool reg_install(struct fiber_block *b, struct jit_ctx *ctx, const struct reg_entry *r) {
    // Another block of this address space holds the translation (the same
    // code at the same place, still in the cache): b keeps its gadgets.
    if (!slot_claim(ctx, r->idx, b, ctx->base, ctx->base))
        return false;
    b->jit_ctx = ctx;
    b->jit_bucket = r->hash & (REG_BUCKETS - 1);
    b->jit_registered = true;
    b->native_link[0] = r->link[0];
    b->native_link[1] = r->link[1];
    for (unsigned i = 0; i < r->nseg; i++) {
        b->jit_arenas |= UINT64_C(1) << arena_of(r->seg[i].code);
        b->code[r->seg[i].pos] = (unsigned long) r->seg[i].code;
        if (r->seg[i].pos == 0 && n_pinned)
            __atomic_store_n(&b->native_entry, (uintptr_t) r->seg[i].code + entry_off(), __ATOMIC_RELEASE);
    }
    return r->nseg > 0;
}

static bool module_path_has(int mod, const char *sub);

static unsigned *mod_next_idx;   // per module: indices handed out (reg_lock)
static const struct aot_module **mod_aot;   // per module: its AOT image, if any (reg_lock)
static uint8_t *mod_aot_known;
static uint64_t *mod_same, *mod_family;   // per module: bit i = aot_images[i] is its build / of its family (reg_lock)
static uint64_t *mod_blocks, *mod_hits, *mod_moved;   // per module: blocks translated or looked up, AOT installs,
                                                     // of which from an image of another version
static unsigned mod_next_cap;
// per module: indices whose translations an evicted arena had (reg_lock)
struct idx_list { unsigned *v; unsigned n, cap; };
static struct idx_list *mod_free;

// ---- AOT images (asbestos/guest-arm64/aot.h)
//
// Translations of a module recorded from this PIC code and linked into the
// binary. A block whose key matches a recorded translation at the same file
// offset gets that code installed instead of being translated: the key
// covers every guest word, the stream layout and the gadgets, so a match
// means the recorded code is exactly what translating would produce.

static const struct aot_module **aot_images;
static unsigned aot_nimages;
static const struct aot_module *aot_rejected[64];   // registered, made with other conventions or layouts
static unsigned aot_nrejected;
static _Atomic bool aot_off;    // /proc/ish/jit "off": blocks compiled from now on skip the images
static bool aot_family = true;  // images also serve other versions of their module (ISH_AOT_FAMILY=0: no)

// Images register themselves from a constructor in their own object (see
// tools/jit_aot/gen.py), before main: the binary that links an image in is
// the only thing that knows about it.
#define AOT_MAX 64
static const struct aot_module *aot_registered[AOT_MAX];
static unsigned aot_nregistered;

void ish_aot_register(const struct aot_module *m) {
    if (aot_nregistered < AOT_MAX)
        aot_registered[aot_nregistered++] = m;
}

// Bump whenever the code emitted for some guest instruction, stub or exit
// changes: images made before would still pass every other check.
#define JIT_CODE_VERSION 28

// Everything the emitted code bakes in besides the gadgets it names: the
// conventions, the struct layouts it loads from and the TLB / block cache
// hashing. An image made by an ish that differs in any of these would run
// with stale offsets, so it is rejected (never 0: images from before this
// check carry 0 there).
uint32_t jit_abi(void) {
    const uint64_t v[] = {
        JIT_CODE_VERSION, (uint64_t) prologue_words, entry_off(), (uint64_t) n_pinned, CTX_BLK, CTX_SLOT, CTX_CHAIN,
        CTX_FAR,
        FIBER_BLOCK_code, FIBER_BLOCK_addr, offsetof(struct fiber_block, native_entry),
        offsetof(struct fiber_block, jit_ctx), offsetof(struct fiber_block, is_jetsam),
        CPU_pc, CPU_cycle, CPU_poked_ptr, CPU_tls_ptr, offsetof(struct cpu_state, sp),
        offsetof(struct cpu_state, regs), offsetof(struct cpu_state, nzcv), offsetof(struct cpu_state, fp),
        offsetof(struct cpu_state, excl_addr), offsetof(struct cpu_state, excl_val), offsetof(struct cpu_state, fpcr),
        LOCAL_last_block, LOCAL_ret_cache, LOCAL_sp_entry, LOCAL_ss_top, LOCAL_ss,
        sizeof(struct tlb_entry), offsetof(struct tlb_entry, page), offsetof(struct tlb_entry, page_if_writable),
        offsetof(struct tlb_entry, gen), offsetof(struct tlb_entry, data_minus_addr), TLB_BITS, PAGE_BITS,
        offsetof(struct tlb, entries), offsetof(struct tlb, mmu),
        offsetof(struct tlb, block_cache_gen),
        offsetof(struct tlb, block_cache), sizeof(((struct tlb *) 0)->block_cache),
        offsetof(struct mmu, changes), offsetof(struct mmu, asbestos), offsetof(struct asbestos, invalidate_gen),
        sizeof(struct aot_module), sizeof(struct aot_trans),
    };
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < sizeof(v); i++)
        h = (h ^ ((const uint8_t *) v)[i]) * 16777619u;
    return h ? h : 1;
}

unsigned jit_code_version(void) {
    return JIT_CODE_VERSION;
}

static void aot_init(void) {
    unsigned n = aot_nregistered;
    aot_images = n ? malloc(n * sizeof(*aot_images)) : NULL;
    uint32_t abi = jit_abi();
    for (unsigned i = 0; aot_images && i < n; i++) {
        const struct aot_module *m = aot_registered[i];
        if (m->abi != abi || m->prologue_words != prologue_words || (uintptr_t) m->entry_off != entry_off() ||
            m->n_pinned != n_pinned) {
            fprintf(stderr, "⚠️  AOT image of %s was made by an ish with other conventions or layouts "
                    "(abi %08x, this ish %08x), not used\n", m->path, m->abi, abi);
            if (aot_nrejected < 64)
                aot_rejected[aot_nrejected++] = m;
            continue;
        }
        aot_images[aot_nimages++] = m;
    }
}

enum { IMG_NONE, IMG_SAME, IMG_FAMILY };
static int mod_match(int mod, const struct aot_module *m);

static bool mod_tables_fit(int mod) {   // reg_lock held
    if ((unsigned) mod < mod_next_cap)
        return true;
    unsigned cap = mod_next_cap ? 2 * mod_next_cap : 64;
    while (cap <= (unsigned) mod) cap *= 2;
    unsigned *idx = realloc(mod_next_idx, cap * sizeof(*idx));
    if (idx) mod_next_idx = idx;
    const struct aot_module **img = realloc(mod_aot, cap * sizeof(*img));
    if (img) mod_aot = img;
    uint8_t *known = realloc(mod_aot_known, cap);
    if (known) mod_aot_known = known;
    uint64_t *blocks = realloc(mod_blocks, cap * sizeof(*blocks));
    if (blocks) mod_blocks = blocks;
    uint64_t *hits = realloc(mod_hits, cap * sizeof(*hits));
    if (hits) mod_hits = hits;
    uint64_t *moved = realloc(mod_moved, cap * sizeof(*moved));
    if (moved) mod_moved = moved;
    uint64_t *same = realloc(mod_same, cap * sizeof(*same));
    if (same) mod_same = same;
    uint64_t *family = realloc(mod_family, cap * sizeof(*family));
    if (family) mod_family = family;
    struct idx_list *freed = realloc(mod_free, cap * sizeof(*freed));
    if (freed) mod_free = freed;
    if (!idx || !img || !known || !blocks || !hits || !moved || !same || !family || !freed)
        return false;
    memset(mod_free + mod_next_cap, 0, (cap - mod_next_cap) * sizeof(*freed));
    memset(mod_next_idx + mod_next_cap, 0, (cap - mod_next_cap) * sizeof(*idx));
    memset(mod_aot + mod_next_cap, 0, (cap - mod_next_cap) * sizeof(*img));
    memset(mod_aot_known + mod_next_cap, 0, cap - mod_next_cap);
    memset(mod_blocks + mod_next_cap, 0, (cap - mod_next_cap) * sizeof(*blocks));
    memset(mod_hits + mod_next_cap, 0, (cap - mod_next_cap) * sizeof(*hits));
    memset(mod_moved + mod_next_cap, 0, (cap - mod_next_cap) * sizeof(*moved));
    memset(mod_same + mod_next_cap, 0, (cap - mod_next_cap) * sizeof(*same));
    memset(mod_family + mod_next_cap, 0, (cap - mod_next_cap) * sizeof(*family));
    mod_next_cap = cap;
    return true;
}

// A translation index for module mod (reg_lock held, mod_tables_fit(mod)):
// a new one while there are, then one an evicted arena's translation had
// (idx_free()). A new one is no block's slot in any context yet, where one
// freed may be an invalidated block's still, till it is freed: a block that
// would reuse its translation keeps its gadgets till then (slot_claim()).
// CTX_MAX when there is none.
static unsigned idx_take(int mod) {
    if (mod_next_idx[mod] < CTX_MAX)
        return mod_next_idx[mod]++;
    struct idx_list *l = &mod_free[mod];
    return l->n != 0 ? l->v[--l->n] : CTX_MAX;
}

// A module's indices all taken (idx_take()): the translations that have
// them are in the region, and only an eviction frees them, which nothing
// asked for while the region had room. JavaScriptCore writes code all along,
// in one module ([anon]) for every process: on the device (856, a 512MB
// region 308MB used, no arena evicted yet) its indices were all taken, and of
// 5464 blocks hot in 20 s 22 got native code, the rest gadgets for good. The
// oldest arena that may have code, but the one in use, is evicted as one is
// when the region nears its end, its translations' indices free. With none
// but the one in use, the block runs as gadgets: a flush took every index to
// have them all taken again at once, the hot code translated again (bltx,
// CTX_MAX 2^16 to try it: the region flushed again and again, 24K
// translations a second, 20% more CPU a turn of Claude Code's). reg_lock
// held.
static _Atomic uint64_t st_idx_out;
static void idx_ran_out(void) {
    atomic_fetch_add_explicit(&st_idx_out, 1, memory_order_relaxed);
    unsigned now = arena_at(atomic_load(&region_used));
    for (unsigned i = 1; i < n_arenas; i++) {
        unsigned k = (now + i) % n_arenas;
        if (atomic_load(&arena_held[k])) {
            request_eviction(k);
            return;
        }
    }
}

static void idx_free(int mod, unsigned idx) {
    if ((unsigned) mod >= mod_next_cap || idx >= CTX_MAX)
        return;
    struct idx_list *l = &mod_free[mod];
    if (l->n == l->cap) {
        unsigned cap = l->cap ? 2 * l->cap : 256;
        unsigned *v = realloc(l->v, cap * sizeof(*v));
        if (v == NULL)
            return;   // not reused: a module has CTX_MAX
        l->v = v;
        l->cap = cap;
    }
    l->v[l->n++] = idx;
}

// The first image of a module (reg_lock held), NULL if none.
static const struct aot_module *mod_image(int mod) {
    if (!mod_tables_fit(mod))
        return NULL;
    if (!mod_aot_known[mod]) {
        mod_aot_known[mod] = 1;
        // Several images may fit one module (versions of a file without a
        // build-id share its path); each block matches at most the one
        // recorded from its bytes.
        for (unsigned i = 0; i < aot_nimages; i++) {
            int match = mod_match(mod, aot_images[i]);
            if (match == IMG_NONE)
                continue;
            if (match == IMG_SAME)
                mod_same[mod] |= 1ULL << i;
            else
                mod_family[mod] |= 1ULL << i;
            // shown in /proc/ish/jit: this build's image if there is one
            if (!mod_aot[mod] || (match == IMG_SAME && !(mod_same[mod] & ((1ULL << i) - 1))))
                mod_aot[mod] = aot_images[i];
        }
    }
    return mod_aot[mod];
}

static bool key_is_gadget(unsigned i) {
    return i >= 7 && (i - 7) % 9 >= 7;
}

// Where each image's translations of a file offset start (reg_lock): its
// trans[] is sorted by offset, and a lookup reads first[] for its bucket of
// offsets instead of binary-searching the whole table (about 15 steps for
// libpython, most of them cache misses). Made when the image is first
// looked up, about one bucket per translation.
struct aot_offidx {
    uint32_t *first;            // bucket -> index of its first translation; nb + 1 entries
    uint64_t lo;                // offset of trans[0]
    size_t nb;
    unsigned shift;             // bucket = (off - lo) >> shift
    bool made;
};
static struct aot_offidx *aot_offidx;   // one per aot_images[]

static const struct aot_offidx *aot_offidx_get(unsigned img) {
    if (!aot_offidx)
        aot_offidx = calloc(aot_nimages ? aot_nimages : 1, sizeof(*aot_offidx));
    if (!aot_offidx)
        return NULL;
    struct aot_offidx *x = &aot_offidx[img];
    if (x->made)
        return x->first ? x : NULL;
    x->made = true;
    const struct aot_module *m = aot_images[img];
    if (!m->ntrans || m->ntrans > UINT32_MAX)
        return NULL;
    uint64_t lo = m->trans[0].off, span = m->trans[m->ntrans - 1].off - lo + 1;
    unsigned shift = 0;
    while ((span >> shift) > m->ntrans)
        shift++;
    size_t nb = ((span - 1) >> shift) + 1;
    uint32_t *first = malloc((nb + 1) * sizeof(*first));
    if (!first)
        return NULL;
    size_t t = 0;
    for (size_t bk = 0; bk <= nb; bk++) {
        while (t < m->ntrans && ((m->trans[t].off - lo) >> shift) < bk)
            t++;
        first[bk] = (uint32_t) t;
    }
    *x = (struct aot_offidx) {first, lo, nb, shift, true};
    return x;
}

// Key words of a recorded translation against a block's (gadgets excepted:
// the image has 0 there, the pointers are compared separately).
static bool aot_key_same(const struct aot_trans *t, const uint32_t *k, unsigned nkey) {
    const uint32_t *tk = aot_rel(&t->key);
    for (unsigned i = 1; i < 7 && i < nkey; i++)
        if (tk[i] != k[i])
            return false;
    for (unsigned u = 7, c = 7; u + 9 <= nkey; u += 9, c += AOT_KEY_UNIT) {
        const uint32_t *ku = &k[u], *tu = &tk[c];
        if (ku[0] != tu[0] || ku[1] != tu[1] || ku[2] != tu[2] || ku[3] != tu[3] || ku[4] != 0 ||
            ku[5] != tu[4] || ku[6] != tu[5])
            return false;
    }
    return true;
}

// Word i of t's key as reg_key() lays it out (the image leaves out words that are 0).
static uint32_t aot_key_word(const struct aot_trans *t, unsigned i) {
    static const int8_t at[9] = {0, 1, 2, 3, -1, 4, 5, -1, -1};
    const uint32_t *tk = aot_rel(&t->key);
    if (i < 7)
        return tk[i];
    int j = at[(i - 7) % 9];
    return j < 0 ? 0 : tk[7 + AOT_KEY_UNIT * ((i - 7) / 9) + (unsigned) j];
}

static const void *aot_gadget(const struct aot_trans *t, unsigned u) {
    return aot_rel(&((const int32_t *) aot_rel(&t->gadget))[u]);
}

// The recorded translation of b (key as built by reg_key), if image img has it.
static const struct aot_trans *aot_find(unsigned img, const struct fiber_block *b,
                                        const struct jit_units *U, const uint32_t *key, unsigned nkey) {
    const struct aot_module *m = aot_images[img];
    uint64_t off = key[1] | (uint64_t) key[2] << 32;
    size_t lo = 0, hi = m->ntrans;
    const struct aot_offidx *x = aot_offidx_get(img);
    if (x) {
        if (off < x->lo || ((off - x->lo) >> x->shift) >= x->nb)
            return NULL;
        size_t bk = (off - x->lo) >> x->shift;
        lo = x->first[bk];
        hi = x->first[bk + 1];
    }
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        if (m->trans[mid].off < off) lo = mid + 1; else hi = mid;
    }
    for (; lo < m->ntrans && m->trans[lo].off == off; lo++) {
        const struct aot_trans *t = &m->trans[lo];
        if (t->nkey != nkey || t->nunits != U->n)
            continue;
        bool same = aot_key_same(t, key, nkey);
        for (unsigned u = 0; same && u < U->n; u++) {
            uintptr_t g = U->u[u].start < b->used ? b->code[U->u[u].start] : 0;
            same = (uintptr_t) aot_gadget(t, u) == g;
        }
        if (same)
            return t;
    }
    return NULL;
}

// Instruction words of a key: the guest words of each unit.
static bool key_is_insn(unsigned i) {
    return i >= 7 && ((i - 7) % 9 == 5 || (i - 7) % 9 == 6);
}

// A guest word with the pc-relative immediate left out where the translation
// does not depend on it: block-end branches get their targets from the
// block's code stream (built from the module's own bytes), and adr / adrp
// targets are relative to the slot's dbase (mov_guest_ref()), set from the
// block's own words when it is installed.
static uint32_t insn_norm(uint32_t w) {
    if ((w & 0x7C000000u) == 0x14000000u) return w & 0xFC000000u;            // b, bl
    if ((w & 0xFF000010u) == 0x54000000u) return w & 0xFF00001Fu;            // b.cond
    if ((w & 0x7E000000u) == 0x34000000u) return w & 0xFF00001Fu;            // cbz / cbnz
    if ((w & 0x7E000000u) == 0x36000000u) return w & 0xFFF8001Fu;            // tbz / tbnz
    if ((w & 0x1F000000u) == 0x10000000u) return w & 0x9F00001Fu;            // adr / adrp
    return w;
}

// Target of adr / adrp w at pc.
static uint64_t adr_target(uint32_t w, uint64_t pc) {
    int64_t imm = sext(((w >> 5) & 0x7ffff) << 2 | ((w >> 29) & 3), 21);
    return (w & 0x80000000u) ? (pc & ~0xfffULL) + ((uint64_t) imm << 12) : pc + (uint64_t) imm;
}

// Content of a translation's key, wherever the block is: every word after
// the module, file offset and page offset (instruction words as insn_norm()
// has them), except the gadgets (runtime pointers; compared separately).
// gen.py computes the same hash.
static uint64_t key_content_hash(const uint32_t *k, unsigned n) {
    uint64_t h = 0xcbf29ce484222325ull;
    for (unsigned i = 4; i < n; i++)
        if (!key_is_gadget(i))
            h = (h ^ (key_is_insn(i) ? insn_norm(k[i]) : k[i])) * 0x100000001b3ull;
    return h;
}

// Where the block would run: its address space and module mapping. A moved
// block can only have a translation whose slot is free or serves its place.
struct aot_place {
    struct asbestos *a; int mod; uint64_t base;
    const struct aot_module *m; struct jit_ctx *ctx;   // the last context looked up for image m
};

static bool aot_slot_usable(struct aot_place *p, const struct aot_module *m, const struct aot_trans *t,
                            const struct fiber_block *b) {
    if (p->m != m) {
        p->ctx = ctx_get(p->a, p->mod, p->base, m);
        p->m = m;
    }
    struct jit_ctx *ctx = p->ctx;
    if (!ctx)
        return false;
    struct fiber_block *owner = __atomic_load_n(&ctx->slot[t->idx].blk, __ATOMIC_ACQUIRE);
    return !owner || owner == b;
}

// Would recorded translation t (key tk) run block b (key k, at file offset
// off) right, and with what dbase? Every word must be the same except the
// immediates insn_norm() leaves out; where adr / adrp targets moved, all of
// the block's must have moved by the same distance, which dbase then adds.
// A self-loop translation also keeps its branches.
static bool aot_fits_moved(const struct aot_trans *t, const uint32_t *k, unsigned nkey, uint64_t off,
                           const struct fiber_block *b, uint64_t *dbase, bool *fixed_out) {
    bool loop = t->loop != 0, fixed = false, have = false;
    int64_t shift = (int64_t) (off - t->off);   // no adr / adrp: as the code moved
    for (unsigned i = 4; i < nkey; i++) {
        if (key_is_gadget(i))
            continue;
        uint32_t w = aot_key_word(t, i);
        if (!key_is_insn(i) || loop) {
            if (w != k[i]) return false;
            continue;
        }
        if (insn_norm(w) != insn_norm(k[i])) return false;
        fixed |= w != k[i];
    }
    for (unsigned u = 0; u < k[4]; u++) {
        const uint32_t *ku = &k[7 + 9 * u];
        uint64_t dpc = ku[3] | (uint64_t) ku[4] << 32;
        for (unsigned j = 0; j < (ku[2] & 0xff) && j < 2; j++) {
            if ((ku[5 + j] & 0x1F000000u) != 0x10000000u)
                continue;
            int64_t d = (int64_t) (adr_target(ku[5 + j], off + dpc + 4 * j) -
                                   adr_target(aot_key_word(t, 7 + 9 * u + 5 + j), t->off + dpc + 4 * j));
            if (have && d != shift)
                return false;
            have = true;
            shift = d;
        }
    }
    *dbase = b->addr - off + (uint64_t) shift;
    *fixed_out = fixed;
    return true;
}

// The recorded translation of a block with the same code as b at another
// file offset (another version of the module, where code before it grew or
// shrank): the code is right with its constants relative to base + the
// distance the block moved (identical bytes keep every pc-relative distance)
// and adr / adrp targets relative to dbase (aot_fits_moved()).
static const struct aot_trans *aot_find_moved(const struct aot_module *m, const struct fiber_block *b,
                                              const struct jit_units *U, const uint32_t *key, unsigned nkey,
                                              struct aot_place *place, uint64_t off, uint64_t *dbase,
                                              bool *fixed) {
    if (!m->by_hash)
        return NULL;
    uint64_t h = key_content_hash(key, nkey);
    size_t lo = 0, hi = m->nhash;
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        if (m->by_hash[mid].hash < h) lo = mid + 1; else hi = mid;
    }
    for (; lo < m->nhash && m->by_hash[lo].hash == h; lo++) {
        const struct aot_trans *t = &m->trans[m->by_hash[lo].trans];
        if (t->nkey != nkey || t->nunits != U->n)
            continue;
        bool same = true;
        for (unsigned u = 0; same && u < U->n; u++) {
            uintptr_t g = U->u[u].start < b->used ? b->code[U->u[u].start] : 0;
            same = (uintptr_t) aot_gadget(t, u) == g;
        }
        // The same code is often recorded at several places (short
        // epilogues and the like, one per function): take a copy whose slot
        // is free rather than give up on the first.
        if (same && aot_fits_moved(t, key, nkey, off, b, dbase, fixed) && aot_slot_usable(place, m, t, b))
            return t;
    }
    return NULL;
}

// Look b up in the images recorded from this very file (at its file offset).
static const struct aot_trans *aot_find_same(int mod, const struct fiber_block *b, const struct jit_units *U,
                                             const uint32_t *key, unsigned nkey, const struct aot_module **found) {
    uint64_t images = mod_same[mod];   // mod_image() made it
    for (unsigned i = 0; images; i++, images >>= 1) {
        if (!(images & 1))
            continue;
        const struct aot_trans *t = aot_find(i, b, U, key, nkey);
        if (t) {
            *found = aot_images[i];
            return t;
        }
    }
    return NULL;
}

// Look b up in the images of other versions of its module: at its offset,
// else wherever its code was recorded.
static const struct aot_trans *aot_find_family(int mod, const struct fiber_block *b, const struct jit_units *U,
                                               const uint32_t *key, unsigned nkey, struct aot_place *place,
                                               uint64_t off, const struct aot_module **found, uint64_t *dbase,
                                               bool *fixed) {
    uint64_t images = mod_family[mod];
    for (unsigned i = 0; images; i++, images >>= 1) {
        if (!(images & 1))
            continue;
        const struct aot_module *m = aot_images[i];
        // at its recorded offset: base (a candidate aot_find_moved() turned
        // down may have left another dbase here)
        *dbase = b->addr - off;
        *fixed = false;
        const struct aot_trans *t = aot_find(i, b, U, key, nkey);
        if (!t)
            t = aot_find_moved(m, b, U, key, nkey, place, off, dbase, fixed);
        if (t) {
            *found = m;
            return t;
        }
    }
    return NULL;
}

// Install recorded translation t for b; false if its slot has another owner.
// A translation has one slot, so it serves one block at a time: a block
// matched by content can have the same bytes as one at another offset (a
// short epilogue, duplicated code), and the first to get the translation
// keeps it until it leaves the cache.
static bool aot_install(struct fiber_block *b, struct jit_ctx *ctx, const struct aot_trans *t, int32_t entry,
                        uint64_t dbase) {
    // The recorded constants are relative to the guest address of file
    // offset 0 where the block was recorded: here, b->addr - t->off.
    if (!slot_claim(ctx, t->idx, b, b->addr - t->off, dbase))
        return false;
    b->jit_ctx = ctx;
    b->native_link[0] = (uint32_t *) aot_rel(&t->link[0]);
    b->native_link[1] = (uint32_t *) aot_rel(&t->link[1]);
    const struct aot_seg *seg = aot_rel(&t->seg);
    for (unsigned i = 0; i < t->nseg; i++) {
        uintptr_t code = (uintptr_t) aot_rel(&seg[i].code);
        b->code[seg[i].pos] = (unsigned long) code;
        if (seg[i].pos == 0 && n_pinned)
            __atomic_store_n(&b->native_entry, code + (uintptr_t) entry, __ATOMIC_RELEASE);
    }
    return true;
}

// Short-lived commands repeatedly install the same blocks from exact images.
// Cache only contiguous, single-page blocks that end in a branch.
// The stream contains guest addresses, so its key includes the absolute PC.
// Published entries are immutable and contain no per-address-space pointers.
struct aot_block_template {
    addr_t pc;
    const struct aot_module *image;
    const struct aot_trans *trans;
    int mod;
    unsigned size, guest_bytes, jump[2], self;
    unsigned long code[];   // followed by the decoded guest bytes
};

struct template_slot {
    _Atomic(struct aot_block_template *) block;
    int seen_mod;
    addr_t seen_pc;
    uint64_t seen_mm;
};
#define TEMPLATE_SLOT_BITS 16
#define TEMPLATE_IMAGE_BYTES (4u * 1024 * 1024)
#define TEMPLATE_CACHE_BYTES (12u * 1024 * 1024)
static struct template_slot template_slots[1u << TEMPLATE_SLOT_BITS];
static size_t template_image_bytes[AOT_MAX];   // reg_lock
static size_t template_bytes;   // reg_lock, including variable-length streams
static _Atomic uint64_t st_template_reused;

static struct template_slot *template_slot(addr_t pc, int mod) {
    uint64_t hash = ((pc >> 2) ^ (pc >> 29) ^ ((uint64_t) mod * UINT64_C(0x85ebca6b))) * UINT64_C(0x9e3779b97f4a7c15);
    return &template_slots[hash >> (64 - TEMPLATE_SLOT_BITS)];
}

static bool template_code_page(const struct pt_entry *pt) {
    return pt && pt->data->fd && (__atomic_load_n(&pt->flags, __ATOMIC_RELAXED) &
            (P_EXEC | P_WRITE | P_SHARED | P_ANONYMOUS)) == P_EXEC;
}

static uint64_t mapped_file_offset(const struct pt_entry *pt, addr_t pc) {
    return pt->data->file_offset - pt->data->file_offset % real_page_size + pt->offset + PGOFFSET(pc);
}

// reg_lock held. The AOT segments are installed, but this new block has
// never run or been chained. gen_link() will bind its self pointer and exits
// to each new block. Save exactly the guest words that the decoder consumed.
static void remember_aot_block(const struct gen_state *s, const struct jit_units *U, struct mm *mm, int mod,
                               const struct aot_module *img, const struct aot_trans *t) {
    addr_t pc = s->block->addr;
    if (rec_file || cm_on || g_trace_highbits || img != mod_aot[mod] || !mod_same[mod])
        return;
    unsigned image = (unsigned) __builtin_ctzll(mod_same[mod]);
    struct template_slot *slot = template_slot(pc, mod);
    if (atomic_load_explicit(&slot->block, memory_order_relaxed) ||
            template_bytes >= TEMPLATE_CACHE_BYTES || template_image_bytes[image] >= TEMPLATE_IMAGE_BYTES)
        return;
    if (slot->seen_mod != mod || slot->seen_pc != pc || !slot->seen_mm) {
        slot->seen_mod = mod;
        slot->seen_pc = pc;
        slot->seen_mm = mm->seq;
        return;
    }
    uint32_t words[40];
    size_t bytes = s->ip - pc;
    if (slot->seen_mm == mm->seq || !bytes || bytes > sizeof(words) || PGOFFSET(pc) + bytes > PAGE_SIZE ||
            s->b_follow_depth || !template_code_page(mem_pt(&mm->mem, PAGE(pc))))
        return;
    unsigned n = 0;
    for (unsigned i = 0; i < U->n; i++) {
        const struct jit_unit *u = &U->u[i];
        if (!u->n || u->pc != pc + 4 * n || 4 * (n + u->n) > bytes)
            return;
        memcpy(words + n, u->w, 4 * u->n);
        n += u->n;
    }
    // A terminating branch never peeks beyond the bytes we will compare.
    if (4 * n != bytes || !U->u[U->n - 1].last || arm64_classify_insn(words[n - 1]) != INSN_BRANCH)
        return;
    size_t code_bytes = s->size * sizeof(unsigned long);
    size_t total = sizeof(struct aot_block_template) + code_bytes + bytes;
    if (total > TEMPLATE_CACHE_BYTES - template_bytes || total > TEMPLATE_IMAGE_BYTES - template_image_bytes[image])
        return;
    struct aot_block_template *entry = malloc(total);
    if (!entry)
        return;
    *entry = (struct aot_block_template) { .pc = pc, .image = img, .trans = t, .mod = mod, .size = s->size,
        .guest_bytes = bytes, .jump = {s->jump_ip[0], s->jump_ip[1]}, .self = s->block_patch_ip };
    memcpy(entry->code, s->block->code, code_bytes);
    if (entry->self)
        entry->code[entry->self] = 0;
    memcpy(entry->code + entry->size, words, bytes);
    template_bytes += total;
    template_image_bytes[image] += total;
    atomic_store_explicit(&slot->block, entry, memory_order_release);
}

static void count_decided(enum jit_outcome outcome);

struct fiber_block *jit_restore_aot_block(addr_t ip, struct tlb *tlb) {
    if (!pic_on || !aot_nimages || aot_off || cm_on || rec_file || g_trace_highbits)
        return NULL;
    struct mem *mem = container_of(tlb->mmu, struct mem, mmu);
    struct pt_entry *pt = mem_pt(mem, PAGE(ip));
    if (!template_code_page(pt))
        return NULL;
    int mod = atomic_load_explicit(&pt->data->jit_mod, memory_order_acquire) - 1;
    if (mod < 0)
        return NULL;
    struct aot_block_template *entry = atomic_load_explicit(&template_slot(ip, mod)->block, memory_order_acquire);
    if (!entry || entry->pc != ip || entry->mod != mod || entry->trans->off != mapped_file_offset(pt, ip))
        return NULL;
    uint64_t base = ip - entry->trans->off;
    const void *bytes = __tlb_read_ptr(tlb, ip);
    if (!bytes || memcmp(bytes, entry->code + entry->size, entry->guest_bytes))
        return NULL;
    uint64_t t0 = jit_ticks();
    struct jit_ctx *ctx = ctx_get(tlb->mmu->asbestos, entry->mod, base, entry->image);
    if (!ctx)
        return NULL;
    size_t code_bytes = entry->size * sizeof(unsigned long);
    struct fiber_block *b = malloc(sizeof(*b) + code_bytes);
    if (!b)
        return NULL;
    b->addr = ip;
    b->used = entry->size;
    jit_block_init(b);
    b->jit_units = true;
    memcpy(b->code, entry->code, code_bytes);
    gen_link(b, ip + entry->guest_bytes, entry->jump, entry->self);
    if (!aot_install(b, ctx, entry->trans, entry->image->entry_off, base)) {
        free(b);
        return NULL;
    }
    pthread_mutex_lock(&reg_lock);
    mod_blocks[entry->mod]++;
    mod_hits[entry->mod]++;
    pthread_mutex_unlock(&reg_lock);
    atomic_fetch_add_explicit(&st_blocks, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&st_aot, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&st_template_reused, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&st_ticks, jit_ticks() - t0, memory_order_relaxed);
    count_decided(JIT_NATIVE);
    return b;
}

static bool in_aot_text(uintptr_t pc, const struct aot_module **img) {
    for (unsigned i = 0; i < aot_nimages; i++)
        if (pc >= (uintptr_t) aot_images[i]->text_start && pc < (uintptr_t) aot_images[i]->text_end) {
            if (img) *img = aot_images[i];
            return true;
        }
    return false;
}

// What aot_find_family() found for a key, kept for the next block with the same
// key (in any process of this ish): another version's module only costs its
// search once. Keyed by the key's two independent hashes; a translation that
// no image has is remembered too (that is the costly search).
struct aot_memo {
    uint64_t h, h2;
    int32_t img, trans;        // trans < 0: no image has it
    int64_t dshift;            // dbase - (b->addr - off)
    uint32_t fixed, valid;
};
#define AOT_MEMO_BITS 17   // entries, 2-way: a python start looks up ~40k blocks
static struct aot_memo *aot_memo;   // reg_lock
static _Atomic uint64_t st_memo_hits, st_search_n, st_search_ticks;

// Look b up in the images of its module (reg_lock held): those recorded from
// this very file first, so that with several images of one family linked in,
// the one made from this build wins wherever it has the block; then other
// versions, through the memo.
static const struct aot_trans *aot_lookup(int mod, const struct fiber_block *b, const struct jit_units *U,
                                          const uint32_t *key, unsigned nkey, struct aot_place *place, uint64_t off,
                                          const struct aot_module **found, uint64_t *dbase, bool *fixed) {
    *dbase = b->addr - off;
    *fixed = false;
    const struct aot_trans *t = aot_find_same(mod, b, U, key, nkey, found);
    if (t || !mod_family[mod])
        return t;
    uint64_t h2, h = reg_hash(key, nkey, &h2);
    if (!aot_memo)
        aot_memo = calloc((size_t) 1 << AOT_MEMO_BITS, sizeof(*aot_memo));
    struct aot_memo *mo = NULL;
    if (aot_memo) {
        struct aot_memo *set = &aot_memo[h & ((1u << AOT_MEMO_BITS) - 2)];
        mo = set[0].valid && set[0].h == h && set[0].h2 == h2 ? &set[0] :
             set[1].valid && set[1].h == h && set[1].h2 == h2 ? &set[1] : NULL;
        if (!mo)   // to fill: an empty way, else the one not refilled last time
            mo = !set[0].valid ? &set[0] : !set[1].valid ? &set[1] : &set[(h >> AOT_MEMO_BITS) & 1];
    }
    if (mo && mo->valid && mo->h == h && mo->h2 == h2) {
        // (its slot may be taken in this address space: aot_install() says)
        atomic_fetch_add_explicit(&st_memo_hits, 1, memory_order_relaxed);
        if (mo->trans < 0)
            return NULL;
        *found = aot_images[mo->img];
        *dbase = b->addr - off + (uint64_t) mo->dshift;
        *fixed = mo->fixed;
        return &(*found)->trans[mo->trans];
    }
    uint64_t ts = jit_ticks();
    t = aot_find_family(mod, b, U, key, nkey, place, off, found, dbase, fixed);
    atomic_fetch_add_explicit(&st_search_ticks, jit_ticks() - ts, memory_order_relaxed);
    atomic_fetch_add_explicit(&st_search_n, 1, memory_order_relaxed);
    if (mo) {
        mo->h = h; mo->h2 = h2; mo->valid = 1;
        mo->trans = -1;
        if (t) {
            for (unsigned i = 0; i < aot_nimages; i++)
                if (aot_images[i] == *found) mo->img = (int32_t) i;
            mo->trans = (int32_t) (t - (*found)->trans);
            mo->dshift = (int64_t) (*dbase - (b->addr - off));
            mo->fixed = *fixed;
        }
    }
    return t;
}

// Translate b, or install an earlier translation with the same key: native
// code, a segment of it at least (its code[] then has native code in some
// slot; native_entry only when the first unit's is, and registers are pinned),
// the rest of it gadgets; or gadgets. Compiled (not hot), one no image and no
// translation of another's has is left till it is hot (JIT_LATER), unless
// translations are recorded (all of the module's are wanted) or jit_hot_runs
// is 0. Hot (INT_JIT_HOT), the image was looked for as it was compiled, and it
// is counted among its module's blocks then.
static enum jit_outcome jit_translate(struct fiber_block *b, const struct jit_units *U, struct em *e, uint32_t *key,
                                      const struct gen_state *decoded) {
    bool hot = decoded == NULL;
    e->record = false;
    // while a flush clears the region nothing goes into it, and nothing in it
    // is reused (it is to be written over): gadgets till hot, for after it
    bool flush_on = atomic_load(&flushing);
    if (!pic_on) {
        if (flush_on)
            return hot || !b->jit_remaining ? JIT_GADGETS : JIT_LATER;
        jit_native(b, U, e);
        return e->ninst > 0 ? JIT_NATIVE : JIT_GADGETS;
    }
    uint64_t off, base;
    int mod = jit_locate(b->addr, &off, &base);
    struct asbestos *a = cm_tlb ? cm_tlb->mmu->asbestos : NULL;
    if (mod < 0 || !a || !U->n || !one_mapping(U, mod, base))
        return JIT_GADGETS;
    bool images_only = flag(&aot_only);
    unsigned nkey = reg_key(b, U, mod, off, key);
    // Hot blocks have already missed their image. Anonymous code has base
    // zero and normally has no image. Hash these outside the registry lock;
    // a zero-base mapping is still eligible for the usual image lookup.
    bool hash_ready = !images_only && (hot || base == 0 || !aot_nimages);
    uint64_t h2 = 0, h = hash_ready ? reg_hash(key, nkey, &h2) : 0;
    pthread_mutex_lock(&reg_lock);
    const struct aot_module *img = hot ? NULL : mod_image(mod);
    struct aot_place place = {a, mod, base, NULL, NULL};
    uint64_t dbase = base;
    bool fixed = false;
    const struct aot_trans *at = NULL;
    if (img && !aot_off) {
        uint64_t t0 = jit_ticks();
        at = aot_lookup(mod, b, U, key, nkey, &place, off, &img, &dbase, &fixed);
        atomic_fetch_add_explicit(&st_find_ticks, jit_ticks() - t0, memory_order_relaxed);
    }
    if (!hot && (unsigned) mod < mod_next_cap)
        mod_blocks[mod]++;
    if (at) {
        pthread_mutex_unlock(&reg_lock);
        struct jit_ctx *actx = ctx_get(a, mod, base, img);
        if (!actx)
            return JIT_GADGETS;
        if (!aot_install(b, actx, at, img->entry_off, dbase)) {
            atomic_fetch_add_explicit(&st_aot_busy, 1, memory_order_relaxed);
            return JIT_GADGETS;
        }
        bool moved = at->off != off;
        atomic_fetch_add_explicit(&st_aot, 1, memory_order_relaxed);
        if (moved)
            atomic_fetch_add_explicit(&st_aot_moved, 1, memory_order_relaxed);
        if (fixed)
            atomic_fetch_add_explicit(&st_aot_fixed, 1, memory_order_relaxed);
        pthread_mutex_lock(&reg_lock);
        if ((unsigned) mod < mod_next_cap) {
            mod_hits[mod]++;
            mod_moved[mod] += moved;
            struct mm *mm = MM_OF_MEM(container_of(cm_tlb->mmu, struct mem, mmu));
            if (decoded && !moved && !fixed && dbase == base)
                remember_aot_block(decoded, U, mm, mod, img, at);
        }
        pthread_mutex_unlock(&reg_lock);
        return JIT_NATIVE;
    }
    if (images_only) {
        pthread_mutex_unlock(&reg_lock);
        return JIT_GADGETS;
    }
    if (flush_on) {
        pthread_mutex_unlock(&reg_lock);
        return hot || !b->jit_remaining ? JIT_GADGETS : JIT_LATER;
    }
    // Stripe by file offset so ASLR and the order blocks run in do not affect
    // which image owns a block. Nearby blocks can still link within an image.
    if (rec_file && (!module_path_has(mod, rec_mod) || (off >> 16) % rec_parts != rec_part)) {
        pthread_mutex_unlock(&reg_lock);
        return JIT_GADGETS;
    }

    if (!hash_ready)
        h = reg_hash(key, nkey, &h2);
    if (!reg_table)
        reg_table = calloc(REG_BUCKETS, sizeof(*reg_table));
    bool have_registry = reg_table != NULL;
    struct reg_entry *r = have_registry ? reg_table[h & (REG_BUCKETS - 1)] : NULL;
    // jit_control can release the history independently of arena eviction.
    // Snapshot just the hint, never its backing storage.
    bool defer = !hot && b->jit_remaining && !rec_file;
    uint32_t rehot = defer && evicted && h2 && evicted[h & (REHEAT_SLOTS - 1)] == h2 ? jit_rehot_runs : 0;
    pthread_mutex_unlock(&reg_lock);

    // Concurrent registrations only prepend. The first grace period of
    // asbestos_jit_flush drains every pass that saw flushing clear before
    // it can unlink or free any entry. As for reg_install below, this
    // snapshot remains valid until the pass ends.
    for (; r; r = r->next)
        if (r->hash == h && r->hash2 == h2 && r->nkey == nkey)
            break;
    if (!r && defer) {
        if (rehot) {
            b->jit_reheat = true;
            b->jit_remaining = rehot;
            atomic_fetch_add_explicit(&st_reheat, 1, memory_order_relaxed);
        }
        return JIT_LATER;
    }
    if (!have_registry)
        return JIT_GADGETS;

    // The dynamic context is only needed to install or emit a translation.
    struct jit_ctx *ctx = ctx_get(a, mod, base, NULL);
    if (!ctx)
        return JIT_GADGETS;
    if (r) {
        bool native = reg_install(b, ctx, r);
        atomic_fetch_add_explicit(&st_shared, 1, memory_order_relaxed);
        return native ? JIT_NATIVE : JIT_GADGETS;
    }
    pthread_mutex_lock(&reg_lock);
    bool fit = mod_tables_fit(mod);
    unsigned idx = fit ? idx_take(mod) : CTX_MAX;
    if (fit && idx >= CTX_MAX)
        idx_ran_out();
    pthread_mutex_unlock(&reg_lock);
    if (idx >= CTX_MAX)
        return JIT_GADGETS;
    // The code may run as soon as the first segment is installed.
    e->record = rec_file != NULL;
    e->idx = idx;
    e->base = base;
    b->jit_ctx = ctx;
    slot_set(ctx, idx, b, base, base);
    jit_native(b, U, e);
    // installed as it was translated, registered for others or not
    enum jit_outcome native = e->ninst > 0 ? JIT_NATIVE : JIT_GADGETS;
    if (e->ninst > sizeof(e->inst) / sizeof(e->inst[0]))
        return native;
    r = malloc(sizeof(*r) + (e->record ? nkey * 4 : 0));
    if (!r)
        return native;
    r->seg = malloc(e->ninst * sizeof(*r->seg) + 1);
    if (!r->seg) {
        free(r);
        return native;
    }
    r->hash = h;
    r->hash2 = h2;
    r->mod = mod;
    r->off = off;
    r->nkey = nkey;
    r->idx = idx;
    r->link[0] = b->native_link[0];
    r->link[1] = b->native_link[1];
    r->link_orig[0] = b->native_link_orig[0];
    r->link_orig[1] = b->native_link_orig[1];
    _Static_assert(sizeof(e->inst) / sizeof(e->inst[0]) <= UINT16_MAX, "nseg must fit all segments");
    r->nseg = e->ninst;
    r->arena = jit_single_arena(b->jit_arenas);
    if (e->record)
        memcpy(r->key, key, nkey * 4);
    for (unsigned i = 0; i < e->ninst; i++) {
        r->seg[i].pos = e->inst[i].pos;
        r->seg[i].code = e->inst[i].code;
        r->seg[i].rec = e->inst[i].rec;
    }
    pthread_mutex_lock(&reg_lock);
    unsigned bucket = h & (REG_BUCKETS - 1);
    r->next = reg_table[bucket];
    reg_table[bucket] = r;
    b->jit_bucket = bucket;
    b->jit_registered = true;
    if (n_arenas > 1) {
        uint64_t bit = UINT64_C(1) << (bucket % 64);
        for (uint64_t arenas = b->jit_arenas; arenas; arenas &= arenas - 1)
            arena_buckets[__builtin_ctzll(arenas)][bucket / 64] |= bit;
    }
    pthread_mutex_unlock(&reg_lock);
    return native;
}

// ================================================================ host faults
//
// A host fault (SIGSEGV, SIGBUS) in native code. Native code reaches guest
// memory through a checked TLB entry. The two addressing forms share this prefix:
//   ldp   page and data_minus_addr from the TLB entry
//   sub, cmp                            check the entire access against the page
//   b.hi  exit                          the TLB check: a miss goes to the unit's exit (or,
//                                       a check of the last access's entry, to the full
//                                       lookup out of line, whose b.hi goes there)
//   add   x9, x11, x9                   only for a base-only access
//   ldr   xN or qN, [x1, #...]          0 to 2: registers loaded on first use
//   a load or store at [x9] or a scalar access at [x11, x9]
// so a fault there is the access's: its TLB entry was valid and the host
// memory behind it was not (another thread unmapped it between the check and
// the access). Up to the access nothing the guest sees has changed, and going
// on at its exit is what a TLB miss there does: back to the unit's gadget,
// which runs the access again (and should that fault too, the gadget engine's
// precise path takes it). Anywhere else nothing tells where to retry from:
// the run loop kills the process (INT_JIT_NATIVE_FAULT) and logs what was
// recorded here, a sample to extend access_exit() with.

static _Atomic uint64_t st_fault_resumed, st_fault_unknown;

// The exit of the guest access whose host instruction is at pc, in code
// [lo, hi); 0 if pc is not one.
static uintptr_t access_exit(uintptr_t pc, uintptr_t lo, uintptr_t hi) {
    const uint32_t *p = (const uint32_t *) pc;
    bool indexed = (p[0] & ~(LDST_SIZE_OPC | LDST_SIMD | 31u)) == LDST_INDEXED;
    if (!indexed && ((p[0] & 0x0A000000u) != 0x08000000u || ((p[0] >> 5) & 31) != T_A))
        return 0;
    unsigned k = 1;
    while (k <= 2 && pc - 4 * k >= lo &&
           ((p[-(int) k] & 0xFFC003E0u) == 0xF9400020u ||                     // ldr xN, [x1, #imm]
            (p[-(int) k] & 0xFFC003E0u) == 0x3DC00020u))                      // ldr qN, [x1, #imm]
        k++;
    unsigned branch_back = indexed ? k : k + 1;
    if (pc - lo < 4 * (branch_back + 3))
        return 0;
    uint32_t add = 0x8B000000u | (T_A << 16) | (T_E << 5) | T_A;
    const uint32_t *branch = p - branch_back;
    uint32_t bhi = *branch;
    if ((!indexed && p[-(int) k] != add) || (bhi & 0xFF00001Fu) != 0x54000008u ||
            (branch[-1] & 0xFFC003FFu) != (0xF100001Fu | (T_P << 5)) || branch[-2] != TLB_RANGE_SUB ||
            (branch[-3] != tlb_pair(false) && branch[-3] != tlb_pair(true)))
        return 0;
    uintptr_t at = (uintptr_t) branch;
    uintptr_t target = at + (uintptr_t) (4 * sext((bhi >> 5) & 0x7ffff, 19));
    // A check that reused the last access's TLB entry goes to the full
    // lookup (tlb_lookup()), whose b.hi goes to the exit
    if (target >= lo && target + 4 * (TLB_CHECK_WORDS + 1) <= hi && *(const uint32_t *) target == TLB_LOOKUP_FIRST) {
        at = target + 4 * TLB_CHECK_WORDS;
        bhi = *(const uint32_t *) at;
        if ((bhi & 0xFF00001Fu) != 0x54000008u)
            return 0;
        target = at + (uintptr_t) (4 * sext((bhi >> 5) & 0x7ffff, 19));
    }
    return target >= lo && target < hi ? target : 0;
}

// Pinned guest registers live only in host registers inside native code:
// copy them from the signal context into cpu_state. img: the AOT image pc is
// in, NULL for the code region.
static void sync_pinned(ucontext_t *uc, uintptr_t pc, const struct aot_module *img) {
    if (n_pinned <= 0)
        return;
    char *cpu = (char *) UC_X(uc, 1);
    // Faults only happen at guest accesses, which in a loop block are all in
    // the promoted body. (Blocking lock: this runs in a signal handler, but
    // only for faults inside native code, never from within loopmap_add.)
    struct loopmap lm = {0};
    if (img == NULL) {
        pthread_mutex_lock(&loopmap_lock);
        for (unsigned k = 0; k < nloopmaps; k++)
            if (pc >= loopmaps[k].lo && pc < loopmaps[k].hi) { lm = loopmaps[k]; break; }
        pthread_mutex_unlock(&loopmap_lock);
    } else {
        for (unsigned k = 0; k < img->ntrans; k++) {
            const struct aot_loop *l = aot_rel(&img->trans[k].loop);
            if (!l || pc < (uintptr_t) l->lo || pc >= (uintptr_t) l->hi)
                continue;
            lm.n = l->n;
            memcpy(lm.g, l->g, 8); memcpy(lm.d, l->d, 8); memcpy(lm.h, l->h, 8);
            break;
        }
    }
    for (int i = 0; i < n_pinned; i++) {
        bool donor = false;
        for (unsigned k = 0; k < lm.n; k++) donor |= lm.d[k] == pin_guest[i];
        if (!donor)
            *(uint64_t *) (cpu + greg_off(pin_guest[i])) = UC_X(uc, pin_host[i]);
    }
    for (unsigned k = 0; k < lm.n; k++)
        *(uint64_t *) (cpu + greg_off(lm.g[k])) = UC_X(uc, lm.h[k]);
}

// The last fault in native code not at an access, until the run loop takes it
// (jit_take_unknown_fault()) on the same thread.
static __thread struct {
    bool pending;
    uintptr_t pc, addr, lo;
    const char *area;          // the AOT image's guest path, NULL for the code region
    uint32_t words[8];         // from pc - 4 * before
    unsigned before, n;
    uint64_t host[31], host_sp;
} unknown_fault;

enum jit_fault jit_native_fault(void *ucontext, uintptr_t addr, bool as_unknown, uintptr_t *resume) {
    ucontext_t *uc = ucontext;
    uintptr_t pc = UC_PC(uc);
    const struct aot_module *img = NULL;
    uintptr_t lo, hi;
    if (region != NULL && pc >= (uintptr_t) region && pc < (uintptr_t) region + region_size) {
        lo = (uintptr_t) region;
        hi = lo + region_size;
    } else if (in_aot_text(pc, &img)) {
        lo = (uintptr_t) img->text_start;
        hi = (uintptr_t) img->text_end;
    } else {
        return JIT_FAULT_NONE;
    }
    uintptr_t target = as_unknown ? 0 : access_exit(pc, lo, hi);
    if (target != 0) {
        atomic_fetch_add_explicit(&st_fault_resumed, 1, memory_order_relaxed);
        *resume = target;
        return JIT_FAULT_RESUME;
    }
    atomic_fetch_add_explicit(&st_fault_unknown, 1, memory_order_relaxed);
    sync_pinned(uc, pc, img);
    unknown_fault.pc = pc;
    unknown_fault.addr = addr;
    unknown_fault.lo = lo;
    unknown_fault.area = img != NULL ? img->path : NULL;
    unknown_fault.before = 0;
    while (unknown_fault.before < 6 && pc - 4 * (unknown_fault.before + 1) >= lo)
        unknown_fault.before++;
    unknown_fault.n = 0;
    for (uintptr_t a = pc - 4 * unknown_fault.before; a < hi && unknown_fault.n < 8; a += 4)
        unknown_fault.words[unknown_fault.n++] = *(const uint32_t *) a;
    for (int r = 0; r < 31; r++)
        unknown_fault.host[r] = UC_X(uc, r);
    unknown_fault.host_sp = UC_SP(uc);
    unknown_fault.pending = true;
    return JIT_FAULT_UNKNOWN;
}

bool jit_unknown_fault_pending(void) {
    return unknown_fault.pending;
}

// The slot of context ctx the code at the fault read, from the words before
// the faulting load: ldr_off()'s `ldr xd, [x29, #off]`, or `add xd, x29,
// #hi, lsl #12` and `ldr xd, [xd, #lo]`. -1 if they are neither.
static long fault_slot_read(void) {
    unsigned k = unknown_fault.before;
    if (k < 1)
        return -1;
    uint32_t ldr = unknown_fault.words[k - 1];
    unsigned off;
    if ((ldr & 0xFFC003E0u) == (0xF9400000u | 29u << 5)) {
        off = ((ldr >> 10) & 0xfff) * 8;
    } else if (k >= 2 && (ldr & 0xFFC00000u) == 0xF9400000u &&
               (unknown_fault.words[k - 2] & 0xFFC003E0u) == (0x91400000u | 29u << 5) &&
               ((ldr >> 5) & 31) == (unknown_fault.words[k - 2] & 31)) {
        off = (((unknown_fault.words[k - 2] >> 10) & 0xfff) << 12) + ((ldr >> 10) & 0xfff) * 8;
    } else {
        return -1;
    }
    if (off < CTX_BLK || (off - CTX_BLK) % CTX_SLOT != 0)
        return -1;
    return (long) ((off - CTX_BLK) / CTX_SLOT);
}

// n bytes from p, if they are readable: a block a stale chain names may be
// freed, its memory gone, where a load would fault in the report itself
// (write() says EFAULT instead)
static bool read_safe(void *dst, const void *p, size_t n) {
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    static int fds[2] = {-1, -1};
    pthread_mutex_lock(&lock);
    bool ok = (fds[0] >= 0 || pipe(fds) == 0) && write(fds[1], p, n) == (ssize_t) n &&
              read(fds[0], dst, n) == (ssize_t) n;
    pthread_mutex_unlock(&lock);
    return ok;
}

// What the native code at the fault ran with and was (PIC): its context (x29)
// -- module, mapping and address space, against the faulting thread's --, the
// translation at pc, the slot it read, and that slot's last claims and
// releases.
static size_t fault_ctx_report(char *buf, size_t size, const struct cpu_state *cpu) {
    size_t n = 0;
#define OUT(...) do { if (n < size) n += (size_t) snprintf(buf + n, size - n, __VA_ARGS__); } while (0)
    uintptr_t x29 = (uintptr_t) unknown_fault.host[29];
    struct asbestos *own = cpu->mmu != NULL ? cpu->mmu->asbestos : NULL;
    bool found = false;
    int mod = -1;
    uint64_t base = 0;
    const char *image = NULL;
    struct asbestos *of = NULL;
    pthread_mutex_lock(&ctx_lock);
    for (struct ctx_node *c = all_ctxs; c != NULL; c = c->all_next) {
        if ((uintptr_t) c->ctx != x29)
            continue;
        found = true;
        mod = c->mod;
        base = c->base;
        image = c->owner != NULL ? ((const struct aot_module *) c->owner)->path : NULL;
        of = c->asbestos;
        break;
    }
    pthread_mutex_unlock(&ctx_lock);
    char path[256] = "";
    if (found) {
        jit_module_path(mod, path, sizeof(path));
        OUT("  context (x29) %#lx: module %d %s at %#llx%s%s, of address space %p%s\n", (unsigned long) x29, mod, path,
            (unsigned long long) base, image != NULL ? ", image " : "", image != NULL ? image : "", (void *) of,
            of == own ? " (the faulting thread's)" : ", not the faulting thread's");
    } else {
        OUT("  context (x29) %#lx: none of the address spaces' (the faulting thread's: %p)\n", (unsigned long) x29,
            (void *) own);
    }

    // The code that ran: at pc, or, a fault in STUB_GENERIC (its first load,
    // or its check's CHAIN_BAD, an image's copy of it too), the translation of
    // the slot its w10 names (idx << 2 | link: the chain site's, or the
    // refused path's), whose block the slot has
    uintptr_t at = unknown_fault.pc;
    long stub_idx = -1;
    bool chain_bad = unknown_fault.addr == CHAIN_BAD && unknown_fault.host[8] == CHAIN_BAD;
    bool generic = chain_bad;
    for (unsigned k = 0; !generic && k < n_arenas; k++)
        generic = arena_stubs[k][STUB_GENERIC] == unknown_fault.pc;
    if (generic) {
        uint32_t p = (uint32_t) unknown_fault.host[10];
        unsigned link = p & 3;
        stub_idx = (long) (p >> 2);
        OUT("  STUB_GENERIC%s, slot %ld, link %u; %llu arenas evicted so far\n",
            chain_bad ? "'s check: x9 names another successor than the slot's block expects" : "", stub_idx, link,
            (unsigned long long) atomic_load(&st_evictions));
        struct fiber_block owner_copy, to_copy;
        const struct fiber_block *owner = NULL, *to = NULL;
        unsigned long code0 = 0;
        if (found && (unsigned long) stub_idx < CTX_MAX)
            owner = __atomic_load_n(&((const struct jit_ctx *) x29)->slot[stub_idx].blk, __ATOMIC_ACQUIRE);
        if (owner == NULL) {
            OUT("  the slot: no block%s\n", found ? "" : " (no context)");
        } else if (!read_safe(&owner_copy, owner, sizeof(owner_copy)) ||
                   !read_safe(&code0, (const char *) owner + offsetof(struct fiber_block, code), sizeof(code0))) {
            OUT("  the slot's block %p: not readable\n", (void *) owner);
        } else {
            OUT("  the slot's block %p: guest %#llx, its successors %#llx %#llx, code %#lx%s\n", (void *) owner,
                (unsigned long long) owner_copy.addr, (unsigned long long) (owner_copy.old_jump_ip[0] & ~(1UL << 63)),
                (unsigned long long) (owner_copy.old_jump_ip[1] & ~(1UL << 63)), code0,
                owner_copy.is_jetsam ? ", jetsam" : "");
            // its translation, below: the registry's, if it is the code region's
            if (code0 >= (uintptr_t) region && code0 < (uintptr_t) region + region_size)
                at = (uintptr_t) code0;
        }
        uintptr_t x9 = (uintptr_t) unknown_fault.host[9];
        if (x9 != 0) {
            to = (const struct fiber_block *) (x9 - offsetof(struct fiber_block, code));
            if (read_safe(&to_copy, to, sizeof(to_copy)))
                OUT("  x9 %#lx: block %p, guest %#llx, context %p%s, slot %u, native entry %#lx%s\n", (unsigned long) x9,
                    (void *) to, (unsigned long long) to_copy.addr, to_copy.jit_ctx,
                    (uintptr_t) to_copy.jit_ctx == x29 ? " (this one)" : "", to_copy.jit_idx,
                    (unsigned long) to_copy.native_entry, to_copy.is_jetsam ? ", jetsam" : "");
            else
                OUT("  x9 %#lx: not readable (a block freed, its memory gone)\n", (unsigned long) x9);
        } else {
            OUT("  x9 0: no successor\n");
        }
        // what became of the two blocks: their claims and releases of slots
        uint64_t total = atomic_load_explicit(&slot_events_n, memory_order_relaxed);
        uint64_t span = total < SLOT_EVENTS ? total : SLOT_EVENTS, now = jit_ticks();
        const struct fiber_block *who[2] = {owner, to};
        for (int w = 0; w < 2; w++) {
            if (who[w] == NULL || (w == 1 && who[1] == who[0]))
                continue;
            unsigned shown = 0;
            OUT("  block %p's slot claims and releases, newest first:", (void *) who[w]);
            for (uint64_t k = 0; k < span && shown < 6; k++) {
                const struct slot_event *ev = &slot_events[(total - 1 - k) % SLOT_EVENTS];
                if (ev->b != who[w])
                    continue;
                shown++;
                OUT("\n    %llu ms ago: %s slot %u of context %p, as guest %#llx", slot_age_ms(now, ev->ticks),
                    ev->kind == SLOT_CLAIMED ? "claimed" : ev->kind == SLOT_RELEASED ? "released" : "released (not its)",
                    ev->idx, (void *) ev->ctx, (unsigned long long) ev->addr);
            }
            OUT("%s\n", shown == 0 ? " none" : "");
        }
    }

    // the translation at it: the registry's segment starting nearest below it
    const struct reg_entry *tr = NULL;
    uintptr_t seg = 0;
    unsigned tr_mod = 0, tr_idx = 0, tr_nseg = 0;
    uint64_t tr_off = 0;
    pthread_mutex_lock(&reg_lock);
    for (unsigned i = 0; reg_table != NULL && i < REG_BUCKETS; i++)
        for (const struct reg_entry *r = reg_table[i]; r != NULL; r = r->next)
            for (unsigned s = 0; s < r->nseg; s++) {
                uintptr_t c = (uintptr_t) r->seg[s].code;
                if (c <= at && c > seg) {
                    seg = c;
                    tr = r;
                }
            }
    if (tr != NULL) {
        tr_mod = (unsigned) tr->mod;
        tr_off = tr->off;
        tr_idx = tr->idx;
        tr_nseg = tr->nseg;
    }
    pthread_mutex_unlock(&reg_lock);
    if (tr != NULL) {
        jit_module_path((int) tr_mod, path, sizeof(path));
        OUT("  translation: module %u %s, file offset %#llx, slot %u, %u segments; %#lx past its segment's start%s\n",
            tr_mod, path, (unsigned long long) tr_off, tr_idx, tr_nseg, (unsigned long) (at - seg),
            found && (int) tr_mod != mod ? " (not the context's module)" : "");
    } else {
        OUT("  translation: none of the registry's\n");
    }

    long read = stub_idx >= 0 ? stub_idx : fault_slot_read();
    if (read >= 0)
        OUT("  the slot it read: %ld, %s\n", read,
            tr != NULL && (unsigned long) read == tr_idx ? "the translation's" : "not the translation's");
    long idx = read >= 0 ? read : tr != NULL ? (long) tr_idx : -1;
    if (found && idx >= 0 && (unsigned long) idx < CTX_MAX) {
        const struct jit_ctx *ctx = (const struct jit_ctx *) x29;
        const struct fiber_block *holder = __atomic_load_n(&ctx->slot[idx].blk, __ATOMIC_ACQUIRE);
        OUT("  slot %ld now: block %p, base %#llx\n", idx, (void *) holder, (unsigned long long) ctx->slot[idx].base);
    }
    if (idx < 0)
        return n;
    uint64_t total = atomic_load_explicit(&slot_events_n, memory_order_relaxed);
    uint64_t span = total < SLOT_EVENTS ? total : SLOT_EVENTS, now = jit_ticks();
    static const char *const kinds[] = {"claimed", "released", "released, not its own (another's)"};
    unsigned shown = 0, for_ctx = 0;
    OUT("  slot %ld, newest first, of the last %llu claims and releases:", idx, (unsigned long long) span);
    for (uint64_t k = 0; k < span; k++) {
        const struct slot_event *ev = &slot_events[(total - 1 - k) % SLOT_EVENTS];
        if ((uintptr_t) ev->ctx != x29)
            continue;
        for_ctx++;
        if (ev->idx != (uint32_t) idx || shown >= 8)
            continue;
        shown++;
        OUT("\n    %llu ms ago: %s by block %p (guest %#llx)", slot_age_ms(now, ev->ticks),
            ev->kind < 3 ? kinds[ev->kind] : "?", (void *) ev->b, (unsigned long long) ev->addr);
    }
    OUT("%s\n  (%u of them of this context)\n", shown == 0 ? " none" : "", for_ctx);
    // the same slot in the other contexts: which installed the translation
    shown = 0;
    OUT("  slot %ld in other contexts, newest first:", idx);
    for (uint64_t k = 0; k < span && shown < 8; k++) {
        const struct slot_event *ev = &slot_events[(total - 1 - k) % SLOT_EVENTS];
        if ((uintptr_t) ev->ctx == x29 || ev->idx != (uint32_t) idx)
            continue;
        shown++;
        int emod = -1;
        uint64_t ebase = 0;
        const struct asbestos *eof = NULL;
        pthread_mutex_lock(&ctx_lock);
        for (struct ctx_node *c = all_ctxs; c != NULL; c = c->all_next) {
            if (c->ctx != ev->ctx)
                continue;
            emod = c->mod;
            ebase = c->base;
            eof = c->asbestos;
            break;
        }
        pthread_mutex_unlock(&ctx_lock);
        OUT("\n    %llu ms ago: %s by block %p (guest %#llx), context %p: module %d at %#llx, address space %p%s",
            slot_age_ms(now, ev->ticks), ev->kind < 3 ? kinds[ev->kind] : "?", (void *) ev->b,
            (unsigned long long) ev->addr, (void *) ev->ctx, emod, (unsigned long long) ebase, (void *) eof,
            eof == own ? " (the faulting thread's)" : "");
    }
    OUT("%s\n", shown == 0 ? " none" : "");
#undef OUT
    return n;
}

size_t jit_take_unknown_fault(char *buf, size_t size, const struct cpu_state *cpu) {
    unknown_fault.pending = false;
    size_t n = 0;
#define OUT(...) do { if (n < size) n += (size_t) snprintf(buf + n, size - n, __VA_ARGS__); } while (0)
    OUT("JIT: host fault in native code, not at a guest access: nothing tells where to retry from, so the "
        "process is killed (SIGSEGV). A sample for access_exit() in asbestos/guest-arm64/jit.c:\n");
    OUT("  host pc %#lx = %s+%#lx, fault address %#lx\n", (unsigned long) unknown_fault.pc,
        unknown_fault.area != NULL ? unknown_fault.area : "code region", (unsigned long) (unknown_fault.pc - unknown_fault.lo),
        (unsigned long) unknown_fault.addr);
    OUT("  host code from pc-%u:", 4 * unknown_fault.before);
    for (unsigned i = 0; i < unknown_fault.n; i++)
        OUT(i == unknown_fault.before ? " [%08x]" : " %08x", unknown_fault.words[i]);
    OUT("\n  guest: block pc %#llx sp %#llx", (unsigned long long) cpu->pc, (unsigned long long) cpu->sp);
    for (int r = 0; r < 31; r++)
        OUT("%sx%d %#llx", r % 4 == 0 ? "\n   " : " ", r, (unsigned long long) cpu->regs[r]);
    OUT("\n  host: sp %#llx", (unsigned long long) unknown_fault.host_sp);
    for (int r = 0; r < 31; r++)
        OUT("%sx%d %#llx", r % 4 == 0 ? "\n   " : " ", r, (unsigned long long) unknown_fault.host[r]);
    OUT("\n");
    // an image's code too when it is STUB_GENERIC's check (its copy of the stub)
    bool chain_bad = unknown_fault.addr == CHAIN_BAD && unknown_fault.host[8] == CHAIN_BAD;
    if (pic_on && (unknown_fault.area == NULL || chain_bad) && n < size)
        n += fault_ctx_report(buf + n, size - n, cpu);
#undef OUT
    return n;
}


// ================================================================ code map
//
// ISH_JIT_MAP=<file>: remember which guest code every block and native
// segment came from, as (module path, file offset), and write it at exit:
//   M <id> <blocks> <translated units> <segments> <code bytes> <path>
//   S <host code> <words> <id> <file offset of the first unit> <guest pc> <units> <first insn>
// Host PC samples of native code resolve to modules through the S lines; the
// same identity is what a recorder needs to find the code in another process.

// A module is one file build: its ELF build-id when it has one (wherever it
// is installed), else its path.
struct cm_module {
    char path[256];              // the first path it was seen at
    uint8_t id[20], id_len;      // NT_GNU_BUILD_ID, id_len 0 if none
    uint64_t blocks, units, segments, bytes;
};
struct cm_segment { uint64_t code, off, pc; uint32_t words, units, insn; int mod; };
static pthread_mutex_t cm_lock = PTHREAD_MUTEX_INITIALIZER;
static struct cm_module *cm_mods;
static unsigned cm_nmods, cm_capmods;
static struct cm_segment *cm_segs;
static size_t cm_nsegs, cm_capsegs;

// NT_GNU_BUILD_ID of the ELF file behind fd (at most 20 bytes); 0 if none.
static unsigned elf_build_id(struct fd *fd, uint8_t id[20]) {
    uint8_t eh[64];
    if (!fd->ops->pread || fd->ops->pread(fd, eh, sizeof(eh), 0) != sizeof(eh))
        return 0;
    if (memcmp(eh, "\177ELF\2\1", 6) != 0)   // 64-bit little endian
        return 0;
    uint64_t phoff;
    uint16_t phentsize, phnum;
    memcpy(&phoff, eh + 0x20, 8);
    memcpy(&phentsize, eh + 0x36, 2);
    memcpy(&phnum, eh + 0x38, 2);
    uint8_t ph[64 * 56];
    if (phentsize != 56 || phnum == 0 || phnum > 64 ||
        fd->ops->pread(fd, ph, (size_t) phnum * 56, (off_t) phoff) != (ssize_t) phnum * 56)
        return 0;
    for (unsigned i = 0; i < phnum; i++) {
        uint32_t type;
        uint64_t noff, nsize;
        memcpy(&type, ph + 56 * i, 4);
        memcpy(&noff, ph + 56 * i + 8, 8);
        memcpy(&nsize, ph + 56 * i + 32, 8);
        uint8_t n[1024];
        if (type != 4 /* PT_NOTE */ || nsize > sizeof(n) || fd->ops->pread(fd, n, nsize, (off_t) noff) != (ssize_t) nsize)
            continue;
        for (uint64_t p = 0; p + 12 <= nsize;) {
            uint32_t namesz, descsz, ntype;
            memcpy(&namesz, n + p, 4);
            memcpy(&descsz, n + p + 4, 4);
            memcpy(&ntype, n + p + 8, 4);
            uint64_t name = p + 12, desc = name + ((namesz + 3u) & ~3u);
            if (desc + descsz > nsize)
                break;
            if (ntype == 3 /* NT_GNU_BUILD_ID */ && namesz == 4 && !memcmp(n + name, "GNU", 4) &&
                descsz > 0 && descsz <= 20) {
                memcpy(id, n + desc, descsz);
                return descsz;
            }
            p = desc + ((descsz + 3u) & ~3u);
        }
    }
    return 0;
}

static int cm_module_of(const char *path, const uint8_t *id, unsigned id_len) {
    for (unsigned i = 0; i < cm_nmods; i++)
        if (id_len ? cm_mods[i].id_len == id_len && !memcmp(cm_mods[i].id, id, id_len)
                   : !cm_mods[i].id_len && !strcmp(cm_mods[i].path, path))
            return (int) i;
    if (cm_nmods == cm_capmods) {
        unsigned cap = cm_capmods ? 2 * cm_capmods : 64;
        struct cm_module *m = realloc(cm_mods, cap * sizeof(*m));
        if (!m)
            return -1;
        cm_mods = m;
        cm_capmods = cap;
    }
    struct cm_module *m = &cm_mods[cm_nmods];
    memset(m, 0, sizeof(*m));
    snprintf(m->path, sizeof(m->path), "%s", path);
    memcpy(m->id, id, id_len);
    m->id_len = (uint8_t) id_len;
    return (int) cm_nmods++;
}

// Module and file offset of guest address pc (cm_lock held), and the data
// mapped there. The caller runs guest code, so the address space is
// read-locked.
static int cm_locate(addr_t pc, uint64_t *off, struct data **datap) {
    *off = 0;
    if (!cm_tlb)
        return -1;
    struct mem *mem = container_of(cm_tlb->mmu, struct mem, mmu);
    struct pt_entry *pt = mem_pt(mem, PAGE(pc));
    if (!pt)
        return -1;
    struct data *data = pt->data;
    if (datap)
        *datap = data;
    // realfs maps the file from file_offset rounded down to a host page, and
    // pt->offset counts from there.
    if (data->fd)
        *off = mapped_file_offset(pt, pc);
    // Looked up once per mapping (shared by forked address spaces).
    int cached = atomic_load_explicit(&data->jit_mod, memory_order_relaxed);
    if (cached)
        return cached - 1;
    char path[MAX_PATH] = "[anon]";
    uint8_t id[20];
    unsigned id_len = 0;
    if (data->name) {
        snprintf(path, sizeof(path), "%s", data->name);
    } else if (data->fd) {
        if (generic_getpath(data->fd, path) < 0)
            snprintf(path, sizeof(path), "[unnamed file]");
        id_len = elf_build_id(data->fd, id);
    }
    int mod = cm_module_of(path, id, id_len);
    if (mod >= 0)
        atomic_store_explicit(&data->jit_mod, mod + 1, memory_order_release);
    return mod;
}

static int jit_locate(addr_t pc, uint64_t *off, uint64_t *base) {
    pthread_mutex_lock(&cm_lock);
    struct data *data;
    int mod = cm_locate(pc, off, &data);
    bool anon = mod >= 0 && !data->fd;
    pthread_mutex_unlock(&cm_lock);
    if (mod < 0)
        return -1;
    if (anon)
        *off = pc;
    *base = pc - *off;
    return mod;
}

int jit_prof_locate(struct tlb *tlb, addr_t pc, uint64_t *off) {
    struct tlb *saved = cm_tlb;
    cm_tlb = tlb;
    uint64_t base;
    int mod = jit_locate(pc, off, &base);
    cm_tlb = saved;
    return mod;
}

void jit_module_path(int mod, char *buf, size_t size) {
    pthread_mutex_lock(&cm_lock);
    snprintf(buf, size, "%s", (unsigned) mod < cm_nmods ? cm_mods[mod].path : "?");
    pthread_mutex_unlock(&cm_lock);
}

// Was image m recorded from this module (IMG_SAME: by build-id when both have
// one, the same build anywhere in the file system, else by path), or from
// another version of it (IMG_FAMILY: the file name matches the image's
// family pattern, e.g. "libz.so.1*")? Either way every block is still
// checked word by word before it gets recorded code, so the pattern only
// picks which images to search.
static int mod_match(int mod, const struct aot_module *m) {
    pthread_mutex_lock(&cm_lock);
    int match = IMG_NONE;
    if (mod >= 0 && (unsigned) mod < cm_nmods) {
        const struct cm_module *c = &cm_mods[mod];
        bool same = c->id_len && m->build_id_len ? c->id_len == m->build_id_len && !memcmp(c->id, m->build_id, c->id_len)
                                                 : !strcmp(c->path, m->path);
        const char *name = strrchr(c->path, '/');
        name = name ? name + 1 : c->path;
        if (same)
            match = IMG_SAME;
        else if (aot_family && m->family && fnmatch(m->family, name, 0) == 0)
            match = IMG_FAMILY;
    }
    pthread_mutex_unlock(&cm_lock);
    return match;
}

static bool module_path_has(int mod, const char *sub) {
    pthread_mutex_lock(&cm_lock);
    bool has = mod >= 0 && (unsigned) mod < cm_nmods && strstr(cm_mods[mod].path, sub);
    pthread_mutex_unlock(&cm_lock);
    return has;
}

// ---- ISH_JIT_RECORD: one JSON object per translation
//   {"mod", "off", "idx", "key": [...], "keysym": {"i": "sym"}, "segs": [
//     {"pos", "code" (host address), "words": [...],
//      "rel": [[at, "sym", name] | [at, "exit"] | [at, "stub", id]],
//      "links": [[slot, at, target translation | -1, target segment, target word]],
//      "loop": [head, end, [promoted], [donors], [host regs]] | null}]}
// Host addresses become symbol names (gadgets, fiber_ret, ...; "@region" for
// the code region); a direct link resolves to the translation it went to.
// The header has the shared stubs: "exit_stub" (words) and "stubs" (id 1...:
// {"words", "rel"}), which an image carries copies of.

static void rec_sym(FILE *f, uintptr_t p) {
    Dl_info info;
    if (p == (uintptr_t) region) {
        fputs("\"@region\"", f);
    } else if (dladdr((void *) p, &info) && info.dli_sname && (uintptr_t) info.dli_saddr == p) {
        fprintf(f, "\"%s\"", info.dli_sname);
    } else if (dladdr((void *) p, &info) && info.dli_sname) {
        fprintf(f, "\"%s+%lu\"", info.dli_sname, (unsigned long) (p - (uintptr_t) info.dli_saddr));
    } else {
        fprintf(f, "\"?%lx\"", (unsigned long) p);
    }
}

static void rec_rels(FILE *f, const struct rec_seg *rs) {
    for (unsigned j = 0; j < rs->nrel; j++) {
        fprintf(f, "%s[%u, ", j ? ", " : "", rs->rel[j].at);
        if (rs->rel[j].kind == REL_EXIT && rs->rel[j].val == STUB_EXIT) {
            fprintf(f, "\"exit\"]");
        } else if (rs->rel[j].kind == REL_EXIT) {
            fprintf(f, "\"stub\", %lu]", (unsigned long) rs->rel[j].val);
        } else {
            fprintf(f, "\"sym\", ");
            rec_sym(f, rs->rel[j].val);
            fprintf(f, "]");
        }
    }
}

struct rec_where { uintptr_t lo, hi; unsigned t, seg; };
static int rec_where_cmp(const void *a, const void *b) {
    uintptr_t x = ((const struct rec_where *) a)->lo, y = ((const struct rec_where *) b)->lo;
    return x < y ? -1 : x > y;
}

static void rec_write(const char *path) {
    FILE *f = fopen(path, "w");
    if (!f)
        return;
    pthread_mutex_lock(&reg_lock);
    // Pass 1: the recorded translations, in a fixed order, and where their code is.
    size_t n = 0, cap = 1024, nw = 0, capw = 4096;
    struct reg_entry **t = malloc(cap * sizeof(*t));
    struct rec_where *w = malloc(capw * sizeof(*w));
    for (unsigned bkt = 0; reg_table && bkt < REG_BUCKETS && t && w; bkt++) {
        for (struct reg_entry *r = reg_table[bkt]; r; r = r->next) {
            if (!r->nseg || !r->seg[0].rec)
                continue;
            if (n == cap) t = realloc(t, (cap *= 2) * sizeof(*t));
            for (unsigned i = 0; i < r->nseg && t; i++) {
                if (nw == capw) w = realloc(w, (capw *= 2) * sizeof(*w));
                if (!w || !r->seg[i].rec) break;
                w[nw++] = (struct rec_where) {(uintptr_t) r->seg[i].code,
                                              (uintptr_t) r->seg[i].code + 4 * r->seg[i].rec->nwords, (unsigned) n, i};
            }
            if (t) t[n++] = r;
        }
    }
    if (t && w)
        qsort(w, nw, sizeof(*w), rec_where_cmp);
    // The conventions the code was generated with.
    // region_full: the code region filled up, so the recording misses what ran after that.
    fprintf(f, "{\"header\": {\"abi\": %u, \"prologue_words\": %d, \"entry_off\": %lu, \"n_pinned\": %d, "
            "\"region_full\": %s, \"region_used\": %zu, \"exit_stub\": [",
            jit_abi(), prologue_words, (unsigned long) entry_off(), n_pinned, region_full ? "true" : "false",
            region_full ? region_size : (size_t) region_used);
    for (unsigned i = 0; i < exit_stub_words; i++)
        fprintf(f, "%s%u", i ? ", " : "", ((uint32_t *) exit_stub)[i]);
    fprintf(f, "], \"stubs\": [");
    for (int id = STUB_GENERIC; id < NSTUBS && stub_rec[id]; id++) {
        fprintf(f, "%s{\"words\": [", id > STUB_GENERIC ? ", " : "");
        for (unsigned j = 0; j < stub_rec[id]->nwords; j++)
            fprintf(f, "%s%u", j ? ", " : "", stub_rec[id]->words[j]);
        fprintf(f, "], \"rel\": [");
        rec_rels(f, stub_rec[id]);
        fprintf(f, "]}");
    }
    fprintf(f, "]}}\n");
    // Pass 2: write them.
    for (size_t k = 0; t && w && k < n; k++) {
        // recorded, so its key kept (e->record)
        struct reg_entry *r = t[k];
        uint64_t off = r->off;
        fprintf(f, "{\"mod\": ");
        pthread_mutex_lock(&cm_lock);
        fprintf(f, "\"%s\"", (unsigned) r->mod < cm_nmods ? cm_mods[r->mod].path : "?");
        pthread_mutex_unlock(&cm_lock);
        fprintf(f, ", \"off\": %llu, \"idx\": %u, \"key\": [", (unsigned long long) off, r->idx);
        for (unsigned i = 0; i < r->nkey; i++)
            fprintf(f, "%s%u", i ? ", " : "", r->key[i]);
        fprintf(f, "], \"keysym\": {");
        // gadget pointer of each unit: key words 7 + 9 * unit + 7 / 8
        for (unsigned u = 0, first = 1; 7 + 9 * u + 8 < r->nkey; u++) {
            uintptr_t g = r->key[7 + 9 * u + 7] | (uintptr_t) r->key[7 + 9 * u + 8] << 32;
            if (!g) continue;
            fprintf(f, "%s\"%u\": ", first ? "" : ", ", 7 + 9 * u + 7);
            rec_sym(f, g);
            first = 0;
        }
        fprintf(f, "}, \"segs\": [");
        for (unsigned i = 0; i < r->nseg; i++) {
            const struct rec_seg *rs = r->seg[i].rec;
            if (!rs) continue;
            fprintf(f, "%s{\"pos\": %u, \"code\": %lu, \"words\": [", i ? ", " : "", r->seg[i].pos,
                    (unsigned long) r->seg[i].code);
            for (unsigned j = 0; j < rs->nwords; j++)
                fprintf(f, "%s%u", j ? ", " : "", rs->words[j]);
            fprintf(f, "], \"rel\": [");
            rec_rels(f, rs);
            fprintf(f, "], \"links\": [");
            for (int slot = 0, first = 1; slot < 2; slot++) {
                if (rs->link_at[slot] < 0) continue;
                uint32_t *site = (uint32_t *) (r->seg[i].code + 4 * (unsigned) rs->link_at[slot]);
                uint64_t lit = __atomic_load_n((uint64_t *) (site + 1), __ATOMIC_ACQUIRE);
                long tt = -1, ts = 0, tw = 0;
                if (lit != LINK_UNSET) {
                    uintptr_t target = (uintptr_t) site + lit;
                    size_t lo = 0, hi = nw;
                    while (lo < hi) {
                        size_t mid = (lo + hi) / 2;
                        if (w[mid].lo <= target) lo = mid + 1; else hi = mid;
                    }
                    if (lo && target < w[lo - 1].hi) {
                        tt = w[lo - 1].t;
                        ts = w[lo - 1].seg;
                        tw = (long) (target - w[lo - 1].lo) / 4;
                    }
                }
                fprintf(f, "%s[%d, %d, %ld, %ld, %ld]", first ? "" : ", ", slot, rs->link_at[slot], tt, ts, tw);
                first = 0;
            }
            fprintf(f, "], \"loop\": ");
            if (rs->loop) {
                fprintf(f, "[%d, %d, [", rs->loop_head, rs->body_end);
                for (unsigned j = 0; j < rs->npromo; j++) fprintf(f, "%s%d", j ? ", " : "", rs->promo_g[j]);
                fprintf(f, "], [");
                for (unsigned j = 0; j < rs->npromo; j++) fprintf(f, "%s%d", j ? ", " : "", rs->donor_g[j]);
                fprintf(f, "], [");
                for (unsigned j = 0; j < rs->npromo; j++) fprintf(f, "%s%d", j ? ", " : "", rs->promo_h[j]);
                fprintf(f, "]]");
            } else {
                fprintf(f, "null");
            }
            fprintf(f, "}");
        }
        fprintf(f, "]}\n");
    }
    pthread_mutex_unlock(&reg_lock);
    free(t);
    free(w);
    fclose(f);
}

static void cm_block(struct fiber_block *b) {
    pthread_mutex_lock(&cm_lock);
    uint64_t off;
    int mod = cm_locate(b->addr, &off, NULL);
    if (mod >= 0)
        cm_mods[mod].blocks++;
    pthread_mutex_unlock(&cm_lock);
}

static void cm_segment(const struct jit_units *U, unsigned first, unsigned end,
                       const uint8_t *code, unsigned words) {
    pthread_mutex_lock(&cm_lock);
    uint64_t off;
    int mod = cm_locate(U->u[first].pc, &off, NULL);
    if (mod >= 0) {
        cm_mods[mod].units += end - first;
        cm_mods[mod].segments++;
        cm_mods[mod].bytes += 4 * (uint64_t) words;
    }
    if (cm_nsegs == cm_capsegs) {
        size_t cap = cm_capsegs ? 2 * cm_capsegs : 65536;
        struct cm_segment *n = realloc(cm_segs, cap * sizeof(*n));
        if (!n) {
            pthread_mutex_unlock(&cm_lock);
            return;
        }
        cm_segs = n;
        cm_capsegs = cap;
    }
    cm_segs[cm_nsegs++] = (struct cm_segment) {
        (uint64_t) (uintptr_t) code, off, U->u[first].pc, words, end - first, U->u[first].w[0], mod};
    pthread_mutex_unlock(&cm_lock);
}

static void cm_write(const char *path) {
    FILE *f = fopen(path, "w");
    if (!f)
        return;
    pthread_mutex_lock(&cm_lock);
    for (unsigned i = 0; i < cm_nmods; i++)
        fprintf(f, "M %u %llu %llu %llu %llu %s\n", i, (unsigned long long) cm_mods[i].blocks,
                (unsigned long long) cm_mods[i].units, (unsigned long long) cm_mods[i].segments,
                (unsigned long long) cm_mods[i].bytes, cm_mods[i].path);
    for (size_t i = 0; i < cm_nsegs; i++)
        fprintf(f, "S %llx %u %d %llx %llx %u %08x\n", (unsigned long long) cm_segs[i].code, cm_segs[i].words,
                cm_segs[i].mod, (unsigned long long) cm_segs[i].off, (unsigned long long) cm_segs[i].pc,
                cm_segs[i].units, cm_segs[i].insn);
    pthread_mutex_unlock(&cm_lock);
    fclose(f);
}

// ================================================================ entry

int jit_control(const char *cmd, size_t len) {
    while (len && (cmd[len - 1] == '\n' || cmd[len - 1] == ' '))
        len--;
    if (len == 2 && !memcmp(cmd, "on", 2)) {
        aot_off = false;
        return 0;
    }
    if (len == 3 && !memcmp(cmd, "off", 3)) {
        aot_off = true;
        return 0;
    }
    if (len == 6 && !memcmp(cmd, "region", 6))
        return jit_region_now(false) ? 0 : -2;
    // Both settings apply to new blocks. A running countdown is unchanged.
    bool rehot = len > 6 && !memcmp(cmd, "rehot ", 6);
    if (!rehot && (len <= 4 || memcmp(cmd, "hot ", 4)))
        return -1;
    size_t prefix = rehot ? 6 : 4;
    char digits[16];
    if (len - prefix >= sizeof(digits))
        return -1;
    memcpy(digits, cmd + prefix, len - prefix);
    digits[len - prefix] = '\0';
    char *end;
    unsigned long runs = strtoul(digits, &end, 10);
    if (end != digits + (len - prefix) || runs > UINT32_MAX)
        return -1;
    pthread_mutex_lock(&reg_lock);
    atomic_store(rehot ? &jit_rehot_runs : &jit_hot_runs, (uint32_t) runs);
    if (!runs) {
        free(evicted);
        evicted = NULL;
    }
    pthread_mutex_unlock(&reg_lock);
    return 0;
}

// /proc/ish/jit: what runs and whether the AOT images are being used.
size_t jit_describe(char *buf, size_t size) {
    size_t n = 0;
#define OUT(...) do { if (n < size) n += (size_t) snprintf(buf + n, size - n, __VA_ARGS__); } while (0)
    bool on = flag(&jit_on), images_only = flag(&aot_only);
    const char *mode = !on ? "off (gadgets only)" :
                       images_only ? "AOT images only (no executable memory)" :
                       pic_on ? "JIT, position-independent" : "JIT";
    OUT("mode: %s\n", mode);
    if (on && !images_only)
        OUT("code region: %.1f of %zu MB used%s, in arena %u of %u (%zu MB each, its own stubs at its start), "
            "arenas evicted %llu (the oldest as the one in use nears its end: its blocks translated again once "
            "hot), flushed %llu times (when full: every block translated again once hot); %s\n",
            region_taken() / 1048576.0, region_size >> 20,
            region_full ? (flushing ? " (full: being flushed)" : " (full: a flush asked for)") : "",
            arena_now(), n_arenas, arena_size >> 20, (unsigned long long) st_evictions,
            (unsigned long long) st_flushes, region_how);
    else if (region == NULL && region_how[0] != '\0')
        OUT("code region: none: %s\n", region_how);
    if (on && !images_only)
        OUT("native segments emitted: %llu, code bytes including stubs: %llu\n",
            (unsigned long long) st_segments, (unsigned long long) st_bytes);
    if (on && !images_only && st_evictions) {
        OUT("arena eviction time (including grace periods): %.1f ms total, %.1f ms longest\n",
            jit_ticks_ms(eviction.total), jit_ticks_ms(eviction.longest));
        OUT("arena grace periods: %.3f ms total, %.3f ms longest\n",
            jit_ticks_ms(grace_wait.total), jit_ticks_ms(grace_wait.longest));
        OUT("arena reclaim (excluding grace periods): %.3f ms total, %.3f ms longest\n",
            jit_ticks_ms(reclaim.total), jit_ticks_ms(reclaim.longest));
        OUT("arena registry cleanup: %.3f ms total, %.3f ms longest, %llu buckets, %llu entries removed, %llu links reset\n",
            jit_ticks_ms(registry.total), jit_ticks_ms(registry.longest),
            (unsigned long long) st_evict_buckets, (unsigned long long) st_evict_entries,
            (unsigned long long) st_evict_links);
    }
    if (on && !images_only)
        OUT("translation indices: a module's %u all taken at %llu translations (the oldest arena but the one in "
            "use evicted then, its translations' indices free; none: the block runs as gadgets)\n", CTX_MAX,
            (unsigned long long) st_idx_out);
    OUT("AOT: %s (echo on|off > /proc/ish/jit; affects blocks compiled afterwards, i.e. new processes)\n",
        aot_off ? "off" : "on");
    OUT("blocks translated or looked up: %llu, AOT installs: %llu (moved: %llu, with pc-relative immediates "
        "fixed: %llu, slot taken elsewhere: %llu), reused: %llu\n", (unsigned long long) st_blocks,
        (unsigned long long) st_aot, (unsigned long long) st_aot_moved, (unsigned long long) st_aot_fixed,
        (unsigned long long) st_aot_busy, (unsigned long long) st_shared);
    // what the meters' JIT gauge is the share of, lately (jit_block_counts)
    uint64_t blocks, native;
    jit_block_counts(&blocks, &native);
    OUT("blocks decided: %llu, with native code (an image's, translated or reused) %llu, %.1f%%; the rest gadgets\n",
        (unsigned long long) blocks, (unsigned long long) native,
        blocks ? 100.0 * (double) native / (double) blocks : 0.0);
    uint64_t later = st_later, hot_done = st_hot;
    OUT("hot translation: after %u runs as gadgets (echo hot <runs> > /proc/ish/jit; 0: as compiled), "
        "for blocks compiled afterwards: %llu left till hot, %llu of them hot and translated "
        "(%llu with native code), %llu never hot yet\n", jit_hot_runs, (unsigned long long) later,
        (unsigned long long) hot_done, (unsigned long long) st_hot_native,
        (unsigned long long) (later > hot_done ? later - hot_done : 0));
    if (on && pic_on && !images_only && !rec_file && jit_hot_runs) {
        uint32_t rehot = jit_rehot_runs;
        if (rehot)
            OUT("after eviction: %u runs, %llu matches, %llu with native code\n",
                rehot, (unsigned long long) st_reheat, (unsigned long long) st_reheat_native);
        else
            OUT("after eviction: same threshold (echo rehot <runs> > /proc/ish/jit; 0: disable tracking)\n");
    }
    OUT("hot decodes reused: %llu\n", (unsigned long long) st_hot_reused);
    OUT("other versions: %s (ISH_AOT_FAMILY=0 turns off)\n", aot_family ? "images serve their family" : "off");
    OUT("image lookups: %.1f ms (%llu answered from the memo; %llu searches of other versions: %.1f ms)\n",
        jit_ticks_ms(st_find_ticks), (unsigned long long) st_memo_hits,
        (unsigned long long) st_search_n, jit_ticks_ms(st_search_ticks));
    OUT("host faults in native code: %llu went on at the access's TLB-miss exit, %llu elsewhere (process killed)\n",
        (unsigned long long) st_fault_resumed, (unsigned long long) st_fault_unknown);
    OUT("TLB checks of the last access's entry (an access through the same register), translated: %llu\n",
        (unsigned long long) st_tlb_reused);
    OUT("TLB checks of the last stack access's entry (an access through sp, from another segment), translated: %llu\n",
        (unsigned long long) st_tlb_sp);
    OUT("calls by a host bl, translated: %llu; rets by a host ret, translated: %llu%s\n",
        (unsigned long long) st_ss_calls, (unsigned long long) st_ss_rets, ss_off ? " (ISH_JIT_SS=0: off)" : "");
    OUT("images: %u in use, %u rejected (abi %08x)\n", aot_nimages, aot_nrejected, jit_abi());
    for (unsigned i = 0; i < aot_nimages; i++)
        OUT("  ok        %s (%u translations, family %s)\n", aot_images[i]->path, aot_images[i]->ntrans,
            aot_images[i]->family ? aot_images[i]->family : "-");
    for (unsigned i = 0; i < aot_nrejected; i++)
        OUT("  rejected  %s (made by an ish with other conventions or layouts)\n", aot_rejected[i]->path);
    // Modules that have an image: hits tell whether the module file is the
    // one the image was recorded from (no hits at all: a different version).
    pthread_mutex_lock(&reg_lock);
    OUT("AOT blocks restored across execs: %llu, template bytes: %zu\n", (unsigned long long) st_template_reused, template_bytes);
    OUT("modules with an image (blocks / AOT hits / of which moved):\n");
    for (unsigned m = 0; m < mod_next_cap; m++) {
        if (!mod_aot[m])
            continue;
        pthread_mutex_lock(&cm_lock);
        const char *path = (unsigned) m < cm_nmods ? cm_mods[m].path : mod_aot[m]->path;
        pthread_mutex_unlock(&cm_lock);
        OUT("  %-40s %8llu / %-8llu / %-8llu %s\n", path, (unsigned long long) mod_blocks[m],
            (unsigned long long) mod_hits[m], (unsigned long long) mod_moved[m],
            mod_hits[m] ? "" : mod_blocks[m] ? "<- no match: module file differs from the recorded one" : "");
    }
    for (unsigned i = 0; i < aot_nimages; i++) {
        bool seen = false;
        for (unsigned m = 0; m < mod_next_cap && !seen; m++)
            seen = mod_aot_known[m] && ((mod_same[m] | mod_family[m]) >> i & 1);
        if (!seen)
            OUT("  %-40s not loaded by any process yet\n", aot_images[i]->path);
    }
    // Where the other blocks are, for picking the next images to record: the
    // modules without an image with the most. [anon] is code the guest wrote
    // at run time (JIT compilers': HotSpot's interpreter and compiled
    // methods, V8's), which no image can serve. Blocks count compilations,
    // not time: code a JIT compiler rewrites is compiled again.
    if (pic_on) {
        uint64_t total = 0;
        for (unsigned m = 0; m < mod_next_cap; m++)
            total += mod_blocks[m];
        OUT("modules without an image, most blocks first (blocks, %% of the %llu in modules):\n",
            (unsigned long long) total);
        uint64_t prev = UINT64_MAX;
        unsigned prev_m = 0, shown = 0, rest = 0;
        uint64_t rest_blocks = 0;
        for (unsigned m = 0; m < mod_next_cap; m++)
            if (!mod_aot[m] && mod_blocks[m])
                rest++, rest_blocks += mod_blocks[m];
        // the 15 with the most, in order: each round the most below the last one shown
        // (ties in index order)
        for (; shown < 15 && shown < rest; shown++) {
            unsigned best = UINT_MAX;
            for (unsigned m = 0; m < mod_next_cap; m++) {
                if (mod_aot[m] || !mod_blocks[m])
                    continue;
                bool below = mod_blocks[m] < prev || (mod_blocks[m] == prev && m > prev_m);
                if (below && (best == UINT_MAX || mod_blocks[m] > mod_blocks[best]))
                    best = m;
            }
            prev = mod_blocks[best], prev_m = best;
            rest_blocks -= mod_blocks[best];
            pthread_mutex_lock(&cm_lock);
            const char *path = best < cm_nmods ? cm_mods[best].path : "?";
            OUT("  %-40s %8llu  %4.1f%%%s\n", path, (unsigned long long) mod_blocks[best],
                100.0 * (double) mod_blocks[best] / (double) total,
                strcmp(path, "[anon]") == 0 ? "  (written at run time: no image can serve it)" : "");
            pthread_mutex_unlock(&cm_lock);
        }
        if (rest > shown)
            OUT("  %u more modules                         %8llu  %4.1f%%\n", rest - shown,
                (unsigned long long) rest_blocks, 100.0 * (double) rest_blocks / (double) total);
    }
    pthread_mutex_unlock(&reg_lock);
#undef OUT
    return n < size ? n : size;
}

void jit_report(void) {
    // ISH_JIT_DUMP=<file>: [u64 region base][u64 bytes][code], for attributing
    // host PC samples to generated code.
    if (!flag(&jit_on))
        return;
    const char *dump = getenv("ISH_JIT_DUMP");
    if (dump) {
        FILE *f = fopen(dump, "wb");
        if (f) {
            uint64_t base = (uint64_t) (uintptr_t) region, used = region_used;
            fwrite(&base, 8, 1, f);
            fwrite(&used, 8, 1, f);
            fwrite(region, 1, used, f);
            fclose(f);
        }
    }
    const char *map = getenv("ISH_JIT_MAP");
    if (map && cm_on)
        cm_write(map);
    if (rec_file) {
        rec_write(rec_file);
        if (region_full)
            fprintf(stderr, "❌ JIT: the %zu MB code region filled up: %s misses what ran after that\n",
                    region_size >> 20, rec_file);
    }
    if (!getenv("ISH_JIT_STATS"))
        return;
    fprintf(stderr,
            "🛠  JIT(%s): blocks %llu, segments %llu, units %llu, code %llu KB, compile %.1f ms | "
            "block ends %llu (not translated %llu), direct links %llu, loop blocks %llu | "
            "unsupported insns %llu, out of regs %llu | TLB checks of the last entry %llu, of sp's %llu | shared %llu, "
            "AOT %llu (%u images)\n",
            dual_map ? (pic_on ? "dual-map, PIC" : "dual-map") : (pic_on ? "MAP_JIT, PIC" : "MAP_JIT"),
            (unsigned long long) st_blocks, (unsigned long long) st_segments, (unsigned long long) st_units,
            (unsigned long long) st_bytes / 1024, jit_ticks_ms(st_ticks), (unsigned long long) st_block_ends,
            (unsigned long long) st_block_end_fail, (unsigned long long) st_links, (unsigned long long) st_loops,
            (unsigned long long) st_unsupported_insns, (unsigned long long) st_fail_regs,
            (unsigned long long) st_tlb_reused, (unsigned long long) st_tlb_sp,
            (unsigned long long) st_shared, (unsigned long long) st_aot, aot_nimages);
}

static pthread_once_t init_once = PTHREAD_ONCE_INIT;

// Whether the options are set (jit_init() got past ISH_JIT=0): a code region
// may come after the start only then
static bool jit_configured;

// An MB count from the environment, from 1 to max; 0 (said) if it is none
static unsigned env_mb(const char *name, unsigned max) {
    const char *v = getenv(name);
    if (v == NULL)
        return 0;
    char *end;
    unsigned long mb = strtoul(v, &end, 10);
    if (*v != '\0' && *end == '\0' && mb >= 1 && mb <= max)
        return (unsigned) mb;
    fprintf(stderr, "⚠️  JIT: %s=%s is no size from 1 to %u MB\n", name, v, max);
    return 0;
}

// The region's size, and its arenas', as it is about to be made: from
// ISH_JIT_REGION_MB, else jit_set_region_mb()'s (the app's setting), else
// REGION_MB_DEFAULT. Keep the requested capacity with at most 64 arenas.
// A recording keeps the full 128 MiB reach of a single set of stubs.
static void region_config(void) {
    unsigned mb = env_mb("ISH_JIT_REGION_MB", REGION_MB_MAX);
    if (mb == 0)
        mb = __atomic_load_n(&region_mb_wanted, __ATOMIC_RELAXED);
    if (mb > REGION_MB_MAX) {
        fprintf(stderr, "⚠️  JIT: a code region of %u MB asked for, more than %u MB\n", mb, REGION_MB_MAX);
        mb = 0;
    }
    if (mb == 0)
        mb = REGION_MB_DEFAULT;
    unsigned amb = env_mb("ISH_JIT_ARENA_MB", ARENA_MB_MAX);
    if (amb == 0) {
        amb = getenv("ISH_JIT_RECORD") ? ARENA_MB_MAX : ARENA_MB_DEFAULT;
        while (mb > JIT_MAX_ARENAS * amb)
            amb *= 2;
    }
    region_size = (size_t) mb << 20;
    arena_size = (size_t) amb << 20;
    if (getenv("ISH_JIT_RECORD") != NULL && region_size > arena_size)
        region_size = arena_size;
    if (region_size > (size_t) JIT_MAX_ARENAS * arena_size) {
        fprintf(stderr, "⚠️  JIT: a %u MB region is more than %u arenas of %u MB: %u MB\n", mb, JIT_MAX_ARENAS, amb,
                JIT_MAX_ARENAS * amb);
        region_size = (size_t) JIT_MAX_ARENAS * arena_size;
    }
    n_arenas = (unsigned) ((region_size + arena_size - 1) / arena_size);
}

// The stubs of every arena, each at its start, and region_used after the
// first's: the same code at each base (place_arena_base()), they take the
// same room in each, arena_floor.
static void make_arena_stubs(void) {
    bool outlined = pic_on && n_pinned && !env_off("ISH_JIT_STUBS");
    size_t floor = 0;
    for (unsigned k = 0; k < n_arenas; k++) {
        stub_arena = (int) k;
        stub_used = 0;
        make_exit_stub(k);
        if (outlined)
            make_stubs(k);
        if (stub_used > floor)
            floor = stub_used;
    }
    stub_arena = -1;
    arena_floor = floor;
    region_floor = floor;
    atomic_store(&region_used, floor);
    atomic_store(&arena_held[0], true);
}

void jit_set_region_mb(unsigned mb) {
    __atomic_store_n(&region_mb_wanted, mb, __ATOMIC_RELAXED);
}

static unsigned host_simd_features(void) {
    unsigned features = 0;
#ifdef __APPLE__
    static const struct {
        const char *key;
        unsigned bit;
    } probes[] = {
        {"hw.optional.arm.FEAT_DotProd", SIMD_DOTPROD},
        {"hw.optional.arm.FEAT_I8MM", SIMD_I8MM},
        {"hw.optional.arm.FEAT_RDM", SIMD_RDM},
        {"hw.optional.arm.FEAT_FRINTTS", SIMD_FRINTTS},
        {"hw.optional.arm.FEAT_JSCVT", SIMD_JSCVT},
        {"hw.optional.arm.FEAT_FCMA", SIMD_FCMA},
        {"hw.optional.arm.FEAT_FHM", SIMD_FHM},
    };
    for (unsigned i = 0; i < sizeof(probes) / sizeof(probes[0]); i++) {
        int enabled;
        size_t size = sizeof(enabled);
        if (sysctlbyname(probes[i].key, &enabled, &size, NULL, 0) == 0 && enabled)
            features |= probes[i].bit;
    }
#else
#ifdef HWCAP_ASIMDDP
    if (getauxval(AT_HWCAP) & HWCAP_ASIMDDP) features |= SIMD_DOTPROD;
#endif
#ifdef HWCAP_ASIMDRDM
    if (getauxval(AT_HWCAP) & HWCAP_ASIMDRDM) features |= SIMD_RDM;
#endif
#ifdef HWCAP_ASIMDFHM
    if (getauxval(AT_HWCAP) & HWCAP_ASIMDFHM) features |= SIMD_FHM;
#endif
#ifdef HWCAP_FCMA
    if (getauxval(AT_HWCAP) & HWCAP_FCMA) features |= SIMD_FCMA;
#endif
#ifdef HWCAP_JSCVT
    if (getauxval(AT_HWCAP) & HWCAP_JSCVT) features |= SIMD_JSCVT;
#endif
#ifdef HWCAP2_FRINT
    if (getauxval(AT_HWCAP2) & HWCAP2_FRINT) features |= SIMD_FRINTTS;
#endif
#ifdef HWCAP2_I8MM
    if (getauxval(AT_HWCAP2) & HWCAP2_I8MM) features |= SIMD_I8MM;
#endif
#endif
    return features;
}

static void jit_init(void) {
    if (env_off("ISH_JIT"))
        return;
    // Without a code region (-Djit_emit=false, or no executable memory at
    // run time) only AOT images run: PIC conventions, nothing translated,
    // until one comes (jit_region_now()). ISH_JIT_REGION_LATE=1 maps none
    // here, as iOS without a debugger has none: to try that on Linux and macOS.
    bool have_region = false;
    bool dual = !TARGET_OS_OSX || getenv("ISH_JIT_DUALMAP") != NULL;
    region_config();
#ifndef ISH_JIT_NO_EMIT
    const char *late = getenv("ISH_JIT_REGION_LATE");
    if (late && late[0] == '1')
        region_none("none mapped at the start (ISH_JIT_REGION_LATE=1)");
    else
        have_region = dual ? map_dual(REGION_AS_AT_START) : map_jit();
#else
    (void) dual;
    region_none("this build maps none (-Djit_emit=false)");
#endif
    bool have_images = aot_nregistered > 0;
    link_off = env_off("ISH_JIT_LINK");
    loop_off = env_off("ISH_JIT_LOOP");
    ss_off = env_off("ISH_JIT_SS");
    simd_on = !env_off("ISH_JIT_SIMD");
    simd_features = host_simd_features();
    pin_on = !env_off("ISH_JIT_PIN");
    // AOT images are PIC code, so PIC is the default once one is linked in.
    const char *pic = getenv("ISH_JIT_PIC");
    pic_on = pic ? pic[0] == '1' : have_images;
    if (!have_region)
        pic_on = true;
    pin_init(pin_on);
    cm_on = getenv("ISH_JIT_MAP") != NULL;
    rec_file = pic_on && have_region ? getenv("ISH_JIT_RECORD") : NULL;
    jit_hot_runs = env_runs("ISH_JIT_HOT", jit_hot_runs);
    // Under code pressure, require sustained reuse before spending another
    // slot. See benchmark/jit-thresholds for the Codex eviction sweep.
    jit_rehot_runs = env_runs("ISH_JIT_REHOT", 64);
    rec_mod = getenv("ISH_JIT_RECORD_MOD") ? getenv("ISH_JIT_RECORD_MOD") : "ld-musl";
    const char *part = getenv("ISH_JIT_RECORD_PART");
    if (rec_file && part) {
        int index, count;
        char extra;
        if (sscanf(part, "%d/%d%c", &index, &count, &extra) != 2 || index < 0 || index >= count) {
            fprintf(stderr, "❌ JIT: invalid ISH_JIT_RECORD_PART=%s (expected index/count, starting at 0)\n", part);
            exit(EXIT_FAILURE);
        }
        rec_part = (unsigned) index;
        rec_parts = (unsigned) count;
    }
    if (have_region) {
        make_arena_stubs();
        jit_exec_ready();
    }
    if (pic_on)
        aot_init();
    const char *fam = getenv("ISH_AOT_FAMILY");
    aot_family = !(fam && fam[0] == '0');
    const char *ao = getenv("ISH_JIT_AOT_ONLY");
    aot_only_forced = ao && ao[0] == '1';
    aot_only = pic_on && (!have_region || aot_only_forced);
    jit_configured = true;
    if (!have_region && !have_images) {
        fprintf(stderr, "⚠️  JIT: no code region and no AOT images, running gadgets only\n");
        return;
    }
    if (aot_only && !aot_nimages)
        return;
    jit_on = true;
}

// The code region, for a JIT that started without one (iOS: no debugger
// then): from the debugger that has iSH now (JIT26; the caller knows it
// answers, as StikJIT's does where TXM is), or mapped here (iOS: a debugger
// has had iSH, where there is no TXM). Blocks compiled from then on are
// translated; those before stay as they were. False, and /proc/ish/jit says
// why, if there is none.
static pthread_mutex_t region_lock = PTHREAD_MUTEX_INITIALIZER;

bool jit_region_now(bool from_debugger) {
    pthread_once(&init_once, jit_init);
    pthread_mutex_lock(&region_lock);
    bool translating = false;
    if (!jit_configured) {
        region_none("the JIT is off (ISH_JIT=0)");
    } else if (region != NULL) {
        translating = !aot_only;
    } else if (aot_only_forced) {
        region_none("AOT images only (ISH_JIT_AOT_ONLY=1)");
    } else {
#ifndef ISH_JIT_NO_EMIT
        bool dual = !TARGET_OS_OSX || getenv("ISH_JIT_DUALMAP") != NULL;
        enum region_from from = from_debugger ? REGION_FROM_DEBUGGER : REGION_MAPPED_HERE;
        region_config();   // the app's setting as it is now
        if (dual ? map_dual(from) : !from_debugger && map_jit()) {
            make_arena_stubs();
            jit_exec_ready();
            // The region and its stubs first: a thread that reads either flag
            // set finds them
            __atomic_store_n(&aot_only, false, __ATOMIC_RELEASE);
            __atomic_store_n(&jit_on, true, __ATOMIC_RELEASE);
            fprintf(stderr, "🛠  JIT: code region now: %s\n", region_how);
            translating = true;
        } else if (!dual && from_debugger) {
            region_none("only iOS asks a debugger for the code region");
        }
#else
        (void) from_debugger;
        region_none("this build maps none (-Djit_emit=false)");
#endif
    }
    pthread_mutex_unlock(&region_lock);
    return translating;
}

bool jit_translates_with_room(void) {
    pthread_once(&init_once, jit_init);
    return flag(&jit_on) && !flag(&aot_only) && !atomic_load(&region_full);
}

bool jit_aot_serves(const char *path) {
    pthread_once(&init_once, jit_init);
    if (!flag(&jit_on))
        return false;
    for (unsigned i = 0; i < aot_nimages; i++)
        if (strcmp(aot_images[i]->path, path) == 0)
            return true;
    return false;
}

// A bounded window of short, contiguous decodes, not an allocation per
// cold block. Only the guest words and unit boundaries need to survive.
enum { HOT_SLOTS = 256, HOT_WORDS = 12 };
struct hot_decode {
    uintptr_t block;
    unsigned generation;
    uint16_t paired;
    uint8_t count, words;
    uint8_t end[HOT_WORDS];
    uint32_t code[HOT_WORDS];
};

// Per-thread scratch: the units of the block being compiled and the emitter.
struct jit_scratch {
    struct jit_units units;
    struct em em;
    uint32_t key[REG_KEY_MAX];
    struct hot_decode hot[HOT_SLOTS];
};
static pthread_key_t scratch_key;
static pthread_once_t scratch_once = PTHREAD_ONCE_INIT;
static __thread struct jit_scratch *scratch;

static void scratch_key_init(void) {
    pthread_key_create(&scratch_key, free);
}

static struct jit_scratch *get_scratch(void) {
    if (scratch)
        return scratch;
    pthread_once(&scratch_once, scratch_key_init);
    scratch = malloc(sizeof(*scratch));
    if (scratch) {
        memset(scratch->hot, 0, sizeof(scratch->hot));
        pthread_setspecific(scratch_key, scratch);
    }
    return scratch;
}

struct jit_units *jit_units_begin(struct tlb *tlb) {
    pthread_once(&init_once, jit_init);
    if (!flag(&jit_on))
        return NULL;
    struct jit_scratch *s = get_scratch();
    if (!s)
        return NULL;
    // All steps of this block use the same TLB, including hot recompiles.
    cm_tlb = tlb;
    s->units.n = 0;
    return &s->units;
}

static struct hot_decode *hot_slot(addr_t pc) {
    return &scratch->hot[((pc >> 2) ^ (pc >> 10)) % HOT_SLOTS];
}

static void remember_hot_decode(const struct gen_state *s, const struct jit_units *U) {
    const struct fiber_block *b = s->block;
    size_t bytes = s->ip - b->addr;
    struct hot_decode *d = hot_slot(b->addr);
    d->block = 0;
    if (!pic_on || cm_on || g_trace_highbits || s->b_follow_depth || !U->n || !bytes ||
            bytes > sizeof(d->code) || PGOFFSET(b->addr) + bytes > PAGE_SIZE ||
            b->used > UINT8_MAX || !U->u[U->n - 1].last)
        return;
    unsigned n = 0, paired = 0;
    for (unsigned i = 0; i < U->n; i++) {
        const struct jit_unit *u = &U->u[i];
        if (!u->n || u->pc != b->addr + 4 * n || n + u->n > HOT_WORDS)
            return;
        d->end[i] = (uint8_t) u->end;
        d->code[n++] = u->w[0];
        if (u->n == 2) {
            paired |= 1u << i;
            d->code[n++] = u->w[1];
        }
    }
    if (4 * n != bytes || arm64_classify_insn(d->code[n - 1]) != INSN_BRANCH)
        return;
    d->generation = cm_tlb->mmu->asbestos->free_gen;
    d->count = (uint8_t) U->n;
    d->words = (uint8_t) n;
    d->paired = (uint16_t) paired;
    d->block = (uintptr_t) b;
}

// Under asbestos->lock, as for the original compile. free_gen excludes
// recycled blocks. Never reuse units across a change to the guest code.
struct jit_units *jit_reuse_hot_units(const struct fiber_block *b, struct tlb *tlb) {
    if (!scratch || cm_on || g_trace_highbits)
        return NULL;
    struct hot_decode *d = hot_slot(b->addr);
    if (d->block != (uintptr_t) b || d->generation != tlb->mmu->asbestos->free_gen ||
            b->end_addr - b->addr + 1 != d->words * 4u || b->used != d->end[d->count - 1])
        return NULL;
    struct mem *mem = container_of(tlb->mmu, struct mem, mmu);
    if (!template_code_page(mem_pt(mem, PAGE(b->addr))))
        return NULL;
    const void *bytes = __tlb_read_ptr(tlb, b->addr);
    if (!bytes || memcmp(bytes, d->code, d->words * 4u))
        return NULL;
    struct jit_units *U = jit_units_begin(tlb);
    if (!U)
        return NULL;
    U->n = d->count;
    unsigned n = 0;
    for (unsigned i = 0; i < U->n; i++) {
        struct jit_unit *u = &U->u[i];
        u->start = i ? d->end[i - 1] : 0;
        u->end = d->end[i];
        u->pc = b->addr + 4 * n;
        u->n = 1 + ((d->paired >> i) & 1);
        u->follow = false;
        u->last = i + 1 == U->n;
        u->w[0] = d->code[n++];
        u->w[1] = u->n == 2 ? d->code[n++] : 0;
    }
    atomic_fetch_add_explicit(&st_hot_reused, 1, memory_order_relaxed);
    return U;
}

void jit_block_init(struct fiber_block *b) {
    b->native_link[0] = b->native_link[1] = NULL;
    b->native_loop = NULL;
    b->native_entry = 0;
    b->jit_ctx = NULL;
    b->jit_idx = 0;
    b->jit_registered = false;
    b->jit_arenas = 0;
    b->jit_reheat = false;
    b->jit_remaining = jit_hot_runs;
    b->jit_first = 0;
}

// A block decided (native code or gadgets for good), for the meters' share:
// st_native_blocks after st_decided, so a reading of both never has more native
// than decided. By what jit_translate says, not native_entry, which is the
// first unit's native code only, with pinned registers: counted by it, a block
// whose native code began further in was not, and the share fell as low as 0.
static void count_decided(enum jit_outcome outcome) {
    atomic_fetch_add_explicit(&st_decided, 1, memory_order_release);
    if (outcome == JIT_NATIVE)
        atomic_fetch_add_explicit(&st_native_blocks, 1, memory_order_release);
}

enum jit_outcome jit_block(const struct gen_state *decoded, struct jit_units *U) {
    struct fiber_block *b = decoded->block;
    if (!U || U->n > JIT_MAX_UNITS)
        return JIT_GADGETS;
    uint64_t t0 = jit_ticks();
    if (cm_on)
        cm_block(b);
    enum jit_outcome outcome = jit_translate(b, U, &scratch->em, scratch->key, decoded);
    atomic_fetch_add_explicit(&st_ticks, jit_ticks() - t0, memory_order_relaxed);
    atomic_fetch_add_explicit(&st_blocks, 1, memory_order_relaxed);
    if (outcome == JIT_LATER) {
        remember_hot_decode(decoded, U);
        atomic_fetch_add_explicit(&st_later, 1, memory_order_relaxed);
    } else
        count_decided(outcome);
    return outcome;
}

bool jit_block_hot(struct fiber_block *b, struct jit_units *U) {
    if (!U || U->n > JIT_MAX_UNITS)
        return false;
    uint64_t t0 = jit_ticks();
    enum jit_outcome outcome = jit_translate(b, U, &scratch->em, scratch->key, NULL);
    atomic_fetch_add_explicit(&st_ticks, jit_ticks() - t0, memory_order_relaxed);
    atomic_fetch_add_explicit(&st_hot, 1, memory_order_relaxed);
    if (outcome == JIT_NATIVE) {
        atomic_fetch_add_explicit(&st_hot_native, 1, memory_order_relaxed);
        if (b->jit_reheat)
            atomic_fetch_add_explicit(&st_reheat_native, 1, memory_order_relaxed);
    }
    count_decided(outcome);
    return outcome == JIT_NATIVE;
}

void jit_block_counts(uint64_t *blocks, uint64_t *native) {
    *native = atomic_load_explicit(&st_native_blocks, memory_order_acquire);
    *blocks = atomic_load_explicit(&st_decided, memory_order_acquire);
}

bool jit_region_is_full(void) {
    return atomic_load(&region_full);
}

bool jit_paused(void) {
    return atomic_load_explicit(&flushing, memory_order_relaxed);
}

bool jit_flush_wanted(void) {
    return atomic_load_explicit(&flush_wanted, memory_order_relaxed) ||
           atomic_load_explicit(&evict_wanted, memory_order_relaxed) >= 0;
}

int jit_flush_claim(void) {
    // One flush or eviction at a time. A translation begun before the claim
    // finds the region full till it ends, and asks for a flush again: claimed
    // by another thread then, a second flush took the region from its start
    // as the first let translations go on, and gave code that was running, or
    // was to be linked to, to other code.
    bool busy = false;
    if (!atomic_compare_exchange_strong(&flushing, &busy, true))
        return JIT_FLUSH_NONE;
    bool wanted = true;
    if (atomic_compare_exchange_strong(&flush_wanted, &wanted, false))
        return JIT_FLUSH_ALL;
    // evict_wanted stays till the end: region_alloc() asks for no other
    int k = atomic_load(&evict_wanted);
    if (k >= 0) {
        eviction_started = jit_ticks();
        return k;
    }
    atomic_store(&flushing, false);
    return JIT_FLUSH_NONE;
}

struct eviction_counts { unsigned buckets, entries, links; };

// A bucket can have collisions, or the source may already have been
// evicted. Always check the current entry and branch literal before patching.
static void evict_registry_bucket(unsigned bucket, unsigned k, bool may_link, uintptr_t lo, uintptr_t hi,
                                  struct eviction_counts *counts) {
    counts->buckets++;
    struct reg_entry **p = &reg_table[bucket];
    while (*p != NULL) {
        struct reg_entry *r = *p;
        // A bucket collision normally needs no access to the separately
        // allocated segment list. Only a translation spanning arenas does.
        bool in = r->arena == k;
        if (r->arena == JIT_MAX_ARENAS)
            for (unsigned i = 0; i < r->nseg; i++)
                if (arena_of(r->seg[i].code) == k) {
                    in = true;
                    break;
                }
        if (in) {
            *p = r->next;
            counts->entries++;
            remember_eviction(r);
            idx_free(r->mod, r->idx);
            free(r->seg);
            free(r);
            continue;
        }
        for (int i = 0; may_link && i < 2; i++) {
            uint32_t *site = r->link[i];
            if (site == NULL)
                continue;
            uint64_t lit = __atomic_load_n((uint64_t *) (site + 1), __ATOMIC_ACQUIRE);
            uintptr_t target = (uintptr_t) site + (uintptr_t) (int64_t) lit;
            if (lit == LINK_UNSET || target < lo || target >= hi)
                continue;
            counts->links++;
            patch_insn(site, r->link_orig[i]);
            claim_u64((uint64_t *) (site + 1), lit, LINK_UNSET);
        }
        p = &r->next;
    }
}

// The translations in arena k leave the registry, their indices free for
// others (idx_free()); those that stay have their direct links into it
// undone, the branch back to the fall-through and the literal LINK_UNSET:
// the arena is other code's from now. No thread runs any of its code, or a
// block chained to one that did: asbestos_jit_flush() invalidated them
// (jit_arenas) and waited. A link site's own translation goes on running:
// its block's slot is unchained, so the branch is not taken as it is
// patched, and jit_chain_ok() claims it again from LINK_UNSET. reg_lock held.
static void evict_arena(unsigned k) {
    struct eviction_counts counts = {0};
    uintptr_t lo = (uintptr_t) region + (uintptr_t) k * arena_size, hi = (uintptr_t) region + arena_end(k);
    // This thread is between guest passes. On MAP_JIT keep it writable
    // across all the unlinks instead of toggling twice per link.
    jit_write_begin();
    for (unsigned word = 0; reg_table && word < REG_BUCKET_WORDS; word++) {
        uint64_t owners = arena_buckets[k][word];
        uint64_t links = atomic_exchange_explicit(&incoming[k][word], 0, memory_order_relaxed);
        uint64_t candidates = owners | links;
        arena_buckets[k][word] = 0;
        while (candidates) {
            unsigned bit = __builtin_ctzll(candidates);
            uint64_t mask = UINT64_C(1) << bit;
            candidates &= candidates - 1;
            evict_registry_bucket(word * 64 + bit, k, links & mask, lo, hi, &counts);
        }
    }
    jit_exec_ready();
    atomic_fetch_add_explicit(&st_evict_buckets, counts.buckets, memory_order_relaxed);
    atomic_fetch_add_explicit(&st_evict_entries, counts.entries, memory_order_relaxed);
    atomic_fetch_add_explicit(&st_evict_links, counts.links, memory_order_relaxed);
    // the loop blocks' ranges in it are other code's now: one of them would
    // give a fault there the wrong registers to sync (sync_pinned())
    pthread_mutex_lock(&loopmap_lock);
    unsigned kept = 0;
    for (unsigned i = 0; i < nloopmaps; i++)
        if (loopmaps[i].lo < lo || loopmaps[i].lo >= hi)
            loopmaps[kept++] = loopmaps[i];
    nloopmaps = kept;
    pthread_mutex_unlock(&loopmap_lock);
}

void jit_flush_end(int what, uint64_t grace) {
    pthread_mutex_lock(&reg_lock);
    // No table means the normal cold threshold, including under memory pressure.
    if (reg_table && !evicted && !rec_file && jit_hot_runs && jit_rehot_runs)
        evicted = calloc(REHEAT_SLOTS, sizeof(*evicted));
    if (what == JIT_FLUSH_ALL) {
        for (unsigned bucket = 0; reg_table != NULL && bucket < REG_BUCKETS; bucket++) {
            struct reg_entry *r = reg_table[bucket];
            while (r != NULL) {
                struct reg_entry *next = r->next;
                remember_eviction(r);
                free(r->seg);
                free(r);
                r = next;
            }
            reg_table[bucket] = NULL;
        }
        if (n_arenas > 1) {
            memset(arena_buckets, 0, n_arenas * sizeof(arena_buckets[0]));
            // No native links can be claimed until the full flush ends.
            memset(incoming, 0, n_arenas * sizeof(incoming[0]));
        }
        // a module's indices from 0 again: a slot an invalidated block still
        // holds is taken over (slot_set), and its jit_block_free leaves it be
        if (mod_next_idx != NULL)
            memset(mod_next_idx, 0, mod_next_cap * sizeof(*mod_next_idx));
        for (unsigned mod = 0; mod_free != NULL && mod < mod_next_cap; mod++)
            mod_free[mod].n = 0;
        // the loop blocks' ranges are other code's now: one of them would give a
        // fault there the wrong registers to sync (sync_pinned())
        pthread_mutex_lock(&loopmap_lock);
        nloopmaps = 0;
        pthread_mutex_unlock(&loopmap_lock);
        for (unsigned k = 1; k < n_arenas; k++)
            atomic_store(&arena_held[k], false);
        atomic_store(&region_used, region_floor);
        atomic_store(&region_full, false);
        atomic_fetch_add(&st_flushes, 1);
        // what was asked meanwhile was of the region full before
        atomic_store(&flush_wanted, false);
    } else {
        uint64_t cleanup = jit_ticks();
        evict_arena((unsigned) what);
        atomic_store(&arena_held[what], false);
        uint64_t end = jit_ticks();
        note_time(&eviction, end - eviction_started);
        note_time(&grace_wait, grace);
        note_time(&reclaim, end - eviction_started - grace);
        note_time(&registry, end - cleanup);
        atomic_fetch_add(&st_evictions, 1);
    }
    atomic_store(&evict_wanted, -1);
    atomic_store(&flushing, false);
    pthread_mutex_unlock(&reg_lock);
}

uint64_t jit_flushes(void) {
    return atomic_load_explicit(&st_flushes, memory_order_acquire) +
           atomic_load_explicit(&st_evictions, memory_order_acquire);
}

static _Atomic uint64_t ss_epoch;   // jit_flush_invalidated()

void jit_flush_invalidated(void) {
    atomic_fetch_add_explicit(&ss_epoch, 1, memory_order_release);
}

void jit_frame_enter(struct fiber_frame *frame, unsigned free_gen) {
    // An entry returns to the block end a call's block left in its native
    // code, which reads that block (non-PIC) or its context slot (PIC, the
    // chain copies, which stop following a freed block's slots): not after
    // the block is freed. Blocks are freed with no thread running them (the
    // jetsam lock held to write), so none runs native code with such an
    // entry: emptied as the next run enters, as the block cache is. Likewise
    // after a flush or an eviction, which gives code addresses to other
    // code once the passes of the run loop running as it invalidated the
    // blocks have ended (asbestos_jit_flush()): counted at the invalidation,
    // not at the end (jit_flushes()), or a pass entered between the two
    // would keep its entries into code that became other code's meanwhile
    // (a host fault in native code, a 1 MB arena evicted under it).
    uint64_t epoch = atomic_load_explicit(&ss_epoch, memory_order_acquire);
    if (frame->ss_epoch == epoch && frame->ss_free_gen == free_gen)
        return;
    memset(frame->ss, 0, sizeof(frame->ss));
    frame->ss_epoch = epoch;
    frame->ss_free_gen = free_gen;
}

bool jit_region_usage(size_t *used, size_t *size) {
    pthread_once(&init_once, jit_init);
    if (!flag(&jit_on) || flag(&aot_only)) {
        *used = *size = 0;
        return false;
    }
    *size = region_size;
    *used = region_taken();
    return true;
}

// A native segment covering units [first, end) of block b is installed at
// code (words instructions, stubs included). This is where a recording mode
// hooks in to capture translations.
static void jit_segment_installed(struct fiber_block *b, const struct jit_units *U, unsigned first,
                                  unsigned end, const uint8_t *code, unsigned words) {
    (void) b;
    atomic_fetch_add_explicit(&st_segments, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&st_units, end - first, memory_order_relaxed);
    if (cm_on)
        cm_segment(U, first, end, code, words);
}
