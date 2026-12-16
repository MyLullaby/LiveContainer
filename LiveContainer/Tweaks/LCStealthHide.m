//
//  LCStealthHide.m
//  LiveContainer
//
//  Multi-layer stealth cloaking for injected LiveContainer and TweakLoader
//  images. Masks ObjC runtime image lists, Mach VM region path queries,
//  proc_pidpath, and NSBundle discovery while keeping LiveContainer internal
//  callers functional.
//

#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <libkern/OSByteOrder.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <objc/runtime.h>
#include <os/lock.h>
#include <stdarg.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#import "../../litehook/src/litehook.h"
#import "../LCMachOUtils.h"
#import "../LCSharedUtils.h"
#import "../utils.h"
#import "Tweaks.h"
#include "./libproc.h"
#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif

#ifndef PROC_PIDREGIONPATHINFO
#define PROC_PIDREGIONPATHINFO 8
#endif
#ifndef PROC_PIDREGIONPATHINFO2
#define PROC_PIDREGIONPATHINFO2 21
#endif
#ifndef PROC_PIDREGIONPATHINFO3
#define PROC_PIDREGIONPATHINFO3 22
#endif

typedef struct {
    uintptr_t start;
    uintptr_t end;
} LCStealthAddrRange;

static os_unfair_lock sRangeLock = OS_UNFAIR_LOCK_INIT;
static LCStealthAddrRange *sHiddenRanges = NULL;
static size_t sHiddenRangeCount = 0;
static size_t sHiddenRangeCapacity = 0;

static char sLcMainBundlePath[PATH_MAX] = {0};
static char sLcMainBundleResolvedPath[PATH_MAX] = {0};
static char sGlobalTweaksPath[PATH_MAX] = {0};
static char sGuestAppBundlePath[PATH_MAX] = {0};
static char sGuestAppBundleResolvedPath[PATH_MAX] = {0};
static char sGuestExecutablePath[PATH_MAX] = {0};

static NSString *sHostTeamID = nil;
static NSString *sHostBundleID = nil;
static NSString *sGuestBundleIdentifier = nil;
static NSString *sGuestTeamID = nil;
static NSString *sGuestSigningIdentifier = nil;
static NSString *sGuestApplicationIdentifier = nil;
static NSDictionary *sGuestOriginalEntitlements = nil;
static NSData *sGuestEntitlementsXMLData = nil;
static char sGuestSigningIdentifierCString[256] = {0};
static char sGuestTeamIDCString[64] = {0};
static const void *sGuestEntitlementsXMLBytes = NULL;
static size_t sGuestEntitlementsXMLLength = 0;
static bool sGuestNeedsJIT = false;

static const char * _Nonnull * (*orig_objc_copyImageNames)(unsigned int *outCount) = NULL;
static const char * (*orig_class_getImageName)(Class cls) = NULL;
static const char * _Nonnull * (*orig_objc_copyClassNamesForImage)(const char *image, unsigned int *outCount) = NULL;
static int (*orig_proc_regionfilename)(int pid, uint64_t address, void *buffer, uint32_t buffersize) = NULL;
static int (*orig_proc_pidinfo)(int pid, int flavor, uint64_t arg, void *buffer, int buffersize) = NULL;
static int (*orig_proc_pidpath)(int pid, void *buffer, uint32_t buffersize) = NULL;

static CFTypeRef (*orig_SecTaskCopyValueForEntitlement)(void *task, CFStringRef entitlement, CFErrorRef *error) = NULL;
static CFDictionaryRef (*orig_SecTaskCopyValuesForEntitlements)(void *task, CFArrayRef entitlements, CFErrorRef *error) = NULL;
static CFStringRef (*orig_SecTaskCopyTeamIdentifier)(void *task, CFErrorRef *error) = NULL;
static CFStringRef (*orig_SecTaskCopySigningIdentifier)(void *task, CFErrorRef *error) = NULL;

static int (*orig_csops)(pid_t pid, unsigned int ops, void *useraddr, size_t usersize) = NULL;
static int (*orig_csops_audittoken)(pid_t pid, unsigned int ops, void *useraddr, size_t usersize, audit_token_t *token) = NULL;

static int (*orig_stat)(const char *path, struct stat *buf) = NULL;
static int (*orig_lstat)(const char *path, struct stat *buf) = NULL;
static int (*orig_access)(const char *path, int amode) = NULL;
static FILE *(*orig_fopen)(const char *filename, const char *mode) = NULL;
static int (*orig_open)(const char *path, int oflag, ...) = NULL;

static const char *lcStripPrivatePrefix(const char *path) {
    if (!path) return "";
    if (strncmp(path, "/private/", 9) == 0) {
        return path + 8;
    }
    return path;
}

static bool lcHasNormalizedPrefix(const char *path, const char *prefix) {
    if (!path || !prefix || prefix[0] == '\0') return false;
    const char *p = lcStripPrivatePrefix(path);
    const char *q = lcStripPrivatePrefix(prefix);
    size_t qLen = strlen(q);
    if (strncmp(p, q, qLen) != 0) return false;
    return p[qLen] == '\0' || p[qLen] == '/';
}

static void lcCapturePathCString(NSString *nsPath, char *dst, size_t dstSize) {
    if (nsPath.length == 0 || !dst || dstSize == 0) return;
    const char *rep = nsPath.fileSystemRepresentation;
    if (rep && rep[0] != '\0') {
        strlcpy(dst, rep, dstSize);
    }
}

static bool lcIsGuestPath(const char *path) {
    if (!path || path[0] == '\0') {
        return false;
    }
    return (sGuestAppBundlePath[0] != '\0' && lcHasNormalizedPrefix(path, sGuestAppBundlePath)) ||
           (sGuestAppBundleResolvedPath[0] != '\0' && lcHasNormalizedPrefix(path, sGuestAppBundleResolvedPath));
}

static bool lcIsHostBundlePath(const char *path) {
    if (!path || path[0] == '\0') {
        return false;
    }
    return (sLcMainBundlePath[0] != '\0' && lcHasNormalizedPrefix(path, sLcMainBundlePath)) ||
           (sLcMainBundleResolvedPath[0] != '\0' && lcHasNormalizedPrefix(path, sLcMainBundleResolvedPath));
}

static bool lcHasNormalizedPrefixLen(const char *path, size_t pathLen, const char *prefix) {
    if (!path || pathLen == 0 || !prefix || prefix[0] == '\0') return false;
    if (pathLen >= 9 && strncmp(path, "/private/", 9) == 0) {
        path += 8;
        pathLen -= 8;
    }
    const char *q = lcStripPrivatePrefix(prefix);
    size_t qLen = strlen(q);
    if (qLen == 0 || pathLen < qLen) return false;
    if (strncmp(path, q, qLen) != 0) return false;
    return pathLen == qLen || path[qLen] == '/';
}

static bool lcIsGuestPathLen(const char *path, size_t pathLen) {
    return (sGuestAppBundlePath[0] != '\0' && lcHasNormalizedPrefixLen(path, pathLen, sGuestAppBundlePath)) ||
           (sGuestAppBundleResolvedPath[0] != '\0' && lcHasNormalizedPrefixLen(path, pathLen, sGuestAppBundleResolvedPath));
}

