#import "LCGuestURLRouter.h"
#import "LCDebugLog.h"
#import "LCSharedUtils.h"
#import "UIKitPrivate.h"
#import "utils.h"
#import "Tweaks.h"
#include <math.h>
#include <os/lock.h>
#include <sys/stat.h>

// shortcut: Keep one callback target for 15 minutes; track requests separately if concurrent login flows are needed.
static NSDictionary *returnTarget;
static NSDate *returnDate;
static BOOL initialURLDelivered;
static char LCGuestContextKey, LCGuestSourceKey;

static BOOL LCValidComponent(NSString *value) {
    return value.length && [value isEqualToString:value.lastPathComponent] && ![@[@".", @".."] containsObject:value];
}

static BOOL LCIsGuestScheme(NSString *scheme) {
    return scheme.length && ![@[@"http", @"https", @"file", @"sidestore"] containsObject:scheme.lowercaseString] &&
        ![LCSharedUtils isValidLCScheme:scheme];
}

static NSArray *LCSchemes(NSDictionary *info) {
    NSMutableArray *schemes = [NSMutableArray new];
    id types = info[@"CFBundleURLTypes"];
    if (![types isKindOfClass:NSArray.class]) return schemes;
    for (id type in types) {
        if (![type isKindOfClass:NSDictionary.class]) continue;
        id values = type[@"CFBundleURLSchemes"];
        if (![values isKindOfClass:NSArray.class]) continue;
        for (id scheme in values) {
            if ([scheme isKindOfClass:NSString.class] && LCIsGuestScheme(scheme)) [schemes addObject:[scheme lowercaseString]];
        }
    }
    return schemes;
}

static NSSet<NSString *> *LCOwnGuestSchemes(void) {
    static os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    static NSString *cachedBundlePath;
    static NSDictionary *cachedInfo;
    static NSSet<NSString *> *cachedSchemes;

    NSBundle *mainBundle = NSBundle.mainBundle;
    NSString *bundlePath = mainBundle.bundlePath;
    NSDictionary *info = mainBundle.infoDictionary;

    os_unfair_lock_lock(&lock);
    if (cachedSchemes &&
        cachedInfo == info &&
        (cachedBundlePath == bundlePath || [cachedBundlePath isEqualToString:bundlePath])) {
        NSSet<NSString *> *result = cachedSchemes;
        os_unfair_lock_unlock(&lock);
        return result;
    }
    os_unfair_lock_unlock(&lock);

    NSSet<NSString *> *schemes = [NSSet setWithArray:LCSchemes(info)];

    os_unfair_lock_lock(&lock);
    cachedBundlePath = [bundlePath copy];
    cachedInfo = info;
    cachedSchemes = schemes;
    os_unfair_lock_unlock(&lock);
    return schemes;
}

static BOOL LCOwnsGuestURL(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    return LCIsGuestScheme(scheme) && [LCOwnGuestSchemes() containsObject:scheme];
}

static NSArray<NSString *> *LCGuestRoots(void) {
    NSMutableArray *roots = [NSMutableArray new];
    NSString *home = @(getenv("LC_HOME_PATH") ?: "");
    if (home.length) [roots addObject:[home stringByAppendingPathComponent:@"Documents/Applications"]];
    static NSURL *primaryDocuments;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSData *bookmark = [NSUserDefaults.lcSharedDefaults dataForKey:@"LCLaunchExtensionPrivateDocBookmark"];
        if (bookmark) {
            BOOL stale = NO;
            NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:(1UL << 10) relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
            if ([url startAccessingSecurityScopedResource]) primaryDocuments = url;
        }
    });
    NSString *primary = [primaryDocuments.path stringByAppendingPathComponent:@"Applications"];
    if (primary && ![roots containsObject:primary]) [roots addObject:primary];
    NSString *shared = [[[LCSharedUtils appGroupPath] path] stringByAppendingPathComponent:@"LiveContainer/Applications"];
    if (shared && ![roots containsObject:shared]) [roots addObject:shared];
    NSMutableOrderedSet *resolved = [NSMutableOrderedSet new];
    for (NSString *root in roots) [resolved addObject:root.stringByResolvingSymlinksInPath];
    return resolved.array;
}

typedef struct {
    BOOL exists;
    dev_t dev;
    ino_t ino;
    off_t size;
    struct timespec mtime;
    struct timespec ctime;
} LCFileStatSignature;

static LCFileStatSignature LCStatSignatureForPath(NSString *path) {
    LCFileStatSignature sig = {};
    const char *cpath = path.fileSystemRepresentation;
    if (!cpath || cpath[0] == '\0') return sig;
    struct stat st;
    if (stat(cpath, &st) != 0) return sig;
    sig.exists = YES;
    sig.dev = st.st_dev;
    sig.ino = st.st_ino;
    sig.size = st.st_size;
    sig.mtime = st.st_mtimespec;
    sig.ctime = st.st_ctimespec;
    return sig;
}

static BOOL LCFileStatSignatureEqual(LCFileStatSignature a, LCFileStatSignature b) {
    if (a.exists != b.exists) return NO;
    if (!a.exists) return YES;
    return a.dev == b.dev &&
           a.ino == b.ino &&
           a.size == b.size &&
           a.mtime.tv_sec == b.mtime.tv_sec &&
           a.mtime.tv_nsec == b.mtime.tv_nsec &&
           a.ctime.tv_sec == b.ctime.tv_sec &&
           a.ctime.tv_nsec == b.ctime.tv_nsec;
}

@interface LCSharedGuestAppEntry : NSObject
@property (nonatomic, copy) NSString *bundleName;
@property (nonatomic, copy) NSString *bundlePath;
@property (nonatomic, copy) NSString *infoPath;
@property (nonatomic, copy) NSString *appInfoPath;
@property (nonatomic) LCFileStatSignature infoStat;
@property (nonatomic) LCFileStatSignature appInfoStat;
@property (nonatomic, copy) NSSet<NSString *> *schemes;
@property (nonatomic) BOOL hasAppInfo;
@property (nonatomic, copy) NSArray<NSString *> *containers;
@end

