#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdatomic.h>
#include "kernel/calls.h"
#include "util/sync.h"
#include "fs/path.h"

// === Path Normalize Cache ===
//
// [T-ish-pathcache-global] One process-wide cache of path_normalize results.
//
// It used to be `__thread`: 64 entries x ~8 KB, memset on first use in every
// host thread. Every guest process is its own host thread (task_thread), so
// under fork+exec the cache was born empty for each process, served ~0 hits
// over a lifetime of a handful of opens, and cost a 525 KB memset per fork
// on top. A Time Profiler capture of a 40-way fork storm (2026-09-19) put
// 85% of 261% CPU under path_normalize: every component of every path did a
// fakefs readlink (SQLite) and, for directories, a stat (SQLite + host
// fstatat) — for the same dozen paths, millions of times.
//
// Now one table shared by all threads. Correctness keeps the old TTL bound
// and ADDS explicit invalidation: every namespace mutation that can change
// what a path resolves to (link/unlink/rename/symlink/mknod/mkdir/rmdir,
// mount/umount) bumps `path_cache_gen`, and an entry stored under an older
// generation is ignored. The generation is snapshotted BEFORE the
// normalization whose result is stored, so a mutation racing the walk can
// only make the entry stale-and-rejected, never stale-and-served. The TTL
// remains the bound for changes the kernel cannot observe (host-side edits
// under bind mounts).
//
// Only successful normalizations are cached — errors never are — so a
// cached entry can only ever be wrong about what a *symlink* resolves to.

#define PATH_CACHE_SIZE 512
#define PATH_CACHE_TTL_NS 100000000  // 100ms TTL

struct path_cache_entry {
    char input_path[MAX_PATH];     // Original path (with at_path prefix if any)
    char normalized[MAX_PATH];     // Normalized result
    uint64_t timestamp;            // nanosecond timestamp
    uint64_t gen;                  // path_cache_gen snapshot the result belongs to
    int flags;                     // N_SYMLINK_FOLLOW or N_SYMLINK_NOFOLLOW
    bool valid;
};

// The critical sections are a strcmp and a strcpy (~100 ns) against a miss
// path measured in tens of microseconds, so one mutex does not convoy even
// under a 40-thread storm. The table lives in BSS: nothing is memset per
// thread any more, and the 4 MB is shared instead of 525 KB per thread.
static struct path_cache_entry path_cache[PATH_CACHE_SIZE];
static lock_t path_cache_lock = LOCK_INITIALIZER;
static _Atomic uint64_t path_cache_gen = 1;

// [T-ish-cpu-top] Counters for the host's [CPUTop] line. Misses are split by
// reason so a log line can say WHY the cache is not helping: `slot` = the
// path was never cached or its slot holds another path (capacity/collision),
// `gen` = a namespace mutation invalidated it, `ttl` = older than 100 ms,
// `flags` = cached under the other follow/nofollow mode.
static _Atomic uint64_t pc_hits, pc_miss_slot, pc_miss_gen, pc_miss_ttl, pc_miss_flags, pc_invals;

void path_cache_stats(uint64_t out[6]) {
    out[0] = atomic_load(&pc_hits);      out[1] = atomic_load(&pc_miss_slot);
    out[2] = atomic_load(&pc_miss_gen);  out[3] = atomic_load(&pc_miss_ttl);
    out[4] = atomic_load(&pc_miss_flags); out[5] = atomic_load(&pc_invals);
}

void path_cache_invalidate(void) {
    atomic_fetch_add_explicit(&path_cache_gen, 1, memory_order_release);
    atomic_fetch_add(&pc_invals, 1);
}

static inline uint64_t path_cache_snapshot(void) {
    return atomic_load_explicit(&path_cache_gen, memory_order_acquire);
}

// Simple hash function for path strings
static inline uint32_t path_hash(const char *str) {
    uint32_t hash = 5381;
    int c;
    while ((c = *str++))
        hash = ((hash << 5) + hash) + c; // hash * 33 + c
    return hash;
}

// Get current time in nanoseconds
static inline uint64_t get_time_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ULL + ts.tv_nsec;
}

