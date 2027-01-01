//
//  SecItem.m
//  LiveContainer
//
//  Created by s s on 2024/11/29.
//
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <objc/runtime.h>
@import LocalAuthentication;
#import "utils.h"
#import <CommonCrypto/CommonDigest.h>
#import "../../litehook/src/litehook.h"
#import "LCGlobalRebind.h"
#import "LCSharedUtils.h"
#import "LCMachOUtils.h"
#import "LCManagedKeychain.h"
#import "LCKeychainACL.h"
#import "LCDebugLog.h"
#include <dlfcn.h>

extern void* (*msHookFunction)(void *symbol, void *hook, void **old);
OSStatus (*orig_SecItemAdd)(CFDictionaryRef attributes, CFTypeRef *result) = SecItemAdd;
OSStatus (*orig_SecItemCopyMatching)(CFDictionaryRef query, CFTypeRef *result) = SecItemCopyMatching;
OSStatus (*orig_SecItemUpdate)(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) = SecItemUpdate;
OSStatus (*orig_SecItemDelete)(CFDictionaryRef query) = SecItemDelete;
SecKeyRef (*orig_SecKeyCreateRandomKey)(CFDictionaryRef parameters, CFErrorRef *error) = SecKeyCreateRandomKey;
SecKeyRef (*orig_SecKeyCreateWithData)(CFDataRef keyData, CFDictionaryRef parameters, CFErrorRef *error) = SecKeyCreateWithData;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
OSStatus (*orig_SecKeyGeneratePair)(CFDictionaryRef query, SecKeyRef *publicKey, SecKeyRef *privateKey) = SecKeyGeneratePair;
#pragma clang diagnostic pop
CFDictionaryRef (*orig_SecKeyCopyAttributes)(SecKeyRef key) = SecKeyCopyAttributes;
CFDataRef (*orig_SecKeyCopyExternalRepresentation)(SecKeyRef key, CFErrorRef *error) = SecKeyCopyExternalRepresentation;
CFDataRef (*orig_SecKeyCreateSignature)(SecKeyRef key, SecKeyAlgorithm algorithm, CFDataRef dataToSign, CFErrorRef *error) = SecKeyCreateSignature;
CFDataRef (*orig_SecKeyCreateDecryptedData)(SecKeyRef key, SecKeyAlgorithm algorithm, CFDataRef ciphertext, CFErrorRef *error) = SecKeyCreateDecryptedData;
CFDataRef (*orig_SecKeyCopyKeyExchangeResult)(SecKeyRef privateKey, SecKeyAlgorithm algorithm, SecKeyRef publicKey, CFDictionaryRef parameters, CFErrorRef *error) = SecKeyCopyKeyExchangeResult;

// Resolve the true Security.framework exports directly via dlsym so third-party
// tweaks that also globally rebind SecItem* cannot form a mutual recursion loop.
static void LCResolveRealSecurityFunctions(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOLOAD);
        if (!security) return;
        void *sym = NULL;
        if ((sym = dlsym(security, "SecItemAdd"))) orig_SecItemAdd = (OSStatus (*)(CFDictionaryRef, CFTypeRef *))sym;
        if ((sym = dlsym(security, "SecItemCopyMatching"))) orig_SecItemCopyMatching = (OSStatus (*)(CFDictionaryRef, CFTypeRef *))sym;
        if ((sym = dlsym(security, "SecItemUpdate"))) orig_SecItemUpdate = (OSStatus (*)(CFDictionaryRef, CFDictionaryRef))sym;
        if ((sym = dlsym(security, "SecItemDelete"))) orig_SecItemDelete = (OSStatus (*)(CFDictionaryRef))sym;
        if ((sym = dlsym(security, "SecKeyCreateRandomKey"))) orig_SecKeyCreateRandomKey = (SecKeyRef (*)(CFDictionaryRef, CFErrorRef *))sym;
        if ((sym = dlsym(security, "SecKeyCreateWithData"))) orig_SecKeyCreateWithData = (SecKeyRef (*)(CFDataRef, CFDictionaryRef, CFErrorRef *))sym;
        if ((sym = dlsym(security, "SecKeyGeneratePair"))) orig_SecKeyGeneratePair = (OSStatus (*)(CFDictionaryRef, SecKeyRef *, SecKeyRef *))sym;
        if ((sym = dlsym(security, "SecKeyCopyAttributes"))) orig_SecKeyCopyAttributes = (CFDictionaryRef (*)(SecKeyRef))sym;
        if ((sym = dlsym(security, "SecKeyCopyExternalRepresentation"))) orig_SecKeyCopyExternalRepresentation = (CFDataRef (*)(SecKeyRef, CFErrorRef *))sym;
        if ((sym = dlsym(security, "SecKeyCreateSignature"))) orig_SecKeyCreateSignature = (CFDataRef (*)(SecKeyRef, SecKeyAlgorithm, CFDataRef, CFErrorRef *))sym;
        if ((sym = dlsym(security, "SecKeyCreateDecryptedData"))) orig_SecKeyCreateDecryptedData = (CFDataRef (*)(SecKeyRef, SecKeyAlgorithm, CFDataRef, CFErrorRef *))sym;
        if ((sym = dlsym(security, "SecKeyCopyKeyExchangeResult"))) orig_SecKeyCopyKeyExchangeResult = (CFDataRef (*)(SecKeyRef, SecKeyAlgorithm, SecKeyRef, CFDictionaryRef, CFErrorRef *))sym;
    });
}

