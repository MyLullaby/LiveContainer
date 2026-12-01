#import "../UIKitPrivate.h"
#import "../utils.h"

static UIInterfaceOrientation orientationLock;

typedef FBSSceneParameters *(*LCSceneParametersInitIMP)(id __attribute__((ns_consumed)), SEL, NSDictionary *) __attribute__((ns_returns_retained));
static LCSceneParametersInitIMP originalSceneParametersInit;

static FBSSceneParameters *LCSceneParametersInit(id self __attribute__((ns_consumed)), SEL selector,
                                                NSDictionary *dictionary) __attribute__((ns_returns_retained));
static FBSSceneParameters *LCSceneParametersInit(id self __attribute__((ns_consumed)), SEL selector,
                                                NSDictionary *dictionary) {
    FBSSceneParameters *parameters = originalSceneParametersInit(self, selector, dictionary);
    UIMutableApplicationSceneSettings *settings = [parameters.settings mutableCopy];
    UIMutableApplicationSceneClientSettings *clientSettings = [parameters.clientSettings mutableCopy];
    [settings setInterfaceOrientation:orientationLock];
    [clientSettings setInterfaceOrientation:orientationLock];
    parameters.settings = settings;
    parameters.clientSettings = clientSettings;
    return parameters;
}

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
        // Resolve this private class at runtime so the shared framework can link without it.
        Class sceneParameters = NSClassFromString(@"FBSSceneParameters");
        Method sceneInit = class_getInstanceMethod(sceneParameters, NSSelectorFromString(@"initWithXPCDictionary:"));
        if (sceneInit) {
            originalSceneParametersInit = (LCSceneParametersInitIMP)method_getImplementation(sceneInit);
            method_setImplementation(sceneInit, (IMP)LCSceneParametersInit);
        }
        for (NSArray *entry in @[
            @[UIViewController.class, @"__supportedInterfaceOrientations", @"lc_orientation_supportedInterfaceOrientations"],
            @[UIViewController.class, @"shouldAutorotateToInterfaceOrientation:", @"lc_orientation_shouldAutorotateToInterfaceOrientation:"],
            @[UIWindow.class, @"setAutorotates:forceUpdateInterfaceOrientation:", @"lc_orientation_setAutorotates:forceUpdateInterfaceOrientation:"]]) {
            Class cls = entry[0];
            SEL original = NSSelectorFromString(entry[1]);
            if ([cls instancesRespondToSelector:original]) swizzle(cls, original, NSSelectorFromString(entry[2]));
        }
    });
}
