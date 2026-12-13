#import "UserPreferences.h"

NS_ASSUME_NONNULL_BEGIN

// Drive the app's Terminal through its real tty driver. The simulated
// guest echoes input to output without starting a Linux process.
// Each producer retains the fixture and writes via the thread-safe tty
// driver. UI state and terminal lifecycle stay on the main actor.
NS_SWIFT_SENDABLE
__attribute__((visibility("default")))
@interface TTYFixture : NSObject
@property (nonatomic, readonly) id bridge NS_SWIFT_MAIN_ACTOR;
@property (nonatomic, readonly) NSUInteger batches;
@property (nonatomic, readonly, nullable) NSString *title NS_SWIFT_MAIN_ACTOR;
- (void)writeOutput:(NSData *)bytes;
- (void)sendInput:(NSData *)bytes NS_SWIFT_MAIN_ACTOR;
@property (nonatomic, readonly) BOOL hasUserInput NS_SWIFT_MAIN_ACTOR;
- (BOOL)lookupMatches NS_SWIFT_MAIN_ACTOR;
- (void)hangup NS_SWIFT_MAIN_ACTOR;
- (void)destroy NS_SWIFT_MAIN_ACTOR;
@end

// A single guest process for the history sampler. Its clock is controlled
// by tests, or uses real Mach queries during the overhead measurement.
@interface UsageFixture : NSObject
+ (void)process:(NSString *)name started:(uint64_t)ticks cpu:(uint64_t)cpu exiting:(BOOL)exiting;
+ (NSDictionary<NSString *, NSNumber *> *)sample:(BOOL)enabled;
+ (void)benchmark;
@end

NS_ASSUME_NONNULL_END
