//
//  LCLocationGate.m
//  LiveContainer
//
//  Puts a LiveContainer prompt between a guest app's location requests and the system.
//  LiveContainer's own system location authorization is never changed.
//

#import <CoreLocation/CoreLocation.h>
#import <NetworkExtension/NEHotspotNetwork.h>
#import <SystemConfiguration/CaptiveNetwork.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/runtime.h>
#import "../../litehook/src/litehook.h"
#import "../utils.h"
#import "LCDebugLog.h"

static BOOL gDenied;
static BOOL gAsked;
// Set once the user passes this launch's request on to the system.
static BOOL gForwarded;
// Each entry is @[forward, deny], run when the prompt is answered.
static NSMutableArray<NSArray<dispatch_block_t> *> *gPending;
static UIWindow *gPromptWindow;
static __weak UIWindow *gPreviousKeyWindow;
static id gSceneObserver;

static CLAuthorizationStatus (*orig_authorizationStatus)(id, SEL);
static CLAuthorizationStatus (*orig_classAuthorizationStatus)(id, SEL);
static void (*orig_requestWhenInUseAuthorization)(id, SEL);
static void (*orig_requestAlwaysAuthorization)(id, SEL);
static void (*orig_startUpdatingLocation)(id, SEL);
static void (*orig_requestLocation)(id, SEL);
static void (*orig_startMonitoringSignificantLocationChanges)(id, SEL);
static void (*orig_startMonitoringVisits)(id, SEL);
static void (*orig_startMonitoringForRegion)(id, SEL, CLRegion *);
static CLLocation *(*orig_location)(id, SEL);
static void (*orig_fetchCurrentWithCompletionHandler)(id, SEL, void (^)(NEHotspotNetwork *));
static CFDictionaryRef (*orig_CNCopyCurrentNetworkInfo)(CFStringRef);

// Markers live next to LCAppInfo.plist, so LiveContainer saving its own copy cannot overwrite
// the guest's prompt answer. LCAppInfo.m reads the same markers.
static NSString *LCMarkerPath(NSString *name) {
    return [NSBundle.mainBundle.bundlePath stringByAppendingPathComponent:name];
}

static CLAuthorizationStatus LCGuestStatus(CLAuthorizationStatus status) {
    if (gDenied) return kCLAuthorizationStatusDenied;
    return gForwarded ? status : kCLAuthorizationStatusNotDetermined;
}

static void LCNotifyAuthorizationChange(CLLocationManager *manager) {
    dispatch_async(dispatch_get_main_queue(), ^{
        id<CLLocationManagerDelegate> delegate = manager.delegate;
        if ([delegate respondsToSelector:@selector(locationManagerDidChangeAuthorization:)]) {
            [delegate locationManagerDidChangeAuthorization:manager];
        } else if ([delegate respondsToSelector:@selector(locationManager:didChangeAuthorizationStatus:)]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [delegate locationManager:manager didChangeAuthorizationStatus:LCGuestStatus(orig_authorizationStatus(manager, @selector(authorizationStatus)))];
#pragma clang diagnostic pop
        }
    });
}

static void LCFailWithDenied(CLLocationManager *manager) {
    dispatch_async(dispatch_get_main_queue(), ^{
        id<CLLocationManagerDelegate> delegate = manager.delegate;
        if ([delegate respondsToSelector:@selector(locationManager:didFailWithError:)]) {
            [delegate locationManager:manager didFailWithError:[NSError errorWithDomain:kCLErrorDomain code:kCLErrorDenied userInfo:nil]];
        }
    });
}

static void LCMarkLocationAsked(void) {
    if (gAsked) return;
    gAsked = YES;
    BOOL saved = [NSData.data writeToFile:LCMarkerPath(@"LCLocationAsked") atomically:YES];
    LCDebugLog(@"LocationGate", @"first request saved=%d path=%@", saved, LCMarkerPath(@"LCLocationAsked"));
}

static void LCResolvePrompt(BOOL forward) {
    gPromptWindow.hidden = YES;
    gPromptWindow = nil;
    [gPreviousKeyWindow makeKeyWindow];
    if (forward) {
        gForwarded = YES;
    } else {
        gDenied = YES;
        BOOL saved = [NSData.data writeToFile:LCMarkerPath(@"LCLocationDenied") atomically:YES];
        LCDebugLog(@"LocationGate", @"deny forever saved=%d path=%@", saved, LCMarkerPath(@"LCLocationDenied"));
    }
    LCDebugLog(@"LocationGate", @"prompt answered forward=%d pending=%lu", forward, (unsigned long)gPending.count);
    NSArray<NSArray<dispatch_block_t> *> *pending = gPending;
    gPending = [NSMutableArray new];
    for (NSArray<dispatch_block_t> *entry in pending) entry[forward ? 0 : 1]();
}

static void LCEnqueue(dispatch_block_t forward, dispatch_block_t deny);

