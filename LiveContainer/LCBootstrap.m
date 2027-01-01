#import "FoundationPrivate.h"
#import "LCMachOUtils.h"
#import "LCSharedUtils.h"
#import "Tweaks/LCGlobalRebind.h"
#import "Tweaks/LCGuestLaunchMetrics.h"
#import "Tweaks/LCGuestURLRouter.h"
#import "Tweaks/LCDebugLog.h"
#import "UIKitPrivate.h"
#import "utils.h"

#include <mach/mach.h>
#include <mach-o/dyld.h>
#include <mach-o/dyld_images.h>
#include <objc/runtime.h>

#include <dlfcn.h>
#include <execinfo.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <stdlib.h>
#import "../litehook/src/litehook.h"
#import "Tweaks/Tweaks.h"
#import "Tweaks/DeviceSpoofing.h"
#include <mach-o/ldsyms.h>

extern char **environ;
static int (*appMain)(int, char**, char**);
NSUserDefaults *lcUserDefaults;
NSUserDefaults *lcSharedDefaults;
NSString *lcAppGroupPath;
NSString* lcAppUrlScheme;
NSBundle* lcMainBundle;
NSDictionary* guestAppInfo;
NSDictionary* guestContainerInfo;
NSString* lcGuestAppId;
NSString* lcLaunchURL;
bool isLiveProcess = false;
bool isSharedBundle = false;
bool isSideStore = false;
bool sideStoreExist = false;

@implementation NSUserDefaults(LiveContainer)
+ (instancetype)lcUserDefaults {
    return lcUserDefaults;
}
+ (instancetype)lcSharedDefaults {
    if(!lcSharedDefaults) {
        lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    }
    return lcSharedDefaults;
}
+ (NSString *)lcAppGroupPath {
    return lcAppGroupPath;
}
+ (NSString *)lcAppUrlScheme {
    return lcAppUrlScheme;
}
+ (NSBundle *)lcMainBundle {
    return lcMainBundle;
}
+ (NSDictionary *)guestAppInfo {
    return guestAppInfo;
}

+ (NSDictionary *)guestContainerInfo {
    return guestContainerInfo;
}

+ (bool)isLiveProcess {
    return isLiveProcess;
}
+ (bool)isSharedApp {
    return isSharedBundle;
}
+ (bool)isSideStore {
    return isSideStore;
}
+ (bool)sideStoreExist {
    return sideStoreExist;
}

+ (NSString*)lcGuestAppId {
    return lcGuestAppId;
}
+ (NSString*)lcLaunchURL {
    return lcLaunchURL;
}
@end

static BOOL checkJITEnabled() {
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
    return YES;
#else
    if([lcUserDefaults boolForKey:@"LCIgnoreJITOnLaunch"]) {
        return NO;
    }
    // check if jailbroken
    if (access("/usr/lib/systemhook.dylib", R_OK) == 0) {
        return YES;
    }
    
    // check csflags
    int flags;
    csops(getpid(), 0, &flags, sizeof(flags));
    return (flags & CS_DEBUGGED) != 0;
#endif
}

static uint64_t rnd64(uint64_t v, uint64_t r) {
    r--;
    return (v + r) & ~r;
}

void overwriteMainCFBundle(void) {
    // Overwrite CFBundleGetMainBundle
    uint32_t *pc = (uint32_t *)CFBundleGetMainBundle;
    void **mainBundleAddr = 0;
    
#if !TARGET_OS_SIMULATOR
    if(@available(iOS 27.0, *)) {
        // at least in iOS 27.0 db1, the logic is inversed and the __mainBundle is right after the first tbz instruction
        while (true) {
            bool isTbz = ((*pc) & 0x7F000000) == 0x36000000;
            if (isTbz) {
                // adrp <- pc-1
                // tbz <- pc
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)(pc+1), (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
    } else {
#endif
        while (true) {
            uint64_t addr = aarch64_get_tbnz_jump_address(*pc, (uint64_t)pc);
            if (addr) {
                // adrp <- pc-1
                // tbnz <- pc
                // ...
                // ldr  <- addr
                mainBundleAddr = (void **)aarch64_emulate_adrp_ldr(*(pc-1), *(uint32_t *)addr, (uint64_t)(pc-1));
                break;
            }
            ++pc;
        }
#if !TARGET_OS_SIMULATOR
    }
#endif
    assert(mainBundleAddr != NULL);
    *mainBundleAddr = (__bridge void *)NSBundle.mainBundle._cfBundle;
}

void overwriteMainNSBundle(NSBundle *newBundle) {
    // Overwrite NSBundle.mainBundle
    // iOS 16: x19 is _MergedGlobals
    // iOS 17: x19 is _MergedGlobals+4

    NSString *oldPath = NSBundle.mainBundle.executablePath;
    uint32_t *mainBundleImpl = (uint32_t *)method_getImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)));
    for (int i = 0; i < 20; i++) {
        void **_MergedGlobals = (void **)aarch64_emulate_adrp_add(mainBundleImpl[i], mainBundleImpl[i+1], (uint64_t)&mainBundleImpl[i]);
        if (!_MergedGlobals) continue;

        // In iOS 17, adrp+add gives _MergedGlobals+4, so it uses ldur instruction instead of ldr
        if ((mainBundleImpl[i+4] & 0xFF000000) == 0xF8000000) {
            uint64_t ptr = (uint64_t)_MergedGlobals - 4;
            _MergedGlobals = (void **)ptr;
        }

        for (int mgIdx = 0; mgIdx < 20; mgIdx++) {
            if (_MergedGlobals[mgIdx] == (__bridge void *)NSBundle.mainBundle) {
                _MergedGlobals[mgIdx] = (__bridge void *)newBundle;
                break;
            }
        }
    }

    assert(![NSBundle.mainBundle.executablePath isEqualToString:oldPath]);
}

typedef struct {
    void *gap_0x0[2];                  // 0x00, 0x08
    char *mainExecutablePath_old;      // 0x10
    void *gap_0x18;                    // 0x18
    char *mainExecutablePath_18_4;     // 0x20
    size_t mainExecutablePathLen_27_0; // 0x28
} DyldConfig;
typedef struct {
    void *gap_0x0;
    DyldConfig *dyldConfig;
} DyldAPI;

int hook__NSGetExecutablePath_overwriteExecPath(DyldAPI* dyldApiInstancePtr, char* newPath, uint32_t* bufsize) {
    assert(dyldApiInstancePtr != 0);
    DyldConfig* dyldConfig = dyldApiInstancePtr->dyldConfig;
    assert(dyldConfig != 0);
    
    char** mainExecutablePathPtr = 0;
    // mainExecutablePath is at 0x10 for iOS 15~18.3.2, 0x20 for iOS 18.4+
    if(dyldConfig->mainExecutablePath_old != 0 && dyldConfig->mainExecutablePath_old[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_old);
    } else if (dyldConfig->mainExecutablePath_18_4 != 0 && dyldConfig->mainExecutablePath_18_4[0] == '/') {
        mainExecutablePathPtr = &(dyldConfig->mainExecutablePath_18_4);
    } else {
        assert(mainExecutablePathPtr != 0);
    }

    kern_return_t ret = builtin_vm_protect(mach_task_self(), (mach_vm_address_t)dyldConfig, sizeof(dyldConfig), false, PROT_READ | PROT_WRITE);
    if(ret != KERN_SUCCESS) {
        assert(os_tpro_is_supported());
        os_thread_self_restrict_tpro_to_rw();
    }
    *mainExecutablePathPtr = newPath;
    
    // in iOS 27, the length is also cached, it's at +0x28
    if(@available(iOS 27.0, *)) {
        dyldConfig->mainExecutablePathLen_27_0 = strlen(newPath);
    }
    
    if(ret != KERN_SUCCESS) {
        os_thread_self_restrict_tpro_to_ro();
    }

    return 0;
}