static bool lcIsHostBundlePathLen(const char *path, size_t pathLen) {
    return (sLcMainBundlePath[0] != '\0' && lcHasNormalizedPrefixLen(path, pathLen, sLcMainBundlePath)) ||
           (sLcMainBundleResolvedPath[0] != '\0' && lcHasNormalizedPrefixLen(path, pathLen, sLcMainBundleResolvedPath));
}

static bool lcIsHiddenProvisionPath(const char *path) {
    if (!path || path[0] == '\0') {
        return false;
    }
    const char *slash = strrchr(path, '/');
    if (!slash || strcmp(slash + 1, "embedded.mobileprovision") != 0) {
        return false;
    }

    size_t parentLen = (size_t)(slash - path);
    while (parentLen > 1 && path[parentLen - 1] == '/') {
        --parentLen;
    }
    if (parentLen >= 2 && path[parentLen - 2] == '/' && path[parentLen - 1] == '.') {
        parentLen -= 2;
        while (parentLen > 1 && path[parentLen - 1] == '/') {
            --parentLen;
        }
    }
    if (parentLen == 0) {
        return false;
    }
    return lcIsGuestPathLen(path, parentLen) || lcIsHostBundlePathLen(path, parentLen);
}

static bool lcIsHiddenProvisionNSStringPath(NSString *path) {
    if (![path isKindOfClass:NSString.class] || ![path hasSuffix:@"embedded.mobileprovision"]) {
        return false;
    }
    NSString *standardized = path.stringByStandardizingPath;
    const char *rep = standardized.fileSystemRepresentation;
    return lcIsHiddenProvisionPath(rep);
}

static BOOL lcIsMobileProvisionResourceQuery(NSBundle *bundle, NSString *name, NSString *ext) {
    if (!bundle || ![name isKindOfClass:NSString.class] || name.length == 0) {
        return NO;
    }
    const char *bundlePath = bundle.bundlePath.fileSystemRepresentation;
    if (!lcIsGuestPath(bundlePath) && !lcIsHostBundlePath(bundlePath)) {
        return NO;
    }
    NSString *lowerName = name.lowercaseString;
    NSString *lowerExt = [ext isKindOfClass:NSString.class] ? ext.lowercaseString : @"";
    if ([lowerName isEqualToString:@"embedded"] && [lowerExt isEqualToString:@"mobileprovision"]) {
        return YES;
    }
    if ([lowerName isEqualToString:@"embedded.mobileprovision"] && lowerExt.length == 0) {
        return YES;
    }
    return NO;
}

bool LCStealthIsHiddenPath(const char *path) {
    if (!path || path[0] == '\0') {
        return false;
    }

    // Never hide guest app binaries/frameworks unless an explicit TweakLoader symlink lives inside it.
    if (lcIsGuestPath(path)) {
        return strstr(path, "/TweakLoader.dylib") != NULL;
    }

    if (lcIsHostBundlePath(path)) {
        return true;
    }
    if (sGlobalTweaksPath[0] != '\0' && lcHasNormalizedPrefix(path, sGlobalTweaksPath)) {
        return true;
    }

    static const char *const kHiddenSubstrings[] = {
        "/LiveContainer.app",
        "/LiveProcess.appex",
        "/LiveContainerShared.framework",
        "/SideStoreSupport.framework",
        "/TweakLoader.dylib",
        "/Tweaks/",
        "/procursus/",
        "/CydiaSubstrate",
        "CydiaSubstrate.framework",
        "libsubstitute",
        "libhooker",
        "ellekit"
    };
    size_t count = sizeof(kHiddenSubstrings) / sizeof(kHiddenSubstrings[0]);
    for (size_t i = 0; i < count; ++i) {
        if (strstr(path, kHiddenSubstrings[i]) != NULL) {
            return true;
        }
    }
    return false;
}

static void lcAppendHiddenRangeLocked(uintptr_t start, uintptr_t end) {
    if (end <= start) return;
    for (size_t i = 0; i < sHiddenRangeCount; ++i) {
        if (sHiddenRanges[i].start == start && sHiddenRanges[i].end == end) {
            return;
        }
    }
    if (sHiddenRangeCount >= sHiddenRangeCapacity) {
        size_t newCap = sHiddenRangeCapacity == 0 ? 32 : sHiddenRangeCapacity * 2;
        LCStealthAddrRange *grown = (LCStealthAddrRange *)realloc(sHiddenRanges, newCap * sizeof(LCStealthAddrRange));
        if (!grown) return;
        sHiddenRanges = grown;
        sHiddenRangeCapacity = newCap;
    }
    sHiddenRanges[sHiddenRangeCount++] = (LCStealthAddrRange){ start, end };
}

static void lcRegisterSegmentsForHeader(const struct mach_header *header, intptr_t slide) {
    if (!header || header->magic != MH_MAGIC_64) {
        return;
    }
    const struct mach_header_64 *header64 = (const struct mach_header_64 *)header;
    const uint8_t *cursor = (const uint8_t *)(header64 + 1);

    os_unfair_lock_lock(&sRangeLock);
    for (uint32_t i = 0; i < header64->ncmds; ++i) {
        const struct load_command *cmd = (const struct load_command *)cursor;
        if (cmd->cmdsize == 0) break;
        if (cmd->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const struct segment_command_64 *)cmd;
            if (seg->vmsize > 0 && strcmp(seg->segname, "__PAGEZERO") != 0) {
                uintptr_t start = (uintptr_t)((intptr_t)seg->vmaddr + slide);
                uintptr_t end = start + (uintptr_t)seg->vmsize;
                lcAppendHiddenRangeLocked(start, end);
            }
        }
        cursor += cmd->cmdsize;
    }
    os_unfair_lock_unlock(&sRangeLock);
}

static const char *lcFindImageNameForHeader(const struct mach_header *header) {
    if (!header || !orig_dyld_image_count || !orig_dyld_get_image_header || !orig_dyld_get_image_name) {
        return NULL;
    }
    uint32_t count = orig_dyld_image_count();
    for (uint32_t i = 0; i < count; ++i) {
        if (orig_dyld_get_image_header(i) == header) {
            return orig_dyld_get_image_name(i);
        }
    }
    return NULL;
}

static void lcStealthImageAdded(const struct mach_header *header, intptr_t slide) {
    if (!header) {
        return;
    }
    Dl_info dlInfo;
    const char *path = NULL;
    if (dladdr(header, &dlInfo) && dlInfo.dli_fname) {
        path = dlInfo.dli_fname;
    } else {
        path = lcFindImageNameForHeader(header);
    }
    if (LCStealthIsHiddenPath(path)) {
        lcRegisterSegmentsForHeader(header, slide);
    }
}

static __thread __unsafe_unretained NSMutableDictionary<NSValue *, NSNumber *> *sStealthRegistrationCache = nil;

