#import "LCSharedUtils.h"
#import "Tweaks/LCDebugLog.h"
#import "FoundationPrivate.h"
#import "UIKitPrivate.h"
#import "utils.h"
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <sys/file.h>
#include <unistd.h>
@import MachO;

extern NSUserDefaults *lcUserDefaults;
extern NSString *lcAppUrlScheme;
extern NSBundle *lcMainBundle;

NSString* FBSOpenApplicationOptionKeyActivateAsClassic = @"__ActivateAsClassic";
NSString* FBSOpenApplicationOptionKeyPayloadURL = @"__PayloadURL";

@interface LCSharedUtils ()
+ (void)transitionGuestToLibraryReturningToURL:(NSURL *)returnURL;
@end

static NSURL *LCShareRequestFile(NSString *scheme) {
    if (!scheme.length || ![LCSharedUtils isValidLCScheme:scheme]) return nil;
    NSURL *directory = [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"Library/Caches/LCShareRequests" isDirectory:YES];
    return [directory URLByAppendingPathComponent:[scheme stringByAppendingPathExtension:@"plist"]];
}

static int LCLockShareRequest(NSURL *file, NSError **error) {
    // Serialize writes and consumption without locking the plist inode that atomic writes replace.
    NSURL *lockFile = [file URLByAppendingPathExtension:@"lock"];
    int fd = open(lockFile.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd >= 0 && flock(fd, LOCK_EX) == 0) return fd;
    int code = errno;
    if (fd >= 0) close(fd);
    if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil];
    return -1;
}

static NSURL *LCReadShareRequest(NSURL *file, NSString *scheme) {
    NSDictionary *request = [NSDictionary dictionaryWithContentsOfURL:file error:nil];
    NSDate *date = request[@"date"];
    NSString *value = request[@"url"];
    if (![date isKindOfClass:NSDate.class] || fabs(date.timeIntervalSinceNow) > 30 ||
        ![value isKindOfClass:NSString.class]) return nil;
    NSURL *url = [NSURL URLWithString:value];
    return [url.scheme isEqualToString:scheme] ? url : nil;
}

@implementation LCGuestLaunchTarget

- (instancetype)initWithPath:(NSString *)path info:(NSDictionary *)info sharedRoot:(NSURL *)sharedRoot {
    if (!(self = [super init])) return nil;
    _bundlePath = path;
    _info = info;
    _sharedRoot = sharedRoot;
    return self;
}

@end

static BOOL LCValidLaunchFolderName(id value) {
    return [value isKindOfClass:NSString.class] && [value length] &&
           [value isEqual:[value lastPathComponent]] && ![value isEqual:@"."] && ![value isEqual:@".."];
}

static BOOL LCAppHasContainer(NSDictionary *info, NSString *folder) {
    // Older installs only have LCDataUUID. Non-default selections are in LCContainers.
    if ([folder isEqual:info[@"LCDataUUID"]]) return YES;
    NSArray *containers = info[@"LCContainers"];
    if (![containers isKindOfClass:NSArray.class]) return NO;
    for (NSDictionary *entry in containers) {
        if ([entry isKindOfClass:NSDictionary.class] && [folder isEqual:entry[@"folderName"]]) return YES;
    }
    return NO;
}

@implementation LCSharedUtils

+ (NSURL *)managedKeychainRootForOwner:(NSString *)ownerPath {
    if (!ownerPath.isAbsolutePath) return nil;
    NSURL *owner = [NSURL fileURLWithPath:ownerPath isDirectory:YES];
    return [owner URLByAppendingPathComponent:@"Library/Application Support/LCManagedKeychain" isDirectory:YES];
}

+ (NSURL *)managedKeychainURLForApp:(NSString *)appFolder container:(NSString *)containerID owner:(NSString *)ownerPath {
    NSURL *root = [self managedKeychainRootForOwner:ownerPath];
    if (!root || !appFolder.length || !containerID.length) return nil;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"];
    NSString *app = [appFolder stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    NSString *container = [containerID stringByAddingPercentEncodingWithAllowedCharacters:allowed];
    if (!app.length || !container.length) return nil;
    return [[root URLByAppendingPathComponent:app isDirectory:YES] URLByAppendingPathComponent:container isDirectory:YES];
}

+ (NSString*) teamIdentifier {
    static NSString* ans = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
#if !TARGET_OS_SIMULATOR
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        if (taskSelf) {
            CFErrorRef error = NULL;
            CFTypeRef cfans = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("com.apple.developer.team-identifier"), &error);
            if (cfans) {
                if (CFGetTypeID(cfans) == CFStringGetTypeID()) {
                    ans = [(__bridge NSString*)cfans copy];
                }
                CFRelease(cfans);
            }
            if (error) {
                CFRelease(error);
            }
            CFRelease(taskSelf);
        }
#endif
        if(!ans) {
            // the above seems not to work if the device is jailbroken by Palera1n, so we use the public api one as backup
            // https://stackoverflow.com/a/11841898
            NSString *tempAccountName = @"bundleSeedID";
            NSDictionary *query = @{
                (__bridge NSString *)kSecClass : (__bridge NSString *)kSecClassGenericPassword,
                (__bridge NSString *)kSecAttrAccount : tempAccountName,
                (__bridge NSString *)kSecAttrService : @"",
                (__bridge NSString *)kSecReturnAttributes: (__bridge NSNumber *)kCFBooleanTrue,
            };
            CFDictionaryRef result = nil;
            OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
            if (status == errSecItemNotFound)
                status = SecItemAdd((__bridge CFDictionaryRef)query, (CFTypeRef *)&result);
            if (status == errSecSuccess) {
                status = SecItemDelete((__bridge CFDictionaryRef)query); // remove temp item
                NSDictionary *dict = (__bridge_transfer NSDictionary *)result;
                NSString *accessGroup = dict[(__bridge NSString *)kSecAttrAccessGroup];
                NSArray *components = [accessGroup componentsSeparatedByString:@"."];
                NSString *bundleSeedID = [[components objectEnumerator] nextObject];
                ans = bundleSeedID;
            }
        }
    });
    return ans;
}