NSString* accessGroup = nil;
NSString* containerId = nil;

static NSURL *managedKeychainDirectory;
static char sManagedKeychainRootRaw[PATH_MAX];
static size_t sManagedKeychainRootRawLen;
static char sManagedKeychainRootResolved[PATH_MAX];
static size_t sManagedKeychainRootResolvedLen;
static LCKeychainMigration *managedKeychainMigration;
static LCKeychainContext *managedKeychainContext;

#pragma mark - LAContext ApplicationPassword Capture

static BOOL (*orig_LAContext_setCredential)(id self, SEL _cmd, NSData *credential, LACredentialType type) = NULL;
static BOOL hook_LAContext_setCredential(id self, SEL _cmd, NSData *credential, LACredentialType type) {
    BOOL result = orig_LAContext_setCredential ? orig_LAContext_setCredential(self, _cmd, credential, type) : YES;
    if (type == LACredentialTypeApplicationPassword) {
        [LCKeychainACL setApplicationPassword:credential forContext:(LAContext *)self];
    }
    return result;
}

static void LCInstallLAContextCredentialHook(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Method m = class_getInstanceMethod(LAContext.class, @selector(setCredential:type:));
        if (!m) return;
        orig_LAContext_setCredential = (BOOL (*)(id, SEL, NSData *, LACredentialType))method_getImplementation(m);
        method_setImplementation(m, (IMP)hook_LAContext_setCredential);
    });
}

#pragma mark - Entitlements Parsing for AccessGroup Sharing

static BOOL LCIsLiveContainerHostGroup(NSString *group) {
    if (![group isKindOfClass:NSString.class]) return YES;
    NSString *lower = group.lowercaseString;
    return [lower containsString:@".com.kdt.livecontainer"] || [lower hasPrefix:@"com.kdt.livecontainer"];
}

static NSDictionary *LCReadBundleMetaPlist(NSBundle *bundle, BOOL isExtension) {
    if (!bundle.bundlePath.length) return nil;
    NSString *metaName = isExtension ? @"LCAppExtension.plist" : @"LCAppInfo.plist";
    NSDictionary *meta = [NSDictionary dictionaryWithContentsOfFile:[bundle.bundlePath stringByAppendingPathComponent:metaName]];
    return [meta isKindOfClass:NSDictionary.class] ? meta : nil;
}

