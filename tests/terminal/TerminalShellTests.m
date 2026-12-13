#import <XCTest/XCTest.h>
#include "app/TerminalShell.h"

@interface TerminalShellTests : XCTestCase
@end

@implementation TerminalShellTests

- (void)testBusyBoxLoginAndForegroundJobs {
    // Observed with /bin/login -f root in a guest pty. The session leader
    // stays in login while zsh takes the foreground in a group of its own.
    struct task login = {.pid = 2, .comm = "login", .general_lock = LOCK_INITIALIZER};
    struct task shell = {.pid = 6, .comm = "zsh", .parent = &login, .general_lock = LOCK_INITIALIZER};
    struct task script = {.pid = 16, .comm = "sh", .parent = &shell, .general_lock = LOCK_INITIALIZER};
    XCTAssertFalse(TerminalIsSessionShell(&login, login.pid));
    XCTAssertTrue(TerminalIsSessionShell(&shell, login.pid));
    XCTAssertFalse(TerminalIsSessionShell(&script, login.pid));
    XCTAssertTrue(TerminalIsSessionShell(&shell, shell.pid));
    XCTAssertFalse(TerminalIsSessionShell(&script, shell.pid));
    shell.zombie = true;
    XCTAssertFalse(TerminalIsSessionShell(&shell, login.pid));
}

@end
