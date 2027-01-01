//
//  NSUserDefaults.m
//  LiveContainer
//
//  Created by s s on 2024/11/29.
//

#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "LCDebugLog.h"
#import "utils.h"
#import "../../litehook/src/litehook.h"
#include "Tweaks.h"
@import ObjectiveC;
@import MachO;
@import CloudKit;
@import Intents;
@import UserNotifications;
@import UIKit;

@interface UNUserNotificationCenter (LCNotificationIdentity)
@property (nonatomic, copy) NSString *bundleIdentifier;
@end

BOOL hook_return_false(void) {
    return NO;
}

void swizzle2(Class class, SEL originalAction, Class class2, SEL swizzledAction) {
    Method m1 = class_getInstanceMethod(class2, swizzledAction);
    class_addMethod(class, swizzledAction, method_getImplementation(m1), method_getTypeEncoding(m1));
    method_exchangeImplementations(class_getInstanceMethod(class, originalAction), class_getInstanceMethod(class, swizzledAction));
}

NSURL* appContainerURL = 0;
NSString* appContainerPath = 0;

void NUDGuestHooksInit(void) {
    appContainerPath = [NSString stringWithUTF8String:getenv("HOME")];
    appContainerURL = [NSURL URLWithString:appContainerPath];
    
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    // fix for macOS host
    method_setImplementation(class_getInstanceMethod(NSClassFromString(@"CFPrefsPlistSource"), @selector(_isSharedInTheiOSSimulator)), (IMP)hook_return_false);
#endif

    Class CFPrefsPlistSourceClass = NSClassFromString(@"CFPrefsPlistSource");

    swizzle2(CFPrefsPlistSourceClass, @selector(initWithDomain:user:byHost:containerPath:containingPreferences:), CFPrefsPlistSource2.class, @selector(hook_initWithDomain:user:byHost:containerPath:containingPreferences:));
#pragma clang diagnostic pop
    
    Class CFXPreferencesClass = NSClassFromString(@"_CFXPreferences");
    NSMutableDictionary* sources = object_getIvar([CFXPreferencesClass copyDefaultPreferences], class_getInstanceVariable(CFXPreferencesClass, "_sources"));

    [sources removeObjectForKey:@"C/A//B/L"];
    [sources removeObjectForKey:@"C/C//*/L"];
    
    // replace _CFPrefsCurrentAppIdentifierCache so kCFPreferencesCurrentApplication refers to the guest app
    const char* coreFoundationPath = "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation";
    mach_header_u* coreFoundationHeader = LCGetLoadedImageHeader(2, coreFoundationPath);
    
#if !TARGET_OS_SIMULATOR
    CFStringRef* _CFPrefsCurrentAppIdentifierCache = getCachedSymbol(@"__CFPrefsCurrentAppIdentifierCache", coreFoundationHeader);
    if(!_CFPrefsCurrentAppIdentifierCache) {
        _CFPrefsCurrentAppIdentifierCache = litehook_find_dsc_symbol(coreFoundationPath, "__CFPrefsCurrentAppIdentifierCache");
        uint64_t offset = (uint64_t)((void*)_CFPrefsCurrentAppIdentifierCache - (void*)coreFoundationHeader);
        saveCachedSymbol(@"__CFPrefsCurrentAppIdentifierCache", coreFoundationHeader, offset);
    }
    [NSUserDefaults.lcUserDefaults _setIdentifier:(__bridge NSString*)CFStringCreateCopy(nil, *_CFPrefsCurrentAppIdentifierCache)];
    *_CFPrefsCurrentAppIdentifierCache = (__bridge CFStringRef)NSUserDefaults.lcGuestAppId;
#else
    // FIXME: for now we skip overwriting _CFPrefsCurrentAppIdentifierCache on simulator, since there is no way to find private symbol
#endif
    
    NSUserDefaults* newStandardUserDefaults = [[NSUserDefaults alloc] initWithSuiteName:@"whatever"];
    [newStandardUserDefaults _setIdentifier:NSUserDefaults.lcGuestAppId];
    NSUserDefaults.standardUserDefaults = newStandardUserDefaults;

#if !TARGET_OS_SIMULATOR
    NSString* selectedLanguage = NSUserDefaults.guestAppInfo[@"LCSelectedLanguage"];
    if(selectedLanguage) {
        [newStandardUserDefaults setObject:@[selectedLanguage] forKey:@"AppleLanguages"];
        CFMutableArrayRef* _CFBundleUserLanguages = getCachedSymbol(@"__CFBundleUserLanguages", coreFoundationHeader);
        if(!_CFBundleUserLanguages) {
            _CFBundleUserLanguages = litehook_find_dsc_symbol(coreFoundationPath, "__CFBundleUserLanguages");
            uint64_t offset = (uint64_t)((void*)_CFBundleUserLanguages - (void*)coreFoundationHeader);
            saveCachedSymbol(@"__CFBundleUserLanguages", coreFoundationHeader, offset);
        }
        // set _CFBundleUserLanguages to selected languages
        NSMutableArray* newUserLanguages = [NSMutableArray arrayWithObjects:selectedLanguage, nil];
        *_CFBundleUserLanguages = (__bridge CFMutableArrayRef)newUserLanguages;
    } else {
        [newStandardUserDefaults removeObjectForKey:@"AppleLanguages"];
    }
#endif
    
    // Create Library/Preferences folder in app's data folder in case it does not exist
    NSFileManager* fm = NSFileManager.defaultManager;
    NSURL* libraryPath = [fm URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].lastObject;
    NSURL* preferenceFolderPath = [libraryPath URLByAppendingPathComponent:@"Preferences"];
    if(![fm fileExistsAtPath:preferenceFolderPath.path]) {
        NSError* error;
        [fm createDirectoryAtPath:preferenceFolderPath.path withIntermediateDirectories:YES attributes:@{} error:&error];
    }

    // 处理iCloud（类方法需要使用 swizzleClassMethod）
    swizzleClassMethod(CKContainer.class, @selector(defaultContainer), @selector(hook_defaultContainer));
    swizzleClassMethod(CKContainer.class, @selector(containerWithIdentifier:),@selector(hook_containerWithIdentifier:));
    // 处理iCloud（实例方法）
    swizzle(CKContainer.class, @selector(accountStatusWithCompletionHandler:), @selector(hook_accountStatusWithCompletionHandler:));
    swizzle(CKContainer.class, @selector(fetchUserRecordIDWithCompletionHandler:), @selector(hook_fetchUserRecordIDWithCompletionHandler:));
    swizzle(CKContainer.class, @selector(requestApplicationPermission:completionHandler:), @selector(hook_requestApplicationPermission:completionHandler:));
    swizzle(CKContainer.class, @selector(addOperation:), @selector(hook_addOperation:));
    // 处理CKDatabase（实例方法）
    swizzle(CKDatabase.class, @selector(fetchRecordWithID:completionHandler:), @selector(hook_fetchRecordWithID:completionHandler:));
    swizzle(CKDatabase.class, @selector(performQuery:inZoneWithID:completionHandler:), @selector(hook_performQuery:inZoneWithID:completionHandler:));
    swizzle(CKDatabase.class, @selector(saveRecord:completionHandler:), @selector(hook_saveRecord:completionHandler:));
    swizzle(CKDatabase.class, @selector(deleteRecordWithID:completionHandler:), @selector(hook_deleteRecordWithID:completionHandler:));
    swizzle(CKDatabase.class, @selector(addOperation:), @selector(hook_addOperation:));
    // 处理Siri（类方法需要使用 swizzleClassMethod）
    swizzleClassMethod(INPreferences.class, @selector(requestSiriAuthorization:),@selector(hook_requestSiriAuthorization:));
    swizzleClassMethod(INPreferences.class, @selector(siriAuthorizationStatus),@selector(hook_siriAuthorizationStatus));
    swizzleClassMethod(INVocabulary.class, @selector(sharedVocabulary),@selector(hook_sharedVocabulary));
    swizzle(INPlayMediaIntent.class, @selector(initWithMediaItems:mediaContainer:playShuffled:playbackRepeatMode:resumePlayback:playbackQueueLocation:playbackSpeed:mediaSearch:),@selector(hook_initWithMediaItems:mediaContainer:playShuffled:playbackRepeatMode:resumePlayback:playbackQueueLocation:playbackSpeed:mediaSearch:));

    // Set the notification identity before guest initializers, even without TweakLoader.
    if ([NSUserDefaults.guestAppInfo[@"fixLocalNotification"] boolValue] || NSUserDefaults.isSideStore) {
        NSString *hostIdentifier = NSUserDefaults.lcMainBundle.bundleIdentifier;
        UNUserNotificationCenter *center = UNUserNotificationCenter.currentNotificationCenter;
        if (hostIdentifier.length && [center respondsToSelector:@selector(setBundleIdentifier:)]) {
            center.bundleIdentifier = hostIdentifier;
            LCLaunchLog(@"Notification", @"using host identity %@", hostIdentifier);
        }
    }

    // Keep authorization requests and both generations of permission queries consistent.
    swizzle(UNNotificationSettings.class, @selector(authorizationStatus), @selector(hook_authorizationStatus));
    swizzle(UNNotificationSettings.class, @selector(soundSetting), @selector(hook_soundSetting));
    swizzle(UNNotificationSettings.class, @selector(badgeSetting), @selector(hook_badgeSetting));
    swizzle(UNNotificationSettings.class, @selector(alertSetting), @selector(hook_alertSetting));
    swizzle(UNNotificationSettings.class, @selector(lockScreenSetting), @selector(hook_lockScreenSetting));
    swizzle(UNNotificationSettings.class, @selector(notificationCenterSetting), @selector(hook_notificationCenterSetting));
    swizzle(UNNotificationSettings.class, @selector(alertStyle), @selector(hook_alertStyle));
    swizzle(UNUserNotificationCenter.class, @selector(getNotificationSettingsWithCompletionHandler:), @selector(hook_getNotificationSettingsWithCompletionHandler:));
    swizzle(UNUserNotificationCenter.class, @selector(requestAuthorizationWithOptions:completionHandler:), @selector(hook_requestAuthorizationWithOptions:completionHandler:));
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    swizzle(UIApplication.class, @selector(currentUserNotificationSettings), @selector(hook_currentUserNotificationSettings));
#pragma clang diagnostic pop
}