+ (NSString *)appGroupID {
    static dispatch_once_t once;
    static NSString *appGroupID = @"Unknown";
    dispatch_once(&once, ^{
        NSString *teamId = [self teamIdentifier];
        NSMutableArray* possibleAppGroups = [NSMutableArray array];
        if (teamId.length > 0) {
            [possibleAppGroups addObject:[@"group.com.SideStore.SideStore" stringByAppendingPathExtension:teamId]];
            [possibleAppGroups addObject:[@"group.com.rileytestut.AltStore" stringByAppendingPathExtension:teamId]];
        }
        [possibleAppGroups addObject:@"group.com.SideStore.SideStore"];
        [possibleAppGroups addObject:@"group.com.rileytestut.AltStore"];
        
        // we prefer app groups with "Apps" in it, which indicate this app group is actually used by the store.
        for (NSString *group in possibleAppGroups) {
            NSURL *path = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
            if(!path) {
                continue;
            }
            NSURL *bundlePath = [path URLByAppendingPathComponent:@"Apps"];
            if ([NSFileManager.defaultManager fileExistsAtPath:bundlePath.path]) {
                // This will fail if LiveContainer is installed in both stores, but it should never be the case
                appGroupID = group;
                return;
            }
        }
        
        // if no "Apps" is found, we choose a valid group
        for (NSString *group in possibleAppGroups) {
            NSURL *path = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:group];
            if(!path) {
                continue;
            }
            appGroupID = group;
            return;
        }
        
        // if no possibleAppGroup is found, we detect app group from entitlement file
        // Cache app group after importing cert so we don't have to analyze executable every launch
        NSString *cached = [lcUserDefaults objectForKey:@"LCAppGroupID"];
        if (cached && [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:cached]) {
            appGroupID = cached;
            return;
        }
        CFErrorRef error = NULL;
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        if (!taskSelf) {
            return;
        }
        CFTypeRef value = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("com.apple.security.application-groups"), &error);
        CFRelease(taskSelf);
        if (error) {
            CFRelease(error);
        }
        
        if(!value) {
            return;
        }
        NSArray* appGroups = (__bridge_transfer NSArray *)value;
        if([appGroups isKindOfClass:[NSArray class]] && appGroups.count > 0) {
            appGroupID = [appGroups firstObject];
        }
    });
    return appGroupID;
}

+ (NSURL*) appGroupPath {
    static NSURL *appGroupPath = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        appGroupPath = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:[LCSharedUtils appGroupID]];
    });
    return appGroupPath;
}

+ (NSString *)certificatePassword {
    NSUserDefaults* nud = NSUserDefaults.lcSharedDefaults ?: NSUserDefaults.standardUserDefaults;
    return [nud objectForKey:@"LCCertificatePassword"];
}

+ (BOOL)launchToGuestAppWithClassicMode:(NSUInteger)classicMode {
    return [self relaunchWithClassicMode:classicMode exitHandler:nil];
}

