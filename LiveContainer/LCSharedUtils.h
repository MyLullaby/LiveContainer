@import Foundation;

// Outcome of handling a return-to-library URL for this LiveContainer instance.
// The caller (LCTabView, which owns the UI) decides what to do with it: a
// restart is only required when a guest app currently occupies this process.
typedef NS_ENUM(NSInteger, LCReturnToLibraryResult) {
    // Not addressed to this instance; handle the URL normally.
    LCReturnToLibraryResultNotHandled = 0,
    // Already on the library interface: reveal the app list without restarting.
    LCReturnToLibraryResultShowAppList,
    // A guest app is running: relaunch this instance back to the app list.
    LCReturnToLibraryResultRestart,
};

// One launch request, one source for the app's path, settings and container.
@interface LCGuestLaunchTarget : NSObject
@property (nonatomic, readonly, nonnull) NSString *bundlePath;
@property (nonatomic, readonly, nonnull) NSDictionary<NSString *, id> *info;
@property (nonatomic, readonly, nullable) NSURL *sharedRoot;
@end

@interface LCSharedUtils : NSObject
+ (NSString*) teamIdentifier;
+ (NSString *)appGroupID;
+ (NSURL*) appGroupPath;
+ (nullable NSURL *)managedKeychainRootForOwner:(NSString *)ownerPath NS_SWIFT_NAME(managedKeychainRoot(owner:));
+ (nullable NSURL *)managedKeychainURLForApp:(NSString *)appFolder container:(NSString *)containerID owner:(NSString *)ownerPath
    NS_SWIFT_NAME(managedKeychainURL(app:container:owner:));
+ (NSString *)certificatePassword;
+ (BOOL)launchToGuestAppWithClassicMode:(NSUInteger)classicMode;
+ (BOOL)launchToGuestAppWithURL:(NSURL *)url;
+ (BOOL)isReturnToLibraryURL:(NSURL *)url NS_SWIFT_NAME(isReturnToLibraryURL(_:));
+ (LCReturnToLibraryResult)returnToLibrary;
+ (LCReturnToLibraryResult)handleReturnToLibraryURL:(NSURL *)url NS_SWIFT_NAME(handleReturnToLibraryURL(_:));
+ (BOOL)queueShareURL:(NSURL *)url forHost:(NSString *)scheme error:(NSError * _Nullable * _Nullable)error
    NS_SWIFT_NAME(queueShareURL(_:forHost:));
+ (void)cancelShareURL:(NSURL *)url forHost:(NSString *)scheme NS_SWIFT_NAME(cancelShareURL(_:forHost:));
+ (nullable NSURL *)pendingShareURL;
+ (nullable NSURL *)takePendingShareURL;
+ (nullable NSURL *)guestStopURLForContainer:(NSString *)folderName host:(NSString *)scheme
    NS_SWIFT_NAME(guestStopURL(container:host:));
+ (nullable NSDictionary<NSString *, NSString *> *)takeGuestStopRequest:(NSURL *)url NS_SWIFT_NAME(takeGuestStopRequest(_:));
+ (BOOL)handleGuestStopURL:(NSURL *)url;
+ (void)setWebPageUrlForNextLaunch:(NSString*)urlString;
+ (BOOL)isLCSchemeInUse:(NSString*)lc;
+ (BOOL)isCurrentGuestContainer:(NSString *)folderName;
+ (nullable NSString *)runningShareHostForContainer:(NSString *)folderName
    NS_SWIFT_NAME(runningShareHost(container:));
+ (NSString*)getContainerUsingLCSchemeWithFolderName:(NSString*)folderName;
+ (void)setContainerUsingByLC:(NSString*)lc folderName:(NSString*)folderName auditToken:(uint64_t)val57;
+ (void)moveSharedAppFolderBack;
+ (NSBundle*)findBundleWithBundleId:(NSString*)bundleId isSharedAppOut:(bool*)isSharedAppOut;
+ (void)dumpPreferenceToPath:(NSString*)plistLocationTo dataUUID:(NSString*)dataUUID;
+ (nullable LCGuestLaunchTarget *)guestLaunchTargetForBundleId:(nonnull NSString *)bundleId
                                                     container:(nullable NSString *)container
    NS_SWIFT_NAME(guestLaunchTarget(bundleID:container:));
+ (NSString*)findDefaultContainerWithBundleId:(NSString*)bundleId;
+ (NSInteger)lcSchemeIndex:(NSString *)scheme;
+ (BOOL)isValidLCScheme:(NSString *)scheme;
+ (BOOL)canOpenLCScheme:(NSString *)scheme;
+ (NSArray<NSString*>*)lcUnorderedUrlSchemes;
+ (NSArray<NSString*>*)lcUrlSchemes;
@end