// Try to get cached normalized path
// Returns 0 on cache hit, -1 on cache miss
static int path_cache_get(const char *full_path, int flags, char *out, uint64_t gen) {
    uint32_t index = path_hash(full_path) % PATH_CACHE_SIZE;
    struct path_cache_entry *entry = &path_cache[index];
    uint64_t now = get_time_ns();

    lock(&path_cache_lock);
    _Atomic uint64_t *why = NULL;
    if (!entry->valid || strcmp(entry->input_path, full_path) != 0) why = &pc_miss_slot;
    else if (entry->gen != gen)                                    why = &pc_miss_gen;
    else if (now - entry->timestamp > PATH_CACHE_TTL_NS)          why = &pc_miss_ttl;
    else if (entry->flags != flags)                                why = &pc_miss_flags;
    bool hit = (why == NULL);
    if (hit)
        strcpy(out, entry->normalized);
    unlock(&path_cache_lock);
    atomic_fetch_add(hit ? &pc_hits : why, 1);
    return hit ? 0 : -1;
}

// Store normalized path in cache
static void path_cache_set(const char *full_path, int flags, const char *normalized, uint64_t gen) {
    uint32_t index = path_hash(full_path) % PATH_CACHE_SIZE;
    struct path_cache_entry *entry = &path_cache[index];
    uint64_t now = get_time_ns();

    lock(&path_cache_lock);
    strncpy(entry->input_path, full_path, MAX_PATH - 1);
    entry->input_path[MAX_PATH - 1] = '\0';
    strncpy(entry->normalized, normalized, MAX_PATH - 1);
    entry->normalized[MAX_PATH - 1] = '\0';
    entry->flags = flags;
    entry->timestamp = now;
    entry->gen = gen;   // the snapshot taken before the walk, not now
    entry->valid = true;
    unlock(&path_cache_lock);
}