static NSDictionary *LCReadBundleEntitlements(NSBundle *bundle, BOOL isExtension, NSDictionary *meta) {
    if (!bundle) return nil;
    // 0. Try cached original guest entitlements saved before patching/re-signing.
    NSDictionary *cached = meta ? meta[@"LCOriginalEntitlements"] : LCReadBundleMetaPlist(bundle, isExtension)[@"LCOriginalEntitlements"];
    if ([cached isKindOfClass:NSDictionary.class] && cached.count > 0) {
        return cached;
    }
    // 1. Try Mach-O LC_CODE_SIGNATURE embedded entitlements XML.
    if (bundle.executablePath.length) {
        NSString *xml = getExecutableEntitlementXML(bundle.executablePath);
        if ([xml isKindOfClass:NSString.class] && [xml containsString:@"<plist"]) {
            NSData *data = [xml dataUsingEncoding:NSUTF8StringEncoding];
            id parsed = data ? [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil] : nil;
            if ([parsed isKindOfClass:NSDictionary.class]) return parsed;
        }
    }
    // 2. Fallback: embedded.mobileprovision CMS plist (contains Entitlements dictionary).
    NSString *provPath = [bundle.bundlePath stringByAppendingPathComponent:@"embedded.mobileprovision"];
    NSData *provData = [NSData dataWithContentsOfFile:provPath];
    if (provData.length) {
        NSData *startTag = [@"<plist" dataUsingEncoding:NSUTF8StringEncoding];
        NSData *endTag = [@"</plist>" dataUsingEncoding:NSUTF8StringEncoding];
        NSRange start = [provData rangeOfData:startTag options:0 range:NSMakeRange(0, provData.length)];
        if (start.location != NSNotFound) {
            NSRange end = [provData rangeOfData:endTag options:0 range:NSMakeRange(start.location, provData.length - start.location)];
            if (end.location != NSNotFound) {
                NSData *xmlData = [provData subdataWithRange:NSMakeRange(start.location, NSMaxRange(end) - start.location)];
                id prov = [NSPropertyListSerialization propertyListWithData:xmlData options:0 format:nil error:nil];
                if ([prov isKindOfClass:NSDictionary.class] && [prov[@"Entitlements"] isKindOfClass:NSDictionary.class]) {
                    return prov[@"Entitlements"];
                }
            }
        }
    }
    return nil;
}