static bool lcStealthIsGuestImage(const mach_header_u *header) {
    if (!header) {
        return false;
    }
    NSValue *cacheKey = nil;
    if (sStealthRegistrationCache) {
        cacheKey = [NSValue valueWithPointer:header];
        NSNumber *cached = sStealthRegistrationCache[cacheKey];
        if (cached) {
            return cached.boolValue;
        }
    }
    Dl_info dlInfo = {};
    const char *path = NULL;
    if (dladdr(header, &dlInfo) && dlInfo.dli_fname) {
        path = dlInfo.dli_fname;
    } else {
        path = lcFindImageNameForHeader((const struct mach_header *)header);
    }
    bool isGuest = (path && path[0] != '\0' && lcIsGuestPath(path) && !LCStealthIsHiddenPath(path));
    if (sStealthRegistrationCache && cacheKey) {
        sStealthRegistrationCache[cacheKey] = @(isGuest);
    }
    return isGuest;
}

bool LCStealthIsInternalAddress(const void *addr) {
    if (!addr) return false;
#ifdef __PTRAUTH_INTRINSICS__
    uintptr_t p = (uintptr_t)ptrauth_strip((void *)addr, ptrauth_key_return_address);
#else
    uintptr_t p = (uintptr_t)addr;
#endif
    p &= 0x0000FFFFFFFFFFFFULL;
    os_unfair_lock_lock(&sRangeLock);
    bool found = false;
    for (size_t i = 0; i < sHiddenRangeCount; ++i) {
        uintptr_t start = sHiddenRanges[i].start & 0x0000FFFFFFFFFFFFULL;
        uintptr_t end = sHiddenRanges[i].end & 0x0000FFFFFFFFFFFFULL;
        if (p >= start && p < end) {
            found = true;
            break;
        }
    }
    os_unfair_lock_unlock(&sRangeLock);
    return found;
}

static const char * _Nonnull *hook_objc_copyImageNames(unsigned int *outCount) {
    if (!orig_objc_copyImageNames) {
        if (outCount) *outCount = 0;
        return NULL;
    }
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_objc_copyImageNames(outCount);
    }
    unsigned int rawCount = 0;
    const char * _Nonnull *rawNames = orig_objc_copyImageNames(&rawCount);
    if (!rawNames) {
        if (outCount) *outCount = 0;
        return NULL;
    }
    const char **filtered = (const char **)malloc(sizeof(char *) * ((size_t)rawCount + 1));
    if (!filtered) {
        if (outCount) *outCount = rawCount;
        return rawNames;
    }
    unsigned int kept = 0;
    for (unsigned int i = 0; i < rawCount; ++i) {
        const char *name = rawNames[i];
        if (!LCStealthIsHiddenPath(name)) {
            filtered[kept++] = name;
        }
    }
    filtered[kept] = NULL;
    free((void *)rawNames);
    if (outCount) *outCount = kept;
    return (const char * _Nonnull *)filtered;
}

static const char *hook_class_getImageName(Class cls) {
    if (!orig_class_getImageName) {
        return NULL;
    }
    const char *name = orig_class_getImageName(cls);
    if (!name) return NULL;
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return name;
    }
    if (LCStealthIsHiddenPath(name)) {
        return NULL;
    }
    return name;
}

static const char * _Nonnull *hook_objc_copyClassNamesForImage(const char *image, unsigned int *outCount) {
    if (image && !LCStealthIsInternalAddress(__builtin_return_address(0)) && LCStealthIsHiddenPath(image)) {
        if (outCount) *outCount = 0;
        const char **empty = (const char **)calloc(1, sizeof(char *));
        return (const char * _Nonnull *)empty;
    }
    if (!orig_objc_copyClassNamesForImage) {
        if (outCount) *outCount = 0;
        return NULL;
    }
    return orig_objc_copyClassNamesForImage(image, outCount);
}

static int hook_proc_regionfilename(int pid, uint64_t address, void *buffer, uint32_t buffersize) {
    if (!orig_proc_regionfilename) {
        errno = ENOSYS;
        return 0;
    }
    int ret = orig_proc_regionfilename(pid, address, buffer, buffersize);
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return ret;
    }
    bool hiddenAddr = (address != 0 && LCStealthIsInternalAddress((const void *)(uintptr_t)address));
    bool hiddenPath = (ret > 0 && buffer && LCStealthIsHiddenPath((const char *)buffer));
    if (hiddenAddr || hiddenPath) {
        if (buffer && buffersize > 0) {
            ((char *)buffer)[0] = '\0';
        }
        return 0;
    }
    return ret;
}

static int hook_proc_pidinfo(int pid, int flavor, uint64_t arg, void *buffer, int buffersize) {
    if (!orig_proc_pidinfo) {
        errno = ENOSYS;
        return 0;
    }
    int ret = orig_proc_pidinfo(pid, flavor, arg, buffer, buffersize);
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return ret;
    }
    if ((flavor == PROC_PIDREGIONPATHINFO || flavor == PROC_PIDREGIONPATHINFO2 || flavor == PROC_PIDREGIONPATHINFO3) &&
        ret >= MAXPATHLEN && buffer != NULL) {
        const char *vipPath = (const char *)buffer + (ret - MAXPATHLEN);
        if (vipPath[0] != '\0' && LCStealthIsHiddenPath(vipPath)) {
            if (buffersize > 0) {
                memset(buffer, 0, (size_t)buffersize);
            }
            errno = EINVAL;
            return 0;
        }
    }
    return ret;
}

static int hook_proc_pidpath(int pid, void *buffer, uint32_t buffersize) {
    if (!orig_proc_pidpath) {
        errno = ENOSYS;
        return 0;
    }
    int ret = orig_proc_pidpath(pid, buffer, buffersize);
    if (pid == getpid() &&
        !LCStealthIsInternalAddress(__builtin_return_address(0)) &&
        ret > 0 && buffer && buffersize > 0 &&
        sGuestExecutablePath[0] != '\0' &&
        LCStealthIsHiddenPath((const char *)buffer)) {
        size_t copied = strlcpy((char *)buffer, sGuestExecutablePath, buffersize);
        return (int)(copied < buffersize ? copied : buffersize - 1);
    }
    return ret;
}

#pragma mark - Guest Signing Identity & Entitlements Spoofing

static BOOL lcIsHostIdentifierString(NSString *value) {
    if (![value isKindOfClass:NSString.class] || value.length == 0) {
        return NO;
    }
    NSString *lower = value.lowercaseString;
    if ([lower containsString:@".com.kdt.livecontainer"] || [lower hasPrefix:@"com.kdt.livecontainer"]) {
        return YES;
    }
    if (sHostBundleID.length > 0) {
        NSString *hostLower = sHostBundleID.lowercaseString;
        if ([lower isEqualToString:hostLower] || [lower hasSuffix:[@"." stringByAppendingString:hostLower]]) {
            return YES;
        }
    }
    return NO;
}

static BOOL lcContainsHostArtifact(id value) {
    if ([value isKindOfClass:NSString.class]) {
        NSString *str = (NSString *)value;
        NSString *lower = str.lowercaseString;
        if (sHostTeamID.length > 0 && [str containsString:sHostTeamID]) {
            return YES;
        }
        if (sHostBundleID.length > 0 && [lower containsString:sHostBundleID.lowercaseString]) {
            return YES;
        }
        if ([lower containsString:@"livecontainer"] || [lower containsString:@"sidestore"] || [lower containsString:@"altstore"]) {
            return YES;
        }
        return NO;
    }
    if ([value isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)value) {
            if (lcContainsHostArtifact(item)) {
                return YES;
            }
        }
        return NO;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSDictionary *dict = (NSDictionary *)value;
        for (id key in dict) {
            if (lcContainsHostArtifact(key) || lcContainsHostArtifact(dict[key])) {
                return YES;
            }
        }
        return NO;
    }
    return NO;
}