NSArray* appleIdentifierPrefixes = @[
    @"com.apple.",
    @"group.com.apple.",
    @"systemgroup.com.apple."
];

bool isAppleIdentifier(NSString* identifier) {
    for(NSString* cur in appleIdentifierPrefixes) {
        if([identifier hasPrefix:cur]) {
            return true;
        }
    }
    return false;
}


@implementation CFPrefsPlistSource2
-(id)hook_initWithDomain:(CFStringRef)domain user:(CFStringRef)user byHost:(bool)host containerPath:(CFStringRef)containerPath containingPreferences:(id)arg5 {
    if(isAppleIdentifier((__bridge NSString*)domain)) {
        return [self hook_initWithDomain:domain user:user byHost:host containerPath:containerPath containingPreferences:arg5];
    }
    if(user == kCFPreferencesAnyUser) {
        user = kCFPreferencesCurrentUser;
    }
    return [self hook_initWithDomain:domain user:user byHost:host containerPath:(__bridge CFStringRef)appContainerPath containingPreferences:arg5];
}
@end


@implementation INPreferences (hook)
+ (void)hook_requestSiriAuthorization:(void (^)(INSiriAuthorizationStatus))handler {
    NSLog(@"Swizzled requestSiriAuthorization, denying access");
    if (handler) {
        handler(INSiriAuthorizationStatusDenied);
    }
}
+ (INSiriAuthorizationStatus)hook_siriAuthorizationStatus {
    NSLog(@"Swizzled requestSiriAuthorization, denying access");
    return INSiriAuthorizationStatusDenied;
}
@end