@implementation LCSharedGuestAppEntry
@end

static id LCSharedGuestIndexLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSObject new];
    });
    return lock;
}

static NSString *sCachedRawAppGroupPath;
static NSString *sCachedSharedRoot;
static LCFileStatSignature sCachedRootStat;
static NSArray<LCSharedGuestAppEntry *> *sOrderedSharedEntries;
static NSDictionary<NSString *, LCSharedGuestAppEntry *> *sSharedEntriesByBundle;
static NSDictionary<NSString *, NSArray<LCSharedGuestAppEntry *> *> *sSharedEntriesByScheme;

static NSSet<NSString *> *LCReadSchemesAtPath(NSString *infoPath, LCFileStatSignature statSig) {
    if (!statSig.exists) return [NSSet set];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
    return [info isKindOfClass:NSDictionary.class] ? [NSSet setWithArray:LCSchemes(info)] : [NSSet set];
}

static void LCReadContainersAtPath(NSString *appInfoPath, LCFileStatSignature statSig, BOOL *outHasAppInfo, NSArray<NSString *> **outContainers) {
    if (!statSig.exists) {
        *outHasAppInfo = NO;
        *outContainers = @[];
        return;
    }
    NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:appInfoPath];
    if (![settings isKindOfClass:NSDictionary.class]) {
        *outHasAppInfo = NO;
        *outContainers = @[];
        return;
    }
    NSMutableArray<NSString *> *containers = [NSMutableArray new];
    id defaultContainer = settings[@"LCDataUUID"];
    if ([defaultContainer isKindOfClass:NSString.class]) {
        [containers addObject:defaultContainer];
    }
    id listedContainers = settings[@"LCContainers"];
    if ([listedContainers isKindOfClass:NSArray.class]) {
        for (id entry in listedContainers) {
            if (![entry isKindOfClass:NSDictionary.class]) continue;
            id folder = entry[@"folderName"];
            if ([folder isKindOfClass:NSString.class] && ![containers containsObject:folder]) {
                [containers addObject:folder];
            }
        }
    }
    *outHasAppInfo = YES;
    *outContainers = [containers copy];
}

static void LCRebuildSharedSchemeIndexLocked(void) {
    NSMutableDictionary<NSString *, NSMutableArray<LCSharedGuestAppEntry *> *> *byScheme = [NSMutableDictionary new];
    for (LCSharedGuestAppEntry *entry in sOrderedSharedEntries) {
        for (NSString *scheme in entry.schemes) {
            NSMutableArray<LCSharedGuestAppEntry *> *bucket = byScheme[scheme];
            if (!bucket) {
                bucket = [NSMutableArray new];
                byScheme[scheme] = bucket;
            }
            [bucket addObject:entry];
        }
    }
    NSMutableDictionary<NSString *, NSArray<LCSharedGuestAppEntry *> *> *frozen = [NSMutableDictionary dictionaryWithCapacity:byScheme.count];
    [byScheme enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSMutableArray<LCSharedGuestAppEntry *> *value, BOOL *stop) {
        frozen[key] = [value copy];
    }];
    sSharedEntriesByScheme = [frozen copy];
}

static LCSharedGuestAppEntry *LCBuildOrReuseSharedEntry(NSString *bundleName,
                                                        NSString *sharedRoot,
                                                        LCSharedGuestAppEntry *existing,
                                                        LCFileStatSignature infoStat,
                                                        LCFileStatSignature appInfoStat,
                                                        BOOL *outSchemesChanged) {
    BOOL infoMatches = existing && LCFileStatSignatureEqual(existing.infoStat, infoStat);
    BOOL appInfoMatches = existing && LCFileStatSignatureEqual(existing.appInfoStat, appInfoStat);
    if (infoMatches && appInfoMatches) {
        return existing;
    }
    LCSharedGuestAppEntry *updated = [LCSharedGuestAppEntry new];
    updated.bundleName = bundleName;
    if (existing) {
        updated.bundlePath = existing.bundlePath;
        updated.infoPath = existing.infoPath;
        updated.appInfoPath = existing.appInfoPath;
    } else {
        NSString *bundlePath = [sharedRoot stringByAppendingPathComponent:bundleName];
        updated.bundlePath = bundlePath;
        updated.infoPath = [bundlePath stringByAppendingPathComponent:@"Info.plist"];
        updated.appInfoPath = [bundlePath stringByAppendingPathComponent:@"LCAppInfo.plist"];
    }
    updated.infoStat = infoStat;
    updated.appInfoStat = appInfoStat;
    if (infoMatches) {
        updated.schemes = existing.schemes;
    } else {
        updated.schemes = LCReadSchemesAtPath(updated.infoPath, infoStat);
        if (outSchemesChanged) *outSchemesChanged = YES;
    }
    if (appInfoMatches) {
        updated.hasAppInfo = existing.hasAppInfo;
        updated.containers = existing.containers;
    } else {
        BOOL hasAppInfo = NO;
        NSArray<NSString *> *containers = @[];
        LCReadContainersAtPath(updated.appInfoPath, appInfoStat, &hasAppInfo, &containers);
        updated.hasAppInfo = hasAppInfo;
        updated.containers = containers;
    }
    return updated;
}