+ (BOOL)relaunchWithClassicMode:(NSUInteger)classicMode exitHandler:(void (^)(BOOL))exitHandler {
    __block BOOL terminationRequested = NO;
    __block NSUInteger failedAttempts = 0;
    __block NSUInteger tries = 2;
    void (^completionHandler)(BOOL) = ^(BOOL success) {
        if (exitHandler) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (terminationRequested) return;
                if (!success) {
                    if (++failedAttempts == tries) {
                        terminationRequested = YES;
                        LCDebugLog(@"ReturnToLibrary", @"relaunch failed; keeping guest alive");
                        exitHandler(NO);
                    }
                    return;
                }
                terminationRequested = YES;
                exitHandler(YES);
            });
            return;
        }
        // syscall(SYS_ptrace, PT_DENY_ATTACH, 0, 0, 0);
        __asm__ __volatile__ (
                              "mov x0, #31\n"
                              "mov x16, #26\n"
                              "svc #0x80"
                              );
        raise(SIGKILL);
    };
    
    if (!self.certificatePassword) {
        NSString *urlScheme = nil;
        NSString *tsPath = [NSString stringWithFormat:@"%@/../_TrollStore", NSBundle.mainBundle.bundlePath];
        if (!access(tsPath.UTF8String, F_OK)) {
            urlScheme = @"apple-magnifier://enable-jit?bundle-id=%@";
        }
        
        if(urlScheme) {
            tries = 1;
            NSURL *launchURL = [NSURL URLWithString:[NSString stringWithFormat:urlScheme, NSBundle.mainBundle.bundleIdentifier]];
            UIApplication *application = [NSClassFromString(@"UIApplication") sharedApplication];
            [application openURL:launchURL options:@{} completionHandler:completionHandler];
            return YES;
        }
    }

    _LSOpenConfiguration *configuration = [[PrivClass(_LSOpenConfiguration) alloc] init];
    if(classicMode) {
        NSMutableDictionary* dict = [NSMutableDictionary new];
        dict[FBSOpenApplicationOptionKeyActivateAsClassic] = @(classicMode);
        configuration.frontBoardOptions = dict;
    }
    LSApplicationWorkspace* workspace = [PrivClass(LSApplicationWorkspace) defaultWorkspace];
    
    for (NSUInteger i = 0; i < tries; i++) {
        [workspace openApplicationWithBundleIdentifier:NSUserDefaults.lcMainBundle.bundleIdentifier
                                         configuration:configuration
                                     completionHandler:^(BOOL success, NSError* error) {
            NSLog(@"[LC] Relaunch callback: bundle=%@ success=%d error=%@", NSUserDefaults.lcMainBundle.bundleIdentifier, success, error);
            completionHandler(success);
        }];
    }
    return YES;
}

+ (BOOL)isReturnToLibraryURL:(NSURL *)url {
    // Compare against this instance's own scheme so that LiveContainer2 only
    // reacts to livecontainer2://return-to-library and never takes over the URL
    // addressed to another installed instance.
    return [url.scheme isEqualToString:NSUserDefaults.lcAppUrlScheme] &&
           [url.host isEqualToString:@"return-to-library"];
}