static NSDictionary *lcSanitizeStealthEntitlements(NSDictionary *raw, NSString *guestBundleID) {
    if (![raw isKindOfClass:NSDictionary.class] || raw.count == 0) {
        return nil;
    }
    NSString *appID = [raw[@"application-identifier"] isKindOfClass:NSString.class] ? raw[@"application-identifier"] : nil;
    if (appID.length > 0) {
        if (lcIsHostIdentifierString(appID)) {
            return nil;
        }
        if (guestBundleID.length > 0 &&
            !([appID isEqualToString:guestBundleID] || [appID hasSuffix:[@"." stringByAppendingString:guestBundleID]])) {
            return nil;
        }
    }

    NSMutableDictionary *sanitized = [raw mutableCopy];
    [sanitized removeObjectForKey:@"get-task-allow"];
    [sanitized removeObjectForKey:@"com.apple.security.get-task-allow"];

    for (NSString *key in sanitized.allKeys) {
        id val = sanitized[key];
        if ([val isKindOfClass:NSArray.class]) {
            NSMutableArray *filtered = [NSMutableArray array];
            for (id entry in (NSArray *)val) {
                if ([entry isKindOfClass:NSString.class]) {
                    if ([(NSString *)entry length] > 0 && !lcIsHostIdentifierString((NSString *)entry)) {
                        [filtered addObject:entry];
                    }
                } else {
                    [filtered addObject:entry];
                }
            }
            if (filtered.count > 0) {
                sanitized[key] = [filtered copy];
            } else {
                [sanitized removeObjectForKey:key];
            }
        } else if ([val isKindOfClass:NSString.class] && lcIsHostIdentifierString((NSString *)val)) {
            [sanitized removeObjectForKey:key];
        }
    }
    return sanitized.count > 0 ? [sanitized copy] : nil;
}

static void lcInitGuestSigningIdentity(void) {
    static dispatch_once_t identityOnceToken;
    dispatch_once(&identityOnceToken, ^{
        NSDictionary *appInfo = NSUserDefaults.guestAppInfo;
        sGuestNeedsJIT = [appInfo[@"isJITNeeded"] boolValue] || [appInfo[@"is32bit"] boolValue];
        NSBundle *mainBundle = NSBundle.mainBundle;
        NSString *hostTeamId = [LCSharedUtils teamIdentifier];
        NSString *hostBundleId = NSUserDefaults.lcMainBundle.bundleIdentifier;
        sHostTeamID = ([hostTeamId isKindOfClass:NSString.class] && hostTeamId.length > 0) ? [hostTeamId copy] : nil;
        sHostBundleID = ([hostBundleId isKindOfClass:NSString.class] && hostBundleId.length > 0) ? [hostBundleId copy] : nil;

        NSString *guestBundleId = nil;
        if ([appInfo[@"doUseLCBundleId"] boolValue] &&
            [appInfo[@"LCOrignalBundleIdentifier"] isKindOfClass:NSString.class] &&
            [appInfo[@"LCOrignalBundleIdentifier"] length] > 0) {
            guestBundleId = appInfo[@"LCOrignalBundleIdentifier"];
        } else {
            guestBundleId = mainBundle.bundleIdentifier;
        }
        sGuestBundleIdentifier = ([guestBundleId isKindOfClass:NSString.class] && guestBundleId.length > 0) ? [guestBundleId copy] : nil;

        NSDictionary *rawEntitlements = [appInfo[@"LCOriginalEntitlements"] isKindOfClass:NSDictionary.class]
            ? appInfo[@"LCOriginalEntitlements"] : nil;
        NSDictionary *sigInfo = nil;
        if (rawEntitlements.count == 0 && mainBundle.executablePath.length > 0) {
            sigInfo = LCExtractMachOCodeSignatureInfo(mainBundle.executablePath.fileSystemRepresentation);
            if ([sigInfo[@"entitlements"] isKindOfClass:NSDictionary.class]) {
                rawEntitlements = sigInfo[@"entitlements"];
            }
        }
        sGuestOriginalEntitlements = lcSanitizeStealthEntitlements(rawEntitlements, sGuestBundleIdentifier);

        NSString *teamID = [appInfo[@"LCOriginalTeamID"] isKindOfClass:NSString.class] ? appInfo[@"LCOriginalTeamID"] : nil;
        if (teamID.length == 0) {
            NSString *entTeam = sGuestOriginalEntitlements[@"com.apple.developer.team-identifier"];
            if ([entTeam isKindOfClass:NSString.class] && entTeam.length > 0) {
                teamID = entTeam;
            }
        }
        if (teamID.length == 0) {
            NSString *entAppID = sGuestOriginalEntitlements[@"application-identifier"];
            if ([entAppID isKindOfClass:NSString.class]) {
                NSRange dotRange = [entAppID rangeOfString:@"."];
                if (dotRange.location == 10) {
                    teamID = [entAppID substringToIndex:10];
                }
            }
        }
        sGuestTeamID = (teamID.length > 0) ? [teamID copy] : nil;
        if (sGuestTeamID.length > 0) {
            strlcpy(sGuestTeamIDCString, sGuestTeamID.UTF8String, sizeof(sGuestTeamIDCString));
        }

        NSString *signingID = [appInfo[@"LCOriginalSigningIdentifier"] isKindOfClass:NSString.class]
            ? appInfo[@"LCOriginalSigningIdentifier"] : nil;
        if (signingID.length == 0 || lcIsHostIdentifierString(signingID)) {
            signingID = sGuestBundleIdentifier;
        }
        sGuestSigningIdentifier = (signingID.length > 0) ? [signingID copy] : nil;
        if (sGuestSigningIdentifier.length > 0) {
            strlcpy(sGuestSigningIdentifierCString, sGuestSigningIdentifier.UTF8String, sizeof(sGuestSigningIdentifierCString));
        }

        NSString *appID = [sGuestOriginalEntitlements[@"application-identifier"] isKindOfClass:NSString.class]
            ? sGuestOriginalEntitlements[@"application-identifier"] : nil;
        if (appID.length == 0 && sGuestTeamID.length > 0 && sGuestBundleIdentifier.length > 0) {
            appID = [NSString stringWithFormat:@"%@.%@", sGuestTeamID, sGuestBundleIdentifier];
        }
        sGuestApplicationIdentifier = (appID.length > 0) ? [appID copy] : nil;

        if (sGuestOriginalEntitlements.count > 0) {
            sGuestEntitlementsXMLData = [NSPropertyListSerialization dataWithPropertyList:sGuestOriginalEntitlements
                                                                                  format:NSPropertyListXMLFormat_v1_0
                                                                                 options:0
                                                                                   error:nil];
            if (sGuestEntitlementsXMLData.length > 0) {
                sGuestEntitlementsXMLBytes = sGuestEntitlementsXMLData.bytes;
                sGuestEntitlementsXMLLength = sGuestEntitlementsXMLData.length;
            }
        }
    });
}

