#import <Foundation/Foundation.h>
#include <time.h>

// Compare with elapsed time on the same launch thread. Worker CPU is excluded.
static inline double LCLaunchThreadCPUMs(void) {
    return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) / 1e6;
}

// Held by the caller across the guest's main(). No retained windows or scene delegates.
@interface LCGuestLaunchMetrics : NSObject
- (instancetype)initWithApp:(NSString *)app mainStart:(NSTimeInterval)start detailed:(BOOL)detailed;
- (void)invalidate;
@end