static NSArray<NSDictionary *> *LCCandidatesForGuestScheme(NSString *scheme) {
    if (!scheme.length) return @[];
    NSString *rawGroupPath = LCSharedUtils.appGroupPath.path;
    if (!rawGroupPath.length) return @[];

    @synchronized (LCSharedGuestIndexLock()) {
        if (!sCachedSharedRoot || ![sCachedRawAppGroupPath isEqualToString:rawGroupPath]) {
            sCachedRawAppGroupPath = [rawGroupPath copy];
            sCachedSharedRoot = [rawGroupPath stringByAppendingPathComponent:@"LiveContainer/Applications"].stringByResolvingSymlinksInPath;
            sCachedRootStat = (LCFileStatSignature){};
            sOrderedSharedEntries = nil;
            sSharedEntriesByBundle = nil;
            sSharedEntriesByScheme = nil;
        }
        NSString *sharedRoot = sCachedSharedRoot;
        if (!sharedRoot.length) return @[];

        LCFileStatSignature currentRootStat = LCStatSignatureForPath(sharedRoot);
        if (!currentRootStat.exists) {
            sCachedRootStat = currentRootStat;
            sOrderedSharedEntries = @[];
            sSharedEntriesByBundle = @{};
            sSharedEntriesByScheme = @{};
            return @[];
        }

        if (!sOrderedSharedEntries || !LCFileStatSignatureEqual(currentRootStat, sCachedRootStat)) {
            NSArray<NSString *> *names = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:sharedRoot error:nil] sortedArrayUsingSelector:@selector(compare:)];
            NSMutableArray<LCSharedGuestAppEntry *> *ordered = [NSMutableArray arrayWithCapacity:names.count];
            NSMutableDictionary<NSString *, LCSharedGuestAppEntry *> *byBundle = [NSMutableDictionary dictionaryWithCapacity:names.count];
            for (NSString *name in names) {
                LCSharedGuestAppEntry *existing = sSharedEntriesByBundle[name];
                NSString *infoPath = existing ? existing.infoPath : [[sharedRoot stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"Info.plist"];
                NSString *appInfoPath = existing ? existing.appInfoPath : [[sharedRoot stringByAppendingPathComponent:name] stringByAppendingPathComponent:@"LCAppInfo.plist"];
                LCFileStatSignature infoStat = LCStatSignatureForPath(infoPath);
                LCFileStatSignature appInfoStat = LCStatSignatureForPath(appInfoPath);
                LCSharedGuestAppEntry *entry = LCBuildOrReuseSharedEntry(name, sharedRoot, existing, infoStat, appInfoStat, NULL);
                [ordered addObject:entry];
                byBundle[name] = entry;
            }
            sCachedRootStat = currentRootStat;
            sOrderedSharedEntries = [ordered copy];
            sSharedEntriesByBundle = [byBundle copy];
            LCRebuildSharedSchemeIndexLocked();
        } else {
            NSArray<LCSharedGuestAppEntry *> *matched = sSharedEntriesByScheme[scheme];
            if (!matched.count) return @[];

            NSMutableArray<LCSharedGuestAppEntry *> *mutableOrdered = nil;
            NSMutableDictionary<NSString *, LCSharedGuestAppEntry *> *mutableByBundle = nil;
            for (LCSharedGuestAppEntry *entry in matched) {
                LCFileStatSignature infoStat = LCStatSignatureForPath(entry.infoPath);
                LCFileStatSignature appInfoStat = LCStatSignatureForPath(entry.appInfoPath);
                LCSharedGuestAppEntry *refreshed = LCBuildOrReuseSharedEntry(entry.bundleName, sharedRoot, entry, infoStat, appInfoStat, NULL);
                if (refreshed != entry) {
                    if (!mutableOrdered) mutableOrdered = [sOrderedSharedEntries mutableCopy];
                    if (!mutableByBundle) mutableByBundle = [sSharedEntriesByBundle mutableCopy];
                    NSUInteger idx = [mutableOrdered indexOfObjectIdenticalTo:entry];
                    if (idx != NSNotFound) mutableOrdered[idx] = refreshed;
                    mutableByBundle[refreshed.bundleName] = refreshed;
                }
            }
            if (mutableOrdered) {
                sOrderedSharedEntries = [mutableOrdered copy];
                sSharedEntriesByBundle = [mutableByBundle copy];
                LCRebuildSharedSchemeIndexLocked();
            }
        }

        NSArray<LCSharedGuestAppEntry *> *matched = sSharedEntriesByScheme[scheme];
        if (!matched.count) return @[];
        NSMutableArray<NSDictionary *> *snapshot = [NSMutableArray arrayWithCapacity:matched.count];
        for (LCSharedGuestAppEntry *entry in matched) {
            [snapshot addObject:@{
                @"bundle": entry.bundleName,
                @"hasAppInfo": @(entry.hasAppInfo),
                @"containers": entry.containers ?: @[]
            }];
        }
        return [snapshot copy];
    }
}

static BOOL LCHasSharedTargetForURL(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    if (!LCIsGuestScheme(scheme)) return NO;
    for (NSDictionary *entry in LCCandidatesForGuestScheme(scheme)) {
        if ([entry[@"hasAppInfo"] boolValue]) return YES;
    }
    return NO;
}

static NSDictionary *LCTargetForURL(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    if (!LCIsGuestScheme(scheme)) return nil;
    BOOL returning = returnTarget && -returnDate.timeIntervalSinceNow < 900 && [returnTarget[@"schemes"] containsObject:scheme];
    NSDictionary *firstTarget, *runningTarget;
    for (NSDictionary *entry in LCCandidatesForGuestScheme(scheme)) {
        if (![entry[@"hasAppInfo"] boolValue]) continue;
        NSString *name = entry[@"bundle"];
        NSArray<NSString *> *containers = entry[@"containers"];
        for (NSString *folder in containers) {
            NSDictionary *target = @{@"bundle": name, @"container": folder};
            // Replies still return to the specific container that initiated the request.
            if (returning && [returnTarget[@"bundle"] isEqualToString:name] && [returnTarget[@"container"] isEqualToString:folder]) {
                LCDebugLog(@"GuestURL", @"resolve scheme=%@ result=callback bundle=%@ container=%@", scheme, name, folder);
                return target;
            }
            if (!runningTarget && [LCSharedUtils getContainerUsingLCSchemeWithFolderName:folder]) runningTarget = target;
        }
        if (!firstTarget) firstTarget = @{@"bundle": name, @"container": containers.firstObject ?: @""};
    }
    NSDictionary *target = runningTarget ?: firstTarget;
    LCDebugLog(@"GuestURL", @"resolve scheme=%@ result=%@ bundle=%@ container=%@", scheme, runningTarget ? @"running" : target ? @"installed" : @"not-installed", target[@"bundle"] ?: @"none", target[@"container"] ?: @"none");
    return target;
}