+ (BOOL)queueShareURL:(NSURL *)url forHost:(NSString *)scheme error:(NSError **)error {
    if (![self isValidLCScheme:scheme] || ![url.scheme isEqualToString:scheme]) {
        if (error) *error = [NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorBadURL userInfo:nil];
        return NO;
    }
    NSURL *file = LCShareRequestFile(scheme);
    if (!file) {
        if (error) *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileNoSuchFileError
                                           userInfo:@{NSLocalizedDescriptionKey: @"无法访问 LiveContainer 的共享目录。"}];
        return NO;
    }
    if (![NSFileManager.defaultManager createDirectoryAtURL:file.URLByDeletingLastPathComponent
                                withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    int lock = LCLockShareRequest(file, error);
    if (lock < 0) return NO;
    NSDictionary *request = @{@"url": url.absoluteString, @"date": NSDate.date};
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:request format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    BOOL saved = data && [data writeToURL:file options:NSDataWritingAtomic error:error];
    close(lock);
    return saved;
}

+ (void)cancelShareURL:(NSURL *)url forHost:(NSString *)scheme {
    NSURL *file = LCShareRequestFile(scheme);
    if (!file) return;
    int lock = LCLockShareRequest(file, nil);
    if (lock < 0) return;
    NSDictionary *request = [NSDictionary dictionaryWithContentsOfURL:file error:nil];
    if ([url.absoluteString isEqual:request[@"url"]]) [NSFileManager.defaultManager removeItemAtURL:file error:nil];
    close(lock);
}

+ (NSURL *)pendingShareURL {
    NSString *scheme = NSUserDefaults.lcAppUrlScheme;
    NSURL *file = LCShareRequestFile(scheme);
    return file ? LCReadShareRequest(file, scheme) : nil;
}

+ (NSURL *)takePendingShareURL {
    NSString *scheme = NSUserDefaults.lcAppUrlScheme;
    NSURL *file = LCShareRequestFile(scheme);
    if (!file || ![NSFileManager.defaultManager fileExistsAtPath:file.path]) return nil;
    int lock = LCLockShareRequest(file, nil);
    if (lock < 0) return nil;
    NSURL *url = LCReadShareRequest(file, scheme);
    BOOL removed = [NSFileManager.defaultManager removeItemAtURL:file error:nil];
    close(lock);
    return removed ? url : nil;
}

+ (NSURL *)guestStopURLForContainer:(NSString *)folderName host:(NSString *)scheme {
    NSString *source = NSUserDefaults.lcAppUrlScheme;
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    if (!defaults || ![self isValidLCScheme:scheme] || ![self isValidLCScheme:source]) return nil;
    NSString *nonce = NSUUID.UUID.UUIDString;
    [defaults setObject:@{@"container": folderName, @"nonce": nonce, @"source": source, @"date": NSDate.date}
                 forKey:[@"LCGuestStop." stringByAppendingString:scheme]];
    if (![defaults synchronize]) return nil;
    return [NSURL URLWithString:[NSString stringWithFormat:@"%@://stop-guest?%@", scheme, nonce]];
}

+ (NSDictionary<NSString *, NSString *> *)takeGuestStopRequest:(NSURL *)url {
    if (![url.scheme isEqualToString:NSUserDefaults.lcAppUrlScheme] || ![url.host isEqualToString:@"stop-guest"] ||
        !url.query.length || ![[NSUUID alloc] initWithUUIDString:url.query]) return nil;
    NSUserDefaults *defaults = NSUserDefaults.lcSharedDefaults;
    NSString *key = [@"LCGuestStop." stringByAppendingString:url.scheme];
    NSDictionary *request = [defaults dictionaryForKey:key];
    if (![request[@"nonce"] isEqualToString:url.query]) return nil;
    [defaults removeObjectForKey:key];
    [defaults synchronize];
    NSDate *date = request[@"date"];
    if (!date || fabs(date.timeIntervalSinceNow) > 15) return nil;
    NSString *source = request[@"source"];
    if (![self isValidLCScheme:source]) return nil;
    return @{@"container": request[@"container"], @"source": source};
}

+ (BOOL)handleGuestStopURL:(NSURL *)url {
    if (NSUserDefaults.isLiveProcess || ![url.host isEqualToString:@"stop-guest"] ||
        ![url.scheme isEqualToString:NSUserDefaults.lcAppUrlScheme]) return NO;
    NSDictionary *request = [self takeGuestStopRequest:url];
    if (request) {
        NSURL *returnURL = [NSURL URLWithString:[request[@"source"] stringByAppendingString:@"://resume-guest-maintenance"]];
        if ([self isCurrentGuestContainer:request[@"container"]]) {
            [self transitionGuestToLibraryReturningToURL:returnURL];
        } else {
            UIApplication *application = [NSClassFromString(@"UIApplication") sharedApplication];
            [application openURL:returnURL options:@{} completionHandler:nil];
        }
    }
    return YES;
}

+ (LCReturnToLibraryResult)handleReturnToLibraryURL:(NSURL *)url {
    LCDebugLog(@"ReturnToLibrary", @"enter scheme=%@ action=%@ myScheme=%@ myBundle=%@ guest=%@ liveProcess=%d",
          url.scheme, url.host, NSUserDefaults.lcAppUrlScheme,
          NSBundle.mainBundle.bundleIdentifier, NSUserDefaults.lcGuestAppId, NSUserDefaults.isLiveProcess);
    if (![self isReturnToLibraryURL:url]) {
        LCDebugLog(@"ReturnToLibrary", @"not handled: scheme mismatch (url.scheme=%@ mine=%@)", url.scheme, NSUserDefaults.lcAppUrlScheme);
        return LCReturnToLibraryResultNotHandled;
    }
    for (NSURLQueryItem *item in [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO].queryItems) {
        if (![item.name isEqualToString:@"plugin-url"]) continue;
        NSURL *file = item.value ? [NSURL URLWithString:item.value] : nil;
        if (file.isFileURL && [@[@"dylib", @"deb", @"zip"] containsObject:file.pathExtension.lowercaseString]) {
            [NSUserDefaults.lcSharedDefaults setObject:file.absoluteString forKey:@"LCPluginPendingImportURL"];
            [NSUserDefaults.lcSharedDefaults synchronize];
        }
    }
    return [self returnToLibrary];
}

+ (LCReturnToLibraryResult)returnToLibrary {
    LCDebugLog(@"ReturnToLibrary", @"requested: scheme=%@ guest=%@ liveProcess=%d", NSUserDefaults.lcAppUrlScheme, NSUserDefaults.lcGuestAppId, NSUserDefaults.isLiveProcess);
    if (NSUserDefaults.isLiveProcess) {
        // The library belongs to the host, not this extension's process or defaults.
        NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@://return-to-library", NSUserDefaults.lcAppUrlScheme]];
        dispatch_async(dispatch_get_main_queue(), ^{
            UIApplication *application = [NSClassFromString(@"UIApplication") sharedApplication];
            LCDebugLog(@"ReturnToLibrary", @"liveProcess: forwarding to host");
            [application openURL:url options:@{} completionHandler:^(BOOL success) {
                LCDebugLog(@"ReturnToLibrary", @"forwarded to host: success=%d", success);
            }];
        });
        return LCReturnToLibraryResultShowAppList;
    }

    // No guest loaded means this instance is already showing the library, so the
    // app list can be revealed in place. Restarting here would only cost a cold
    // launch and could not possibly return a different screen.
    if (!NSUserDefaults.lcGuestAppId) {
        LCDebugLog(@"ReturnToLibrary", @"library in place: ShowAppList (no restart)");
        return LCReturnToLibraryResultShowAppList;
    }

    [self transitionGuestToLibraryReturningToURL:nil];
    return LCReturnToLibraryResultRestart;
}

+ (void)transitionGuestToLibraryReturningToURL:(NSURL *)returnURL {
    dispatch_async(dispatch_get_main_queue(), ^{
        static BOOL pending;
        if (pending) return;
        pending = YES;
        UIApplication *application = [NSClassFromString(@"UIApplication") sharedApplication];
        __block id observer;
        __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
        void (^cancel)(void) = ^{
            if (observer) {
                [NSNotificationCenter.defaultCenter removeObserver:observer];
                observer = nil;
            }
            pending = NO;
            if (task != UIBackgroundTaskInvalid) {
                UIBackgroundTaskIdentifier finishedTask = task;
                task = UIBackgroundTaskInvalid;
                [application endBackgroundTask:finishedTask];
            }
        };
        task = [application beginBackgroundTaskWithName:@"LCReturnToLibrary" expirationHandler:^{
            LCDebugLog(@"ReturnToLibrary", @"background time expired; keeping guest alive");
            cancel();
        }];
        if (task == UIBackgroundTaskInvalid) {
            LCDebugLog(@"ReturnToLibrary", @"background execution unavailable; return cancelled");
            cancel();
            return;
        }
        void (^didEnterBackground)(void) = ^{
            if (!observer) return;
            [NSNotificationCenter.defaultCenter removeObserver:observer];
            observer = nil;
            LCDebugLog(@"ReturnToLibrary", @"didEnterBackground received");
            // Let the current lifecycle notification finish before scheduling the relaunch.
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!pending || task == UIBackgroundTaskInvalid) return;
                [NSUserDefaults.standardUserDefaults synchronize];
                [lcUserDefaults setObject:@"ui" forKey:@"selected"];
                [lcUserDefaults removeObjectForKey:@"selectedContainer"];
                [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
                [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
                [lcUserDefaults synchronize];
                LCDebugLog(@"ReturnToLibrary", @"background callbacks returned; %@", returnURL ? @"stopping guest" : @"requesting relaunch");
                void (^finish)(BOOL) = ^(BOOL success) {
                    if (!pending || task == UIBackgroundTaskInvalid) return;
                    if (!success) { cancel(); return; }
                    [NSUserDefaults.standardUserDefaults synchronize];
                    [lcUserDefaults synchronize];
                    if ([application respondsToSelector:@selector(_terminateWithStatus:)]) {
                        LCDebugLog(@"ReturnToLibrary", @"exit method=UIKit status=0");
                        [application _terminateWithStatus:0];
                    } else {
                        LCDebugLog(@"ReturnToLibrary", @"exit method=exit status=0");
                        exit(0);
                    }
                };
                if (returnURL) finish(YES);
                else [self relaunchWithClassicMode:0 exitHandler:finish];
            });
        };
        observer = [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidEnterBackgroundNotification object:application queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            didEnterBackground();
        }];
        if (returnURL) {
            [application openURL:returnURL options:@{} completionHandler:^(BOOL success) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (!success) cancel();
                    else if (application.applicationState == UIApplicationStateBackground) didEnterBackground();
                });
            }];
        } else if (application.applicationState == UIApplicationStateBackground) {
            didEnterBackground();
        } else {
            LCDebugLog(@"ReturnToLibrary", @"requesting real background transition");
            [application suspend];
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (!observer) return;
            LCDebugLog(@"ReturnToLibrary", @"no background notification; return cancelled");
            cancel();
        });
    });
}