// `*uncacheable` is set when the walk followed a procfs symlink. Those name
// the calling process or a pid that comes and goes (/proc/self,
// /proc/<pid>/exe, /proc/<pid>/fd/N), so the result must not be cached.
static int __path_normalize(const char *at_path, const char *path, char *out, int flags, bool *uncacheable,
                            unsigned resolve, struct mount *base_mount) {
    // you must choose one
    if (flags & N_SYMLINK_FOLLOW)
        assert(!(flags & N_SYMLINK_NOFOLLOW));
    else
        assert(flags & N_SYMLINK_NOFOLLOW);

    const char *p = path;
    char *o = out;
    *o = '\0';
    int n = MAX_PATH - 1;

    if (strcmp(path, "") == 0)
        return _ENOENT;

    if (at_path != NULL && strcmp(at_path, "/") != 0) {
        // [T-ish-pathnorm-overflow] The base path must leave room for at least
        // "/x" plus the terminator, or the component loop below writes past
        // `out`. `n` is signed and every later check is `n == 0`, so a base
        // that overruns the buffer used to drive `n` NEGATIVE, skipping the
        // ENAMETOOLONG exit entirely: each iteration then wrote a bare '/'
        // (line "output a slash" is unconditional) while the name copy was
        // blocked by `--n > 0`, producing "//" runs that fail
        // path_is_normalized() — the assert seen in the field — after already
        // having scribbled past the end of the caller's MAX_PATH buffer.
        size_t at_len = strlen(at_path);
        if (at_len + 2 > (size_t) n)
            return _ENAMETOOLONG;
        strcpy(o, at_path);
        n -= at_len;
        o += at_len;
    }

    // A scoped walk starts at the actual dirfd. Retain its prefix when an
    // absolute link restarts an IN_ROOT walk or ".." reaches the boundary.
    size_t floor = resolve & (RESOLVE_BENEATH_ | RESOLVE_IN_ROOT_) ? (size_t) (o - out) : 0;
    int links = 0;
    char pending[MAX_PATH];
    while (*p == '/')
        p++;

    while (*p != '\0') {
        if (p[0] == '.') {
            if (p[1] == '\0' || p[1] == '/') {
                // single dot path component, ignore
                p++;
                while (*p == '/')
                    p++;
                continue;
            } else if (p[1] == '.' && (p[2] == '\0' || p[2] == '/')) {
                // double dot path component, delete the last component
                if ((size_t) (o - out) == floor) {
                    if (resolve & RESOLVE_BENEATH_)
                        return _EXDEV;
                } else {
                    if ((resolve & RESOLVE_NO_XDEV_) && (size_t) (o - out) == strlen(base_mount->point))
                        return _EXDEV;
                    do {
                        o--;
                        n++;
                    } while (*o != '/');
                }
                p += 2;
                while (*p == '/')
                    p++;
                continue;
            }
        }

        // [T-ish-pathnorm-overflow] Bail BEFORE writing the separator when
        // there is no room for it plus at least one name byte and the NUL.
        // Previously the slash was written unconditionally and only an exact
        // `n == 0` was caught afterwards, so an already-exhausted buffer both
        // overflowed and emitted "//".
        if (n < 2)
            return _ENAMETOOLONG;
        // output a slash
        *o++ = '/'; n--;
        char *c = o;
        // copy up to a slash or null
        while (*p != '/' && *p != '\0' && --n > 0)
            *o++ = *p++;
        // eat any slashes
        while (*p == '/')
            p++;

        // `<= 0` rather than `== 0`: the loop above can leave n at 0 having
        // consumed its last byte, and a defensive lower bound keeps a future
        // accounting slip from sailing past this exit again.
        if (n <= 0)
            return _ENAMETOOLONG;

        bool follow = (flags & N_SYMLINK_FOLLOW) || *p != '\0' || (resolve && p[-1] == '/');
        if (follow || (resolve & RESOLVE_NO_XDEV_)) {
            char possible_symlink[MAX_PATH];
            *o = '\0';
            strcpy(possible_symlink, out);
            struct mount *mount = find_mount_and_trim_path(possible_symlink);
            assert(path_is_normalized(possible_symlink));
            if ((resolve & RESOLVE_NO_XDEV_) && mount != base_mount) {
                mount_release(mount);
                return _EXDEV;
            }
            if (!follow) {
                mount_release(mount);
                continue;
            }
            int res = _EINVAL;
            // the stat below, if the file system gives it with the readlink
            // (readlink_or_stat): its result, 1 if not
            struct statbuf stat;
            int stat_err = 1;
            bool answered = false;
            if (mount->fs->readlink_or_stat) {
                res = mount->fs->readlink_or_stat(mount, possible_symlink, c, MAX_PATH - (c - out), &stat);
                answered = res != _ENOSYS;
                if (!answered)
                    res = _EINVAL;
                else if (res < 0)
                    stat_err = res == _EINVAL ? 0 : res;
            }
            if (!answered && mount->fs->readlink)
                res = mount->fs->readlink(mount, possible_symlink, c, MAX_PATH - (c - out));
            if (res >= 0) {
                bool proc = mount->fs == &procfs;
                mount_release(mount);
                // /proc/self is an ordinary relative link. Process fd,
                // exe, cwd and map_files entries refer to kernel objects.
                if ((resolve & RESOLVE_NO_SYMLINKS_) ||
                        (proc && (resolve & (RESOLVE_NO_MAGICLINKS_ | RESOLVE_BENEATH_ | RESOLVE_IN_ROOT_)) &&
                         strcmp(possible_symlink, "/self") != 0))
                    return _ELOOP;
                if (proc)
                    *uncacheable = true;
                if (++links > 40)
                    return _ELOOP;
                if ((size_t) res >= MAX_PATH - (size_t) (c - out))
                    return _ENAMETOOLONG;

                // Splice the target before the remaining components. Resume
                // at the link's parent without walking its prefix a second
                // time. p may already point into pending.
                bool absolute = res && *c == '/';
                if (absolute && (resolve & RESOLVE_BENEATH_))
                    return _EXDEV;
                if (absolute && (resolve & RESOLVE_NO_XDEV_) && !(resolve & RESOLVE_IN_ROOT_) &&
                        base_mount->point[0] != '\0')
                    return _EXDEV;
                size_t slash = p[-1] == '/';
                size_t tail = strlen(p);
                if (res + slash + tail >= sizeof(pending))
                    return _ENAMETOOLONG;
                memmove(pending + res + slash, p, tail + 1);
                memcpy(pending, c, res);
                if (slash)
                    pending[res] = '/';
                o = absolute ? out + floor : c - 1;
                n = MAX_PATH - 1 - (o - out);
                p = pending;
                while (*p == '/')
                    p++;
                continue;
            }

            // if there's a slash after this component, ensure that if it
            // exists, it's a directory and that we have execute perms on it
            if (*(p - 1) == '/') {
                int err = stat_err != 1 ? stat_err : mount->fs->stat(mount, possible_symlink, &stat);
                mount_release(mount);
                if (err >= 0) {
                    if (!S_ISDIR(stat.mode))
                        return _ENOTDIR;
                    err = access_check(&stat, AC_X);
                    if (err < 0)
                        return err;
                } else if (*p != '\0') {
                    // A component that is not, with more after it, is its
                    // error, as Linux's walk says (ENOENT): taken for one, a
                    // ".." after it took it away, and "xyzzy/.." was "."
                    // (CPython's test_pathlib, test_glob_dotdot). The last,
                    // a trailing slash after it, may be one to make
                    // ("sub/" for mkdir).
                    return err;
                }
            } else {
                mount_release(mount);
            }
        }
    }

    *o = '\0';
    assert(path_is_normalized(out));

    return 0;
}