static void LCRouteError(NSString *message) {
    LCDebugLog(@"GuestURL", @"error=%@", message);
    UIViewController *vc = nil;
    for (UIWindowScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class] || scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in scene.windows) if (window.isKeyWindow) vc = window.rootViewController;
    }
    while (vc.presentedViewController) vc = vc.presentedViewController;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"应用间跳转" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:alert animated:YES completion:nil];
}

@implementation LCGuestURLRouter
+ (BOOL)canRouteURL:(NSURL *)url {
    return !NSUserDefaults.isSideStore && (LCOwnsGuestURL(url) || LCHasSharedTargetForURL(url));
}

+ (NSDictionary *)requestForURL:(NSURL *)url {
    if (![url.scheme.lowercaseString isEqualToString:NSUserDefaults.lcAppUrlScheme.lowercaseString] ||
        ![url.host isEqualToString:@"guest-route"]) return nil;
    NSMutableDictionary *values = [NSMutableDictionary new];
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems) {
        if (!item.value || values[item.name]) return nil;
        values[item.name] = item.value;
    }
    NSString *bundle = values[@"bundle-name"], *container = values[@"container-folder-name"];
    NSData *data = [[NSData alloc] initWithBase64EncodedString:values[@"open-url"] ?: @"" options:0];
    NSString *original = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    // A never-launched app gets its first data container from runApp.
    if (!LCValidComponent(bundle) || (container && !LCValidComponent(container)) ||
        !original.length || !LCIsGuestScheme([NSURL URLWithString:original].scheme)) return nil;
    values[@"url"] = original;
    return values;
}
@end

static void LCSendGuestURL(NSURL *url, NSDictionary *target, void (^completion)(BOOL)) {
    NSString *container = target[@"container"];
    NSString *running = container.length ? [LCSharedUtils getContainerUsingLCSchemeWithFolderName:container] : nil;
    NSString *destination = running.stringByDeletingPathExtension;
    if (!destination) {
        for (NSString *scheme in [LCSharedUtils lcUrlSchemes]) {
            if ([scheme isEqualToString:NSUserDefaults.lcAppUrlScheme] ||
                [LCSharedUtils isLCSchemeInUse:scheme] || [LCSharedUtils isLCSchemeInUse:[scheme stringByAppendingString:@".liveprocess"]]) continue;
            if ([NSUserDefaults.lcSharedDefaults stringForKey:@"LCLaunchExtensionBundleID"] &&
                [[NSUserDefaults.lcSharedDefaults stringForKey:@"LCLaunchExtensionScheme"] isEqualToString:scheme] &&
                fabs([[NSUserDefaults.lcSharedDefaults objectForKey:@"LCLaunchExtensionLaunchDate"] timeIntervalSinceNow]) < 3) continue;
            if ([LCSharedUtils canOpenLCScheme:scheme]) { destination = scheme; break; }
        }
    }
    if (!destination) {
        LCRouteError(@"没有可用的 LiveContainer，请安装更多 LiveContainer 实例或退出其中正在运行的应用后重试。");
        LCDebugLog(@"GuestURL", @"send scheme=%@ bundle=%@ result=no-available-host", url.scheme.lowercaseString, target[@"bundle"]);
        if (completion) completion(NO);
        return;
    }
    NSURLComponents *control = [NSURLComponents new];
    control.scheme = destination;
    control.host = @"guest-route";
    NSMutableArray *query = [NSMutableArray arrayWithArray:@[
        [NSURLQueryItem queryItemWithName:@"bundle-name" value:target[@"bundle"]],
        [NSURLQueryItem queryItemWithName:@"open-url" value:[[url.absoluteString dataUsingEncoding:NSUTF8StringEncoding] base64EncodedStringWithOptions:0]],
        [NSURLQueryItem queryItemWithName:@"source-bundle" value:NSBundle.mainBundle.bundlePath.lastPathComponent],
        [NSURLQueryItem queryItemWithName:@"source-container" value:@(getenv("HOME")).lastPathComponent]]];
    if (container.length) [query addObject:[NSURLQueryItem queryItemWithName:@"container-folder-name" value:container]];
    control.queryItems = query;
    LCDebugLog(@"GuestURL", @"send scheme=%@ bundle=%@ destination=%@", url.scheme.lowercaseString, target[@"bundle"], destination);
    [UIApplication.sharedApplication openURL:control.URL options:@{} completionHandler:completion];
}

@interface UIOpenURLContext (LCGuestURLRouter)
- (instancetype)initWithURL:(NSURL *)url options:(UISceneOpenURLOptions *)options;
- (NSURL *)lc_guest_URL;
- (UISceneOpenURLOptions *)lc_guest_options;
@end

@interface UISceneOpenURLOptions (LCGuestURLRouter)
+ (instancetype)_optionsFromDictionary:(NSDictionary *)options;
@end

static UIScene *LCForegroundGuestScene(UIApplication *app) {
    UIScene *scene = nil;
    for (UIScene *candidate in app.connectedScenes) {
        if (candidate.activationState == UISceneActivationStateForegroundActive) {
            if ([candidate isKindOfClass:UIWindowScene.class] && ((UIWindowScene *)candidate).keyWindow) {
                scene = candidate;
                break;
            }
            if (!scene || scene.activationState != UISceneActivationStateForegroundActive) scene = candidate;
        } else if (!scene && candidate.activationState == UISceneActivationStateForegroundInactive) {
            scene = candidate;
        }
    }
    return scene;
}

static BOOL LCGuestUsesScenes(void) {
    return NSBundle.mainBundle.infoDictionary[@"UIApplicationSceneManifest"] != nil;
}

static BOOL LCOpenGuestAppDelegateURL(UIApplication *app, NSURL *url, NSString *source) {
    id<UIApplicationDelegate> delegate = app.delegate;
    if ([delegate respondsToSelector:@selector(application:openURL:options:)]) {
        return [delegate application:app openURL:url options:source ? @{UIApplicationOpenURLOptionsSourceApplicationKey: source} : @{}];
    }
    if ([delegate respondsToSelector:@selector(application:openURL:sourceApplication:annotation:)]) {
        return [delegate application:app openURL:url sourceApplication:source annotation:nil];
    }
    return NO;
}