static CFTypeRef lcCopyGuestEntitlementValue(void *task, CFStringRef entitlement, CFErrorRef *error) CF_RETURNS_RETAINED {
    if (error) {
        *error = NULL;
    }
    NSString *key = (__bridge NSString *)entitlement;
    if (![key isKindOfClass:NSString.class] || key.length == 0) {
        return NULL;
    }
    if ([key isEqualToString:@"get-task-allow"] || [key isEqualToString:@"com.apple.security.get-task-allow"]) {
        return NULL;
    }
    if ([key isEqualToString:@"com.apple.developer.team-identifier"]) {
        return sGuestTeamID.length > 0 ? CFBridgingRetain(sGuestTeamID) : NULL;
    }
    if ([key isEqualToString:@"application-identifier"]) {
        return sGuestApplicationIdentifier.length > 0 ? CFBridgingRetain(sGuestApplicationIdentifier) : NULL;
    }
    if (sGuestOriginalEntitlements.count > 0) {
        id val = sGuestOriginalEntitlements[key];
        return val ? CFBridgingRetain(val) : NULL;
    }
    if ([key isEqualToString:@"keychain-access-groups"] ||
        [key isEqualToString:@"com.apple.security.application-groups"] ||
        [key isEqualToString:@"com.apple.developer.associated-domains"]) {
        return NULL;
    }

    if (!orig_SecTaskCopyValueForEntitlement) {
        return NULL;
    }
    CFTypeRef origVal = orig_SecTaskCopyValueForEntitlement(task, entitlement, error);
    if (origVal && lcContainsHostArtifact((__bridge id)origVal)) {
        CFRelease(origVal);
        if (error && *error) {
            CFRelease(*error);
            *error = NULL;
        }
        return NULL;
    }
    return origVal;
}

static CFTypeRef hook_SecTaskCopyValueForEntitlement(void *task, CFStringRef entitlement, CFErrorRef *error) CF_RETURNS_RETAINED {
    if (!task || !entitlement || LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_SecTaskCopyValueForEntitlement ? orig_SecTaskCopyValueForEntitlement(task, entitlement, error) : NULL;
    }
    return lcCopyGuestEntitlementValue(task, entitlement, error);
}

static CFDictionaryRef hook_SecTaskCopyValuesForEntitlements(void *task, CFArrayRef entitlements, CFErrorRef *error) CF_RETURNS_RETAINED {
    if (!task || !entitlements || LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_SecTaskCopyValuesForEntitlements ? orig_SecTaskCopyValuesForEntitlements(task, entitlements, error) : NULL;
    }
    if (error) {
        *error = NULL;
    }
    NSArray *keys = (__bridge NSArray *)entitlements;
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithCapacity:keys.count];
    for (id key in keys) {
        if (![key isKindOfClass:NSString.class]) {
            continue;
        }
        CFErrorRef itemError = NULL;
        CFTypeRef val = lcCopyGuestEntitlementValue(task, (__bridge CFStringRef)key, &itemError);
        if (itemError) {
            CFRelease(itemError);
        }
        if (val) {
            id obj = CFBridgingRelease(val);
            if (obj) {
                result[key] = obj;
            }
        }
    }
    return (CFDictionaryRef)CFBridgingRetain([result copy]);
}

static CFStringRef hook_SecTaskCopyTeamIdentifier(void *task, CFErrorRef *error) CF_RETURNS_RETAINED {
    if (!task || LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_SecTaskCopyTeamIdentifier ? orig_SecTaskCopyTeamIdentifier(task, error) : NULL;
    }
    if (error) {
        *error = NULL;
    }
    return sGuestTeamID.length > 0 ? (CFStringRef)CFBridgingRetain(sGuestTeamID) : NULL;
}

static CFStringRef hook_SecTaskCopySigningIdentifier(void *task, CFErrorRef *error) CF_RETURNS_RETAINED {
    if (!task || LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return orig_SecTaskCopySigningIdentifier ? orig_SecTaskCopySigningIdentifier(task, error) : NULL;
    }
    if (error) {
        *error = NULL;
    }
    return sGuestSigningIdentifier.length > 0 ? (CFStringRef)CFBridgingRetain(sGuestSigningIdentifier) : NULL;
}

#pragma mark - csops / csops_audittoken Hooks

enum {
    LC_CS_OPS_STATUS = 0,
    LC_CS_OPS_ENTITLEMENTS_BLOB = 7,
    LC_CS_OPS_BLOB = 10,
    LC_CS_OPS_IDENTITY = 11,
    LC_CS_OPS_TEAMID = 14,
    LC_CS_OPS_DER_ENTITLEMENTS_BLOB = 16,
    LC_CS_OPS_VALIDATION_CATEGORY = 17,
};

enum {
    LC_CS_VALID = 0x00000001u,
    LC_CS_ADHOC = 0x00000002u,
    LC_CS_GET_TASK_ALLOW = 0x00000004u,
    LC_CS_INVALID_ALLOWED = 0x00000020u,
    LC_CS_SIGNED = 0x20000000u,
};

#define LC_CS_VALIDATION_CATEGORY_APP_STORE 4u

static int lcWriteCsopsStringBlob(const char *str, void *useraddr, size_t usersize) {
    if (!str || str[0] == '\0') {
        errno = ENOENT;
        return -1;
    }
    size_t strLen = strlen(str);
    size_t totalLen = 8 + strLen + 1;
    if (!useraddr || usersize < 8) {
        errno = ERANGE;
        return -1;
    }
    uint32_t hdr[2] = { 0, OSSwapHostToBigInt32((uint32_t)totalLen) };
    if (usersize < totalLen) {
        memcpy(useraddr, hdr, sizeof(hdr));
        errno = ERANGE;
        return -1;
    }
    memcpy(useraddr, hdr, sizeof(hdr));
    memcpy((uint8_t *)useraddr + sizeof(hdr), str, strLen + 1);
    return 0;
}

static int lcWriteCsopsEntitlementsBlob(const void *xmlBytes, size_t xmlLen, void *useraddr, size_t usersize) {
    if (!xmlBytes || xmlLen == 0) {
        errno = ENOENT;
        return -1;
    }
    size_t totalLen = 8 + xmlLen;
    if (!useraddr || usersize < 8) {
        errno = ERANGE;
        return -1;
    }
    if (usersize < totalLen) {
        uint32_t errHdr[2] = { 0, OSSwapHostToBigInt32((uint32_t)totalLen) };
        memcpy(useraddr, errHdr, sizeof(errHdr));
        errno = ERANGE;
        return -1;
    }
    uint32_t hdr[2] = { OSSwapHostToBigInt32(0xfade7171u), OSSwapHostToBigInt32((uint32_t)totalLen) };
    memcpy(useraddr, hdr, sizeof(hdr));
    memcpy((uint8_t *)useraddr + sizeof(hdr), xmlBytes, xmlLen);
    return 0;
}