// Normal cache entries do not record traversed mounts, links or the
// dirfd boundary. Always inspect the actual components for openat2.
int path_normalize_scoped(struct fd *base, const char *path, char *out, int flags, unsigned resolve,
                          size_t *prefix) {
    if (!S_ISDIR(base->type))
        return _ENOTDIR;
    char at_path[MAX_PATH];
    int err = generic_getpath(base, at_path);
    if (err < 0)
        return err;
    *prefix = strcmp(at_path, "/") == 0 ? 0 : strlen(at_path);
    bool via_procfs = false;
    return __path_normalize(at_path, path, out, flags, &via_procfs, resolve, base->mount);
}

int path_normalize(struct fd *at, const char *path, char *out, int flags) {
    bool via_procfs;
    return path_normalize_via(at, path, out, flags, &via_procfs);
}

int path_normalize_via(struct fd *at, const char *path, char *out, int flags, bool *via_procfs) {
    assert(at != NULL);
    *via_procfs = false;
    if (strcmp(path, "") == 0)
        return _ENOENT;

    // start with root or cwd, depending on whether it starts with a slash
    lock(&current->fs->lock);
    if (path[0] == '/')
        at = current->fs->root;
    else if (at == AT_PWD)
        at = current->fs->pwd;
    unlock(&current->fs->lock);

    // A path from a directory fd that is no directory is ENOTDIR, as Linux's
    // path walk says. Its path (a terminal's, a pipe's, one of no mount) was
    // asked for and failed the assert below: fstatat(0, "x") aborted iSH
    // (CPython's test_posix test_stat_dir_fd, dir_fd=False).
    if (at != NULL && !S_ISDIR(at->type))
        return _ENOTDIR;

    char at_path[MAX_PATH];
    if (at != NULL) {
        int err = generic_getpath(at, at_path);
        if (err < 0)
            return err;
        assert(path_is_normalized(at_path));
    }

    // Build full input path for cache lookup
    char full_input[MAX_PATH];
    if (at != NULL && strcmp(at_path, "/") != 0) {
        snprintf(full_input, MAX_PATH, "%s/%s", at_path, path);
    } else {
        strncpy(full_input, path, MAX_PATH - 1);
        full_input[MAX_PATH - 1] = '\0';
    }

    // Snapshot the generation BEFORE looking up or walking: a mutation that
    // lands during the walk bumps past it, so the result we then store is
    // already stale-tagged and the next lookup rejects it.
    uint64_t gen = path_cache_snapshot();
    if (path_cache_get(full_input, flags, out, gen) == 0)
        return 0;

    bool uncacheable = false;
    int result = __path_normalize(at != NULL ? at_path : NULL, path, out, flags, &uncacheable, 0, NULL);
    *via_procfs = uncacheable;

    // Only successful results are cached; an error must be re-derived.
    if (result == 0 && !uncacheable)
        path_cache_set(full_input, flags, out, gen);

    return result;
}


bool path_is_normalized(const char *path) {
    while (*path != '\0') {
        if (*path != '/')
            return false;
        path++;
        if (*path == '/')
            return false;
        while (*path != '/' && *path != '\0')
            path++;
    }
    return true;
}

bool path_next_component(const char **path, char *component, int *err) {
    const char *p = *path;
    if (*p == '\0')
        return false;

    assert(*p == '/');
    p++;
    char *c = component;
    while (*p != '/' && *p != '\0') {
        *c++ = *p++;
        if (c - component >= MAX_NAME) {
            *err = _ENAMETOOLONG;
            return false;
        }
    }
    *c = '\0';
    *path = p;
    return true;
}
