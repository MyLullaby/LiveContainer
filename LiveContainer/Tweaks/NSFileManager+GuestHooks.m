@import Foundation;
#import "utils.h"
#import "LCSharedUtils.h"
#import "Tweaks.h"
#include "../../litehook/src/litehook.h"
#include "../LCMachOUtils.h"
#include <dlfcn.h>
#include <errno.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

BOOL isolateAppGroup = NO;
static NSString *extensionParentContainerPath;
void* webKitHeader = 0;
void NSFMGuestExtensionHooksInit(NSString *parentContainerPath) {
    extensionParentContainerPath = parentContainerPath;
    isolateAppGroup = [NSUserDefaults.guestContainerInfo[@"isolateAppGroup"] boolValue];
    swizzle(NSFileManager.class, @selector(containerURLForSecurityApplicationGroupIdentifier:), @selector(hook_containerURLForSecurityApplicationGroupIdentifier:));
}

static NSString *hostLibrary;
static NSString *guestCookies;

// Inspect the entry itself, including a dangling link left by a previous guest.
static int cookieEntry(NSString *path, mode_t *type) {
    struct stat entry;
    if (lstat(path.fileSystemRepresentation, &entry) == 0) {
        *type = entry.st_mode & S_IFMT;
        return 0;
    }
    if (errno != ENOENT) return errno;
    *type = 0;
    return 0;
}

// A nil target restores LC's own directory. Never replace a real directory
// when both Cookies and Cookies2 exist.
static int switchCookies(NSString *library, NSString *target) {
    NSString *cookies = [library stringByAppendingPathComponent:@"Cookies"];
    NSString *backup = [library stringByAppendingPathComponent:@"Cookies2"];
    mode_t current, saved;
    int err = cookieEntry(backup, &saved);
    if (err) return err;
    if (!target && !saved) return 0;
    if (saved && saved != S_IFDIR) return EINVAL;
    err = cookieEntry(cookies, &current);
    if (err) return err;
    if (target) {
        mode_t guest;
        err = cookieEntry(target, &guest);
        if (err) return err;
        if (guest != S_IFDIR) return guest ? ENOTDIR : ENOENT;
        if ([library.stringByResolvingSymlinksInPath isEqualToString:target.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath]) return EINVAL;
    }

    const char *path = cookies.fileSystemRepresentation;
    const char *original = backup.fileSystemRepresentation;
    if (current == S_IFLNK) {
        if (!saved) return EEXIST;
        NSString *old = [NSFileManager.defaultManager destinationOfSymbolicLinkAtPath:cookies error:nil];
        if (![old hasSuffix:@"/Library/Cookies"]) return EINVAL;
        if ([old isEqualToString:target]) return 0;
        if (unlink(path) != 0) return errno;
    } else if (current) {
        if (saved || current != S_IFDIR) return EEXIST;
        if (renamex_np(path, original, RENAME_EXCL) != 0) return errno;
    } else if (!saved && mkdir(original, 0700) != 0) {
        return errno;
    }
    if (target) {
        if (symlink(target.fileSystemRepresentation, path) == 0) return 0;
        err = errno;
    }
    if (renamex_np(original, path, RENAME_EXCL) != 0) return errno;
    return err;
}

void LCRestoreHostCookies(NSString *library) {
    int err = switchCookies(library, nil);
    if (err) NSLog(@"[LC] Cannot restore Cookies: %d", err);
}