void overwriteExecPath(const char *newExecPath) {
    // dyld4 stores executable path in a different place (iOS 15.0 +)
    // https://github.com/apple-oss-distributions/dyld/blob/ce1cc2088ef390df1c48a1648075bbd51c5bbc6a/dyld/DyldAPIs.cpp#L802
    int (*orig__NSGetExecutablePath)(void* dyldPtr, char* buf, uint32_t* bufsize);
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, hook__NSGetExecutablePath_overwriteExecPath);
    _NSGetExecutablePath((char*)newExecPath, NULL);
    // put the original function back
    performHookDyldApi("_NSGetExecutablePath", 2, (void**)&orig__NSGetExecutablePath, orig__NSGetExecutablePath);
}

static void *getAppEntryPoint(void *handle) {
    uint32_t entryoff = 0;
    const struct mach_header_64 *header = (struct mach_header_64 *)getGuestAppHeader();
    uint8_t *imageHeaderPtr = (uint8_t*)header + sizeof(struct mach_header_64);
    struct load_command *command = (struct load_command *)imageHeaderPtr;
    for(int i = 0; i < header->ncmds; ++i) {
        if(command->cmd == LC_MAIN) {
            struct entry_point_command ucmd = *(struct entry_point_command *)imageHeaderPtr;
            entryoff = ucmd.entryoff;
            break;
        }
        imageHeaderPtr += command->cmdsize;
        command = (struct load_command *)imageHeaderPtr;
    }
    assert(entryoff > 0);
    return (void *)header + entryoff;
}

NSString *LCRunGuestExtension(NSDictionary *request, int argc, char *argv[], char *envp[], char *apple[]) {
    lcMainBundle = NSBundle.mainBundle;
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    [LCSharedUtils certificatePassword];
    isLiveProcess = true;
    lcAppUrlScheme = @"liveprocess";
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName:LCSharedUtils.appGroupID];
    lcAppGroupPath = [request[@"appGroupPath"] length] ? request[@"appGroupPath"] : nil;
    guestAppInfo = request[@"guestAppInfo"];
    guestContainerInfo = request[@"guestContainerInfo"];

    static NSMutableArray<NSURL *> *accessedURLs;
    accessedURLs = [NSMutableArray array];
    for (NSData *bookmark in request[@"bookmarks"]) {
        NSError *error = nil;
        BOOL stale = NO;
        NSURL *url = [NSURL URLByResolvingBookmarkData:bookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:&error];
        if (!url || ![url startAccessingSecurityScopedResource]) {
            return error.localizedDescription ?: @"Unable to access the guest extension or its container";
        }
        [accessedURLs addObject:url];
    }
    NSString *bundlePath = request[@"bundlePath"];
    NSString *appPath = request[@"appBundlePath"];
    NSString *homePath = request[@"containerPath"];
    NSString *lcHomePath = request[@"lcHomePath"];

    NSBundle *bundle = [NSBundle bundleWithPath:bundlePath];

    lcGuestAppId = bundle.bundleIdentifier;
    NSString *originalHome = NSHomeDirectory();
    setenv("LP_HOME_PATH", originalHome.fileSystemRepresentation, 1);
    setenv("LC_HOME_PATH", lcHomePath.fileSystemRepresentation, 1);
    setenv("HOME", homePath.fileSystemRepresentation, 1);
    setenv("CFFIXED_USER_HOME", homePath.fileSystemRepresentation, 1);
    setenv("TMPDIR", [[homePath stringByAppendingPathComponent:@"tmp"] stringByAppendingString:@"/"].fileSystemRepresentation, 1);
    overwriteMainNSBundle(bundle);
    overwriteMainCFBundle();
    const char *executablePath = strdup(bundle.executablePath.fileSystemRepresentation);
    *_CFGetProcessPath() = executablePath;
    overwriteExecPath(executablePath);
    NUDGuestHooksInit();
    NSString *keychainPath = request[@"managedKeychainPath"];
    NSURL *keychainURL = keychainPath.isAbsolutePath ? [NSURL fileURLWithPath:keychainPath isDirectory:YES] : nil;
    NSString *legacyExtKeychainPath = request[@"legacyExtensionKeychainPath"];
    NSURL *legacyExtKeychainURL = legacyExtKeychainPath.isAbsolutePath ? [NSURL fileURLWithPath:legacyExtKeychainPath isDirectory:YES] : nil;
    // Share the parent app's managed keychain store with entitlements-driven AccessGroup isolation/sharing.
    LCGlobalRebindBeginBatch();
    if (!LCManagedKeychainHooksInitForExtension(appPath, bundlePath, homePath, keychainURL, legacyExtKeychainURL)) {
        LCGlobalRebindCommitBatch();
        return @"Unable to install LC keychain hooks for the guest extension.";
    }
    NSFMGuestExtensionHooksInit(request[@"parentContainerPath"]);
    {
        const char *envLogRoot = getenv("LC_ICLOUD_LOG_ROOT_PATH");
        if (envLogRoot && envLogRoot[0] != '\0') {
            [LCDebugLog configureICloudSyncRootURL:[NSURL fileURLWithPath:@(envLogRoot) isDirectory:YES]];
        }
        NSString *parentBundleId = [NSBundle bundleWithPath:appPath].bundleIdentifier ?: lcGuestAppId;
        const char *envICloudRoot = getenv("LC_ICLOUD_ROOT_PATH");
        NSURL *externalICloudURL = (envICloudRoot && envICloudRoot[0] != '\0')
            ? [NSURL fileURLWithPath:@(envICloudRoot) isDirectory:YES]
            : nil;
        LCICloudStorageHooksInit(parentBundleId, guestAppInfo, request[@"parentContainerPath"] ?: homePath, nil, externalICloudURL, externalICloudURL != nil);
    }
    LCPluginPathRedirectInit(appPath ?: bundlePath);
    NSURLSCGuestHooksInit();
    GuestExtensionHooksInit();

    if (!LCSharedUtils.certificatePassword && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        if (@available(iOS 26.0, *)) {
            return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate from SideStore\" / \"Import Certificate\"";
        }
#endif
        if (checkJITEnabled()) init_bypassDyldLibValidation();
    }
    DyldHooksInit(false, true, 0);
    LCGlobalRebindCommitBatch();
    appMainImageIndex = _dyld_image_count();
    __block void *handle = NULL;
    void (^load)(void) = ^{
        handle = dlopen_nolock(bundle.executablePath.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL | RTLD_FIRST);
    };
    NSDictionary *patchInfo = [NSDictionary dictionaryWithContentsOfFile:[bundlePath stringByAppendingPathComponent:@"LCAppExtension.plist"]];
    if (@available(iOS 27.0, *)) {
        if ([patchInfo[@"segCountMismatch"] boolValue]) bypass_linkedit_checks(load);
        else load();
    } else {
        load();
    }
    if (!handle) {
        const char *error = dlerror();
        return error ? @(error) : @"Unable to load the guest extension";
    }
    appExecutableHandle = handle;

    appMain = getAppEntryPoint(handle);
    if (!appMain) {
        return @"Could not find the main entry point";
    }
    appMain(argc, argv, envp);

    return nil;
}