static bool lcHandleCsopsSelfPre(unsigned int ops, void *useraddr, size_t usersize, int *outResult) {
    switch (ops) {
        case LC_CS_OPS_IDENTITY:
            *outResult = lcWriteCsopsStringBlob(sGuestSigningIdentifierCString, useraddr, usersize);
            return true;
        case LC_CS_OPS_TEAMID:
            *outResult = lcWriteCsopsStringBlob(sGuestTeamIDCString, useraddr, usersize);
            return true;
        case LC_CS_OPS_ENTITLEMENTS_BLOB:
            *outResult = lcWriteCsopsEntitlementsBlob(sGuestEntitlementsXMLBytes, sGuestEntitlementsXMLLength, useraddr, usersize);
            return true;
        case LC_CS_OPS_BLOB:
        case LC_CS_OPS_DER_ENTITLEMENTS_BLOB:
            errno = ENOENT;
            *outResult = -1;
            return true;
        case LC_CS_OPS_VALIDATION_CATEGORY: {
            if (!useraddr || usersize < sizeof(uint32_t)) {
                errno = ERANGE;
                *outResult = -1;
                return true;
            }
            uint32_t category = LC_CS_VALIDATION_CATEGORY_APP_STORE;
            memcpy(useraddr, &category, sizeof(category));
            *outResult = 0;
            return true;
        }
        default:
            return false;
    }
}

static void lcSanitizeCsopsStatusPost(int ret, unsigned int ops, void *useraddr, size_t usersize) {
    if (ops == LC_CS_OPS_STATUS && ret == 0 && useraddr && usersize >= sizeof(uint32_t)) {
        uint32_t flags = 0;
        memcpy(&flags, useraddr, sizeof(flags));
        uint32_t mask = LC_CS_GET_TASK_ALLOW | LC_CS_ADHOC | LC_CS_INVALID_ALLOWED;
        if (!sGuestNeedsJIT) {
            mask |= CS_DEBUGGED;
        }
        flags &= ~mask;
        flags |= (uint32_t)(LC_CS_VALID | LC_CS_SIGNED);
        memcpy(useraddr, &flags, sizeof(flags));
    }
}

static int hook_csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize) {
    pid_t selfPid = getpid();
    if ((pid == 0 || pid == selfPid) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        int handledRet = 0;
        if (lcHandleCsopsSelfPre(ops, useraddr, usersize, &handledRet)) {
            return handledRet;
        }
        if (!orig_csops) {
            errno = ENOSYS;
            return -1;
        }
        int ret = orig_csops(pid, ops, useraddr, usersize);
        lcSanitizeCsopsStatusPost(ret, ops, useraddr, usersize);
        return ret;
    }
    if (!orig_csops) {
        errno = ENOSYS;
        return -1;
    }
    return orig_csops(pid, ops, useraddr, usersize);
}

static int hook_csops_audittoken(pid_t pid, unsigned int ops, void *useraddr, size_t usersize, audit_token_t *token) {
    pid_t selfPid = getpid();
    bool isSelf = (pid == 0 || pid == selfPid || (token && (pid_t)token->val[5] == selfPid));
    if (isSelf && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        int handledRet = 0;
        if (lcHandleCsopsSelfPre(ops, useraddr, usersize, &handledRet)) {
            return handledRet;
        }
        if (!orig_csops_audittoken) {
            errno = ENOSYS;
            return -1;
        }
        int ret = orig_csops_audittoken(pid, ops, useraddr, usersize, token);
        lcSanitizeCsopsStatusPost(ret, ops, useraddr, usersize);
        return ret;
    }
    if (!orig_csops_audittoken) {
        errno = ENOSYS;
        return -1;
    }
    return orig_csops_audittoken(pid, ops, useraddr, usersize, token);
}

#pragma mark - embedded.mobileprovision C File Hooks

static int hook_stat(const char *path, struct stat *buf) {
    if (lcIsHiddenProvisionPath(path) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        errno = ENOENT;
        return -1;
    }
    if (!orig_stat) {
        errno = ENOSYS;
        return -1;
    }
    return orig_stat(path, buf);
}

static int hook_lstat(const char *path, struct stat *buf) {
    if (lcIsHiddenProvisionPath(path) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        errno = ENOENT;
        return -1;
    }
    if (!orig_lstat) {
        errno = ENOSYS;
        return -1;
    }
    return orig_lstat(path, buf);
}

static int hook_access(const char *path, int amode) {
    if (lcIsHiddenProvisionPath(path) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        errno = ENOENT;
        return -1;
    }
    if (!orig_access) {
        errno = ENOSYS;
        return -1;
    }
    return orig_access(path, amode);
}

static FILE *hook_fopen(const char *filename, const char *mode) {
    if (lcIsHiddenProvisionPath(filename) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        errno = ENOENT;
        return NULL;
    }
    if (!orig_fopen) {
        errno = ENOSYS;
        return NULL;
    }
    return orig_fopen(filename, mode);
}

static int hook_open(const char *path, int oflag, ...) {
    bool hasMode = (oflag & O_CREAT) != 0;
    mode_t mode = 0;
    if (hasMode) {
        va_list ap;
        va_start(ap, oflag);
        mode = (mode_t)va_arg(ap, int);
        va_end(ap);
    }
    if (lcIsHiddenProvisionPath(path) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        errno = ENOENT;
        return -1;
    }
    if (!orig_open) {
        errno = ENOSYS;
        return -1;
    }
    if (hasMode) {
        return orig_open(path, oflag, (int)mode);
    }
    return orig_open(path, oflag);
}

@interface NSBundle (LCStealthHide)
+ (NSArray<NSBundle *> *)lc_stealth_allBundles;
+ (NSArray<NSBundle *> *)lc_stealth_allFrameworks;
@end

@implementation NSBundle (LCStealthHide)

+ (NSArray<NSBundle *> *)lc_filterVisibleBundles:(NSArray<NSBundle *> *)bundles {
    NSMutableArray<NSBundle *> *filtered = [NSMutableArray arrayWithCapacity:bundles.count];
    for (NSBundle *bundle in bundles) {
        const char *bundlePath = bundle.bundlePath.fileSystemRepresentation;
        const char *execPath = bundle.executablePath.fileSystemRepresentation;
        if (LCStealthIsHiddenPath(bundlePath) || LCStealthIsHiddenPath(execPath)) {
            continue;
        }
        [filtered addObject:bundle];
    }
    return filtered;
}

+ (NSArray<NSBundle *> *)lc_stealth_allBundles {
    NSArray<NSBundle *> *raw = [self lc_stealth_allBundles];
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return raw;
    }
    return [self lc_filterVisibleBundles:raw];
}

+ (NSArray<NSBundle *> *)lc_stealth_allFrameworks {
    NSArray<NSBundle *> *raw = [self lc_stealth_allFrameworks];
    if (LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return raw;
    }
    return [self lc_filterVisibleBundles:raw];
}

- (nullable NSString *)lc_stealth_pathForResource:(nullable NSString *)name ofType:(nullable NSString *)ext {
    if (lcIsMobileProvisionResourceQuery(self, name, ext) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return nil;
    }
    return [self lc_stealth_pathForResource:name ofType:ext];
}

- (nullable NSString *)lc_stealth_pathForResource:(nullable NSString *)name ofType:(nullable NSString *)ext inDirectory:(nullable NSString *)subpath {
    if (lcIsMobileProvisionResourceQuery(self, name, ext) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return nil;
    }
    return [self lc_stealth_pathForResource:name ofType:ext inDirectory:subpath];
}