@implementation CKContainer (hook)
- (void)hook_accountStatusWithCompletionHandler:(void (^)(CKAccountStatus, NSError *))completionHandler {
    LCCloudKitLogMessage(@"CKContainer.accountStatus", nil);
    if (completionHandler) {
        // 返回无账户状态，模拟 iCloud 不可用
        completionHandler(CKAccountStatusNoAccount, [NSError errorWithDomain:@"CloudKit" code:-1 userInfo:@{NSLocalizedDescriptionKey: @"iCloud access denied"}]);
    }
}
+ (CKContainer *)hook_defaultContainer {
    LCCloudKitLogMessage(@"CKContainer.defaultContainer", nil);
    return nil;
}
+ (CKContainer *)hook_containerWithIdentifier:(NSString *)containerIdentifier {
    LCCloudKitLogMessage(@"CKContainer.containerWithIdentifier",
                         containerIdentifier.length ? [NSString stringWithFormat:@"id=%@", containerIdentifier] : @"id=(empty)");
    return nil;
}
// 阻止用户获取令牌
- (void)hook_fetchUserRecordIDWithCompletionHandler:(void (^)(CKRecordID *recordID, NSError *error))completionHandler {
    LCCloudKitLogMessage(@"CKContainer.fetchUserRecordID", nil);
    // 返回虚假信息
    if (completionHandler) {
        NSError *error = [NSError errorWithDomain:CKErrorDomain
                                             code:CKErrorNotAuthenticated
                                         userInfo:@{NSLocalizedDescriptionKey: @"User authentication failed"}];
        completionHandler(nil, error);
    }
}
// 阻止权限检查
- (void)hook_requestApplicationPermission:(CKApplicationPermissions)permission completionHandler:(void (^)(CKApplicationPermissionStatus status, NSError *error))completion {
    LCCloudKitLogMessage(@"CKContainer.requestApplicationPermission", [NSString stringWithFormat:@"perm=%lu", (unsigned long)permission]);
    // 总是返回无权限状态
    if (completion) {
        NSError *error = [NSError errorWithDomain:CKErrorDomain
                                             code:CKErrorPermissionFailure
                                         userInfo:@{NSLocalizedDescriptionKey: @"iCloud access denied"}];
        completion(CKApplicationPermissionStatusDenied, error);
    }
}
- (void)hook_addOperation:(CKOperation *)operation {
    LCCloudKitLogMessage(@"CKContainer.addOperation", operation ? [NSString stringWithFormat:@"op=%@", NSStringFromClass(operation.class)] : nil);
}
@end

