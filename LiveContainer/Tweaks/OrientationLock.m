#import "../UIKitPrivate.h"
#import "../utils.h"

static UIInterfaceOrientation orientationLock;

@implementation FBSSceneParameters (LCOrientationLock)
- (instancetype)lc_orientation_initWithXPCDictionary:(NSDictionary *)dictionary __attribute__((objc_method_family(init))) {
    FBSSceneParameters *parameters = [self lc_orientation_initWithXPCDictionary:dictionary];
    UIMutableApplicationSceneSettings *settings = [parameters.settings mutableCopy];
    UIMutableApplicationSceneClientSettings *clientSettings = [parameters.clientSettings mutableCopy];
    [settings setInterfaceOrientation:orientationLock];
    [clientSettings setInterfaceOrientation:orientationLock];
    parameters.settings = settings;
    parameters.clientSettings = clientSettings;
    return parameters;
}
@end

@implementation UIViewController (LCOrientationLock)
- (UIInterfaceOrientationMask)lc_orientation_supportedInterfaceOrientations {
    return orientationLock == UIInterfaceOrientationLandscapeRight ? UIInterfaceOrientationMaskLandscape : UIInterfaceOrientationMaskPortrait;
}
- (BOOL)lc_orientation_shouldAutorotateToInterfaceOrientation:(NSInteger)orientation {
    return YES;
}
@end

@implementation UIWindow (LCOrientationLock)
- (void)lc_orientation_setAutorotates:(BOOL)autorotates forceUpdateInterfaceOrientation:(BOOL)force {
    [self lc_orientation_setAutorotates:YES forceUpdateInterfaceOrientation:YES];
}
@end

void LCOrientationLockHooksInit(void) {
    if (!NSUserDefaults.lcGuestAppId || NSUserDefaults.isLiveProcess ||
        UIDevice.currentDevice.userInterfaceIdiom != UIUserInterfaceIdiomPhone) return;
    switch ([NSUserDefaults.guestAppInfo[@"LCOrientationLock"] integerValue]) {
        case 1: orientationLock = UIInterfaceOrientationLandscapeRight; break;
        case 2: orientationLock = UIInterfaceOrientationPortrait; break;
        default: return;
    }
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (NSArray *entry in @[
            @[FBSSceneParameters.class, @"initWithXPCDictionary:", @"lc_orientation_initWithXPCDictionary:"],
            @[UIViewController.class, @"__supportedInterfaceOrientations", @"lc_orientation_supportedInterfaceOrientations"],
            @[UIViewController.class, @"shouldAutorotateToInterfaceOrientation:", @"lc_orientation_shouldAutorotateToInterfaceOrientation:"],
            @[UIWindow.class, @"setAutorotates:forceUpdateInterfaceOrientation:", @"lc_orientation_setAutorotates:forceUpdateInterfaceOrientation:"]]) {
            Class cls = entry[0];
            SEL original = NSSelectorFromString(entry[1]);
            if ([cls instancesRespondToSelector:original]) swizzle(cls, original, NSSelectorFromString(entry[2]));
        }
    });
}