+ (BOOL)launchToGuestAppWithURL:(NSURL *)url {
    NSURLComponents* components = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    if(![components.host isEqualToString:@"livecontainer-launch"]) return NO;

    NSString* launchBundleId = nil;
    NSString* openUrl = nil;
    NSString* containerFolderName = nil;
    for (NSURLQueryItem* queryItem in components.queryItems) {
        if ([queryItem.name isEqualToString:@"bundle-name"]) {
            launchBundleId = queryItem.value;
        } else if ([queryItem.name isEqualToString:@"open-url"]){
            NSData *decodedData = [[NSData alloc] initWithBase64EncodedString:queryItem.value options:0];
            openUrl = [[NSString alloc] initWithData:decodedData encoding:NSUTF8StringEncoding];
        } else if ([queryItem.name isEqualToString:@"container-folder-name"]) {
            containerFolderName = queryItem.value;
        }
    }
    if(launchBundleId) {
        if (openUrl) {
            [lcUserDefaults setObject:openUrl forKey:@"launchAppUrlScheme"];
        }
        
        // Attempt to restart LiveContainer with the selected guest app
        [lcUserDefaults setObject:launchBundleId forKey:@"selected"];
        [lcUserDefaults setObject:containerFolderName forKey:@"selectedContainer"];
        NSDictionary *appInfo = [self guestLaunchTargetForBundleId:launchBundleId container:containerFolderName].info;
        NSUInteger classicMode = [appInfo[@"classicMode"] boolValue]
            ? [appInfo[@"LCClassicModeCache"][@"defaultClassicMode"] unsignedIntegerValue]
            : 0;
        return [self launchToGuestAppWithClassicMode:classicMode];
    }
    
    return NO;
}

