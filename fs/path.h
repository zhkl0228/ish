#ifndef PATH_H
#define PATH_H

#define AT_PWD (struct fd *) -2

#define N_SYMLINK_FOLLOW 1
#define N_SYMLINK_NOFOLLOW 2
#define N_PARENT_DIR_WRITE 4

// Linux openat2 resolution constraints, separate from the walk's N_* flags.
#define RESOLVE_NO_XDEV_ 0x01
#define RESOLVE_NO_MAGICLINKS_ 0x02
#define RESOLVE_NO_SYMLINKS_ 0x04
#define RESOLVE_BENEATH_ 0x08
#define RESOLVE_IN_ROOT_ 0x10
#define RESOLVE_CACHED_ 0x20

int path_normalize_scoped(struct fd *base, const char *path, char *out, int flags, unsigned resolve,
                          size_t *prefix);

// Normalizes the path specified and writes the result into the out buffer.
//
// Normalization means:
//  - prepending the current or root directory
//  - converting multiple slashes into one
//  - resolving . and ..
//  - resolving symlinks, skipping the last path component if the follow_links
//    argument is true
// The result will always begin with a slash or be empty.
//
// If the normalized path plus the null terminator would be longer than
// MAX_PATH, _ENAMETOOLONG is returned. The out buffer is expected to be at
// least MAX_PATH in size.
//
// at is the file descriptor to use as a base to interpret relative paths. If
// at is AT_PWD, uses current->pwd (with appropriate locking).
int path_normalize(struct fd *at, const char *path, char *out, int flags);
// The same, and whether the walk followed a procfs symlink (self, fd/N), which
// the result is never cached for, whether it succeeded or not
int path_normalize_via(struct fd *at, const char *path, char *out, int flags, bool *via_procfs);
bool path_is_normalized(const char *path);

// [T-ish-pathcache-global] Drop every cached normalization. Call after any
// namespace mutation that can change what a path resolves to; cheap (one
// atomic increment), entries are rejected lazily.
void path_cache_invalidate(void);
// [T-ish-cpu-top] Cumulative counters: {hits, miss_slot, miss_gen, miss_ttl, miss_flags, invalidations}.
void path_cache_stats(uint64_t out[6]);

// Helper function for iterating through a normalized path.
//
// The *path pointer is advanced to point to the next /, and the next path
// component is copied to component. component must point to a buffer large
// enough to hold a string of MAX_NAME characters.
//
// If the next path component was successfully copied, returns true; otherwise
// returns false. If an error occurred, *err is set to the error code.
// Otherwise, the end of the path has been reached.
bool path_next_component(const char **path, char *component, int *err);

#endif