- (nullable NSURL *)lc_stealth_URLForResource:(nullable NSString *)name withExtension:(nullable NSString *)ext {
    if (lcIsMobileProvisionResourceQuery(self, name, ext) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return nil;
    }
    return [self lc_stealth_URLForResource:name withExtension:ext];
}

- (nullable NSURL *)lc_stealth_URLForResource:(nullable NSString *)name withExtension:(nullable NSString *)ext subdirectory:(nullable NSString *)subpath {
    if (lcIsMobileProvisionResourceQuery(self, name, ext) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return nil;
    }
    return [self lc_stealth_URLForResource:name withExtension:ext subdirectory:subpath];
}

@end

@implementation NSFileManager (LCStealthHide)

- (BOOL)lc_stealth_fileExistsAtPath:(NSString *)path {
    if (lcIsHiddenProvisionNSStringPath(path) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return NO;
    }
    return [self lc_stealth_fileExistsAtPath:path];
}

- (BOOL)lc_stealth_fileExistsAtPath:(NSString *)path isDirectory:(nullable BOOL *)isDirectory {
    if (lcIsHiddenProvisionNSStringPath(path) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        if (isDirectory) {
            *isDirectory = NO;
        }
        return NO;
    }
    return [self lc_stealth_fileExistsAtPath:path isDirectory:isDirectory];
}

@end

@interface NSData (LCStealthHide)
- (nullable instancetype)lc_stealth_initWithContentsOfFile:(NSString *)path __attribute__((objc_method_family(init)));
- (nullable instancetype)lc_stealth_initWithContentsOfFile:(NSString *)path options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr __attribute__((objc_method_family(init)));
@end

@implementation NSData (LCStealthHide)

- (nullable instancetype)lc_stealth_initWithContentsOfFile:(NSString *)path {
    if (lcIsHiddenProvisionNSStringPath(path) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        return nil;
    }
    return [self lc_stealth_initWithContentsOfFile:path];
}

- (nullable instancetype)lc_stealth_initWithContentsOfFile:(NSString *)path options:(NSDataReadingOptions)readOptionsMask error:(NSError **)errorPtr {
    if (lcIsHiddenProvisionNSStringPath(path) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        if (errorPtr) {
            *errorPtr = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadNoSuchFileError userInfo:@{NSFilePathErrorKey: path}];
        }
        return nil;
    }
    return [self lc_stealth_initWithContentsOfFile:path options:readOptionsMask error:errorPtr];
}

@end

@interface NSString (LCStealthHide)
- (nullable instancetype)lc_stealth_initWithContentsOfFile:(NSString *)path encoding:(NSStringEncoding)enc error:(NSError **)error __attribute__((objc_method_family(init)));
- (nullable instancetype)lc_stealth_initWithContentsOfFile:(NSString *)path usedEncoding:(nullable NSStringEncoding *)enc error:(NSError **)error __attribute__((objc_method_family(init)));
@end

@implementation NSString (LCStealthHide)

- (nullable instancetype)lc_stealth_initWithContentsOfFile:(NSString *)path encoding:(NSStringEncoding)enc error:(NSError **)error {
    if (lcIsHiddenProvisionNSStringPath(path) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        if (error) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadNoSuchFileError userInfo:@{NSFilePathErrorKey: path}];
        }
        return nil;
    }
    return [self lc_stealth_initWithContentsOfFile:path encoding:enc error:error];
}

- (nullable instancetype)lc_stealth_initWithContentsOfFile:(NSString *)path usedEncoding:(nullable NSStringEncoding *)enc error:(NSError **)error {
    if (lcIsHiddenProvisionNSStringPath(path) && !LCStealthIsInternalAddress(__builtin_return_address(0))) {
        if (error) {
            *error = [NSError errorWithDomain:NSCocoaErrorDomain code:NSFileReadNoSuchFileError userInfo:@{NSFilePathErrorKey: path}];
        }
        return nil;
    }
    return [self lc_stealth_initWithContentsOfFile:path usedEncoding:enc error:error];
}

@end

void LCStealthRegisterInternalRanges(void) {
    static dispatch_once_t regOnceToken;
    dispatch_once(&regOnceToken, ^{
        NSString *hostBundlePath = nil;
        if (lcMainBundlePath && lcMainBundlePath[0] != '\0') {
            strlcpy(sLcMainBundlePath, lcMainBundlePath, sizeof(sLcMainBundlePath));
            hostBundlePath = @(lcMainBundlePath);
        } else {
            NSString *bundlePath = NSUserDefaults.lcMainBundle.bundlePath;
            if (NSUserDefaults.isLiveProcess && [bundlePath.lastPathComponent isEqualToString:@"LiveProcess.appex"]) {
                bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
            }
            lcCapturePathCString(bundlePath, sLcMainBundlePath, sizeof(sLcMainBundlePath));
            hostBundlePath = bundlePath;
        }
        lcCapturePathCString(hostBundlePath.stringByResolvingSymlinksInPath, sLcMainBundleResolvedPath, sizeof(sLcMainBundleResolvedPath));

        const char *globalTweaksEnv = getenv("LC_GLOBAL_TWEAKS_FOLDER");
        if (globalTweaksEnv && globalTweaksEnv[0] != '\0') {
            strlcpy(sGlobalTweaksPath, globalTweaksEnv, sizeof(sGlobalTweaksPath));
        }
        NSString *guestBundlePath = NSBundle.mainBundle.bundlePath;
        lcCapturePathCString(guestBundlePath, sGuestAppBundlePath, sizeof(sGuestAppBundlePath));
        lcCapturePathCString(guestBundlePath.stringByResolvingSymlinksInPath, sGuestAppBundleResolvedPath, sizeof(sGuestAppBundleResolvedPath));
        lcCapturePathCString(NSBundle.mainBundle.executablePath, sGuestExecutablePath, sizeof(sGuestExecutablePath));

        _dyld_register_func_for_add_image(lcStealthImageAdded);
    });
}

static void *lcResolveSystemSymbol(void *handle, const char *symbol) {
    if (!symbol) return NULL;
    void *(*resolver)(void *, const char *) = orig_dlsym ? orig_dlsym : dlsym;
    void *sym = handle ? resolver(handle, symbol) : NULL;
    if (!sym) {
        sym = resolver(RTLD_DEFAULT, symbol);
    }
    return sym;
}

static void LCInstallSecTaskHooks(void) {
    void *security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOLOAD);
    if (!security) {
        security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
    }
    if (!security) {
        return;
    }

    void *symValue = lcResolveSystemSymbol(security, "SecTaskCopyValueForEntitlement");
    if (symValue) {
        orig_SecTaskCopyValueForEntitlement = (CFTypeRef (*)(void *, CFStringRef, CFErrorRef *))symValue;
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, symValue, hook_SecTaskCopyValueForEntitlement, lcStealthIsGuestImage);
    }
    void *symValues = lcResolveSystemSymbol(security, "SecTaskCopyValuesForEntitlements");
    if (symValues) {
        orig_SecTaskCopyValuesForEntitlements = (CFDictionaryRef (*)(void *, CFArrayRef, CFErrorRef *))symValues;
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, symValues, hook_SecTaskCopyValuesForEntitlements, lcStealthIsGuestImage);
    }
    void *symTeam = lcResolveSystemSymbol(security, "SecTaskCopyTeamIdentifier");
    if (symTeam) {
        orig_SecTaskCopyTeamIdentifier = (CFStringRef (*)(void *, CFErrorRef *))symTeam;
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, symTeam, hook_SecTaskCopyTeamIdentifier, lcStealthIsGuestImage);
    }
    void *symSigning = lcResolveSystemSymbol(security, "SecTaskCopySigningIdentifier");
    if (symSigning) {
        orig_SecTaskCopySigningIdentifier = (CFStringRef (*)(void *, CFErrorRef *))symSigning;
        litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, symSigning, hook_SecTaskCopySigningIdentifier, lcStealthIsGuestImage);
    }
}