@implementation INVocabulary (hook)

+ (instancetype)hook_sharedVocabulary {
    return nil;
}

@end

@implementation INPlayMediaIntent (hook)

- (instancetype)hook_initWithMediaItems:(nullable NSArray<INMediaItem *> *)mediaItems
        mediaContainer:(nullable INMediaItem *)mediaContainer
        playShuffled:(nullable NSNumber *)playShuffled
        playbackRepeatMode:(INPlaybackRepeatMode)playbackRepeatMode
        resumePlayback:(nullable NSNumber *)resumePlayback
        playbackQueueLocation:(INPlaybackQueueLocation)playbackQueueLocation
        playbackSpeed:(nullable NSNumber *)playbackSpeed
        mediaSearch:(nullable INMediaSearch *)mediaSearch {
    return nil;
}

@end

@implementation CKDatabase (hook)
- (void)hook_fetchRecordWithID:(CKRecordID *)recordID completionHandler:(void (NS_SWIFT_SENDABLE ^)(CKRecord * _Nullable record, NSError * _Nullable error))completionHandler {
    LCCloudKitLogMessage(@"CKDatabase.fetchRecord", recordID.recordName.length ? [NSString stringWithFormat:@"record=%@", recordID.recordName] : nil);
    if (completionHandler) {
        NSError *error = [NSError errorWithDomain:CKErrorDomain
                                             code:CKErrorPermissionFailure
                                         userInfo:@{NSLocalizedDescriptionKey: @"iCloud access denied"}];
        completionHandler(nil, error);
    }
}
- (void)hook_performQuery:(CKQuery *)query inZoneWithID:(nullable CKRecordZoneID *)zoneID completionHandler:(void (NS_SWIFT_SENDABLE ^)(NSArray<CKRecord *> * _Nullable results, NSError * _Nullable error))completionHandler {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (query.recordType.length > 0) {
        [parts addObject:[NSString stringWithFormat:@"recordType=%@", query.recordType]];
    }
    if (zoneID.zoneName.length > 0) {
        [parts addObject:[NSString stringWithFormat:@"zone=%@", zoneID.zoneName]];
    }
    LCCloudKitLogMessage(@"CKDatabase.performQuery", parts.count ? [parts componentsJoinedByString:@" "] : nil);
    if (completionHandler) {
        NSError *error = [NSError errorWithDomain:CKErrorDomain
                                             code:CKErrorPermissionFailure
                                         userInfo:@{NSLocalizedDescriptionKey: @"iCloud access denied"}];
        completionHandler(nil, error);
    }
}
- (void)hook_saveRecord:(CKRecord *)record completionHandler:(void (NS_SWIFT_SENDABLE ^)(CKRecord * _Nullable record, NSError * _Nullable error))completionHandler {
    LCCloudKitLogMessage(@"CKDatabase.saveRecord", record.recordType.length ? [NSString stringWithFormat:@"recordType=%@", record.recordType] : nil);
    if (completionHandler) {
        NSError *error = [NSError errorWithDomain:CKErrorDomain
                                             code:CKErrorPermissionFailure
                                         userInfo:@{NSLocalizedDescriptionKey: @"iCloud access denied"}];
        completionHandler(nil, error);
    }
}
- (void)hook_deleteRecordWithID:(CKRecordID *)recordID completionHandler:(void (NS_SWIFT_SENDABLE ^)(CKRecordID * _Nullable recordID, NSError * _Nullable error))completionHandler {
    LCCloudKitLogMessage(@"CKDatabase.deleteRecord", recordID.recordName.length ? [NSString stringWithFormat:@"record=%@", recordID.recordName] : nil);
    if (completionHandler) {
        NSError *error = [NSError errorWithDomain:CKErrorDomain
                                             code:CKErrorPermissionFailure
                                         userInfo:@{NSLocalizedDescriptionKey: @"iCloud access denied"}];
        completionHandler(nil, error);
    }
}
- (void)hook_addOperation:(CKDatabaseOperation *)operation {
    LCCloudKitLogMessage(@"CKDatabase.addOperation", operation ? [NSString stringWithFormat:@"op=%@", NSStringFromClass(operation.class)] : nil);
}
@end