static BOOL LCOpenOwnGuestURL(NSURL *url, UIScene *scene) {
    UIApplication *app = UIApplication.sharedApplication;
    if (!scene) scene = LCForegroundGuestScene(app);
    NSString *source = NSUserDefaults.lcGuestAppId;
    id<UISceneDelegate> sceneDelegate = scene.delegate;
    if (sceneDelegate || LCGuestUsesScenes()) {
        if (![sceneDelegate respondsToSelector:@selector(scene:openURLContexts:)] ||
            ![UIOpenURLContext instancesRespondToSelector:@selector(initWithURL:options:)] ||
            ![UISceneOpenURLOptions respondsToSelector:@selector(_optionsFromDictionary:)]) return NO;
        UISceneOpenURLOptions *sceneOptions = [UISceneOpenURLOptions _optionsFromDictionary:
            @{UIApplicationLaunchOptionsSourceApplicationKey: source}];
        if (!sceneOptions) return NO;
        UIOpenURLContext *context = [[UIOpenURLContext alloc] initWithURL:url options:sceneOptions];
        if (!context) return NO;
        [sceneDelegate scene:scene openURLContexts:[NSSet setWithObject:context]];
        return YES;
    }

    return LCOpenGuestAppDelegateURL(app, url, source);
}

static BOOL LCRouteGuestURL(NSURL *url, UIScene *scene, BOOL universalLinksOnly, void (^completion)(BOOL)) {
    LCDebugLog(@"GuestURL", @"openURL scheme=%@", url.scheme.lowercaseString ?: @"(none)");
    if (LCOwnsGuestURL(url)) {
        // The system registers the LC host, not the running guest's scheme.
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL delivered = !universalLinksOnly && LCOpenOwnGuestURL(url, scene);
            LCDebugLog(@"GuestURL", @"self-open scheme=%@ delivered=%d", url.scheme.lowercaseString, delivered);
            if (completion) completion(delivered);
        });
        return YES;
    }
    NSDictionary *target = LCTargetForURL(url);
    if (!target) return NO;
    dispatch_async(dispatch_get_main_queue(), ^{ LCSendGuestURL(url, target, completion); });
    return YES;
}

static NSURL *LCDecodeGuestURL(NSURL *url, NSString **source) {
    NSDictionary *request = [LCGuestURLRouter requestForURL:url];
    if (!request) return nil;
    NSURL *original = [NSURL URLWithString:request[@"url"]];
    if (![request[@"bundle-name"] isEqualToString:NSBundle.mainBundle.bundlePath.lastPathComponent] ||
        (request[@"container-folder-name"] && ![request[@"container-folder-name"] isEqualToString:@(getenv("HOME")).lastPathComponent]) ||
        ![LCOwnGuestSchemes() containsObject:original.scheme.lowercaseString]) return nil;
    NSString *fromContainer = request[@"source-container"];
    NSString *fromBundle = request[@"source-bundle"];
    NSBundle *sourceBundle;
    NSDictionary *settings;
    if (LCValidComponent(fromBundle) && LCValidComponent(fromContainer)) for (NSString *root in LCGuestRoots()) {
        NSString *path = [root stringByAppendingPathComponent:fromBundle];
        NSDictionary *candidate = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"LCAppInfo.plist"]];
        BOOL known = [candidate[@"LCDataUUID"] isEqualToString:fromContainer];
        for (NSDictionary *entry in candidate[@"LCContainers"]) if ([entry[@"folderName"] isEqualToString:fromContainer]) known = YES;
        if (known) { sourceBundle = [NSBundle bundleWithPath:path]; settings = candidate; break; }
    }
    if (sourceBundle) {
        returnTarget = @{@"bundle": fromBundle, @"container": fromContainer,
                         @"schemes": LCSchemes(sourceBundle.infoDictionary),
                         @"identifier": settings[@"LCOrignalBundleIdentifier"] ?: sourceBundle.bundleIdentifier ?: @""};
        returnDate = NSDate.date;
        *source = returnTarget[@"identifier"];
        LCDebugLog(@"GuestURL", @"receive scheme=%@ source=%@ target=%@", original.scheme.lowercaseString, *source, NSUserDefaults.lcGuestAppId);
    } else {
        LCDebugLog(@"GuestURL", @"receive scheme=%@ rejected=unknown-source", original.scheme.lowercaseString);
        return nil;
    }
    return original;
}

static NSURL *LCURLFromValue(id value) {
    if ([value isKindOfClass:NSURL.class]) return value;
    if ([value isKindOfClass:NSString.class]) return [NSURL URLWithString:value];
    return nil;
}

static BOOL LCHandleGuestControlURL(NSURL *url) {
    return [LCSharedUtils handleGuestStopURL:url] ||
        ([LCSharedUtils isReturnToLibraryURL:url] &&
         [LCSharedUtils handleReturnToLibraryURL:url] != LCReturnToLibraryResultNotHandled);
}

static BOOL LCIsGuestRouteEnvelope(NSURL *url) {
    return [url.scheme.lowercaseString isEqualToString:NSUserDefaults.lcAppUrlScheme.lowercaseString] &&
           [url.host isEqualToString:@"guest-route"];
}

static NSURL *LCGuestLaunchPayload(NSURL *url) {
    NSString *scheme = url.scheme.lowercaseString;
    if ([scheme isEqualToString:NSUserDefaults.lcAppUrlScheme.lowercaseString]) return nil;
    return (LCIsGuestScheme(scheme) || url.isFileURL || [scheme isEqualToString:@"http"] ||
            [scheme isEqualToString:@"https"]) ? url : nil;
}