void NSFMGuestHooksInit(NSString *hostHome, NSString *guestHome) {
    hostLibrary = [hostHome stringByAppendingPathComponent:@"Library"];
    guestCookies = [guestHome stringByAppendingPathComponent:@"Library/Cookies"];
    NSDictionary* infoDict = [NSUserDefaults guestContainerInfo];
    isolateAppGroup = [infoDict[@"isolateAppGroup"] boolValue];
    swizzle(NSFileManager.class, @selector(containerURLForSecurityApplicationGroupIdentifier:), @selector(hook_containerURLForSecurityApplicationGroupIdentifier:));
    
    /// To fix https://github.com/LiveContainer/LiveContainer/issues/888 i.e. WebKit being unable to save cookie issue, we have to hook -[NSFileManager createDirectoryAtPath:withIntermediateDirectories:attributes:error:] so that WebKit still creates bookmark for the symlinked lc's cookies folder, which is resolved by the kernel to the app's cookies folder
    /// see https://github.com/apple-oss-distributions/WebKit/blob/0c8cf3581e5c01d970ea411128007c9325ba2d48/Source/WebKit/Shared/Cocoa/SandboxExtensionCocoa.mm#L159 and https://github.com/apple-oss-distributions/WebKit/blob/0c8cf3581e5c01d970ea411128007c9325ba2d48/Source/WebKit/UIProcess/WebsiteData/WebsiteDataStore.cpp#L2225
    /// WebKit::WebsiteDataStore::createHandleFromResolvedPathIfPossible requires WebKit::WebsiteDataStore::resolvedCookieStorageDirectory to return a non-empty path to create a bookmark, which is possible when WebKit::resolveAndCreateReadWriteDirectoryForSandboxExtension is non-empty. However if -[NSFileManager createDirectoryAtPath:withIntermediateDirectories:attributes:error:] returns false for cookies folder since it's a symlink, resolveAndCreateReadWriteDirectoryForSandboxExtension will return empty value. So that com.apple.WebKit.Networking process does not receive the bookmark and is unable to access the cookies folder.
    // Only report success to WebKit once the guest directory is linked.
    void* dscPtr = getDSCAddr();
    webKitHeader = getCachedSymbol(@"webKitHeader", dscPtr);
    
    if(!webKitHeader) {
        dlopen("/System/Library/Frameworks/WebKit.framework/WebKit", RTLD_GLOBAL);
        webKitHeader = LCGetLoadedImageHeader(0, "/System/Library/Frameworks/WebKit.framework/WebKit");
        saveCachedSymbol(@"webKitHeader", dscPtr, webKitHeader-dscPtr);
    }
    
    swizzle(NSFileManager.class, @selector(createDirectoryAtPath:withIntermediateDirectories:attributes:error:), @selector(hook_createDirectoryAtPath:withIntermediateDirectories:attributes:error:));
    
}

// NSFileManager simulate app group
@implementation NSFileManager(LiveContainerHooks)

- (nullable NSURL *)hook_containerURLForSecurityApplicationGroupIdentifier:(NSString *)groupIdentifier {
    if([groupIdentifier isEqualToString:[NSClassFromString(@"LCSharedUtils") appGroupID]]) {
        return [NSURL fileURLWithPath: NSUserDefaults.lcAppGroupPath];
    }
    NSURL *result;
    if(isolateAppGroup) {
        NSString *homePath = extensionParentContainerPath ?: @(getenv("HOME"));
        result = [NSURL fileURLWithPath:[NSString stringWithFormat:@"%@/LCAppGroup/%@", homePath, groupIdentifier]];
    } else if (NSUserDefaults.lcAppGroupPath){
        result = [NSURL fileURLWithPath:[NSString stringWithFormat:@"%@/LiveContainer/Data/AppGroup/%@", NSUserDefaults.lcAppGroupPath, groupIdentifier]];
    } else {
        result = [NSURL fileURLWithPath:[NSString stringWithFormat:@"%s/Documents/Data/AppGroup/%@", getenv("LC_HOME_PATH"), groupIdentifier]];
    }
    NSURL *cachesURL = [result URLByAppendingPathComponent:@"Library/Caches"];
    static NSMutableSet *ensuredGroupCaches;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        ensuredGroupCaches = [[NSMutableSet alloc] init];
    });
    if (groupIdentifier.length > 0) {
        @synchronized(ensuredGroupCaches) {
            if(![ensuredGroupCaches containsObject:groupIdentifier]) {
                [NSFileManager.defaultManager createDirectoryAtURL:cachesURL withIntermediateDirectories:YES attributes:nil error:nil];
                [ensuredGroupCaches addObject:groupIdentifier];
            }
        }
    }
    return result;
}

- (bool)hook_createDirectoryAtPath:(NSString *)path withIntermediateDirectories:(BOOL)createIntermediates attributes:(NSDictionary<NSFileAttributeKey,id> *)attributes error:(NSError *__autoreleasing  _Nullable *)error {
    void *callerAddr = __builtin_return_address(0);
    if (webKitHeader && callerAddr > webKitHeader && callerAddr < webKitHeader + (32 << 20) &&
        [path hasSuffix:@"/Library/Cookies"]) {
        NSString *parent = path.stringByDeletingLastPathComponent;
        if (![path isEqualToString:guestCookies] && ![parent isEqualToString:hostLibrary] &&
            ![parent.stringByResolvingSymlinksInPath isEqualToString:hostLibrary.stringByResolvingSymlinksInPath]) {
            return [self hook_createDirectoryAtPath:path withIntermediateDirectories:createIntermediates attributes:attributes error:error];
        }
        @synchronized (hostLibrary) {
            int err = switchCookies(hostLibrary, guestCookies);
            if (err && error) {
                *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:err userInfo:@{NSFilePathErrorKey: path}];
            }
            return err == 0;
        }
    }
    return [self hook_createDirectoryAtPath:path withIntermediateDirectories:createIntermediates attributes:attributes error:error];
}

@end