+ (void)setWebPageUrlForNextLaunch:(NSString*) urlString {
    [lcUserDefaults setObject:urlString forKey:@"webPageToOpen"];
}

+ (NSURL*)containerLockPath {
    static dispatch_once_t once;
    static NSURL *infoPath;
    
    dispatch_once(&once, ^{
        infoPath = [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"LiveContainer/containerLock.plist"];
    });
    return infoPath;
}

+ (BOOL)isLCSchemeInUse:(NSString*)lc {
    NSURL* infoPath = [self containerLockPath];
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithContentsOfFile:infoPath.path];
    if (!info) {
        return NO;
    }
    
    NSNumber* num57 = info[lc];
    if(![num57 isKindOfClass:NSNumber.class]) {
        return NO;
    }
    
    uint64_t val57 = [num57 longLongValue];
    audit_token_t token;
    token.val[5] = val57 >> 32;
    token.val[7] = val57 & 0xffffffff;
    
    errno = 0;
    csops_audittoken(token.val[5], 0, NULL, 0, &token);
    return errno != ESRCH;
}

+ (BOOL)isCurrentGuestContainer:(NSString *)folderName {
    if (!folderName.length || !NSUserDefaults.lcGuestAppId) return NO;
    NSDictionary *locks = [NSDictionary dictionaryWithContentsOfURL:[self containerLockPath]];
    NSDictionary *lock = locks[folderName];
    return [lock isKindOfClass:NSDictionary.class] && ([lock[@"auditToken57"] unsignedLongLongValue] >> 32) == (uint64_t)getpid();
}

+ (NSDictionary *)runningContainerLock:(NSString *)folderName {
    if (!folderName.length) return nil;
    NSURL* infoPath = [self containerLockPath];
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithContentsOfFile:infoPath.path];
    if (!info) {
        return nil;
    }
    
    NSDictionary* appUsageInfo = info[folderName];
    if (![appUsageInfo isKindOfClass:NSDictionary.class]) {
        return nil;
    }
    uint64_t val57 = [appUsageInfo[@"auditToken57"] longLongValue];
    audit_token_t token;
    token.val[5] = val57 >> 32;
    token.val[7] = val57 & 0xffffffff;
    
    errno = 0;
    csops_audittoken(token.val[5], 0, NULL, 0, &token);
    return errno==ESRCH ? nil : appUsageInfo;
}

+ (NSString *)getContainerUsingLCSchemeWithFolderName:(NSString *)folderName {
    return [self runningContainerLock:folderName][@"runningLC"];
}

+ (NSString *)runningShareHostForContainer:(NSString *)folderName {
    NSDictionary *lock = [self runningContainerLock:folderName];
    NSString *scheme = lock[@"runningLC"];
    if ([lock[@"liveProcess"] boolValue] && ![scheme hasSuffix:@".liveprocess"]) {
        return [scheme stringByAppendingString:@".liveprocess"];
    }
    return scheme;
}

// lc can be something like livecontainer or livecontainer2.liveprocess, such that one LC can jump to another LC hosting the multitask app when user presses run while it's running
+ (void)setContainerUsingByLC:(NSString*)lc folderName:(NSString*)folderName auditToken:(uint64_t)val57 {
    NSURL* infoPath = [self containerLockPath];
    
    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithContentsOfFile:infoPath.path];
    if (!info) {
        info = [NSMutableDictionary new];
    }
    
    if(val57 == 0) {
        audit_token_t token;
        mach_msg_type_number_t size = TASK_AUDIT_TOKEN_COUNT;
        
        kern_return_t kr = task_info(mach_task_self(), TASK_AUDIT_TOKEN, (task_info_t)&token, &size);
        if (kr != KERN_SUCCESS) {
            NSLog(@"Error getting task audit_token");
        }
        val57 = token.val[7] | ((uint64_t)token.val[5] << 32);
    }
    info[folderName] = @{
        @"runningLC": lc,
        @"auditToken57": @(val57),
        @"liveProcess": @(NSUserDefaults.isLiveProcess)
    };
    
    info[lc] = @(val57);
    if (!NSUserDefaults.isLiveProcess) {
        info[[lc stringByAppendingString:@".standalone"]] = @(val57);
    }

    [info writeBinToFile:infoPath.path atomically:YES];
}

