#import "LCGuestLaunchMetrics.h"
#import "LCDebugLog.h"
#import <UIKit/UIKit.h>

typedef NS_OPTIONS(NSUInteger, LCLaunchEvent) {
    LCLaunchFinished = 1 << 0,
    LCLaunchWindow = 1 << 1,
    LCLaunchActive = 1 << 2,
    LCLaunchQueueReady = 1 << 3,
    LCLaunchStopped = 1 << 4,
};

@interface LCGuestLaunchMetrics ()
// Only the main thread changes these flags. The slow-launch sample reads them off main.
@property (atomic) LCLaunchEvent events;
@end

@implementation LCGuestLaunchMetrics {
    NSString *_app;
    NSTimeInterval _start;
    double _threadCPUStart;
    BOOL _detailed;
}

- (instancetype)initWithApp:(NSString *)app mainStart:(NSTimeInterval)start detailed:(BOOL)detailed {
    if (!(self = [super init])) return nil;
    _app = [app copy];
    _start = start;
    _detailed = detailed;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(activated:) name:UIApplicationDidBecomeActiveNotification object:nil];
    if (!detailed) return self;

    _threadCPUStart = LCLaunchThreadCPUMs();
    [center addObserver:self selector:@selector(finished:) name:UIApplicationDidFinishLaunchingNotification object:nil];
    [center addObserver:self selector:@selector(visible:) name:UIWindowDidBecomeVisibleNotification object:nil];
    [center addObserver:self selector:@selector(backgrounded:) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center addObserver:self selector:@selector(backgrounded:) name:UIApplicationWillTerminateNotification object:nil];

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [weakSelf sampleSlowLaunch];
    });
    // Background-only apps may never show a window. Bound the extra observers,
    // but keep the original first-activation measurement even for a late launch.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [weakSelf stopDetails];
    });
    return self;
}

- (void)sampleSlowLaunch {
    LCLaunchEvent events = self.events;
    if (events & LCLaunchStopped) return;
    LCLaunchLog(@"LaunchMilestone", @"app=%@ pendingMs=%.1f finished=%d window=%d active=%d queueReady=%d",
                _app, (NSProcessInfo.processInfo.systemUptime - _start) * 1000,
                !!(events & LCLaunchFinished), !!(events & LCLaunchWindow),
                !!(events & LCLaunchActive), !!(events & LCLaunchQueueReady));
}

- (void)finished:(NSNotification *)note {
    if (self.events & (LCLaunchFinished | LCLaunchStopped)) return;
    LCLaunchLog(@"LaunchMilestone", @"app=%@ mainToDidFinishMs=%.1f didFinishThreadCpuMs=%.1f",
                _app, (NSProcessInfo.processInfo.systemUptime - _start) * 1000, LCLaunchThreadCPUMs() - _threadCPUStart);
    self.events |= LCLaunchFinished;
    [self checkCompletion];
}

- (void)visible:(NSNotification *)note {
    if (self.events & (LCLaunchWindow | LCLaunchStopped)) return;
    UIWindow *window = note.object;
    if (![window isKindOfClass:UIWindow.class] || window.hidden || window.alpha <= 0 ||
        window.windowLevel != UIWindowLevelNormal || CGRectIsEmpty(window.bounds)) return;
    UIWindowScene *scene = window.windowScene;
    if (scene && ![scene.session.role isEqualToString:UIWindowSceneSessionRoleApplication]) return;

    LCLaunchLog(@"LaunchMilestone", @"app=%@ mainToWindowMs=%.1f windowThreadCpuMs=%.1f",
                _app, (NSProcessInfo.processInfo.systemUptime - _start) * 1000, LCLaunchThreadCPUMs() - _threadCPUStart);
    self.events |= LCLaunchWindow;
    [self checkCompletion];
}

- (void)activated:(NSNotification *)note {
    if (self.events & LCLaunchActive) return;
    NSTimeInterval active = NSProcessInfo.processInfo.systemUptime;
    self.events |= LCLaunchActive;
    [NSNotificationCenter.defaultCenter removeObserver:self name:UIApplicationDidBecomeActiveNotification object:nil];
    LCLaunchLog(@"LaunchTiming", @"app=%@ activeMs=%.1f mainToActiveMs=%.1f",
                _app, active * 1000, (active - _start) * 1000);
    if (!_detailed || (self.events & LCLaunchStopped)) return;

    // Measures main-queue delay after activation, not pixels presented or touch handling.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.events & LCLaunchStopped) return;
        NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
        LCLaunchLog(@"LaunchMilestone", @"app=%@ mainToQueueMs=%.1f activeToQueueMs=%.1f queueThreadCpuMs=%.1f",
                    self->_app, (now - self->_start) * 1000, (now - active) * 1000, LCLaunchThreadCPUMs() - self->_threadCPUStart);
        self.events |= LCLaunchQueueReady;
        [self checkCompletion];
    });
}

- (void)checkCompletion {
    if (self.events == (LCLaunchFinished | LCLaunchWindow | LCLaunchActive | LCLaunchQueueReady)) {
        [self invalidate];
    }
}

- (void)backgrounded:(NSNotification *)note {
    [self stopDetails];
    [LCDebugLog flushLaunchLogs];
}

- (void)stopDetails {
    if (self.events & LCLaunchStopped) return;
    self.events |= LCLaunchStopped;
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center removeObserver:self name:UIApplicationDidFinishLaunchingNotification object:nil];
    [center removeObserver:self name:UIWindowDidBecomeVisibleNotification object:nil];
    [center removeObserver:self name:UIApplicationDidEnterBackgroundNotification object:nil];
    [center removeObserver:self name:UIApplicationWillTerminateNotification object:nil];
}

- (void)invalidate {
    self.events |= LCLaunchStopped;
    [NSNotificationCenter.defaultCenter removeObserver:self];
}
@end