static void LCLogNotificationAuthorization(UNAuthorizationOptions options, BOOL granted, NSError *error) {
    static NSMutableSet<NSString *> *seenKeys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        seenKeys = [NSMutableSet set];
    });
    NSString *key = [NSString stringWithFormat:@"%lu|%d|%@|%ld",
                     (unsigned long)options,
                     granted,
                     error.domain ?: @"",
                     (long)error.code];
    BOOL shouldLog = NO;
    @synchronized (seenKeys) {
        if (seenKeys.count < 64 && ![seenKeys containsObject:key]) {
            [seenKeys addObject:key];
            shouldLog = YES;
        }
    }
    if (shouldLog) {
        LCLaunchLog(@"Notification", @"authorization options=%lu systemGranted=%d error=%@; reporting authorized to guest",
                    (unsigned long)options, granted, error);
    }
}

@implementation UNUserNotificationCenter (hook)

- (void)hook_requestAuthorizationWithOptions:(UNAuthorizationOptions)options completionHandler:(void (^)(BOOL granted, NSError *error))completionHandler {
    [self hook_requestAuthorizationWithOptions:options completionHandler:^(BOOL granted, NSError *error) {
        LCLogNotificationAuthorization(options, granted, error);
        if (completionHandler) {
            completionHandler(YES, nil);
        }
    }];
}

- (void)hook_getNotificationSettingsWithCompletionHandler:(void (^)(UNNotificationSettings *settings))completionHandler {
    // 调用原始方法获取真实的 settings 对象（swizzle 后 hook_ 指向原始实现）
    [self hook_getNotificationSettingsWithCompletionHandler:completionHandler];
    // UNNotificationSettings 的各属性已通过 swizzle 被伪造为已授权状态，
    // 所以直接透传即可，回调中应用读取到的 settings 属性都是伪造值
}

@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@implementation UIApplication (LCNotificationPermissions)

- (UIUserNotificationSettings *)hook_currentUserNotificationSettings {
    UIUserNotificationSettings *settings = [self hook_currentUserNotificationSettings];
    return [UIUserNotificationSettings settingsForTypes:UIUserNotificationTypeAlert | UIUserNotificationTypeBadge | UIUserNotificationTypeSound
                                            categories:settings.categories];
}

@end
#pragma clang diagnostic pop

@implementation UNNotificationSettings (hook)

- (UNAuthorizationStatus)hook_authorizationStatus {
    // 强制返回 Authorized (2)
    return UNAuthorizationStatusAuthorized;
}

// 2. 伪造具体功能的开关状态 (防止应用检查细分权限)
- (UNNotificationSetting)hook_soundSetting {
    return UNNotificationSettingEnabled;
}

- (UNNotificationSetting)hook_badgeSetting {
    return UNNotificationSettingEnabled;
}

- (UNNotificationSetting)hook_alertSetting {
    return UNNotificationSettingEnabled;
}

- (UNNotificationSetting)hook_lockScreenSetting {
    return UNNotificationSettingEnabled;
}

- (UNNotificationSetting)hook_notificationCenterSetting {
    return UNNotificationSettingEnabled;
}

- (UNNotificationSetting)hook_alertStyle {
    return UNAlertStyleBanner;
}

@end