// move app data to private folder to prevent 0xdead10cc https://forums.developer.apple.com/forums/thread/126438
// This method is here for backward compatability, 0xdead10cc is already resolved.
+ (void)moveSharedAppFolderBack {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *libraryPathUrl = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask]
        .lastObject;
    NSError *error;
    NSString *sharedAppDataFolderPath = [libraryPathUrl.path stringByAppendingPathComponent:@"SharedDocuments"];
    if(![fm fileExistsAtPath:sharedAppDataFolderPath]){
        return;
    }
    // move all apps in shared folder back
    NSArray<NSString *> * sharedDataFoldersToMove = [fm contentsOfDirectoryAtPath:sharedAppDataFolderPath error:&error];
    if (!sharedDataFoldersToMove.count) return;

    // something went wrong with app group
    NSURL *appGroupFolder = [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"LiveContainer" isDirectory:YES];
    if (!appGroupFolder) {
        [lcUserDefaults setObject:@"LiveContainer was unable to move the data of shared app back because LiveContainer cannot access app group. Please check JITLess diagnose page in LiveContainer settings for more information." forKey:@"error"];
        return;
    }
    
    NSURL *docPathUrl = [fm URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    for(int i = 0; i < [sharedDataFoldersToMove count]; ++i) {
        NSString* destPath = [appGroupFolder.path stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@", sharedDataFoldersToMove[i]]];
        if([fm fileExistsAtPath:destPath]) {
            [fm
             moveItemAtPath:[sharedAppDataFolderPath stringByAppendingPathComponent:sharedDataFoldersToMove[i]]
             toPath:[docPathUrl.path stringByAppendingPathComponent:[NSString stringWithFormat:@"FOLDER_EXISTS_AT_APP_GROUP_%@", sharedDataFoldersToMove[i]]]
             error:&error
            ];
            
        } else {
            [fm
             moveItemAtPath:[sharedAppDataFolderPath stringByAppendingPathComponent:sharedDataFoldersToMove[i]]
             toPath:destPath
             error:&error
            ];
        }
    }
    
}

+ (NSBundle*)findBundleWithBundleId:(NSString*)bundleId isSharedAppOut:(bool*)isSharedAppOut {
    NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
    
    NSURL *appGroupFolder = nil;
    
    NSString *bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, bundleId];
    NSBundle *appBundle;
    if([NSFileManager.defaultManager fileExistsAtPath:bundlePath]) {
        appBundle = [[NSBundle alloc] initWithPath:bundlePath];
    }

    // not found locally, let's look for the app in shared folder
    if (!appBundle) {
        appGroupFolder = [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"LiveContainer"];
        
        bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, bundleId];
        if([NSFileManager.defaultManager fileExistsAtPath:bundlePath]) {
            appBundle = [[NSBundle alloc] initWithPath:bundlePath];
        }
        if(appBundle) {
            *isSharedAppOut = true;
        }
    } else {
        *isSharedAppOut = false;
    }
    return appBundle;
}