static LCKeychainContext *LCBuildGuestKeychainContext(NSString *appBundlePath,
                                                      NSString *activeBundlePath,
                                                      BOOL isExtension,
                                                      NSURL *legacyExtensionStore) {
    NSBundle *activeBundle = activeBundlePath.length ? [NSBundle bundleWithPath:activeBundlePath] : nil;
    NSBundle *appBundle = appBundlePath.length ? [NSBundle bundleWithPath:appBundlePath] : nil;
    NSDictionary *meta = nil;
    if (!isExtension && [activeBundlePath isEqualToString:NSBundle.mainBundle.bundlePath] &&
        [NSUserDefaults.guestAppInfo isKindOfClass:NSDictionary.class]) {
        meta = NSUserDefaults.guestAppInfo;
    } else {
        meta = LCReadBundleMetaPlist(activeBundle, isExtension);
    }
    NSString *bundleID = activeBundle.bundleIdentifier;
    if (!isExtension && [meta[@"doUseLCBundleId"] boolValue] &&
        [meta[@"LCOrignalBundleIdentifier"] isKindOfClass:NSString.class] &&
        [meta[@"LCOrignalBundleIdentifier"] length] > 0) {
        bundleID = meta[@"LCOrignalBundleIdentifier"];
    }
    if (!bundleID.length) {
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[activeBundlePath stringByAppendingPathComponent:@"Info.plist"]];
        bundleID = [info[@"CFBundleIdentifier"] isKindOfClass:NSString.class] ? info[@"CFBundleIdentifier"] : nil;
    }

    NSDictionary *entitlements = LCReadBundleEntitlements(activeBundle, isExtension, meta);
    NSString *teamID = [entitlements[@"com.apple.developer.team-identifier"] isKindOfClass:NSString.class]
        ? entitlements[@"com.apple.developer.team-identifier"] : nil;
    NSString *appID = [entitlements[@"application-identifier"] isKindOfClass:NSString.class]
        ? entitlements[@"application-identifier"] : nil;
    if (appID && LCIsLiveContainerHostGroup(appID)) appID = nil;
    if (!teamID.length && [meta[@"LCOriginalTeamID"] isKindOfClass:NSString.class] && [meta[@"LCOriginalTeamID"] length] > 0) {
        teamID = meta[@"LCOriginalTeamID"];
    }

    NSArray *rawGroups = [entitlements[@"keychain-access-groups"] isKindOfClass:NSArray.class]
        ? entitlements[@"keychain-access-groups"] : nil;

    NSMutableOrderedSet<NSString *> *guestGroups = [NSMutableOrderedSet orderedSet];
    for (id entry in rawGroups) {
        if (![entry isKindOfClass:NSString.class] || ![entry length]) continue;
        if (LCIsLiveContainerHostGroup(entry)) continue;
        [guestGroups addObject:entry];
    }
    if (appID.length) [guestGroups addObject:appID];

    // App Groups are also valid access groups for Keychain clients. Preserve
    // only groups explicitly declared by the guest entitlements. They come
    // after the app identifier, matching Apple's default-group ordering.
    NSArray *rawAppGroups = [entitlements[@"com.apple.security.application-groups"] isKindOfClass:NSArray.class]
        ? entitlements[@"com.apple.security.application-groups"] : nil;
    for (id entry in rawAppGroups) {
        if (![entry isKindOfClass:NSString.class] || ![entry length]) continue;
        if (LCIsLiveContainerHostGroup(entry)) continue;
        [guestGroups addObject:entry];
    }

    // Check whether the parsed entitlements genuinely belong to this guest binary (not overwritten by LC's profile).
    BOOL hasAuthenticEntitlements = NO;
    if (guestGroups.count > 0 && bundleID.length) {
        if (appID.length && ([appID hasSuffix:bundleID] || [appID isEqualToString:bundleID])) {
            hasAuthenticEntitlements = YES;
        } else {
            for (NSString *g in guestGroups) {
                if ([g hasSuffix:bundleID]) {
                    hasAuthenticEntitlements = YES;
                    break;
                }
            }
        }
    }

    NSString *defaultGroup = guestGroups.firstObject;
    if (!defaultGroup.length && bundleID.length) {
        defaultGroup = teamID.length ? [NSString stringWithFormat:@"%@.%@", teamID, bundleID] : bundleID;
    }

    LCKeychainContext *ctx = [LCKeychainContext new];
    ctx.defaultAccessGroup = defaultGroup;
    ctx.teamIdentifier = teamID;
    ctx.ownsLegacyEmptyGroup = !isExtension;
    ctx.legacyExtensionDirectory = legacyExtensionStore;

    if (hasAuthenticEntitlements) {
        if (defaultGroup.length) [guestGroups addObject:defaultGroup];
        // Keep bare bundleID readable for containers upgraded from before TeamID preservation.
        if (bundleID.length) [guestGroups addObject:bundleID];
        ctx.allowedAccessGroups = guestGroups.set;
        ctx.enforceAccessGroups = YES;
    } else {
        // Decrypted or ZSign-re-signed IPA without original guest keychain-access-groups:
        // keep permissive mode for explicit shared groups, while isolating private default groups
        // between the main app and its PlugIns extensions.
        ctx.enforceAccessGroups = NO;
        NSMutableSet<NSString *> *peerPrivate = [NSMutableSet set];
        if (isExtension && appBundle.bundleIdentifier.length && ![appBundle.bundleIdentifier isEqualToString:bundleID]) {
            [peerPrivate addObject:appBundle.bundleIdentifier];
        }
        if (appBundlePath.length) {
            NSURL *pluginsURL = [NSURL fileURLWithPath:[appBundlePath stringByAppendingPathComponent:@"PlugIns"] isDirectory:YES];
            NSArray<NSURL *> *plugins = [NSFileManager.defaultManager contentsOfDirectoryAtURL:pluginsURL includingPropertiesForKeys:nil options:0 error:nil];
            for (NSURL *url in plugins) {
                if (![url.pathExtension isEqualToString:@"appex"]) continue;
                NSBundle *extBundle = [NSBundle bundleWithURL:url];
                if (extBundle.bundleIdentifier.length && ![extBundle.bundleIdentifier isEqualToString:bundleID]) {
                    [peerPrivate addObject:extBundle.bundleIdentifier];
                }
            }
        }
        if (peerPrivate.count) ctx.excludedPeerPrivateGroups = peerPrivate.copy;
    }
    return ctx;
}

