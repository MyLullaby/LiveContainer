//
//  Tweaks.h
//  LiveContainer
//
//  Created by s s on 2025/2/7.
//

void swizzle(Class class, SEL originalAction, SEL swizzledAction);
bool performHookDyldApi(const char* functionName, uint32_t adrpOffset, void** origFunction, void* hookFunction);

void NUDGuestHooksInit(void);
void LCBackgroundTasksGuestHooksInit(void);
void LCOrientationLockHooksInit(void);
void LCWindowingControlHooksInit(void);
void LCFullscreenBackGestureHooksInit(void);
void LCLocationGateHooksInit(void);
void LCDocumentPickerHooksInit(void);
void LCReturnToLibraryHooksInit(void);
void SecItemGuestHooksInit(void);
void EnvironmentGuestHooksInit(bool hideLiveContainer);
BOOL LCManagedKeychainHooksInit(NSString *bundlePath, NSString *containerPath, NSURL *store, NSString *legacyAlias);
BOOL LCManagedKeychainHooksInitForExtension(NSString *appBundlePath, NSString *extensionBundlePath, NSString *containerPath, NSURL *sharedStore, NSURL *legacyExtensionStore);
NSURL *LCManagedKeychainActiveDirectory(void);
void DyldHooksInit(bool hideLiveContainer, bool hookDlopen, uint32_t spoofSDKVersion);
void LCPatchGuestMachOHeaderInMemory(void);
void NSFMGuestHooksInit(NSString *hostHome, NSString *guestHome);
void LCICloudStorageHooksInit(NSString *guestBundleId, NSDictionary *guestAppInfo, NSString *guestHome, NSString *dataUUID, NSURL *externalRootURL, BOOL isExternalBacking);
void LCRestoreHostCookies(NSString *library);
void NSFMGuestExtensionHooksInit(NSString *parentContainerPath);
void NSURLSCGuestHooksInit(void);
void initDead10ccFix(void);
void IDFVHookInit(NSUUID* uuid);
void LCStealthRegisterInternalRanges(void);
void LCStealthHideInit(void);
bool LCStealthIsHiddenPath(const char *path);
bool LCStealthIsInternalAddress(const void *addr);
void NSExtensionGuestHooksInit(NSURL *appURL, NSURL *containerURL);
void GuestExtensionHooksInit(void);
void LCPluginPathRedirectInit(NSString *appBundlePath);

@interface NSBundle(LiveContainer)
- (instancetype)initWithPathForMainBundle:(NSString *)path;
@end


extern uint32_t appMainImageIndex;
extern const char *lcMainBundlePath;
extern void* (*orig_dlsym)(void * __handle, const char * __symbol);
extern uint32_t (*orig_dyld_image_count)(void);
extern const struct mach_header* (*orig_dyld_get_image_header)(uint32_t image_index);
extern const char* (*orig_dyld_get_image_name)(uint32_t image_index);
extern void* appExecutableHandle;
extern bool tweakLoaderLoaded;
void* getGuestAppHeader(void);
uint32_t LCActualDyldImageCount(void);
void LCSetGuestExecutablePath(const char *path);
void* getDSCAddr(void);
void* getCachedSymbol(NSString* symbolName, struct mach_header_64* header);
void saveCachedSymbol(NSString* symbolName, struct mach_header_64* header, uint64_t offset);
void* dlopen_nolock(const char *path, int mode);
void bypass_linkedit_checks(void (^block)(void));

static void hook_do_nothing(void) {}