// This method is here for backward compatability, preferences is direcrly saved to app's preference folder.
+ (void)dumpPreferenceToPath:(NSString*)plistLocationTo dataUUID:(NSString*)dataUUID {
    NSFileManager* fm = [[NSFileManager alloc] init];
    NSError* error1;
    
    NSDictionary* preferences = [lcUserDefaults objectForKey:dataUUID];
    if(!preferences) {
        return;
    }
    
    [fm createDirectoryAtPath:plistLocationTo withIntermediateDirectories:YES attributes:@{} error:&error1];
    for(NSString* identifier in preferences) {
        NSDictionary* preference = preferences[identifier];
        NSString *itemPath = [plistLocationTo stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.plist", identifier]];
        if([preference count] == 0) {
            // Attempt to delete the file
            [fm removeItemAtPath:itemPath error:&error1];
            continue;
        }
        [preference writeToFile:itemPath atomically:YES];
    }
    [lcUserDefaults removeObjectForKey:dataUUID];
}

+ (LCGuestLaunchTarget *)guestLaunchTargetForBundleId:(NSString *)bundleId container:(NSString *)container {
    if (!LCValidLaunchFolderName(bundleId) || (container && !LCValidLaunchFolderName(container))) return nil;
    // A private and a shared copy can have the same relative bundle path.
    // Keep private-first ordering and match a requested folder before choosing a copy.
    for (int shared = 0; shared < 2; shared++) {
        NSURL *root = shared ? [self.appGroupPath URLByAppendingPathComponent:@"LiveContainer" isDirectory:YES] : nil;
        if (shared && !root) return nil;
        NSString *base = shared ? root.path : [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
        NSString *path = [NSString stringWithFormat:@"%@/Applications/%@", base, bundleId];
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[path stringByAppendingPathComponent:@"LCAppInfo.plist"]];
        if (!info || (container && !LCAppHasContainer(info, container))) continue;
        id defaultFolder = info[@"LCDataUUID"];
        if (!container && defaultFolder && !LCValidLaunchFolderName(defaultFolder)) return nil;
        return [[LCGuestLaunchTarget alloc] initWithPath:path info:info sharedRoot:root];
    }
    return nil;
}

+ (NSString*)findDefaultContainerWithBundleId:(NSString*)bundleId {
    // find app's default container
    NSURL* appGroupFolder = [[LCSharedUtils appGroupPath] URLByAppendingPathComponent:@"LiveContainer"];
    
    NSString* bundleInfoPath = [NSString stringWithFormat:@"%@/Applications/%@/LCAppInfo.plist", appGroupFolder.path, bundleId];
    NSDictionary* infoDict = [NSDictionary dictionaryWithContentsOfFile:bundleInfoPath];
    return infoDict[@"LCDataUUID"];
}

+ (NSInteger)lcSchemeIndex:(NSString *)scheme {
    if (![scheme isKindOfClass:NSString.class]) return 0;
    NSString *lower = scheme.lowercaseString;
    if ([lower isEqualToString:@"livecontainer"]) return 1;
    if (![lower hasPrefix:@"livecontainer"]) return 0;
    NSString *suffix = [lower substringFromIndex:@"livecontainer".length];
    if (!suffix.length || [suffix hasPrefix:@"0"]) return 0;
    for (NSUInteger i = 0; i < suffix.length; i++) {
        unichar ch = [suffix characterAtIndex:i];
        if (ch < '0' || ch > '9') return 0;
    }
    NSInteger value = [suffix integerValue];
    return value >= 2 ? value : 0;
}

+ (BOOL)isValidLCScheme:(NSString *)scheme {
    return [self lcSchemeIndex:scheme] >= 1;
}

+ (BOOL)canOpenLCScheme:(NSString *)scheme {
    if (![self isValidLCScheme:scheme]) return NO;
    NSURL *url = [NSURL URLWithString:[scheme.lowercaseString stringByAppendingString:@"://"]];
    if (!url) return NO;
    Class appClass = NSClassFromString(@"UIApplication");
    if (appClass && [appClass respondsToSelector:@selector(sharedApplication)]) {
        UIApplication *app = [appClass sharedApplication];
        if (app && [app canOpenURL:url]) {
            return YES;
        }
    }
    Class workspaceClass = PrivClass(LSApplicationWorkspace);
    if (workspaceClass && [workspaceClass respondsToSelector:@selector(defaultWorkspace)]) {
        LSApplicationWorkspace *workspace = [workspaceClass defaultWorkspace];
        if (workspace && [workspace respondsToSelector:@selector(isApplicationAvailableToOpenURL:error:)]) {
            NSError *error = nil;
            return [workspace isApplicationAvailableToOpenURL:url error:&error];
        }
    }
    return NO;
}

+ (NSArray<NSString*>*)lcUnorderedUrlSchemes {
    NSMutableSet<NSString *> *schemeSet = [NSMutableSet set];
    [schemeSet addObject:@"livecontainer"];
    for (NSInteger i = 2; i <= 30; i++) {
        [schemeSet addObject:[NSString stringWithFormat:@"livecontainer%ld", (long)i]];
    }
    NSUserDefaults *shared = NSUserDefaults.lcSharedDefaults;
    NSDictionary *rep = [shared dictionaryRepresentation];
    NSString *prefix = @"LCBundleID.";
    for (NSString *key in rep) {
        if ([key hasPrefix:prefix]) {
            NSString *candidate = [key substringFromIndex:prefix.length].lowercaseString;
            if ([self isValidLCScheme:candidate]) {
                [schemeSet addObject:candidate];
            }
        }
    }
    id savedValue = [shared objectForKey:@"LCMultiLaunchPriority"];
    if ([savedValue isKindOfClass:NSArray.class]) {
        for (id value in (NSArray *)savedValue) {
            if ([value isKindOfClass:NSString.class]) {
                NSString *candidate = [(NSString *)value lowercaseString];
                if ([self isValidLCScheme:candidate]) {
                    [schemeSet addObject:candidate];
                }
            }
        }
    }
    return [schemeSet.allObjects sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSInteger ia = [self lcSchemeIndex:a];
        NSInteger ib = [self lcSchemeIndex:b];
        if (ia < ib) return NSOrderedAscending;
        if (ia > ib) return NSOrderedDescending;
        return [a compare:b];
    }];
}

+ (NSArray<NSString*>*)lcUrlSchemes {
    NSArray<NSString *> *defaultSchemes = [self lcUnorderedUrlSchemes];
    NSMutableArray<NSString *> *result = [NSMutableArray array];

    id savedValue = [NSUserDefaults.lcSharedDefaults objectForKey:@"LCMultiLaunchPriority"];
    if([savedValue isKindOfClass:NSArray.class]) {
        for(id value in (NSArray *)savedValue) {
            if(![value isKindOfClass:NSString.class]) {
                continue;
            }

            NSString *scheme = [(NSString *)value lowercaseString];
            if(![self isValidLCScheme:scheme] || [result containsObject:scheme]) {
                continue;
            }

            [result addObject:scheme];
        }
    }

    for(NSString *scheme in defaultSchemes) {
        if(![result containsObject:scheme]) {
            [result addObject:scheme];
        }
    }

    return result;
}
@end