#pragma mark - Guest Image Filter & Managed Hook Trampolines

static const char *LCStripPrivatePrefix(const char *path) {
    if (!path) return "";
    if (strncmp(path, "/private/", 9) == 0) {
        return path + 8;
    }
    return path;
}

static void LCStoreNormalizedRoot(NSString *bundlePath, char *dst, size_t dstSize, size_t *outLen) {
    dst[0] = '\0';
    *outLen = 0;
    if (!bundlePath.length) return;
    const char *raw = LCStripPrivatePrefix(bundlePath.fileSystemRepresentation);
    if (!raw || raw[0] == '\0') return;
    size_t len = strlcpy(dst, raw, dstSize);
    if (len >= dstSize) {
        dst[0] = '\0';
        return;
    }
    while (len > 1 && dst[len - 1] == '/') {
        dst[--len] = '\0';
    }
    if (len + 1 < dstSize) {
        dst[len++] = '/';
        dst[len] = '\0';
        *outLen = len;
    } else {
        dst[0] = '\0';
    }
}

static bool LCMatchesGuestRoot(const char *normPath, const char *root, size_t rootLen) {
    return rootLen > 0 && strncmp(normPath, root, rootLen) == 0;
}

static bool LCManagedKeychainGuestImage(const mach_header_u *header, const char *imagePath) {
    const char *path = imagePath;
    if (!path || path[0] == '\0') {
        Dl_info info = {};
        if (!dladdr(header, &info) || !info.dli_fname) return false;
        path = info.dli_fname;
    }
    const char *normPath = LCStripPrivatePrefix(path);
    if (LCMatchesGuestRoot(normPath, sManagedKeychainRootResolved, sManagedKeychainRootResolvedLen) ||
        LCMatchesGuestRoot(normPath, sManagedKeychainRootRaw, sManagedKeychainRootRawLen)) {
        return true;
    }
    if (strncmp(normPath, "/System/", 8) == 0 ||
        strncmp(normPath, "/usr/", 5) == 0 ||
        strncmp(normPath, "/Developer/", 11) == 0) {
        return false;
    }
    char resolvedBuf[PATH_MAX];
    const char *resolved = realpath(path, resolvedBuf);
    if (!resolved) return false;
    return LCMatchesGuestRoot(LCStripPrivatePrefix(resolved), sManagedKeychainRootResolved, sManagedKeychainRootResolvedLen);
}

static OSStatus LCManagedAdd(CFDictionaryRef input, CFTypeRef *result) {
    return LCManagedKeychainPerformWithContext(managedKeychainDirectory, managedKeychainContext, managedKeychainMigration, LCKeychainAdd, input, NULL, result);
}

static OSStatus LCManagedCopy(CFDictionaryRef input, CFTypeRef *result) {
    return LCManagedKeychainPerformWithContext(managedKeychainDirectory, managedKeychainContext, managedKeychainMigration, LCKeychainCopy, input, NULL, result);
}

static OSStatus LCManagedUpdate(CFDictionaryRef input, CFDictionaryRef updates) {
    return LCManagedKeychainPerformWithContext(managedKeychainDirectory, managedKeychainContext, managedKeychainMigration, LCKeychainUpdate, input, updates, NULL);
}

static OSStatus LCManagedDelete(CFDictionaryRef input) {
    return LCManagedKeychainPerformWithContext(managedKeychainDirectory, managedKeychainContext, managedKeychainMigration, LCKeychainDelete, input, NULL, NULL);
}

static SecKeyRef LCManagedRandomKey(CFDictionaryRef parameters, CFErrorRef *error) {
    return LCManagedCreateRandomKeyWithContext(managedKeychainDirectory, managedKeychainContext, parameters, error);
}

static OSStatus LCManagedKeyPair(CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    return LCManagedGenerateKeyPairWithContext(managedKeychainDirectory, managedKeychainContext, parameters, publicKey, privateKey);
}

static CFDictionaryRef LCManagedHookSecKeyCopyAttributes(SecKeyRef key) {
    CFDictionaryRef native = orig_SecKeyCopyAttributes ? orig_SecKeyCopyAttributes(key) : NULL;
    CFDictionaryRef merged = LCManagedCopyKeyAttributes(key, native);
    if (native) CFRelease(native);
    return merged;
}

