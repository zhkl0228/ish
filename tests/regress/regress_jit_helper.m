// macOS, from the repository root:
// clang -fobjc-arc -fmodules -DGUEST_ARM64=1 -DISH_JIT=1 -I. tests/regress/regress_jit_helper.m -framework Foundation -framework Network -framework NetworkExtension -o /tmp/test-jit-helper && /tmp/test-jit-helper
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wnullability-completeness"
#import "app/BuiltinJIT.m"
#pragma clang diagnostic pop

// No guest kernel, debugger, VPN or extension process in this test.
char *(*get_builtin_jit_report)(void);
char *(*get_tunnel_report)(void);
int (*do_tunnel_action)(const char *, size_t);
bool jit_region_now(bool attached) { abort(); }
void jit_set_region_mb(unsigned mb) { abort(); }
bool jit_region_usage(size_t *used, size_t *size) { return false; }
size_t jit_describe(char *buf, size_t size) { return 0; }
void ish_reclaim_translations(void) { abort(); }
enum entitlement_state host_entitlement(const char *name, char *why, size_t n) { abort(); }
void notify(cond_t *cond) { pthread_cond_broadcast(&cond->cond); }
int wait_for(cond_t *cond, lock_t *lock, struct timespec *timeout) {
    return pthread_cond_wait(&cond->cond, &lock->m);
}

@interface TestExtension : NSObject <ISHNSExtension>
@property (copy) void (^requestCompletionBlock)(NSUUID *, NSArray *);
@property (copy) void (^requestInterruptionBlock)(NSUUID *);
@property NSDictionary *input;
@end
@implementation TestExtension
- (void)beginExtensionRequestWithInputItems:(NSArray *)items completion:(void (^)(NSUUID *))completion {
    self.input = [items.firstObject userInfo];
    completion(NSUUID.UUID);
}
@end

static void testHelper(void) {
    TestExtension *extension = [TestExtension new];
    HelperRequest *helper = [HelperRequest new];
    [helper beginRequest:@{} extension:extension];
    NSMutableArray *lines = [NSMutableArray new];
    void (^report)(NSString *) = ^(NSString *line) { [lines addObject:line]; };
    BOOL (^waiting)(void) = ^BOOL { return NO; };
    assert(![helper waitForSeconds:0.02 attached:waiting progress:report]);
    assert([helper.failure containsString:@"debugger attach"]);
    extension.requestInterruptionBlock(nil);
    assert([helper.failure containsString:@"debugger attach"]);

    helper = [HelperRequest new];
    [helper beginRequest:@{} extension:extension];
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in address = {
        .sin_len = sizeof(address), .sin_family = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_LOOPBACK),
        .sin_port = htons([extension.input[@"progressPort"] unsignedShortValue]),
    };
    NSString *message = [extension.input[@"progressToken"] stringByAppendingString:@"live"];
    for (NSString *line in @[@"unrelated", message]) {
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        assert(sendto(fd, data.bytes, data.length, 0, (struct sockaddr *)&address, sizeof(address)) == data.length);
    }
    close(fd);
    assert([helper waitForSeconds:1 attached:^BOOL { return lines.count != 0; } progress:report]);
    assert([lines isEqual:@[@"live"]]);
    NSExtensionItem *item = [NSExtensionItem new];
    item.userInfo = @{@"log": @[@"live", @"final"]};
    extension.requestCompletionBlock(nil, @[item]);
    assert([helper waitForSeconds:1 attached:nil progress:report]);
    [helper readRemainingLog:report];
    assert(([lines isEqual:@[@"live", @"final"]]));

    helper = [HelperRequest new];
    [helper beginRequest:@{} extension:extension];
    assert(![helper waitForSeconds:0.02 attached:nil progress:report]);
    extension.requestCompletionBlock(nil, @[item]);
    assert(!helper.reply && [helper.failure containsString:@"helper reply"]);

    // Race completion against interruption and the deadline. The group
    // must be left once and the winning result must remain visible.
    for (int i = 0; i < 100; i++) {
        helper = [HelperRequest new];
        [helper beginRequest:@{} extension:extension];
        dispatch_group_t race = dispatch_group_create();
        dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0);
        dispatch_group_async(race, queue, ^{ extension.requestCompletionBlock(nil, @[item]); });
        dispatch_group_async(race, queue, ^{ extension.requestInterruptionBlock(nil); });
        [helper waitForSeconds:0 attached:nil progress:report];
        NSString *failure = helper.failure;
        NSDictionary *reply = helper.reply;
        assert((failure != nil) != (reply != nil));
        dispatch_group_wait(race, DISPATCH_TIME_FOREVER);
        assert(helper.failure == failure && helper.reply == reply);
    }
}

@interface TestJIT : BuiltinJIT
@property BOOL connected;
@property int stops;
@property dispatch_semaphore_t entered;
@property dispatch_semaphore_t releaseHelper;
@end
@implementation TestJIT
- (BOOL)loopbackUp { return self.connected; }
- (uint16_t)remotePairingPort:(NSString **)source { *source = @"test"; return 49152; }
- (NSString *)startOwnTunnel {
    self.connected = YES;
    [self setValue:self forKey:@"ownedTunnel"];
    return nil;
}
- (id)connection { return self; }
- (void)stopVPNTunnel { self.stops++; self.connected = NO; }
- (NSString *)runHelper:(NSString *)operation {
    dispatch_semaphore_signal(self.entered);
    dispatch_semaphore_wait(self.releaseHelper, DISPATCH_TIME_FOREVER);
    return nil;
}
@end

static void testTunnel(void) {
    TestJIT *jit = [TestJIT new];
    jit.entered = dispatch_semaphore_create(0);
    jit.releaseHelper = dispatch_semaphore_create(0);
    [jit resetDeveloperDiskImage];
    assert(dispatch_semaphore_wait(jit.entered, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
    // A stalled helper must not block a program's tunnel request.
    assert([jit programTunnelAction:@"up"] == 0);
    assert(![jit tunnelUp]);
    assert([jit programTunnelAction:@"down"] == 0);
    assert(jit.connected && jit.stops == 0);
    [jit tunnelDown];
    assert(!jit.connected && jit.stops == 1);
    assert(![jit tunnelUp]);
    assert([jit programTunnelAction:@"up"] == 0);
    [jit tunnelDown];
    assert(jit.connected && jit.stops == 1);
    assert([jit programTunnelAction:@"down"] == 0);
    assert(!jit.connected && jit.stops == 2);
    jit.connected = YES;
    assert(![jit tunnelUp]);
    [jit tunnelDown];
    assert(jit.connected && jit.stops == 2);
    dispatch_semaphore_signal(jit.releaseHelper);
}

int main(void) {
    @autoreleasepool {
        alarm(10);
        testHelper();
        testTunnel();
        puts("JIT helper and tunnel tests passed");
    }
}