static void LCEnsureLaunchDirectory(NSString *path) {
    struct stat info;
    if (stat(path.fileSystemRepresentation, &info) == 0 && S_ISDIR(info.st_mode)) return;
    [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
}

static NSString* invokeAppMain(NSString *selectedApp, NSString *selectedContainer, LCGuestLaunchTarget *launchTarget,
                               int argc, char *argv[], NSTimeInterval bootstrapStart) {
    BOOL timingEnabled = [LCDebugLog isEnabled];
    BOOL detailedTiming = timingEnabled && !isLiveProcess && !isSideStore;
    NSString *appError = nil;
    if([[lcUserDefaults objectForKey:@"LCWaitForDebugger"] boolValue]) {
        sleep(100);
    }
    if (!LCSharedUtils.certificatePassword && !isSideStore) {
#if !TARGET_OS_SIMULATOR
        if(@available(iOS 26.0 ,*))  {
            return @"JITLess mode is required since iOS 26. Please set it up in settings. \nPlease go to LiveContainer settings -> tap \"Import Certificate from SideStore\" / \"Import Certificate\"";
        }
#endif
        // First of all, let's check if we have JIT
        for (int i = 0; i < 10 && !checkJITEnabled(); i++) {
            usleep(1000*100);
        }
        if (!checkJITEnabled()) {
            appError = @"JIT was not enabled. If you want to use LiveContainer without JIT, setup JITLess mode in settings.";
            return appError;
        }
    }

    NSTimeInterval infoStart = detailedTiming ? NSProcessInfo.processInfo.systemUptime : 0;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
    
    NSURL *appGroupFolder = nil;
    
    NSString *bundlePath;
    if (!isSideStore && !isLiveProcess) {
        // A missing selection was resolved before checking whether its container is in use.
        if (!launchTarget && selectedContainer) {
            launchTarget = [LCSharedUtils guestLaunchTargetForBundleId:selectedApp container:selectedContainer];
        }
        if (!launchTarget && selectedContainer) return @"未找到指定的应用或数据容器，请重新选择。";
        guestAppInfo = launchTarget.info;
        bundlePath = launchTarget.bundlePath;
        appGroupFolder = launchTarget.sharedRoot;
        isSharedBundle = appGroupFolder != nil;
    } else {
        if (!isSideStore) {
            bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", docPath, selectedApp];
        } else if (isLiveProcess) {
            bundlePath = [[NSBundle.mainBundle.bundleURL.URLByDeletingLastPathComponent.URLByDeletingLastPathComponent URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
        } else {
            bundlePath = [[NSBundle.mainBundle.bundleURL URLByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"] path];
        }
        guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];
        if (!guestAppInfo) {
            appGroupFolder = [LCSharedUtils.appGroupPath URLByAppendingPathComponent:@"LiveContainer" isDirectory:YES];
            bundlePath = [NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selectedApp];
            guestAppInfo = [NSDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/LCAppInfo.plist", bundlePath]];
            isSharedBundle = true;
        }
    }
    if (!guestAppInfo) {
        return @"App bundle not found! Unable to read LCAppInfo.plist.";
    }
    NSTimeInterval infoEnd = detailedTiming ? NSProcessInfo.processInfo.systemUptime : 0;
    
    if([guestAppInfo[@"doUseLCBundleId"] boolValue] ) {
        NSMutableDictionary* infoPlist = [NSMutableDictionary dictionaryWithContentsOfFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath]];
        CFErrorRef error = NULL;
        void* taskSelf = SecTaskCreateFromSelf(NULL);
        if (taskSelf) {
            CFTypeRef value = SecTaskCopyValueForEntitlement(taskSelf, CFSTR("application-identifier"), &error);
            CFRelease(taskSelf);
            if (value) {
                NSString *entStr = (__bridge_transfer NSString *)value;
                if ([entStr isKindOfClass:[NSString class]]) {
                    NSRange dotRange = [entStr rangeOfString:@"."];
                    if (dotRange.location != NSNotFound) {
                        NSString *expectedBundleId = [entStr substringFromIndex:dotRange.location + 1];
                        if(![infoPlist[@"CFBundleIdentifier"] isEqualToString:expectedBundleId]) {
                            infoPlist[@"CFBundleIdentifier"] = expectedBundleId;
                            [infoPlist writeBinToFile:[NSString stringWithFormat:@"%@/Info.plist", bundlePath] atomically:YES];
                        }
                    }
                }
            }
        }
        if (error) {
            CFRelease(error);
        }
    }
    
    NSBundle *appBundle = [[NSBundle alloc] initWithPathForMainBundle:bundlePath];
    
    if(!appBundle) {
        return @"App not found";
    }
    
    // find container in Info.plist
    NSString* dataUUID = selectedContainer;
    if(!dataUUID) {
        dataUUID = guestAppInfo[@"LCDataUUID"];
    }

    if(dataUUID == nil) {
        return @"Container not found!";
    }
    
    if(isLiveProcess && !isSideStore) {
        lcAppUrlScheme = [lcUserDefaults stringForKey:@"hostUrlScheme"];
        [lcUserDefaults removeObjectForKey:@"hostUrlScheme"];
    }
    
    NSError *error;

    // Setup tweak loader
    NSString *tweakFolder = nil;
    if (isSharedBundle) {
        tweakFolder = [appGroupFolder.path  stringByAppendingPathComponent:@"Tweaks"];
    } else {
        tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
    }
    setenv("LC_TWEAKS_FOLDER_ROOT", tweakFolder.UTF8String, 1);

    // Update TweakLoader symlink
    NSString *tweakLoaderPath = [tweakFolder stringByAppendingPathComponent:@"TweakLoader.dylib"];
    if (![fm fileExistsAtPath:tweakLoaderPath]) {
        remove(tweakLoaderPath.UTF8String);
        NSString *bundlePath = NSBundle.mainBundle.bundlePath;
        if([bundlePath hasSuffix:@"PlugIns/LiveProcess.appex"]) {
            // traverse back to LiveContainer.app
            bundlePath = bundlePath.stringByDeletingLastPathComponent.stringByDeletingLastPathComponent;
        }
        NSString *target = [bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"];
        symlink(target.UTF8String, tweakLoaderPath.UTF8String);
    }

    // If JIT is enabled, bypass library validation so we can load arbitrary binaries
    bool isJitEnabled = checkJITEnabled();
    if (isJitEnabled) {
        init_bypassDyldLibValidation();
    }

    // Locate dyld image name address
    const char **path = _CFGetProcessPath();
    const char *oldPath = *path;
    
    // Overwrite @executable_path
    const char *appExecPath = appBundle.executablePath.fileSystemRepresentation;
    *path = appExecPath;
    overwriteExecPath(appExecPath);
    
    // Overwrite NSUserDefaults
    if([guestAppInfo[@"doUseLCBundleId"] boolValue]) {
        lcGuestAppId = guestAppInfo[@"LCOrignalBundleIdentifier"];
    } else {
        lcGuestAppId = appBundle.bundleIdentifier;
        
    }

    // Overwrite home and tmp path
    NSString *newHomePath = nil;
    NSArray<NSDictionary*>* containers = guestAppInfo[@"LCContainers"];
    NSURL* bookmarkURL = nil;

    // see if the container contains a bookmark. if so, resolve it and report error upon failure.
    if(containers && [containers isKindOfClass:NSArray.class]) {
        for(NSDictionary* container in containers){
            if(![container isKindOfClass:NSDictionary.class]) {
                continue;
            }
            if([dataUUID isEqual:container[@"folderName"]]) {
                NSData* bookmarkData = container[@"bookmarkData"];
                if(bookmarkData && [bookmarkData isKindOfClass:NSData.class]) {
                    // we will be killed by watchdog before timedout, so we set this error beforehand.
                    [lcUserDefaults setObject:@"Bookmark resolution timed out. Is the data storage offline?" forKey:@"error"];
                    NSError* err = nil;
                    BOOL isStale = false;
                    bookmarkURL = [NSURL URLByResolvingBookmarkData:bookmarkData options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&err];
                    bool access = [bookmarkURL startAccessingSecurityScopedResource];
                    if(!bookmarkURL || !access) {
                        return [@"Bookmark resolution failed or unable to access the container. You might need to readd the data storage. %@" stringByAppendingString:err.localizedDescription];
                    }
                    [lcUserDefaults removeObjectForKey:@"error"];
                }
                break;
            }
        }
    }
    
    if(isSideStore) {
        if(isLiveProcess) {
            newHomePath = [lcUserDefaults stringForKey:@"specifiedSideStoreContainerPath"];;
            [lcUserDefaults removeObjectForKey:@"specifiedSideStoreContainerPath"];
        } else {
            newHomePath = [docPath stringByAppendingPathComponent:@"SideStore"];
        }
    } else if (bookmarkURL) {
        newHomePath = bookmarkURL.path;
    } else if(isSharedBundle) {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", appGroupFolder.path, dataUUID];
        
    } else {
        newHomePath = [NSString stringWithFormat:@"%@/Data/Application/%@", docPath, dataUUID];
    }
    
    
    NSString *newTmpPath = [newHomePath stringByAppendingPathComponent:@"tmp"];
    remove(newTmpPath.UTF8String);
    symlink(getenv("TMPDIR"), newTmpPath.UTF8String);
    
    if([guestAppInfo[@"doSymlinkInbox"] boolValue]) {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSString* inboxPath = [newHomePath stringByAppendingPathComponent:@"Inbox"];
        
        if (![fm fileExistsAtPath:inboxPath]) {
            [fm createDirectoryAtPath:inboxPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        if([fm fileExistsAtPath:inboxSymlinkPath]) {
            NSString* fileType = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error][NSFileType];
            if(fileType == NSFileTypeDirectory) {
                NSArray* contents = [fm contentsOfDirectoryAtPath:inboxSymlinkPath error:&error];
                for(NSString* content in contents) {
                    [fm moveItemAtPath:[inboxSymlinkPath stringByAppendingPathComponent:content] toPath:[inboxPath stringByAppendingPathComponent:content] error:&error];
                }
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }
        

        symlink(inboxPath.UTF8String, inboxSymlinkPath.UTF8String);
    } else {
        NSString* inboxSymlinkPath = [NSString stringWithFormat:@"%s/%@-Inbox", getenv("TMPDIR"), [appBundle bundleIdentifier]];
        NSDictionary* targetAttribute = [fm attributesOfItemAtPath:inboxSymlinkPath error:&error];
        if(targetAttribute) {
            if(targetAttribute[NSFileType] == NSFileTypeSymbolicLink) {
                [fm removeItemAtPath:inboxSymlinkPath error:&error];
            }
        }

    }
    
    setenv("CFFIXED_USER_HOME", newHomePath.UTF8String, 1);
    setenv("HOME", newHomePath.UTF8String, 1);
    // we don't change TMP's env in case some apps clear cache by directly deleting the tmp folder,
    // which if symlinked, the new tmp cannot be recreated (#1040, #1125) or the app may camplain about the tmp folder being a symlimk (#884)

    // Setup directories
    NSArray *dirList = @[@"Library/Caches", @"Library/Cookies", @"Documents", @"SystemData"];
    for (NSString *dir in dirList) {
        LCEnsureLaunchDirectory([newHomePath stringByAppendingPathComponent:dir]);
    }
    
    NSString* containerInfoPath = [newHomePath stringByAppendingPathComponent:@"LCContainerInfo.plist"];
    guestContainerInfo = [NSDictionary dictionaryWithContentsOfFile:containerInfoPath];
    if (!isSideStore && guestContainerInfo) {
        NSString *existingIDFV = guestContainerInfo[@"spoofedIdentifierForVendor"];
        BOOL hasValidIDFV = [existingIDFV isKindOfClass:NSString.class] && [[NSUUID alloc] initWithUUIDString:existingIDFV] != nil;
        if (!hasValidIDFV) {
            NSString *currentIDFV = UIDevice.currentDevice.identifierForVendor.UUIDString;
            if (currentIDFV.length > 0) {
                NSMutableDictionary *migrated = guestContainerInfo.mutableCopy;
                migrated[@"spoofIdentifierForVendor"] = @YES;
                migrated[@"spoofedIdentifierForVendor"] = currentIDFV;
                guestContainerInfo = migrated.copy;
                NSData *plistData = [NSPropertyListSerialization dataWithPropertyList:guestContainerInfo
                                                                               format:NSPropertyListBinaryFormat_v1_0
                                                                              options:0
                                                                                error:nil];
                if (plistData) {
                    [plistData writeToFile:containerInfoPath atomically:YES];
                }
            }
        }
    }
    
    [LCSharedUtils setContainerUsingByLC:lcAppUrlScheme folderName:dataUUID auditToken:0];

    // Overwrite NSBundle
    overwriteMainNSBundle(appBundle);

    // Overwrite CFBundle
    overwriteMainCFBundle();

    // Overwrite executable info
    if(!appBundle.executablePath) {
        return @"App's executable path not found. Please try force re-signing or reinstalling this app.";
    }

    NSMutableArray<NSString *> *objcArgv = NSProcessInfo.processInfo.arguments.mutableCopy;
    objcArgv[0] = appBundle.executablePath;
    [NSProcessInfo.processInfo performSelector:@selector(setArguments:) withObject:objcArgv];
    NSProcessInfo.processInfo.processName = appBundle.infoDictionary[@"CFBundleExecutable"];
    *_CFGetProgname() = NSProcessInfo.processInfo.processName.UTF8String;
    Class swiftNSProcessInfo = NSClassFromString(@"_NSSwiftProcessInfo");
    if(swiftNSProcessInfo) {
        // Swizzle the arguments method to return the ObjC arguments
        SEL selector = @selector(arguments);
        method_setImplementation(class_getInstanceMethod(swiftNSProcessInfo, selector), class_getMethodImplementation(NSProcessInfo.class, selector));
    }
    
    NSTimeInterval servicesStart = detailedTiming ? NSProcessInfo.processInfo.systemUptime : 0;
    LCGlobalRebindBeginBatch();
    // hook NSUserDefault before running libraries' initializers
    LCLaunchLog(@"Launch", @"begin build=%@ iOS=%@ liveProcess=%d shared=%d sideStore=%d hideLC=%d tweakLoaderDisabled=%d", lcMainBundle.infoDictionary[@"LCVersionInfo"], NSProcessInfo.processInfo.operatingSystemVersionString, isLiveProcess, isSharedBundle, isSideStore, [guestAppInfo[@"hideLiveContainer"] ?: @YES boolValue], [guestAppInfo[@"dontLoadTweakLoader"] ?: @YES boolValue]);
    NUDGuestHooksInit();
    LCDocumentPickerHooksInit();
    LCReturnToLibraryHooksInit();
    LCGuestURLRouterInit();
    LCBackgroundTasksGuestHooksInit();
    LCOrientationLockHooksInit();
    // LiveProcess content is hosted inside a window owned by LC.
    if (!isLiveProcess && [guestAppInfo[@"LCPreferMinimalWindowControls"] ?: @YES boolValue]) {
        LCWindowingControlHooksInit();
    }
    LCFullscreenBackGestureHooksInit();
    NSTimeInterval locationStart = timingEnabled ? NSProcessInfo.processInfo.systemUptime : 0;
    LCLocationGateHooksInit();
    NSTimeInterval locationEnd = timingEnabled ? NSProcessInfo.processInfo.systemUptime : 0;
    NSTimeInterval keychainDuration = 0;
    if ([guestAppInfo[@"helperProcessesSupport"] boolValue]) {
        NSExtensionGuestHooksInit(appBundle.bundleURL, [NSURL fileURLWithPath:newHomePath isDirectory:YES]);
    }
    if(!isSideStore) {
        NSString *owner = isSharedBundle ? appGroupFolder.path : [docPath stringByDeletingLastPathComponent];
        NSURL *store = [LCSharedUtils managedKeychainURLForApp:selectedApp container:dataUUID owner:owner];
        NSString *alias = newHomePath.lastPathComponent;
        // Two external bookmarks can have the same folder name and legacy access group.
        if (bookmarkURL && ![[NSUUID alloc] initWithUUIDString:alias]) alias = nil;
        NSTimeInterval keychainStart = timingEnabled ? NSProcessInfo.processInfo.systemUptime : 0;
        if (!LCManagedKeychainHooksInit(bundlePath, newHomePath, store, alias)) {
            LCGlobalRebindCommitBatch();
            return @"Unable to install LC keychain hooks.";
        }
        if (timingEnabled) keychainDuration = NSProcessInfo.processInfo.systemUptime - keychainStart;
        NSFMGuestHooksInit(isLiveProcess ? @(getenv("LP_HOME_PATH")) : docPath.stringByDeletingLastPathComponent, newHomePath);
        {
            NSURL *externalICloudURL = nil;
            BOOL isExternalICloud = NO;
            NSString *mode = @"global";
            if (isLiveProcess) {
                const char *envICloudRoot = getenv("LC_ICLOUD_ROOT_PATH");
                if (envICloudRoot && envICloudRoot[0] != '\0') {
                    externalICloudURL = [NSURL fileURLWithPath:@(envICloudRoot) isDirectory:YES];
                    isExternalICloud = YES;
                }
                const char *envLogRoot = getenv("LC_ICLOUD_LOG_ROOT_PATH");
                if (envLogRoot && envLogRoot[0] != '\0') {
                    [LCDebugLog configureICloudSyncRootURL:[NSURL fileURLWithPath:@(envLogRoot) isDirectory:YES]];
                }
            } else {
                mode = [guestContainerInfo[@"iCloudStorageMode"] isKindOfClass:NSString.class]
                    ? guestContainerInfo[@"iCloudStorageMode"]
                    : @"global";
                BOOL isolated = [guestContainerInfo[@"isolateAppGroup"] boolValue];
                NSData *iCloudBookmark = nil;
                if ([mode isEqualToString:@"custom"]) {
                    if (dataUUID.length > 0) {
                        iCloudBookmark = [lcUserDefaults dataForKey:[@"LCICloudContainerBookmark." stringByAppendingString:dataUUID]];
                    }
                } else if (![mode isEqualToString:@"local"] && !isolated) {
                    iCloudBookmark = [lcUserDefaults dataForKey:@"LCICloudStorageBookmark"];
                }
                if ([iCloudBookmark isKindOfClass:NSData.class] && iCloudBookmark.length > 0) {
                    BOOL stale = NO;
                    NSError *bmError = nil;
                    NSURL *resolved = [NSURL URLByResolvingBookmarkData:iCloudBookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:&bmError];
                    if (resolved && [resolved startAccessingSecurityScopedResource]) {
                        externalICloudURL = resolved;
                        isExternalICloud = YES;
                    } else {
                        LCDebugLog(@"iCloud", @"failed to resolve iCloud bookmark (mode=%@): %@", mode, bmError.localizedDescription ?: @"access denied");
                    }
                }
                NSURL *logICloudURL = nil;
                if (isExternalICloud && ![mode isEqualToString:@"custom"]) {
                    logICloudURL = externalICloudURL;
                } else {
                    NSData *globalBookmark = [lcUserDefaults dataForKey:@"LCICloudStorageBookmark"];
                    if ([globalBookmark isKindOfClass:NSData.class] && globalBookmark.length > 0) {
                        BOOL stale = NO;
                        NSURL *resolved = [NSURL URLByResolvingBookmarkData:globalBookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
                        if (resolved && [resolved startAccessingSecurityScopedResource]) {
                            static NSURL *retainedLogICloudURL = nil;
                            retainedLogICloudURL = resolved;
                            logICloudURL = resolved;
                        }
                    }
                }
                [LCDebugLog configureICloudSyncRootURL:logICloudURL];
            }
            LCICloudStorageHooksInit(lcGuestAppId, guestAppInfo, newHomePath, dataUUID, externalICloudURL, isExternalICloud);
        }
        LCPluginPathRedirectInit(bundlePath);
        initDead10ccFix();
    }
    if(isLiveProcess) {
        NSURLSCGuestHooksInit();
    }
    // ignore setting handler from guest app
    LCGlobalRebindAdd((void *)NSSetUncaughtExceptionHandler, (void *)hook_do_nothing, NULL);
    
    BOOL hookDlopen = !isSideStore && !isSharedBundle && LCSharedUtils.certificatePassword && isLiveProcess;
    BOOL hideLiveContainer = !isSideStore && [guestAppInfo[@"hideLiveContainer"] ?: @YES boolValue];
    EnvironmentGuestHooksInit(hideLiveContainer);
    DyldHooksInit(hideLiveContainer, hookDlopen, [guestAppInfo[@"spoofSDKVersion"] unsignedIntValue]);
    if (hideLiveContainer) {
        LCStealthHideInit();
    }
    LCGlobalRebindCommitBatch();
    
    if(!isSideStore && [guestContainerInfo[@"spoofIdentifierForVendor"] boolValue]) {
        NSString* idForVendorStr = guestContainerInfo[@"spoofedIdentifierForVendor"];
        if([idForVendorStr isKindOfClass:NSString.class]) {
            NSUUID* idForVendorUUID = [[NSUUID alloc] initWithUUIDString:idForVendorStr];
            if(idForVendorUUID) {
                IDFVHookInit(idForVendorUUID);
            }
        }
    }
    
    BOOL spoofFingerprint = [guestContainerInfo[@"deviceSpoofingEnabled"] boolValue];
    BOOL spoofModel = guestContainerInfo[@"deviceSpoofModelEnabled"]
        ? [guestContainerInfo[@"deviceSpoofModelEnabled"] boolValue]
        : spoofFingerprint;
    if(!isSideStore && (spoofFingerprint || spoofModel)) {
        LCDeviceSpoofingBeginConfiguration();
        LCSetDeviceSpoofingEnabled(NO);
    // Keep runtime fingerprint values isolated per LC container. This avoids
    // two separately installed guests sharing the same boot-session identity
    // while leaving hardware/model compatibility values untouched.
    if (dataUUID.length > 0) {
        LCSetSpoofedInstallationID(dataUUID);
    }
        LCSetModelSpoofingEnabled(spoofModel);
        LCSetFingerprintSpoofingEnabled(spoofFingerprint);
        if (spoofModel) {
            NSString *profileName = [guestContainerInfo[@"deviceSpoofProfile"] isKindOfClass:NSString.class]
                ? guestContainerInfo[@"deviceSpoofProfile"]
                : @"iPhone 16 Pro";
            LCSetDeviceProfile(profileName.length > 0 ? profileName : @"iPhone 16 Pro");
            NSString *deviceName = guestContainerInfo[@"deviceSpoofDeviceName"];
            if ([deviceName isKindOfClass:NSString.class] && deviceName.length > 0) {
                LCSetSpoofedDeviceName(deviceName);
            }
        }
        if ([guestContainerInfo[@"spoofIdentifierForVendor"] boolValue]) {
            NSString *idfv = guestContainerInfo[@"spoofedIdentifierForVendor"];
            if ([idfv isKindOfClass:NSString.class] && idfv.length > 0) {
                LCSetSpoofedVendorID(idfv);
            }
        }
        if (spoofFingerprint) {
            NSString *idfa = guestContainerInfo[@"deviceSpoofIDFA"];
            if ([idfa isKindOfClass:NSString.class] && idfa.length > 0) {
                LCSetSpoofedAdvertisingID(idfa);
            } else {
                LCSetSpoofedAdvertisingID(LCGenerateRandomUUID());
            }
            BOOL spoofExtras = guestContainerInfo[@"deviceSpoofFingerprintExtras"] ? [guestContainerInfo[@"deviceSpoofFingerprintExtras"] boolValue] : YES;
            if (spoofExtras) {
                LCRandomizeBattery();
                LCRandomizeBrightness();
                LCRandomizeUptime();
                LCSetProximitySpoofingEnabled(YES);
                LCSetOrientationSpoofingEnabled(YES);
                LCSetGyroscopeSpoofingEnabled(YES);
                LCSetCanvasFingerprintProtectionEnabled(YES);
                LCSetUserAgentSpoofingEnabled(YES);
                LCUpdateUserAgentForProfile();
            }
        }
        LCDeviceSpoofingEndConfiguration();
        LCSetDeviceSpoofingEnabled(YES);
        DeviceSpoofingGuestHooksInit();
    }
    
    bool is32bit = [guestAppInfo[@"is32bit"] boolValue];
    if(is32bit) {
        [lcUserDefaults removeObjectForKey:@"LC32BitTranslationLayerLogFile"];
        if (!isJitEnabled) {
            return @"JIT is required to run 32-bit apps.";
        }
        
        NSString *selected32BitLayer = guestAppInfo[@"selected32BitEmulator"] ?: [lcSharedDefaults stringForKey:@"LCSelected32BitEmulator"];
        if(selected32BitLayer.length == 0) {
            appError = @"No 32-bit emulator selected";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        NSBundle *selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", docPath, selected32BitLayer]];
        if(!selected32bitLayerBundle) {
            selected32bitLayerBundle = [NSBundle bundleWithPath:[NSString stringWithFormat:@"%@/Applications/%@", appGroupFolder.path, selected32BitLayer]];
        }
        if(!selected32bitLayerBundle) {
            appError = @"The specified 32-bit emulator app is not found";
            NSLog(@"[LCBootstrap] %@", appError);
            *path = oldPath;
            return appError;
        }
        // maybe need to save selected32bitLayerBundle to static variable?
        appExecPath = strdup(selected32bitLayerBundle.executablePath.UTF8String);
        overwriteExecPath(appExecPath);
    }
    if(![guestAppInfo[@"dontInjectTweakLoader"] ?: @YES boolValue]) {
        tweakLoaderLoaded = true;
    }
    
    Class threadClass = NSThread.class;
    IMP threadInitializer = class_getMethodImplementation(object_getClass(threadClass), @selector(initialize));

    // Preload executable to bypass RT_NOLOAD
    LCSetGuestExecutablePath(appExecPath);
    appMainImageIndex = LCActualDyldImageCount();
    // Persist each boundary so a constructor hang still leaves a useful last stage.
    NSString *launchDiagnosticPath = [bundlePath stringByAppendingPathComponent:@"LCPluginLaunch.plist"];
    NSMutableDictionary *launchDiagnostic = [@{
        @"date": NSDate.date,
        @"stage": @"loadingImages"
    } mutableCopy];
    void (^recordLaunchStage)(NSString *, BOOL) = ^(NSString *stage, BOOL failed) {
        launchDiagnostic[@"stage"] = stage;
        if (![launchDiagnostic writeBinToFile:launchDiagnosticPath atomically:YES]) {
            NSLog(@"[LCBootstrap] Could not save plugin launch diagnostics");
        }
        if (failed) {
            [LCDebugLog flushLaunchLogs];
            LCDebugLog(@"Launch", @"stage=%@ error=%@", stage, launchDiagnostic[@"error"] ?: @"none");
        } else {
            LCLaunchLog(@"Launch", @"stage=%@ error=none", stage);
        }
    };
    recordLaunchStage(@"loadingImages", NO);
    __block void *appHandle = 0;
    void (^dlopenBlock)(void) = ^{
        appHandle = dlopen_nolock(appExecPath, RTLD_LAZY|RTLD_GLOBAL|RTLD_FIRST);
    };
    
    double loadCPUStart = detailedTiming ? LCLaunchThreadCPUMs() : 0;
    NSTimeInterval loadStart = timingEnabled ? NSProcessInfo.processInfo.systemUptime : 0;
    BOOL is27up = false;
    if(@available(iOS 27, *)) { is27up = true; }
    if(is27up && [guestAppInfo[@"segCountMismatch"] boolValue]) {
        bypass_linkedit_checks(dlopenBlock);
    } else {
        dlopenBlock();
    }

    appExecutableHandle = appHandle;
    const char *dlerr = dlerror();
    
    if (!appHandle || (uint64_t)appHandle > 0xf00000000000) {
        if (dlerr) {
            appError = @(dlerr);
        } else {
            appError = @"dlopen: an unknown error occurred";
        }
        launchDiagnostic[@"error"] = appError;
        recordLaunchStage(@"loadFailed", YES);
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }
    NSTimeInterval loadEnd = timingEnabled ? NSProcessInfo.processInfo.systemUptime : 0;
    double loadThreadCPU = detailedTiming ? LCLaunchThreadCPUMs() - loadCPUStart : 0;
    recordLaunchStage(@"imagesLoaded", NO);
    
    if([guestAppInfo[@"dontInjectTweakLoader"] ?: @YES boolValue] && ![guestAppInfo[@"dontLoadTweakLoader"] ?: @YES boolValue]) {
        tweakLoaderLoaded = true;
        if(hideLiveContainer) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
        } else {
            dlopen("@loader_path/../TweakLoader.dylib", RTLD_LAZY|RTLD_GLOBAL);
        }
    }
    
    if(isSideStore) {
        tweakLoaderLoaded = true;
        dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/TweakLoader.dylib"].UTF8String, RTLD_LAZY|RTLD_GLOBAL);
    }
    
    if(sideStoreExist) {
        if (!isLiveProcess && (isSideStore || ![guestAppInfo[@"dontInjectTweakLoader"] ?: @YES boolValue])) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        } else if (isLiveProcess && isSideStore) {
            dlopen([lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreSupport.framework/SideStoreSupport"].UTF8String, RTLD_LAZY);
        }
    }
    
    // Fix dynamic properties of some apps
    [NSUserDefaults performSelector:@selector(initialize)];

    BOOL threadInitializerChanged = class_getMethodImplementation(object_getClass(threadClass), @selector(initialize)) != threadInitializer;
    BOOL replayThreadInitialization = [guestAppInfo[@"replayThreadInitialization"] boolValue] && threadInitializerChanged;
    LCLaunchLog(@"ThreadInitialization", @"implementationChanged=%d replayRequested=%d", threadInitializerChanged, replayThreadInitialization);
    NSString *threadDiagnosticPath = [bundlePath stringByAppendingPathComponent:@"LCThreadInitialization.plist"];
    NSMutableDictionary *threadDiagnostic = [@{
        @"date": NSDate.date,
        @"implementationChanged": @(threadInitializerChanged),
        @"replayRequested": @(replayThreadInitialization),
        @"replayCompleted": @NO
    } mutableCopy];
    if (![threadDiagnostic writeBinToFile:threadDiagnosticPath atomically:YES]) {
        NSLog(@"[LCBootstrap] Could not save thread initialization diagnostics");
    }

    // A changed implementation is only a diagnostic; replay requires the app's opt-in.
    if (replayThreadInitialization) {
        [threadClass performSelector:@selector(initialize)];
        threadDiagnostic[@"replayCompleted"] = @YES;
        LCLaunchLog(@"ThreadInitialization", @"replayCompleted=1");
        if (![threadDiagnostic writeBinToFile:threadDiagnosticPath atomically:YES]) {
            NSLog(@"[LCBootstrap] Could not save thread initialization replay result");
        }
    }

    NSTimeInterval bundleStart = detailedTiming ? NSProcessInfo.processInfo.systemUptime : 0;
    // Attempt to load the bundle. 32-bit bundle will always fail because of 32-bit main executable, so ignore it
    if (!is32bit && ![appBundle loadAndReturnError:&error]) {
        appError = error.localizedDescription;
        launchDiagnostic[@"error"] = appError;
        recordLaunchStage(@"bundleFailed", YES);
        NSLog(@"[LCBootstrap] loading bundle failed: %@", error);
        *path = oldPath;
        return appError;
    }
    NSTimeInterval bundleEnd = detailedTiming ? NSProcessInfo.processInfo.systemUptime : 0;
    NSLog(@"[LCBootstrap] loaded bundle");

    // Find main()
    appMain = getAppEntryPoint(appHandle);
    if (!appMain) {
        appError = @"Could not find the main entry point";
        launchDiagnostic[@"error"] = appError;
        recordLaunchStage(@"entryPointMissing", YES);
        NSLog(@"[LCBootstrap] %@", appError);
        *path = oldPath;
        return appError;
    }

    if (hideLiveContainer) {
        LCPatchGuestMachOHeaderInMemory();
    }

    // Go!
    NSLog(@"[LCBootstrap] jumping to main %p", appMain);
    recordLaunchStage(@"enteringMain", NO);
    LCGuestLaunchMetrics *metrics = nil;
    if (timingEnabled) {
        NSTimeInterval beforeMain = NSProcessInfo.processInfo.systemUptime;
        metrics = [[LCGuestLaunchMetrics alloc] initWithApp:selectedApp mainStart:beforeMain detailed:detailedTiming];
        LCLaunchLog(@"LaunchTiming", @"app=%@ bootstrapMs=%.1f preMainMs=%.1f locationMs=%.1f keychainMs=%.1f loadImagesMs=%.1f",
                   selectedApp, bootstrapStart * 1000, (beforeMain - bootstrapStart) * 1000,
                   (locationEnd - locationStart) * 1000, keychainDuration * 1000, (loadEnd - loadStart) * 1000);
        if (detailedTiming) {
            // Adjacent, non-overlapping intervals. Together with loadImagesMs these sum to preMainMs.
            LCLaunchLog(@"LaunchBreakdown", @"app=%@ bootstrapMs=%.1f requestMs=%.1f appInfoMs=%.1f environmentMs=%.1f servicesMs=%.1f afterImagesMs=%.1f bundleMs=%.1f entryMs=%.1f loadThreadCpuMs=%.1f",
                        selectedApp, bootstrapStart * 1000, (infoStart - bootstrapStart) * 1000,
                        (infoEnd - infoStart) * 1000, (servicesStart - infoEnd) * 1000, (loadStart - servicesStart) * 1000,
                        (bundleStart - loadEnd) * 1000, (bundleEnd - bundleStart) * 1000, (beforeMain - bundleEnd) * 1000,
                        loadThreadCPU);
        }
    }
    int ret;
    if(!is32bit) {
        argv[0] = (char *)appExecPath;
        ret = appMain(argc, argv, environ);
    } else {
        char *argv32[] = {(char*)appExecPath, (char*)*path, NULL};
        ret = appMain(sizeof(argv32)/sizeof(*argv32) - 1, argv32, environ);
    }
    [metrics invalidate];
    recordLaunchStage(@"mainReturned", YES);
    return [NSString stringWithFormat:@"App returned from its main function with code %d.", ret];
}

static void exceptionHandler(NSException *exception) {
    NSString *error = [NSString stringWithFormat:@"%@\nCall stack: %@", exception.reason, exception.callStackSymbols];
    if(isLiveProcess) {
        NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
        [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: error}]];
    } else {
        [lcUserDefaults setObject:error forKey:@"error"];
    }
}

int LiveContainerMain(int argc, char *argv[]) {
    NSTimeInterval bootstrapStart = NSProcessInfo.processInfo.systemUptime;
    lcMainBundle = [NSBundle mainBundle];
    lcUserDefaults = NSUserDefaults.standardUserDefaults;
    
    lcSharedDefaults = [[NSUserDefaults alloc] initWithSuiteName: [LCSharedUtils appGroupID]];
    lcAppUrlScheme = NSBundle.mainBundle.infoDictionary[@"CFBundleURLTypes"][0][@"CFBundleURLSchemes"][0];
    lcAppGroupPath = LCSharedUtils.appGroupPath.path;
    isLiveProcess = [lcAppUrlScheme isEqualToString:@"liveprocess"];
    setenv("LC_HOME_PATH", getenv("HOME"), 0);

    NSString *selectedApp = [lcUserDefaults stringForKey:@"selected"];
    NSString *selectedContainer = [lcUserDefaults stringForKey:@"selectedContainer"];
    NSString *launchUrl = nil;
    do {
        if(selectedApp) {
            launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
            break;
        }
        // check launch task in shared defaults
        NSString* scheemFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionScheme"];
        if(![scheemFromLaunchExtension isEqualToString:lcAppUrlScheme]) break;
        NSString* selectedAppFromLaunchExtension = [lcSharedDefaults stringForKey:@"LCLaunchExtensionBundleID"];
        if(!selectedAppFromLaunchExtension) break;
        NSDate* launchDate = [lcSharedDefaults objectForKey:@"LCLaunchExtensionLaunchDate"];
        NSTimeInterval secondsSinceDate = [launchDate timeIntervalSinceNow];
        if (secondsSinceDate >= 0 || secondsSinceDate < -3.0) break;
        
        selectedApp = selectedAppFromLaunchExtension;
        selectedContainer = [lcSharedDefaults stringForKey:@"LCLaunchExtensionContainerName"];
        launchUrl = [lcSharedDefaults stringForKey:@"LCLaunchExtensionLaunchURL"];
        
        [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionBundleID"];
        if (selectedContainer) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionContainerName"];
        if (launchUrl) [lcSharedDefaults removeObjectForKey:@"LCLaunchExtensionLaunchURL"];
    } while (0);
    
    NSString* lastLaunchDataUUID;
    if(!isLiveProcess) {
        lastLaunchDataUUID = [lcUserDefaults objectForKey:@"lastLaunchDataUUID"];
    } else {
        lastLaunchDataUUID = selectedContainer;
    }
    
    // we put all files in app group after fixing 0xdead10cc. This call is here in case user upgraded lc with app's data in private Library/SharedDocuments
    [LCSharedUtils moveSharedAppFolderBack];
    
    if(lastLaunchDataUUID) {
        NSString* lastLaunchType = [lcUserDefaults objectForKey:@"lastLaunchType"];
        NSString* preferencesTo;
        if([lastLaunchType isEqualToString:@"Shared"]) {
            preferencesTo = [LCSharedUtils.appGroupPath.path stringByAppendingPathComponent:[NSString stringWithFormat:@"LiveContainer/Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        } else {
            NSString *docPath = [NSString stringWithFormat:@"%s/Documents", getenv("LC_HOME_PATH")];
            preferencesTo = [docPath stringByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/Library/Preferences", lastLaunchDataUUID]];
        }
        // recover preferences
        // this is not needed anymore, it's here for backward competability
        [LCSharedUtils dumpPreferenceToPath:preferencesTo dataUUID:lastLaunchDataUUID];
        if(!isLiveProcess) {
            [lcUserDefaults removeObjectForKey:@"lastLaunchDataUUID"];
            [lcUserDefaults removeObjectForKey:@"lastLaunchType"];
        }
    }
    // in case some weird apps remove the tmp folder
    LCEnsureLaunchDirectory(@(getenv("TMPDIR")));
    
    if([selectedApp isEqualToString:@"ui"]) {
        selectedApp = nil;
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
    }
    
    if(isLiveProcess) {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"../../Frameworks/SideStoreApp.framework"]];
    } else {
        sideStoreExist = [NSFileManager.defaultManager fileExistsAtPath:[lcMainBundle.bundlePath stringByAppendingPathComponent:@"Frameworks/SideStoreApp.framework"]];
    }

    if([lcUserDefaults boolForKey:@"LCOpenSideStore"] || [selectedApp isEqualToString:@"builtinSideStore"]) {
        if(sideStoreExist) {
            isSideStore = true;
        } else {
            [lcUserDefaults setBool:NO forKey:@"LCOpenSideStore"];
        }
    }
    
    LCGuestLaunchTarget *launchTarget = nil;
    if (selectedApp && !isSideStore && !selectedContainer) {
        if (isLiveProcess) {
            selectedContainer = [LCSharedUtils findDefaultContainerWithBundleId:selectedApp];
        } else {
            launchTarget = [LCSharedUtils guestLaunchTargetForBundleId:selectedApp container:nil];
            selectedContainer = launchTarget.info[@"LCDataUUID"];
        }
    }
    NSString* runningLC = [LCSharedUtils getContainerUsingLCSchemeWithFolderName:selectedContainer];
    // if another instance is running, we just switch to that one, these should be called after uiapplication initialized
    // however if the running lc is liveprocess and current lc is livecontainer1 we just continue
    if(selectedApp && runningLC) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        
        if([runningLC hasSuffix:@"liveprocess"]) {
            runningLC = runningLC.stringByDeletingPathExtension;
        }
        
        NSString* selectedAppBackUp = selectedApp;
        selectedApp = nil;
        dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC));
        dispatch_after(delay, dispatch_get_main_queue(), ^{
            // Base64 encode the data
            NSString* urlStr;
            if(selectedContainer) {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@&container-folder-name=%@", runningLC, selectedAppBackUp, selectedContainer];
            } else {
                urlStr = [NSString stringWithFormat:@"%@://livecontainer-launch?bundle-name=%@", runningLC, selectedAppBackUp];
            }
            
            NSURL* url = [NSURL URLWithString:urlStr];
            if([LCSharedUtils canOpenLCScheme:runningLC] || [[NSClassFromString(@"UIApplication") sharedApplication] canOpenURL:url]){
                [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];
                
                NSString *launchUrl = [lcUserDefaults stringForKey:@"launchAppUrlScheme"];
                // also pass url scheme to another lc
                if(launchUrl) {
                    [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];

                    // Base64 encode the data
                    NSData *data = [launchUrl dataUsingEncoding:NSUTF8StringEncoding];
                    NSString *encodedUrl = [data base64EncodedStringWithOptions:0];
                    
                    NSString* finalUrl = [NSString stringWithFormat:@"%@://open-url?url=%@", runningLC, encodedUrl];
                    NSURL* url = [NSURL URLWithString: finalUrl];
                    
                    [[NSClassFromString(@"UIApplication") sharedApplication] openURL:url options:@{} completionHandler:nil];

                }
            }
        });

    }
    NSSetUncaughtExceptionHandler(&exceptionHandler);
    if (selectedApp || isSideStore) {
        [lcUserDefaults removeObjectForKey:@"selected"];
        [lcUserDefaults removeObjectForKey:@"selectedContainer"];
        if(launchUrl) {
            lcLaunchURL = launchUrl;
            [lcUserDefaults removeObjectForKey:@"launchAppUrlScheme"];
        }
        NSString *appError = invokeAppMain(selectedApp, selectedContainer, launchTarget, argc, argv, bootstrapStart);
        if (appError) {
            [LCDebugLog flushLaunchLogs];
            if(isLiveProcess) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    NSExtensionContext *context = [NSClassFromString(@"LiveProcessHandler") extensionContext];
                    [context cancelRequestWithError:[NSError errorWithDomain:@"LiveProcess" code:1 userInfo:@{NSLocalizedDescriptionKey: appError}]];
                    exit(1);
                });
                // spin and wait for iOS to terminate
                CFRunLoopRun();
            } else {
                [lcUserDefaults setObject:appError forKey:@"error"];
                // potentially unrecovable state, exit now
                return 1;
            }
        }
    }
    
    if(isLiveProcess) {
        NSLog(@"LiveProcess should not launch lcui!");
        return 0;
    }
    
    NSURL *libraryURL = [NSFileManager.defaultManager URLsForDirectory:NSLibraryDirectory inDomains:NSUserDomainMask].firstObject;
    if (libraryURL) LCRestoreHostCookies(libraryURL.path);

    void *LiveContainerSwiftUIHandle = dlopen("@executable_path/Frameworks/LiveContainerSwiftUI.framework/LiveContainerSwiftUI", RTLD_LAZY);
    NSCAssert(LiveContainerSwiftUIHandle, @"%s", dlerror());
    
    if(sideStoreExist) {
        void* sideStoreHandle = dlopen("@executable_path/Frameworks/SideStoreSupport.framework/SideStoreSupport", RTLD_LAZY);
    }

    BOOL loadTweakToItself = [lcUserDefaults boolForKey:@"LCLoadTweaksToSelfv2"];
    // LCAddOnsEnabled is true by default
    NSNumber* addOnsEnabledObj = [lcUserDefaults objectForKey:@"LCAddOnsEnabled"];
    BOOL addOnsEnabled = (!addOnsEnabledObj || [addOnsEnabledObj boolValue]);
    if (loadTweakToItself || addOnsEnabled) {
        NSString *docPath = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject.path;
        NSString *tweakFolder = [docPath stringByAppendingPathComponent:@"Tweaks"];
        
        NSString* addOnFolder = [tweakFolder stringByAppendingPathComponent:@"UIAddOns"];
        
        BOOL loadTweakLoader = true;

        if(addOnsEnabled) {
            NSArray<NSString *> *contents = [NSFileManager.defaultManager contentsOfDirectoryAtPath:addOnFolder error:nil];
            if(contents && contents.count > 0) {
                guestAppInfo = @{@"LCTweakFolder": @"UIAddOns"};
            } else if (!loadTweakToItself) {
                loadTweakLoader = false;
            }
        }
        
        if (loadTweakLoader) {
            setenv("LC_TWEAKS_FOLDER_ROOT", tweakFolder.UTF8String, 1);
#if TARGET_OS_MACCATALYST || TARGET_OS_SIMULATOR
            extern void DyldHookLoadableIntoProcess(void);
            DyldHookLoadableIntoProcess();
#endif
            dlopen("@executable_path/Frameworks/TweakLoader.dylib", RTLD_LAZY);
        }
        
        if (addOnsEnabled) {
            NSNumber* sourceManagerEnabled = [lcUserDefaults objectForKey:@"LCAddOnEnabled.LCSourceManagerAddOn"];
            if(!sourceManagerEnabled || [sourceManagerEnabled boolValue]) dlopen("@executable_path/Frameworks/LCSourceManagerAddOn.dylib", RTLD_LAZY);
        }
    }

    int (*LiveContainerSwiftUIMain)(void) = dlsym(LiveContainerSwiftUIHandle, "main");
    return LiveContainerSwiftUIMain();

}