static CFDataRef LCManagedHookSecKeyCopyExternalRepresentation(SecKeyRef key, CFErrorRef *error) {
    if (!LCManagedKeyIsExportAllowed(key, error)) {
        return NULL;
    }
    return orig_SecKeyCopyExternalRepresentation ? orig_SecKeyCopyExternalRepresentation(key, error) : NULL;
}

static CFDataRef LCManagedHookSecKeyCreateSignature(SecKeyRef key, SecKeyAlgorithm algorithm, CFDataRef dataToSign, CFErrorRef *error) {
    if (!LCManagedAuthorizePrivateKeyUse(key, error)) {
        return NULL;
    }
    return orig_SecKeyCreateSignature ? orig_SecKeyCreateSignature(key, algorithm, dataToSign, error) : NULL;
}

static CFDataRef LCManagedHookSecKeyCreateDecryptedData(SecKeyRef key, SecKeyAlgorithm algorithm, CFDataRef ciphertext, CFErrorRef *error) {
    if (!LCManagedAuthorizePrivateKeyUse(key, error)) {
        return NULL;
    }
    return orig_SecKeyCreateDecryptedData ? orig_SecKeyCreateDecryptedData(key, algorithm, ciphertext, error) : NULL;
}

static CFDataRef LCManagedHookSecKeyCopyKeyExchangeResult(SecKeyRef privateKey, SecKeyAlgorithm algorithm, SecKeyRef publicKey, CFDictionaryRef parameters, CFErrorRef *error) {
    if (!LCManagedAuthorizePrivateKeyUse(privateKey, error)) {
        return NULL;
    }
    return orig_SecKeyCopyKeyExchangeResult ? orig_SecKeyCopyKeyExchangeResult(privateKey, algorithm, publicKey, parameters, error) : NULL;
}

NSURL *LCManagedKeychainActiveDirectory(void) {
    return managedKeychainDirectory;
}

static BOOL LCManagedKeychainHooksInstallInternal(NSString *appBundlePath,
                                                  NSString *activeBundlePath,
                                                  NSString *containerPath,
                                                  NSURL *store,
                                                  NSURL *legacyExtensionStore,
                                                  BOOL isExtension) {
    if (!appBundlePath.isAbsolutePath || !containerPath.isAbsolutePath || !store.isFileURL || !store.path.isAbsolutePath) {
        LCKeychainLogMessage(@"init", @"none", errSecParam, @"invalid-guest-path");
        return NO;
    }
    LCStoreNormalizedRoot(appBundlePath, sManagedKeychainRootRaw, sizeof(sManagedKeychainRootRaw), &sManagedKeychainRootRawLen);
    LCStoreNormalizedRoot(appBundlePath.stringByResolvingSymlinksInPath, sManagedKeychainRootResolved, sizeof(sManagedKeychainRootResolved), &sManagedKeychainRootResolvedLen);
    managedKeychainDirectory = store;
    managedKeychainMigration = [LCKeychainMigration new];
    if (!isExtension) {
        managedKeychainMigration.oldDirectory = [NSURL fileURLWithPath:[containerPath stringByAppendingPathComponent:@"Library/LCManagedKeychain"] isDirectory:YES];
    }
    managedKeychainContext = LCBuildGuestKeychainContext(appBundlePath, activeBundlePath ?: appBundlePath, isExtension, legacyExtensionStore);

    LCResolveRealSecurityFunctions();
    LCInstallLAContextCredentialHook();

    // Only redirect imports from the guest bundle (including PlugIns & Frameworks), not LC or OS frameworks.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    const struct { void *replacee; void *replacement; } hooks[] = {
        { (void *)SecItemAdd, (void *)LCManagedAdd },
        { (void *)SecItemCopyMatching, (void *)LCManagedCopy },
        { (void *)SecItemUpdate, (void *)LCManagedUpdate },
        { (void *)SecItemDelete, (void *)LCManagedDelete },
        { (void *)SecKeyCreateRandomKey, (void *)LCManagedRandomKey },
        { (void *)SecKeyCreateWithData, (void *)LCManagedCreateKeyWithData },
        { (void *)SecKeyGeneratePair, (void *)LCManagedKeyPair },
        { (void *)SecKeyCopyAttributes, (void *)LCManagedHookSecKeyCopyAttributes },
        { (void *)SecKeyCopyExternalRepresentation, (void *)LCManagedHookSecKeyCopyExternalRepresentation },
        { (void *)SecKeyCreateSignature, (void *)LCManagedHookSecKeyCreateSignature },
        { (void *)SecKeyCreateDecryptedData, (void *)LCManagedHookSecKeyCreateDecryptedData },
        { (void *)SecKeyCopyKeyExchangeResult, (void *)LCManagedHookSecKeyCopyKeyExchangeResult },
    };
