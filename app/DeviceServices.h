//
//  DeviceServices.h
//  iSH
//
//  The device's own services for a program, through the tunnel the built-in
//  JIT uses (BuiltinJIT, which a program brings up: /proc/ish/tunnel): its
//  crash reports (/proc/ish/crashlogs, crashlog, crashlog_remove), its system log
//  (/proc/ish/syslog) and its whole screen (/proc/ish/screen), other apps'
//  as well as iSH's, so only when Settings let programs have them.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface DeviceServices : NSObject

// Whether programs may use the device's services (Settings > Built-in JIT).
// Kept out of the standard user defaults, which /proc/ish/.defaults lets a
// program write: a program could let itself.
@property (class) BOOL programsAllowed;

@end

NS_ASSUME_NONNULL_END