static void lcSwizzleInstanceMethodIfPresent(Class cls, SEL origSel, SEL swizzledSel) {
    if (class_getInstanceMethod(cls, origSel) && class_getInstanceMethod(cls, swizzledSel)) {
        swizzle(cls, origSel, swizzledSel);
    }
}

void LCStealthHideInit(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        LCStealthRegisterInternalRanges();
        lcInitGuestSigningIdentity();

        // Dynamically resolve system exports so Release constant-propagation cannot route orig_* through LiveContainerShared's GOT.
        void *libObjc = dlopen("/usr/lib/libobjc.A.dylib", RTLD_NOLOAD);
        void *libSystem = dlopen("/usr/lib/libSystem.B.dylib", RTLD_NOLOAD);

        orig_objc_copyImageNames = (const char * _Nonnull *(*)(unsigned int *))lcResolveSystemSymbol(libObjc, "objc_copyImageNames");
        orig_class_getImageName = (const char *(*)(Class))lcResolveSystemSymbol(libObjc, "class_getImageName");
        orig_objc_copyClassNamesForImage = (const char * _Nonnull *(*)(const char *, unsigned int *))lcResolveSystemSymbol(libObjc, "objc_copyClassNamesForImage");
        orig_proc_regionfilename = (int (*)(int, uint64_t, void *, uint32_t))lcResolveSystemSymbol(libSystem, "proc_regionfilename");
        orig_proc_pidinfo = (int (*)(int, int, uint64_t, void *, int))lcResolveSystemSymbol(libSystem, "proc_pidinfo");
        orig_proc_pidpath = (int (*)(int, void *, uint32_t))lcResolveSystemSymbol(libSystem, "proc_pidpath");

        orig_csops = (int (*)(pid_t, unsigned int, void *, size_t))lcResolveSystemSymbol(libSystem, "csops");
        orig_csops_audittoken = (int (*)(pid_t, unsigned int, void *, size_t, audit_token_t *))lcResolveSystemSymbol(libSystem, "csops_audittoken");
        orig_stat = (int (*)(const char *, struct stat *))lcResolveSystemSymbol(libSystem, "stat");
        orig_lstat = (int (*)(const char *, struct stat *))lcResolveSystemSymbol(libSystem, "lstat");
        orig_access = (int (*)(const char *, int))lcResolveSystemSymbol(libSystem, "access");
        orig_fopen = (FILE *(*)(const char *, const char *))lcResolveSystemSymbol(libSystem, "fopen");
        orig_open = (int (*)(const char *, int, ...))lcResolveSystemSymbol(libSystem, "open");

        if (orig_objc_copyImageNames) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_objc_copyImageNames, hook_objc_copyImageNames, nil);
        }
        if (orig_class_getImageName) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_class_getImageName, hook_class_getImageName, nil);
        }
        if (orig_objc_copyClassNamesForImage) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_objc_copyClassNamesForImage, hook_objc_copyClassNamesForImage, nil);
        }
        if (orig_proc_regionfilename) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_proc_regionfilename, hook_proc_regionfilename, nil);
        }
        if (orig_proc_pidinfo) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_proc_pidinfo, hook_proc_pidinfo, nil);
        }
        if (orig_proc_pidpath) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_proc_pidpath, hook_proc_pidpath, nil);
        }

        __attribute__((objc_precise_lifetime)) NSMutableDictionary<NSValue *, NSNumber *> *regCache = [NSMutableDictionary new];
        sStealthRegistrationCache = regCache;
        LCInstallSecTaskHooks();
        if (orig_csops) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_csops, hook_csops, lcStealthIsGuestImage);
        }
        if (orig_csops_audittoken) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_csops_audittoken, hook_csops_audittoken, lcStealthIsGuestImage);
        }
        if (orig_stat) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_stat, hook_stat, lcStealthIsGuestImage);
        }
        if (orig_lstat) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_lstat, hook_lstat, lcStealthIsGuestImage);
        }
        if (orig_access) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_access, hook_access, lcStealthIsGuestImage);
        }
        if (orig_fopen) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_fopen, hook_fopen, lcStealthIsGuestImage);
        }
        if (orig_open) {
            litehook_rebind_symbol(LITEHOOK_REBIND_GLOBAL, (void *)orig_open, hook_open, lcStealthIsGuestImage);
        }
        sStealthRegistrationCache = nil;

        Class bundleMeta = object_getClass(NSBundle.class);
        swizzle(bundleMeta, @selector(allBundles), @selector(lc_stealth_allBundles));
        swizzle(bundleMeta, @selector(allFrameworks), @selector(lc_stealth_allFrameworks));

        lcSwizzleInstanceMethodIfPresent(NSBundle.class, @selector(pathForResource:ofType:), @selector(lc_stealth_pathForResource:ofType:));
        lcSwizzleInstanceMethodIfPresent(NSBundle.class, @selector(pathForResource:ofType:inDirectory:), @selector(lc_stealth_pathForResource:ofType:inDirectory:));
        lcSwizzleInstanceMethodIfPresent(NSBundle.class, @selector(URLForResource:withExtension:), @selector(lc_stealth_URLForResource:withExtension:));
        lcSwizzleInstanceMethodIfPresent(NSBundle.class, @selector(URLForResource:withExtension:subdirectory:), @selector(lc_stealth_URLForResource:withExtension:subdirectory:));

        lcSwizzleInstanceMethodIfPresent(NSFileManager.class, @selector(fileExistsAtPath:), @selector(lc_stealth_fileExistsAtPath:));
        lcSwizzleInstanceMethodIfPresent(NSFileManager.class, @selector(fileExistsAtPath:isDirectory:), @selector(lc_stealth_fileExistsAtPath:isDirectory:));

        lcSwizzleInstanceMethodIfPresent(NSData.class, @selector(initWithContentsOfFile:), @selector(lc_stealth_initWithContentsOfFile:));
        lcSwizzleInstanceMethodIfPresent(NSData.class, @selector(initWithContentsOfFile:options:error:), @selector(lc_stealth_initWithContentsOfFile:options:error:));

        lcSwizzleInstanceMethodIfPresent(NSString.class, @selector(initWithContentsOfFile:encoding:error:), @selector(lc_stealth_initWithContentsOfFile:encoding:error:));
        lcSwizzleInstanceMethodIfPresent(NSString.class, @selector(initWithContentsOfFile:usedEncoding:error:), @selector(lc_stealth_initWithContentsOfFile:usedEncoding:error:));
    });
}