#pragma clang diagnostic pop
    uint32_t installed = 0;
    for (size_t i = 0; i < sizeof(hooks) / sizeof(hooks[0]); i++) {
        if (LCGlobalRebindAdd(hooks[i].replacee, hooks[i].replacement, LCManagedKeychainGuestImage)) {
            installed++;
        }
    }
    if (installed != sizeof(hooks) / sizeof(hooks[0])) {
        LCKeychainLogMessage(@"init", @"none", errSecNotAvailable, @"hook-registration-failed");
        return NO;
    }
    return YES;
}

BOOL LCManagedKeychainHooksInit(NSString *bundlePath, NSString *containerPath, NSURL *store, NSString *legacyAlias) {
    // Built-in SideStore is a host utility and must retain access to the real
    // system keychain for certificates and refresh credentials. Keep this as
    // a keychain mode decision at the installation boundary so future managed
    // keychain features do not need scattered SideStore special cases.
    if (NSUserDefaults.isSideStore) {
        LCDebugLog(@"Keychain", @"mode=system guest=SideStore managed-hooks=disabled");
        return YES;
    }
    (void)legacyAlias;
    return LCManagedKeychainHooksInstallInternal(bundlePath, bundlePath, containerPath, store, nil, NO);
}

BOOL LCManagedKeychainHooksInitForExtension(NSString *appBundlePath, NSString *extensionBundlePath, NSString *containerPath, NSURL *sharedStore, NSURL *legacyExtensionStore) {
    if (NSUserDefaults.isSideStore) {
        LCDebugLog(@"Keychain", @"mode=system guest=SideStore extension-managed-hooks=disabled");
        return YES;
    }
    return LCManagedKeychainHooksInstallInternal(appBundlePath, extensionBundlePath, containerPath, sharedStore, legacyExtensionStore, YES);
}

#pragma mark - Legacy System Keychain Hooks (Retained for Built-in SideStore compatibility)

OSStatus new_SecItemAdd(CFDictionaryRef attributes, CFTypeRef *result) {
    if (!attributes) {
        return orig_SecItemAdd(attributes, result);
    }
    NSMutableDictionary *attributesCopy = ((__bridge NSDictionary *)attributes).mutableCopy;
    attributesCopy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    if (!attributesCopy[@"alis"]) {
        attributesCopy[@"alis"] = containerId;
    }
    OSStatus status = orig_SecItemAdd((__bridge CFDictionaryRef)attributesCopy, result);
    if (status == errSecParam) {
        return orig_SecItemAdd(attributes, result);
    }
    return status;
}

OSStatus new_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    if (!query) {
        return orig_SecItemCopyMatching(query, result);
    }
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)query).mutableCopy;
    queryCopy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    OSStatus status = orig_SecItemCopyMatching((__bridge CFDictionaryRef)queryCopy, result);
    if (status == errSecParam) {
        return orig_SecItemCopyMatching(query, result);
    }
    return status;
}

OSStatus new_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributesToUpdate) {
    if (!query || !attributesToUpdate) {
        return orig_SecItemUpdate(query, attributesToUpdate);
    }
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)query).mutableCopy;
    queryCopy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    NSMutableDictionary *attrCopy = ((__bridge NSDictionary *)attributesToUpdate).mutableCopy;
    attrCopy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    OSStatus status = orig_SecItemUpdate((__bridge CFDictionaryRef)queryCopy, (__bridge CFDictionaryRef)attrCopy);
    if (status == errSecParam) {
        return orig_SecItemUpdate(query, attributesToUpdate);
    }
    return status;
}