static void LCPresentPrompt(void) {
    LCMarkLocationAsked();
    if (gDenied || gForwarded || gPromptWindow || gSceneObserver) return;
    UIWindowScene *scene = nil;
    for (UIScene *candidate in UIApplication.sharedApplication.connectedScenes) {
        if ([candidate isKindOfClass:UIWindowScene.class] && candidate.activationState == UISceneActivationStateForegroundActive) {
            scene = (UIWindowScene *)candidate;
            break;
        }
    }
    if (!scene) {
        // Requests made during launch wait until the guest's scene is on screen.
        gSceneObserver = [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            [NSNotificationCenter.defaultCenter removeObserver:gSceneObserver];
            gSceneObserver = nil;
            LCPresentPrompt();
        }];
        return;
    }
    NSDictionary *info = NSBundle.mainBundle.infoDictionary;
    NSString *name = info[@"CFBundleDisplayName"] ?: info[@"CFBundleName"] ?: NSUserDefaults.lcGuestAppId;
    NSString *message = [NSString stringWithFormat:@"“%@”请求使用你的位置。\n交给系统：本次启动内由系统决定，LiveContainer 已有的授权会直接生效。\n永久拒绝：之后该应用的位置请求都不会再到达系统，可在应用设置中修改。", name];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"位置权限" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"交给系统" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) { LCResolvePrompt(YES); }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"永久拒绝" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) { LCResolvePrompt(NO); }]];
    gPreviousKeyWindow = scene.keyWindow;
    gPromptWindow = [[UIWindow alloc] initWithWindowScene:scene];
    gPromptWindow.windowLevel = UIWindowLevelAlert + 1;
    gPromptWindow.rootViewController = [UIViewController new];
    [gPromptWindow makeKeyAndVisible];
    [gPromptWindow.rootViewController presentViewController:alert animated:YES completion:nil];
}

static void LCQueue(dispatch_block_t forward, dispatch_block_t deny) {
    [gPending addObject:@[forward, deny]];
    LCPresentPrompt();
}

static void LCEnqueue(dispatch_block_t forward, dispatch_block_t deny) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gDenied) { deny(); return; }
        if (gForwarded) { forward(); return; }
        LCQueue(forward, deny);
    });
}

static void LCGateRequest(CLLocationManager *manager, void (*request)(id, SEL), SEL cmd) {
    // A denied app behaves as if the system had already denied it: requesting again changes nothing.
    if (gDenied) return;
    if (gForwarded) { request(manager, cmd); return; }
    LCEnqueue(^{
        request(manager, cmd);
        // With an existing LiveContainer authorization the system skips its prompt and callback,
        // but until now the guest was told "not determined".
        if (orig_authorizationStatus(manager, @selector(authorizationStatus)) != kCLAuthorizationStatusNotDetermined) {
            LCNotifyAuthorizationChange(manager);
        }
    }, ^{
        LCNotifyAuthorizationChange(manager);
    });
}

static void LCGateUse(CLLocationManager *manager, dispatch_block_t start, BOOL failWhenDenied) {
    dispatch_block_t deny = ^{ if (failWhenDenied) LCFailWithDenied(manager); };
    if (gDenied) { deny(); return; }
    if (gForwarded) { start(); return; }
    LCEnqueue(start, deny);
}

static CLAuthorizationStatus hook_authorizationStatus(id self, SEL _cmd) {
    return LCGuestStatus(orig_authorizationStatus(self, _cmd));
}

static CLAuthorizationStatus hook_classAuthorizationStatus(id self, SEL _cmd) {
    return LCGuestStatus(orig_classAuthorizationStatus(self, _cmd));
}

static void hook_requestWhenInUseAuthorization(id self, SEL _cmd) {
    LCGateRequest(self, orig_requestWhenInUseAuthorization, _cmd);
}

static void hook_requestAlwaysAuthorization(id self, SEL _cmd) {
    LCGateRequest(self, orig_requestAlwaysAuthorization, _cmd);
}

static void hook_startUpdatingLocation(id self, SEL _cmd) {
    LCGateUse(self, ^{ orig_startUpdatingLocation(self, _cmd); }, YES);
}

static void hook_requestLocation(id self, SEL _cmd) {
    LCGateUse(self, ^{ orig_requestLocation(self, _cmd); }, YES);
}

static void hook_startMonitoringSignificantLocationChanges(id self, SEL _cmd) {
    LCGateUse(self, ^{ orig_startMonitoringSignificantLocationChanges(self, _cmd); }, NO);
}

static void hook_startMonitoringVisits(id self, SEL _cmd) {
    LCGateUse(self, ^{ orig_startMonitoringVisits(self, _cmd); }, NO);
}

static void hook_startMonitoringForRegion(id self, SEL _cmd, CLRegion *region) {
    LCGateUse(self, ^{ orig_startMonitoringForRegion(self, _cmd, region); }, NO);
}

static CLLocation *hook_location(id self, SEL _cmd) {
    return !gDenied && gForwarded ? orig_location(self, _cmd) : nil;
}

