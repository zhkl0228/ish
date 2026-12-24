#import "TTYFixture.h"
#import "Terminal.h"
#include "fs/devices.h"
#include "fs/tty.h"
#include "kernel/signal.h"

lock_t ttys_lock = LOCK_INITIALIZER;

void cond_init(cond_t *cond) {
    pthread_cond_init(&cond->cond, NULL);
}

int wait_for_ignore_signals(cond_t *cond, lock_t *mutex, struct timespec *timeout) {
    assert(timeout == NULL);
    return pthread_cond_wait(&cond->cond, &mutex->m);
}

void notify(cond_t *cond) {
    pthread_cond_broadcast(&cond->cond);
}

void ish_printk(const char *format, ...) {
    va_list args;
    va_start(args, format);
    vfprintf(stderr, format, args);
    va_end(args);
}

struct tty *pty_open_fake(struct tty_driver *driver) {
    static int number;
    struct tty *tty = calloc(1, sizeof(*tty));
    lock_init(&tty->lock);
    tty->driver = driver;
    tty->type = TTY_PSEUDO_SLAVE_MAJOR;
    tty->refcount = 1;
    lock(&ttys_lock);
    tty->num = ++number;
    driver->ops->init(tty);
    unlock(&ttys_lock);
    return tty;
}

void tty_release(struct tty *tty) {
    if (--tty->refcount == 0) {
        tty->driver->ops->cleanup(tty);
        pthread_mutex_destroy(&tty->lock.m);
        free(tty);
    }
}

pid_t_ tty_set_winsize_locked(struct tty *tty, struct winsize_ size) {
    tty->winsize = size;
    return tty->fg_group;
}

void tty_hangup(struct tty *tty) {
    tty->hung_up = true;
}

int send_group_signal(dword_t group, int signal, struct siginfo_ info) {
    abort();
}

ssize_t tty_input(struct tty *tty, const char *bytes, size_t size, bool blocking) {
    lock(&tty->lock);
    int written = tty->driver->ops->write(tty, bytes, size, false);
    unlock(&tty->lock);
    return written;
}

@implementation TTYFixture {
    struct tty *_tty;
    Terminal *_terminal;
}

- (instancetype)init {
    if ((self = [super init])) {
        _terminal = [Terminal createPseudoTerminal:&_tty];
    }
    return self;
}

- (id)bridge { return _terminal.ghostty; }
- (NSUInteger)batches { return _terminal.outputCount; }
- (NSString *)title { return _terminal.windowTitle; }
- (void)writeOutput:(NSData *)bytes {
    _tty->driver->ops->write(_tty, bytes.bytes, bytes.length, true);
}
- (void)sendInput:(NSData *)bytes { [_terminal sendInput:bytes]; }
// Allow the benchmark to build against Terminal.h from before quick sessions.
- (BOOL)hasUserInput { return [[_terminal valueForKey:@"hasUserInput"] boolValue]; }
- (BOOL)lookupMatches {
    return [Terminal terminalWithType:_tty->type number:_tty->num] == _terminal;
}
- (void)hangup { [_terminal hangup]; }
- (void)destroy { [_terminal destroy]; }

- (void)dealloc {
    [_terminal destroy];
    lock(&ttys_lock);
    tty_release(_tty);
    unlock(&ttys_lock);
}
@end