// A launch addressed to another guest or another container is not an incoming payload.
static BOOL LCUnwrapLegacyGuestURL(NSURL *url, NSURL **payload) {
    if (![url.scheme.lowercaseString isEqualToString:NSUserDefaults.lcAppUrlScheme.lowercaseString]) return NO;
    BOOL launch = [url.host isEqualToString:@"livecontainer-launch"];
    if (!launch && ![url.host isEqualToString:@"open-url"]) return NO;
    NSString *bundle = nil, *container = nil, *encoded = nil;
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems) {
        if ([item.name isEqualToString:@"bundle-name"]) bundle = item.value;
        if ([item.name isEqualToString:@"container-folder-name"]) container = item.value;
        if ([item.name isEqualToString:launch ? @"open-url" : @"url"]) encoded = item.value;
    }
    if (launch) {
        if (![bundle isEqualToString:NSBundle.mainBundle.bundlePath.lastPathComponent]) return NO;
        NSString *targetContainer = container ?: NSUserDefaults.guestAppInfo[@"LCDataUUID"];
        if (![LCSharedUtils isCurrentGuestContainer:targetContainer]) return NO;
    }
    NSData *data = encoded.length ? [[NSData alloc] initWithBase64EncodedString:encoded options:0] : nil;
    NSString *value = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    *payload = LCGuestLaunchPayload(LCURLFromValue(value));
    return YES;
}

static NSURL *LCAccessSharedGuestFile(NSURL *url) {
    if (!url.isFileURL) return url;
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    NSString *key = @"LCLaunchExtensionFileBookmark";
    NSData *data = [defaults dataForKey:key];
    if (!data) return url;

    static NSMutableDictionary<NSString *, NSURL *> *scopedURLs;
    if (!scopedURLs) scopedURLs = [NSMutableDictionary new];
    NSURL *scoped = [NSURL URLByResolvingBookmarkData:data options:(1UL << 10)
                                       relativeToURL:nil bookmarkDataIsStale:NULL error:nil];
    NSString *path = url.URLByStandardizingPath.URLByResolvingSymlinksInPath.path;
    if (!scoped.isFileURL || ![scoped.URLByStandardizingPath.URLByResolvingSymlinksInPath.path isEqualToString:path]) return url;
    if (!scopedURLs[path]) {
        if (![scoped startAccessingSecurityScopedResource]) return url;
        // The guest may open the file after its URL callback returns.
        scopedURLs[path] = scoped;
    }
    if ([data isEqual:[defaults dataForKey:key]]) [defaults removeObjectForKey:key];
    return scopedURLs[path];
}

static BOOL LCContinueLegacyGuestWebURL(NSURL *url, NSURL *envelope, UIScene *scene) {
    NSString *scheme = url.scheme.lowercaseString;
    if (![scheme isEqualToString:@"https"] &&
        !([envelope.host isEqualToString:@"livecontainer-launch"] && [scheme isEqualToString:@"http"])) return NO;
    UIApplication *app = UIApplication.sharedApplication;
    if (!scene) scene = LCForegroundGuestScene(app);
    NSUserActivity *activity = [[NSUserActivity alloc] initWithActivityType:NSUserActivityTypeBrowsingWeb];
    activity.webpageURL = url;
    BOOL handled = NO;
    id<UISceneDelegate> sceneDelegate = scene.delegate;
    if (sceneDelegate || LCGuestUsesScenes()) {
        if ([sceneDelegate respondsToSelector:@selector(scene:continueUserActivity:)]) {
            [sceneDelegate scene:scene continueUserActivity:activity];
            handled = YES;
        }
    } else if ([app.delegate respondsToSelector:@selector(application:continueUserActivity:restorationHandler:)]) {
        handled = [app.delegate application:app continueUserActivity:activity restorationHandler:^(NSArray<id<UIUserActivityRestoring>> *objects) {
            for (id<UIUserActivityRestoring> object in objects) [object restoreUserActivityState:activity];
        }];
    }
    LCDebugLog(@"GuestURL", @"running-web-delivery scheme=%@ handled=%d", scheme, handled);
    return YES;
}

