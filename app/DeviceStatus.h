//
//  DeviceStatus.h
//  iSH
//

#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, DeviceNetwork) {
    DeviceNetworkUnknown,
    DeviceNetworkOffline,
    DeviceNetworkWiFi,
    DeviceNetworkCellular,
    DeviceNetworkOther,
};

typedef struct {
    NSInteger batteryPercent; // -1 when unavailable
    BOOL charging;
    DeviceNetwork network;
    BOOL usesVPN; // A tunnel on the monitored path, independent of the physical link.
} DeviceStatusReading;

// Read and delivered on the main thread, using the same monitors as /proc.
extern NSNotificationName const DeviceStatusDidChangeNotification;
DeviceStatusReading DeviceStatusCurrent(void);

// Starts keeping what /proc/ish/network and /proc/ish/power say, as iOS says
// it changes: on the main thread, as the app starts
void DeviceStatusStart(void);
// Their get_network_report and get_power_report (fs/proc/ish.h)
char *device_network_report(void);
char *device_power_report(void);
// /proc/ish/device's get_device_report (fs/proc/ish.h)
int device_device_report(char **report);