// WiFi SSID/BSSID uses the host app's location authorization on iOS.
static void hook_fetchCurrentWithCompletionHandler(id self, SEL _cmd, void (^completionHandler)(NEHotspotNetwork *)) {
    if (gDenied) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (completionHandler) completionHandler(nil); });
        return;
    }
    if (!orig_fetchCurrentWithCompletionHandler) {
        if (completionHandler) completionHandler(nil);
        return;
    }
    if (gForwarded) { orig_fetchCurrentWithCompletionHandler(self, _cmd, completionHandler); return; }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gDenied) {
            if (completionHandler) completionHandler(nil);
            return;
        }
        if (gForwarded) {
            orig_fetchCurrentWithCompletionHandler(self, _cmd, completionHandler);
            return;
        }
        LCQueue(^{
            orig_fetchCurrentWithCompletionHandler(self, _cmd, completionHandler);
        }, ^{
            if (completionHandler) completionHandler(nil);
        });
    });
}

static CFDictionaryRef hook_CNCopyCurrentNetworkInfo(CFStringRef interfaceName) {
    if (gDenied) return NULL;
    if (gForwarded) return orig_CNCopyCurrentNetworkInfo ? orig_CNCopyCurrentNetworkInfo(interfaceName) : NULL;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!gDenied && !gForwarded) LCPresentPrompt();
    });
    return NULL;
}

void LCLocationGateHooksInit(void) {
    if (NSUserDefaults.isSideStore || !NSUserDefaults.lcGuestAppId) return;
    gAsked = NO;
    gDenied = [NSFileManager.defaultManager fileExistsAtPath:LCMarkerPath(@"LCLocationDenied")];
    // CoreLocation is normally loaded with the guest executable, after these hooks are installed.
    dlopen("/System/Library/Frameworks/CoreLocation.framework/CoreLocation", RTLD_LAZY);
    dlopen("/System/Library/Frameworks/NetworkExtension.framework/NetworkExtension", RTLD_LAZY);
    dlopen("/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration", RTLD_LAZY);
    Class managerClass = NSClassFromString(@"CLLocationManager");
    if (!managerClass || !class_getInstanceMethod(managerClass, @selector(authorizationStatus))) {
        LCDebugLog(@"LocationGate", @"CLLocationManager unavailable denied=%d", gDenied);
        return;
    }
    gPending = [NSMutableArray new];
    struct { __unsafe_unretained Class cls; SEL sel; IMP hook; IMP *orig; } hooks[] = {
        {managerClass, @selector(authorizationStatus), (IMP)hook_authorizationStatus, (IMP *)&orig_authorizationStatus},
        {object_getClass(managerClass), @selector(authorizationStatus), (IMP)hook_classAuthorizationStatus, (IMP *)&orig_classAuthorizationStatus},
        {managerClass, @selector(requestWhenInUseAuthorization), (IMP)hook_requestWhenInUseAuthorization, (IMP *)&orig_requestWhenInUseAuthorization},
        {managerClass, @selector(requestAlwaysAuthorization), (IMP)hook_requestAlwaysAuthorization, (IMP *)&orig_requestAlwaysAuthorization},
        {managerClass, @selector(startUpdatingLocation), (IMP)hook_startUpdatingLocation, (IMP *)&orig_startUpdatingLocation},
        {managerClass, @selector(requestLocation), (IMP)hook_requestLocation, (IMP *)&orig_requestLocation},
        {managerClass, @selector(startMonitoringSignificantLocationChanges), (IMP)hook_startMonitoringSignificantLocationChanges, (IMP *)&orig_startMonitoringSignificantLocationChanges},
        {managerClass, @selector(startMonitoringVisits), (IMP)hook_startMonitoringVisits, (IMP *)&orig_startMonitoringVisits},
        {managerClass, @selector(startMonitoringForRegion:), (IMP)hook_startMonitoringForRegion, (IMP *)&orig_startMonitoringForRegion},
        {managerClass, @selector(location), (IMP)hook_location, (IMP *)&orig_location},
    };
    for (size_t i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        Method method = class_getInstanceMethod(hooks[i].cls, hooks[i].sel);
        if (method) *hooks[i].orig = method_setImplementation(method, hooks[i].hook);
    }

    Class hotspotClass = NSClassFromString(@"NEHotspotNetwork");
    Method fetchCurrent = class_getClassMethod(hotspotClass, @selector(fetchCurrentWithCompletionHandler:));
    if (fetchCurrent) {
        orig_fetchCurrentWithCompletionHandler = (void *)method_setImplementation(fetchCurrent, (IMP)hook_fetchCurrentWithCompletionHandler);
    }
    void *networkInfo = dlsym(RTLD_DEFAULT, "CNCopyCurrentNetworkInfo");
    if (networkInfo) {
        orig_CNCopyCurrentNetworkInfo = networkInfo;
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, networkInfo, hook_CNCopyCurrentNetworkInfo, nil);
    }
    LCDebugLog(@"LocationGate", @"installed asked=%d denied=%d hotspot=%d captive=%d", gAsked, gDenied, fetchCurrent != NULL, networkInfo != NULL);
}