static NSDictionary *LCGuestContextRequest(UIOpenURLContext *context) {
    @synchronized (context) {
        NSDictionary *cached = objc_getAssociatedObject(context, &LCGuestContextKey);
        if (cached) return cached;
        NSURL *url = [context lc_guest_URL];
        if (![LCGuestURLRouter requestForURL:url]) return nil;
        NSString *source;
        NSURL *decoded = LCDecodeGuestURL(url, &source);
        cached = decoded ? @{@"url": decoded, @"source": source} : @{};
        objc_setAssociatedObject(context, &LCGuestContextKey, cached, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        return cached;
    }
}

@implementation UIOpenURLContext (LCGuestURLRouter)
- (NSURL *)lc_guest_URL {
    NSDictionary *request = LCGuestContextRequest(self);
    return request ? request[@"url"] : [self lc_guest_URL];
}
- (UISceneOpenURLOptions *)lc_guest_options {
    UISceneOpenURLOptions *options = [self lc_guest_options];
    NSDictionary *request = LCGuestContextRequest(self);
    if (request[@"source"]) objc_setAssociatedObject(options, &LCGuestSourceKey, request[@"source"], OBJC_ASSOCIATION_COPY_NONATOMIC);
    return options;
}
@end

@implementation UISceneOpenURLOptions (LCGuestURLRouter)
- (NSString *)lc_guest_sourceApplication {
    return objc_getAssociatedObject(self, &LCGuestSourceKey) ?: [self lc_guest_sourceApplication];
}
@end

@implementation UIApplication (LCGuestURLRouter)
- (BOOL)lc_guest_canOpenURL:(NSURL *)url {
    BOOL routed = [LCGuestURLRouter canRouteURL:url];
    BOOL result = routed || [self lc_guest_canOpenURL:url];
    if (LCIsGuestScheme(url.scheme)) LCLaunchLog(@"GuestURL", @"canOpenURL scheme=%@ guest=%d result=%d", url.scheme.lowercaseString, routed, result);
    return result;
}
- (void)lc_guest_openURL:(NSURL *)url options:(NSDictionary *)options completionHandler:(void (^)(BOOL))completion {
    if (!LCRouteGuestURL(url, nil, [options[UIApplicationOpenURLOptionUniversalLinksOnly] boolValue], completion)) {
        [self lc_guest_openURL:url options:options completionHandler:completion];
    }
}
- (BOOL)lc_guest_openURL:(NSURL *)url {
    return LCRouteGuestURL(url, nil, NO, nil) || [self lc_guest_openURL:url];
}
- (void)lc_guest_applicationOpenURLAction:(id)action payload:(NSDictionary *)payload origin:(id)origin {
    NSURL *url = LCURLFromValue(payload[UIApplicationLaunchOptionsURLKey]);
    if (!url && [action isKindOfClass:UIOpenURLAction.class]) url = [action url];
    if (LCHandleGuestControlURL(url)) return;
    if (LCIsGuestRouteEnvelope(url)) {
        NSString *source;
        NSURL *decoded = LCDecodeGuestURL(url, &source);
        if (!decoded) { LCRouteError(@"目标应用状态已变化，请返回原应用重试。"); return; }
        if ([url.absoluteString isEqualToString:NSUserDefaults.lcLaunchURL]) initialURLDelivered = YES;
        NSMutableDictionary *updated = payload.mutableCopy ?: [NSMutableDictionary new];
        updated[UIApplicationLaunchOptionsURLKey] = decoded.absoluteString;
        if (source) updated[UIApplicationLaunchOptionsSourceApplicationKey] = source;
        [self lc_guest_applicationOpenURLAction:[[UIOpenURLAction alloc] initWithURL:decoded] payload:updated origin:source ?: origin];
        return;
    }
    NSURL *decoded = nil;
    BOOL wrapped = LCUnwrapLegacyGuestURL(url, &decoded);
    NSURL *deliveredURL = wrapped ? decoded : url;
    if ([deliveredURL isEqual:LCURLFromValue(NSUserDefaults.lcLaunchURL)]) initialURLDelivered = YES;
    if (wrapped && (!decoded || LCContinueLegacyGuestWebURL(decoded, url, nil))) return;
    deliveredURL = LCAccessSharedGuestFile(deliveredURL);
    if (wrapped || deliveredURL != url) {
        NSMutableDictionary *updated = payload.mutableCopy ?: [NSMutableDictionary new];
        updated[UIApplicationLaunchOptionsURLKey] = deliveredURL.absoluteString;
        LCDebugLog(@"GuestURL", @"running-delivery scheme=%@ target=app-delegate", deliveredURL.scheme.lowercaseString);
        [self lc_guest_applicationOpenURLAction:[[UIOpenURLAction alloc] initWithURL:deliveredURL] payload:updated origin:origin];
        return;
    }
    [self lc_guest_applicationOpenURLAction:action payload:payload origin:origin];
}
- (void)lc_guest_connectScene:(id)scene transitionContext:(UIApplicationSceneTransitionContext *)context {
    NSURL *incoming = LCURLFromValue(context.payload[UIApplicationLaunchOptionsURLKey]);
    if (!incoming) for (id action in context.actions) if ([action isKindOfClass:UIOpenURLAction.class]) { incoming = [action url]; break; }
    if (LCHandleGuestControlURL(incoming)) {
        NSMutableDictionary *payload = context.payload.mutableCopy;
        [payload removeObjectForKey:UIApplicationLaunchOptionsURLKey];
        context.payload = payload;
        NSMutableSet *actions = context.actions.mutableCopy;
        for (id action in context.actions) {
            if ([action isKindOfClass:UIOpenURLAction.class] && [[action url] isEqual:incoming]) [actions removeObject:action];
        }
        context.actions = actions;
        incoming = nil;
    }
    NSURL *pending = initialURLDelivered ? nil : LCURLFromValue(NSUserDefaults.lcLaunchURL);
    BOOL usePending = pending && context && (LCGuestUsesScenes() || LCIsGuestRouteEnvelope(pending));
    NSURL *url = usePending ? pending : incoming;
    if (LCIsGuestRouteEnvelope(url)) {
        NSString *source;
        NSURL *decoded = LCDecodeGuestURL(url, &source);
        if (usePending || [url isEqual:pending]) initialURLDelivered = YES;
        NSMutableDictionary *payload = context.payload.mutableCopy ?: [NSMutableDictionary new];
        [payload removeObjectForKey:UIApplicationLaunchOptionsURLKey];
        if (decoded) payload[UIApplicationLaunchOptionsURLKey] = url.absoluteString;
        if (source) payload[UIApplicationLaunchOptionsSourceApplicationKey] = source;
        context.payload = payload;
        NSMutableSet *actions = context.actions.mutableCopy ?: [NSMutableSet new];
        for (id action in context.actions) if ([action isKindOfClass:UIOpenURLAction.class]) [actions removeObject:action];
        // Keep the envelope until UIKit creates the URL context, where both URL and options are restored.
        if (decoded) [actions addObject:[[UIOpenURLAction alloc] initWithURL:url]];
        context.actions = actions;
        if (!decoded) dispatch_async(dispatch_get_main_queue(), ^{ LCRouteError(@"目标应用状态已变化，请返回原应用重试。"); });
    } else if (context) {
        NSURL *decoded = nil;
        BOOL wrapped = LCUnwrapLegacyGuestURL(url, &decoded);
        if (!wrapped) decoded = LCGuestLaunchPayload(url);
        if (usePending || [decoded isEqual:pending]) initialURLDelivered = YES;
        NSURL *deliveredURL = LCAccessSharedGuestFile(decoded);
        if (usePending || wrapped || (decoded && deliveredURL != url)) {
            NSMutableDictionary *payload = context.payload.mutableCopy ?: [NSMutableDictionary new];
            payload[UIApplicationLaunchOptionsURLKey] = deliveredURL.absoluteString;
            context.payload = payload;
            NSMutableSet *actions = context.actions.mutableCopy ?: [NSMutableSet new];
            for (id action in context.actions) {
                if (![action isKindOfClass:UIOpenURLAction.class]) continue;
                NSURL *actionURL = [action url], *actionPayload = nil;
                if ([actionURL isEqual:url] || [actionURL isEqual:decoded] ||
                    (LCUnwrapLegacyGuestURL(actionURL, &actionPayload) && [actionPayload isEqual:decoded])) {
                    [actions removeObject:action];
                }
            }
            if (deliveredURL) [actions addObject:[[UIOpenURLAction alloc] initWithURL:deliveredURL]];
            context.actions = actions;
            if (deliveredURL) LCDebugLog(@"GuestURL", @"launch-delivery scheme=%@ target=scene", deliveredURL.scheme.lowercaseString);
        }
    }
    [self lc_guest_connectScene:scene transitionContext:context];
}
@end

@implementation UIScene (LCGuestURLRouter)
- (void)lc_guest_openURL:(NSURL *)url options:(UISceneOpenExternalURLOptions *)options completionHandler:(void (^)(BOOL))completion {
    if (!LCRouteGuestURL(url, self, options.universalLinksOnly, completion)) {
        [self lc_guest_openURL:url options:options completionHandler:completion];
    }
}
- (void)lc_guest_scene:(id)scene didReceiveActions:(NSSet *)actions fromTransitionContext:(id)context {
    NSMutableSet *updated = actions.mutableCopy;
    for (id action in actions) {
        if (![action isKindOfClass:UIOpenURLAction.class]) continue;
        NSURL *url = [action url];
        if (LCHandleGuestControlURL(url)) {
            [updated removeObject:action];
            continue;
        }
        if (LCIsGuestRouteEnvelope(url)) {
            NSString *source;
            NSURL *decoded = LCDecodeGuestURL(url, &source);
            if (decoded) {
                if ([url.absoluteString isEqualToString:NSUserDefaults.lcLaunchURL]) initialURLDelivered = YES;
            } else {
                [updated removeObject:action];
                LCRouteError(@"目标应用状态已变化，请返回原应用重试。");
            }
            continue;
        }
        NSURL *decoded = nil;
        BOOL wrapped = LCUnwrapLegacyGuestURL(url, &decoded);
        NSURL *deliveredURL = wrapped ? decoded : url;
        if ([deliveredURL isEqual:LCURLFromValue(NSUserDefaults.lcLaunchURL)]) initialURLDelivered = YES;
        if (wrapped && (!decoded || LCContinueLegacyGuestWebURL(decoded, url, self))) {
            [updated removeObject:action];
            continue;
        }
        deliveredURL = LCAccessSharedGuestFile(deliveredURL);
        if (wrapped || deliveredURL != url) {
            [updated removeObject:action];
            [updated addObject:[[UIOpenURLAction alloc] initWithURL:deliveredURL]];
            LCDebugLog(@"GuestURL", @"running-delivery scheme=%@ target=scene", deliveredURL.scheme.lowercaseString);
        }
    }
    [self lc_guest_scene:scene didReceiveActions:updated fromTransitionContext:context];
}
@end

void LCGuestURLRouterInit(void) {
    if (!NSUserDefaults.lcGuestAppId || NSUserDefaults.isSideStore) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if ([LCDebugLog isEnabled]) {
            LCLaunchLog(@"GuestURL", @"startup guest-url-r5 build=%@ host=%@ guest=%@ iOS=%@ liveProcess=%d shared=%d tweakLoaderDisabled=%d", NSUserDefaults.lcMainBundle.infoDictionary[@"LCVersionInfo"], NSUserDefaults.lcAppUrlScheme, NSUserDefaults.lcGuestAppId, UIDevice.currentDevice.systemVersion, NSUserDefaults.isLiveProcess, NSUserDefaults.isSharedApp, [NSUserDefaults.guestAppInfo[@"dontLoadTweakLoader"] boolValue]);
            NSArray *schemes = LCSchemes(NSBundle.mainBundle.infoDictionary);
            LCLaunchLog(@"GuestURL", @"own schemes=[%@]", [schemes componentsJoinedByString:@","]);
        }
        [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            if (initialURLDelivered) return;
            NSURL *url = LCURLFromValue(NSUserDefaults.lcLaunchURL);
            NSString *source = nil;
            NSURL *decoded = nil;
            if (LCIsGuestRouteEnvelope(url)) {
                decoded = LCDecodeGuestURL(url, &source);
            } else {
                if (LCGuestUsesScenes()) return;
                if (!LCUnwrapLegacyGuestURL(url, &decoded)) decoded = LCGuestLaunchPayload(url);
            }
            if (!decoded) return;
            initialURLDelivered = YES;
            BOOL handled = LCOpenGuestAppDelegateURL(UIApplication.sharedApplication, LCAccessSharedGuestFile(decoded), source);
            LCDebugLog(@"GuestURL", @"launch-delivery scheme=%@ target=app-delegate handled=%d", decoded.scheme.lowercaseString, handled);
        }];
        for (NSArray *entry in @[
            @[UIOpenURLContext.class, @"URL", @"lc_guest_URL"],
            @[UIOpenURLContext.class, @"options", @"lc_guest_options"],
            @[UISceneOpenURLOptions.class, @"sourceApplication", @"lc_guest_sourceApplication"],
            @[UIApplication.class, @"canOpenURL:", @"lc_guest_canOpenURL:"],
            @[UIApplication.class, @"openURL:", @"lc_guest_openURL:"],
            @[UIApplication.class, @"openURL:options:completionHandler:", @"lc_guest_openURL:options:completionHandler:"],
            @[UIApplication.class, @"_applicationOpenURLAction:payload:origin:", @"lc_guest_applicationOpenURLAction:payload:origin:"],
            @[UIApplication.class, @"_connectUISceneFromFBSScene:transitionContext:", @"lc_guest_connectScene:transitionContext:"],
            @[UIScene.class, @"openURL:options:completionHandler:", @"lc_guest_openURL:options:completionHandler:"],
            @[UIScene.class, @"scene:didReceiveActions:fromTransitionContext:", @"lc_guest_scene:didReceiveActions:fromTransitionContext:"]]) {
            Class cls = entry[0]; SEL original = NSSelectorFromString(entry[1]);
            BOOL available = [cls instancesRespondToSelector:original];
            if (available) swizzle(cls, original, NSSelectorFromString(entry[2]));
            LCLaunchLog(@"GuestURL", @"hook %@ %@ installed=%d", NSStringFromClass(cls), entry[1], available);
        }
    });
}