OSStatus new_SecItemDelete(CFDictionaryRef query) {
    if (!query) {
        return orig_SecItemDelete(query);
    }
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)query).mutableCopy;
    queryCopy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    OSStatus status = orig_SecItemDelete((__bridge CFDictionaryRef)queryCopy);
    if (status == errSecParam) {
        return orig_SecItemDelete(query);
    }
    return status;
}

SecKeyRef new_SecKeyCreateRandomKey(CFDictionaryRef parameters, CFErrorRef *error) {
    if (!parameters) {
        return orig_SecKeyCreateRandomKey(parameters, error);
    }
    NSMutableDictionary *paramsCopy = ((__bridge NSDictionary *)parameters).mutableCopy;
    paramsCopy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    SecKeyRef key = orig_SecKeyCreateRandomKey((__bridge CFDictionaryRef)paramsCopy, error);
    if (!key) {
        if (error && *error) {
            CFRelease(*error);
            *error = NULL;
        }
        key = orig_SecKeyCreateRandomKey(parameters, error);
    }
    return key;
}

SecKeyRef new_SecKeyCreateWithData(CFDataRef keyData, CFDictionaryRef parameters, CFErrorRef *error) {
    if (!parameters) {
        return orig_SecKeyCreateWithData(keyData, parameters, error);
    }
    NSMutableDictionary *paramsCopy = ((__bridge NSDictionary *)parameters).mutableCopy;
    paramsCopy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    SecKeyRef key = orig_SecKeyCreateWithData(keyData, (__bridge CFDictionaryRef)paramsCopy, error);
    if (!key) {
        if (error && *error) {
            CFRelease(*error);
            *error = NULL;
        }
        key = orig_SecKeyCreateWithData(keyData, parameters, error);
    }
    return key;
}

OSStatus new_SecKeyGeneratePair(CFDictionaryRef parameters, SecKeyRef *publicKey, SecKeyRef *privateKey) {
    if (!parameters) {
        return orig_SecKeyGeneratePair(parameters, publicKey, privateKey);
    }
    NSMutableDictionary *queryCopy = ((__bridge NSDictionary *)parameters).mutableCopy;
    queryCopy[(__bridge id)kSecAttrAccessGroup] = accessGroup;
    OSStatus status = orig_SecKeyGeneratePair((__bridge CFDictionaryRef)queryCopy, publicKey, privateKey);
    if (status == errSecParam) {
        return orig_SecKeyGeneratePair(parameters, publicKey, privateKey);
    }
    return status;
}

void SecItemGuestHooksInit(void) {
    LCResolveRealSecurityFunctions();
    containerId = [NSString stringWithUTF8String:getenv("HOME")].lastPathComponent;
    NSDictionary* infoDict = [NSUserDefaults guestContainerInfo];
    int keychainGroupId = [infoDict[@"keychainGroupId"] intValue];
    NSString* groupId = [LCSharedUtils teamIdentifier];
    if (keychainGroupId == 0) {
        accessGroup = [NSString stringWithFormat:@"%@.com.kdt.livecontainer.shared", groupId];
    } else {
        accessGroup = [NSString stringWithFormat:@"%@.com.kdt.livecontainer.shared.%d", groupId, keychainGroupId];
    }

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrAccount: @"NonExistentKey",
        (__bridge id)kSecAttrService: @"NonExistentService",
        (__bridge id)kSecAttrAccessGroup: accessGroup,
        (__bridge id)kSecReturnData: @NO
    };

    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, NULL);
    if (status == errSecMissingEntitlement) {
        NSLog(@"[LC] failed to access keychain access group %@", accessGroup);
        return;
    }

    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemAdd, new_SecItemAdd, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemCopyMatching, new_SecItemCopyMatching, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemUpdate, new_SecItemUpdate, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecItemDelete, new_SecItemDelete, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyCreateRandomKey, new_SecKeyCreateRandomKey, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyCreateWithData, new_SecKeyCreateWithData, nil);
    litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, SecKeyGeneratePair, new_SecKeyGeneratePair, nil);
}
