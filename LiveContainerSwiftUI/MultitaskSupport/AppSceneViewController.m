//
//  AppSceneView.m
//  LiveContainer
//
//  Created by s s on 2025/5/17.
//
#import "AppSceneViewController.h"
#import "DecoratedAppSceneViewController.h"
#import "LiveContainerSwiftUI-Swift.h"
#import "../../LiveContainerSwiftUI/Utilities/LCUtils.h"
#import "PiPManager.h"
#import "Localization.h"
#import "LCSharedUtils.h"
#import "utils.h"
#import "UIKitPrivate+MultitaskSupport.h"

@interface AppSceneViewController()
@property int resizeDebounceToken;
@property CFTimeInterval lastResizeRequestTime;
@property CGPoint normalizedOrigin;
@property bool isNativeWindow;
@property NSUUID* identifier;
@end

@interface AppSceneViewController()
@property(nonatomic) UIWindowScene *hostScene;
@property(nonatomic) NSString *sceneID;
@property(nonatomic) NSExtension* extension;
@property(nonatomic) bool isAppTerminationCleanUpCalled;
@property(nonatomic, readwrite) BOOL maintenanceStopRequested;
@property(nonatomic) NSURL *accessedICloudURL;
@property(nonatomic) NSURL *accessedLogICloudURL;
@end

@implementation AppSceneViewController

static NSMapTable<NSString *, AppSceneViewController *> *LCAppSceneControllers;

- (instancetype)initWithBundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID launchURL:(NSString*)launchURL delegate:(id<AppSceneViewControllerDelegate>)delegate {
    self = [super initWithNibName:nil bundle:nil];
    self.delegate = delegate;
    self.dataUUID = dataUUID;
    self.bundleId = bundleId;
    self.scaleRatio = 1.0;
    self.isAppTerminationCleanUpCalled = false;
    self.isNativeWindow = [NSUserDefaults.lcSharedDefaults integerForKey:@"LCMultitaskMode" ] == 1;
    
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UIKitFixesInit();
    });
    
    // init extension
    NSError* error = nil;
    _extension = [NSExtension extensionWithIdentifier:LCUtils.liveProcessBundleIdentifier error:&error];
    if(error) {
        // Both window hosts need a controller to display the initialization error.
        [delegate appSceneVC:self didInitializeWithError:error];
        return self;
    }
    _extension.preferredLanguages = @[];
    if (!LCAppSceneControllers) LCAppSceneControllers = [NSMapTable strongToWeakObjectsMapTable];
    [LCAppSceneControllers setObject:self forKey:dataUUID];
    
    NSExtensionItem *item = [NSExtensionItem new];
    NSMutableArray* bookmarks = [NSMutableArray array];
    NSMutableDictionary *userInfo = @{
        @"hostUrlScheme": NSUserDefaults.lcAppUrlScheme,
        @"selected": _bundleId,
        @"selectedContainer": _dataUUID,
        @"bookmarks": bookmarks,
        @"lcHomePath": NSHomeDirectory(),
    }.mutableCopy;
    
    if (launchURL) userInfo[@"launchAppUrlScheme"] = launchURL;

    NSURL *docURL = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    bool isSharedApp = false;
    NSBundle *bundle = [LCSharedUtils findBundleWithBundleId:bundleId isSharedAppOut:&isSharedApp];
    NSDictionary *appInfo = [NSDictionary dictionaryWithContentsOfURL:[bundle.bundleURL URLByAppendingPathComponent:@"LCAppInfo.plist"]];
    if (!isSharedApp) {
        NSURL *store = [LCSharedUtils managedKeychainURLForApp:bundleId container:dataUUID owner:NSHomeDirectory()];
        NSData *bookmark = [NSFileManager.defaultManager createDirectoryAtURL:store withIntermediateDirectories:YES attributes:nil error:&error] ?
            [store bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:nil relativeToURL:nil error:&error] : nil;
        if (!bookmark) {
            [delegate appSceneVC:self didInitializeWithError:error ?: [NSError errorWithDomain:@"LiveProcess" code:3
                userInfo:@{NSLocalizedDescriptionKey: @"Unable to share the managed keychain directory"}]];
            return self;
        }
        [bookmarks addObject:bookmark];
    }
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"LCSharePrivateDataWithLiveProcess"]) {
        NSData* bookmarkData = [docURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
        [bookmarks addObject:bookmarkData];
    } else {
        // when mutlitask with private app, we can restrict its sandbox to only its own container
        if (!isSharedApp) {
            NSURL *dataURL = [docURL URLByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@", dataUUID]];
            NSURL *tweaksURL = [docURL URLByAppendingPathComponent:@"Tweaks"];
            [bookmarks addObject:[bundle.bundleURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0]];
            NSData* containerBookmark = [dataURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
            if(containerBookmark) {
                [bookmarks addObject:containerBookmark];
            }
            [bookmarks addObject:[tweaksURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0]];
        }
    }

    // Resolve optional simulated iCloud external folder bookmark and pass a transferable bookmark to LiveProcess.
    if (dataUUID.length > 0) {
        NSURL *containerInfoURL = nil;
        NSURL *accessedExternalContainerURL = nil;
        NSArray<NSDictionary *> *containers = [appInfo[@"LCContainers"] isKindOfClass:NSArray.class] ? appInfo[@"LCContainers"] : nil;
        for (NSDictionary *container in containers) {
            if (![container isKindOfClass:NSDictionary.class]) continue;
            if (![container[@"folderName"] isEqualToString:dataUUID]) continue;
            NSData *bmData = container[@"bookmarkData"];
            if ([bmData isKindOfClass:NSData.class] && bmData.length > 0) {
                BOOL stale = NO;
                NSURL *resolved = [NSURL URLByResolvingBookmarkData:bmData options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
                if (resolved && [resolved startAccessingSecurityScopedResource]) {
                    accessedExternalContainerURL = resolved;
                    containerInfoURL = [resolved URLByAppendingPathComponent:@"LCContainerInfo.plist"];
                }
            }
            break;
        }
        if (!containerInfoURL) {
            if (isSharedApp) {
                NSURL *groupURL = [LCSharedUtils appGroupPath];
                if (groupURL) {
                    containerInfoURL = [groupURL URLByAppendingPathComponent:[NSString stringWithFormat:@"LiveContainer/Data/Application/%@/LCContainerInfo.plist", dataUUID]];
                }
            } else {
                containerInfoURL = [docURL URLByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@/LCContainerInfo.plist", dataUUID]];
            }
        }
        NSDictionary *containerInfo = containerInfoURL ? [NSDictionary dictionaryWithContentsOfURL:containerInfoURL] : nil;
        if (accessedExternalContainerURL) {
            [accessedExternalContainerURL stopAccessingSecurityScopedResource];
        }
        NSString *mode = [containerInfo[@"iCloudStorageMode"] isKindOfClass:NSString.class]
            ? containerInfo[@"iCloudStorageMode"]
            : @"global";
        BOOL isolated = [containerInfo[@"isolateAppGroup"] boolValue];
        NSData *savedICloudBookmark = nil;
        BOOL usedGlobalICloudBookmark = NO;
        if ([mode isEqualToString:@"custom"]) {
            savedICloudBookmark = [NSUserDefaults.standardUserDefaults dataForKey:[@"LCICloudContainerBookmark." stringByAppendingString:dataUUID]];
        } else if (![mode isEqualToString:@"local"] && !isolated) {
            savedICloudBookmark = [NSUserDefaults.standardUserDefaults dataForKey:@"LCICloudStorageBookmark"];
            usedGlobalICloudBookmark = YES;
        }
        if ([savedICloudBookmark isKindOfClass:NSData.class] && savedICloudBookmark.length > 0) {
            BOOL stale = NO;
            NSURL *iCloudURL = [NSURL URLByResolvingBookmarkData:savedICloudBookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
            if (iCloudURL && [iCloudURL startAccessingSecurityScopedResource]) {
                self.accessedICloudURL = iCloudURL;
                NSError *bmErr = nil;
                NSData *transferableBookmark = [iCloudURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:nil relativeToURL:nil error:&bmErr];
                if (transferableBookmark) {
                    userInfo[@"iCloudBookmark"] = transferableBookmark;
                    if (usedGlobalICloudBookmark) {
                        userInfo[@"iCloudLogBookmark"] = transferableBookmark;
                    }
                }
            }
        }
    }
    if (!userInfo[@"iCloudLogBookmark"]) {
        NSData *globalBookmark = [NSUserDefaults.standardUserDefaults dataForKey:@"LCICloudStorageBookmark"];
        if ([globalBookmark isKindOfClass:NSData.class] && globalBookmark.length > 0) {
            BOOL stale = NO;
            NSURL *logURL = [NSURL URLByResolvingBookmarkData:globalBookmark options:0 relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
            if (logURL && [logURL startAccessingSecurityScopedResource]) {
                self.accessedLogICloudURL = logURL;
                NSError *bmErr = nil;
                NSData *transferableLogBookmark = [logURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:nil relativeToURL:nil error:&bmErr];
                if (transferableLogBookmark) {
                    userInfo[@"iCloudLogBookmark"] = transferableLogBookmark;
                }
            }
        }
    }
    item.userInfo = userInfo;
    
    __weak typeof(self) weakSelf = self;
    [_extension setRequestCancellationBlock:^(NSUUID *uuid, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf requestWasCancelledWithError:error];
        });
    }];
    [_extension setRequestInterruptionBlock:^(NSUUID *uuid) {
        [weakSelf appTerminationCleanUp];
    }];
    [_extension beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *identifier) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self requestDidStartWithIdentifier:identifier];
        });
    }];
    
    return self;
}

// Completion, cancellation, and window teardown must agree on which request
// owns the container, even when the extension replies after the window closed.
- (void)requestWasCancelledWithError:(NSError *)error {
    if (self.isAppTerminationCleanUpCalled) return;
    if (error && !self.identifier) [self.delegate appSceneVC:self didInitializeWithError:error];
    [self appTerminationCleanUp];
}

- (void)requestDidStartWithIdentifier:(NSUUID *)identifier {
    if (self.isAppTerminationCleanUpCalled) {
        if (identifier) [self.extension cancelExtensionRequestWithIdentifier:identifier];
        return;
    }
    if (!identifier) {
        NSError *error = [NSError errorWithDomain:@"LiveProcess" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Failed to start app. Child process has unexpectedly crashed"}];
        [self requestWasCancelledWithError:error];
        return;
    }
    self.identifier = identifier;
    self.pid = [self.extension pidForRequestIdentifier:identifier];
    [MultitaskManager registerMultitaskContainerWithContainer:self.dataUUID];
    [self.delegate appSceneVC:self didInitializeWithError:nil];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.isAppTerminationCleanUpCalled) [self setUpAppPresenter];
    });
}

- (void)setUpAppPresenter {
    RBSProcessPredicate* predicate = [PrivClass(RBSProcessPredicate) predicateMatchingIdentifier:@(self.pid)];
    FBProcessManager *manager = [PrivClass(FBProcessManager) sharedInstance];
    // At this point, the process is spawned and we're ready to create a scene to render in our app
    RBSProcessHandle* processHandle = [PrivClass(RBSProcessHandle) handleForPredicate:predicate error:nil];
    [manager registerProcessForAuditToken:processHandle.auditToken];
    UIApplicationSceneSpecification *specification = [UIApplicationSceneSpecification specification];
    
    void (^updateSceneSettings)(id) = ^void(UIMutableApplicationSceneSettings *settings) {
        settings.canShowAlerts = YES;
        settings.cornerRadiusConfiguration = [[PrivClass(BSCornerRadiusConfiguration) alloc] initWithTopLeft:self.view.layer.cornerRadius bottomLeft:self.view.layer.cornerRadius bottomRight:self.view.layer.cornerRadius topRight:self.view.layer.cornerRadius];
        settings.displayConfiguration = UIScreen.mainScreen.displayConfiguration;
        settings.foreground = YES;
        //settings.interruptionPolicy = 2; // reconnect
        settings.level = 1;
        settings.persistenceIdentifier = self.dataUUID;
        settings.statusBarDisabled = !self.isNativeWindow;
        //settings.previewMaximumSize =
        //settings.deviceOrientationEventsEnabled = YES;
        if(!self.usesHostingControllerAPI) {
            settings.safeAreaInsetsPortrait = self.view.safeAreaInsets;
        }
    };
    void (^updateSceneClientSettings)(id) = ^void(UIMutableApplicationSceneClientSettings *clientSettings) {
        clientSettings.interfaceOrientation = UIInterfaceOrientationPortrait;
        clientSettings.statusBarStyle = 0;
    };

    if (@available(iOS 18.0, *)) {
        // Use new API for iOS 18+. While some of these APIs are available since 17.0, we're only interested in fixing event deferring issue
        _UISceneHostingControllerAdvancedConfiguration *config = [[_UISceneHostingControllerAdvancedConfiguration alloc] initWithProcessIdentity:processHandle.identity];
        config.sceneSpecification = specification;
        if (@available(iOS 27.0, *)) {} else {
            // on 27 manually adding this is not need, also setAdditionalExtensions: doesn't exist for some reason
            config.additionalExtensions = [NSOrderedSet orderedSetWithArray:@[
                PrivClass(_UISceneHostingEventDeferringExtension),
            ]];
        }
        self.hostingController = [[_UISceneHostingController alloc] initWithAdvancedConfiguration:config];
        /// !! do NOT use self.hostingController.sceneView here as it breaks keyboard focus on iOS 26 below. I have no idea why this happens even though both return the same object. Maybe sceneView didn't initialize its ViewController properly?
        self.contentView = self.hostingController.sceneViewController.view;
        self.contentView.clipsToBounds = NO;
        // _scenePresenter was a property in 26, but made only ivar in 27
        self.presenter = [self.contentView valueForKey:@"_scenePresenter"];
        self.sceneID = self.presenter.identifier;
        FBScene *scene = self.presenter.scene;
        [scene configureParameters:^(FBSMutableSceneParameters *parameters) {
            [parameters updateSettingsWithBlock:updateSceneSettings];
            [parameters updateClientSettingsWithBlock:updateSceneClientSettings];
        }];
        
        /// Fix keyboard focus by setting up event deferring extension. Previously we worked around it by changing identifier, but that broke other things
        _UISceneEventDeferringHostComponent *deferringComponent = self.hostingController._eventDeferringComponent;
        NSAssert(deferringComponent, @"Unexpectedly nil _UISceneEventDeferringHostComponent");
        if (@available(iOS 27.0, *)) { // _UIKeyboardArbiterUsesDeferringGraph()
            /// UIKitCore`__85-[_UIRemoteViewControllerSceneHostingImpl _viewServiceHostSessionDidConnectToClient:]_block_invoke
            /// iOS 27 requires setting up _UISceneEventDeferringHostComponent for keyboard focus to work
            
            /// Replicate these methods since they are made private
            /// -[_UISceneEventDeferringHostComponent setFirstResponderTrackingSelectionPath:]:
            [deferringComponent setValue:self forKey:@"_firstResponderTrackingSelectionPath"];
            // if (!deferringComponent->_flags.clientIsInChain) return;
            /// -[_UISceneEventDeferringHostComponent becomeFirstResponderIfNecessary]:
            // if (deferringComponent->_flags.maintainHostFirstResponderWhenClientWantsKeyboard)
            
            deferringComponent.grantBehavior = 2;
            deferringComponent.selectionRequestBehavior = 2;
        }
        /// UIKitCore`-[_UISceneHostingController createSceneWithConfiguration:]
        /// Lower iOS uses _UISceneHostingEventDeferringExtension, no further setup needed
        
        // Now it's time to get the initial settings from decorated VC
        [self.delegate appSceneVCWillActivateScene:self];
        [self addChildViewController:self.hostingController.sceneViewController];
        [self.hostingController.sceneViewController didMoveToParentViewController:self];
        
        // For new API, let FBSSceneObserver send host scene events instead of NSExtensionContext
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center removeObserver:self.extension name:UIApplicationDidBecomeActiveNotification object:UIApp];
        [center removeObserver:self.extension name:UIApplicationWillResignActiveNotification object:UIApp];
        [center removeObserver:self.extension name:UIApplicationDidEnterBackgroundNotification object:UIApp];
        [center removeObserver:self.extension name:UIApplicationWillEnterForegroundNotification object:UIApp];
    } else {
        self.sceneID = [NSString stringWithFormat:@"sceneID:%@-%@", @"LiveProcess", self.dataUUID];
        FBSMutableSceneDefinition *definition = [PrivClass(FBSMutableSceneDefinition) definition];
        definition.identity = [PrivClass(FBSSceneIdentity) identityForIdentifier:self.sceneID];
        definition.clientIdentity = [PrivClass(FBSSceneClientIdentity) identityForProcessIdentity:processHandle.identity];
        definition.specification = specification;
        
        FBSMutableSceneParameters *parameters = [PrivClass(FBSMutableSceneParameters) parametersForSpecification:specification];
        [parameters updateSettingsWithBlock:updateSceneSettings];
        [parameters updateClientSettingsWithBlock:updateSceneClientSettings];
        FBScene *scene = [[PrivClass(FBSceneManager) sharedInstance] createSceneWithDefinition:definition initialParameters:parameters];
        self.presenter = [scene.uiPresentationManager createPresenterWithIdentifier:self.sceneID];
        [self.presenter modifyPresentationContext:^(UIMutableScenePresentationContext *context) {
            context.appearanceStyle = 2;
        }];
        [self.presenter activate];
        
        self.contentView = [[UIView alloc] init];
        [self.contentView addSubview:self.presenter.presentationView];
    }
    [self.view addSubview:_contentView];
    
    self.contentView.layer.anchorPoint = CGPointMake(0, 0);
    self.contentView.layer.position = CGPointMake(0, 0);
    
    [self.view.window.windowScene _registerSettingsDiffActionArray:@[self] forKey:self.sceneID];
}

- (void)terminate {
    if(self.isAppRunning) {
        [self.extension _kill:SIGTERM];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self.extension _kill:SIGKILL];
        });
    }
}

+ (BOOL)stopForMaintenanceWithContainer:(NSString *)container {
    AppSceneViewController *controller = [LCAppSceneControllers objectForKey:container];
    if (!controller.isAppRunning) return NO;
    controller.maintenanceStopRequested = YES;
    [controller terminate];
    return YES;
}

- (void)_performActionsForUIScene:(UIScene *)scene withUpdatedFBSScene:(id)fbsScene settingsDiff:(FBSSceneSettingsDiff *)diff fromSettings:(UIApplicationSceneSettings *)settings transitionContext:(id)context lifecycleActionType:(uint32_t)actionType {
    if(!self.isAppRunning) {
        [self appTerminationCleanUp];
    }
    if(!diff) return;
    
    UIMutableApplicationSceneSettings *baseSettings = [diff settingsByApplyingToMutableCopyOfSettings:settings];
    UIApplicationSceneTransitionContext *newContext = [context copy];
    newContext.actions = nil;
    [self.delegate appSceneVC:self didUpdateFromSettings:baseSettings transitionContext:newContext lifecycleActionType:actionType];
}

- (void)viewWillLayoutSubviews {
    /// For native window we let iPadOS handle it however it wants, which is usually live resize (autoresizingMask set in appSceneVCWillActivateScene)
    if(_contentView.autoresizingMask != (UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight)) {
        [self updateFrameWithSettingsBlock:nil];
    }
}
- (void)updateFrameWithSettingsBlock:(void (^)(UIMutableApplicationSceneSettings *settings))block {
    __block int currentDebounceToken = ++_resizeDebounceToken;
    dispatch_block_t queueBlock = ^{
        if(currentDebounceToken != self.resizeDebounceToken) {
            return;
        }
        [self updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
            settings.deviceOrientation = UIDevice.currentDevice.orientation;
            settings.interfaceOrientation = self.view.window.windowScene.interfaceOrientation;
            CGRect frame = self.view.frame;
            if(!self.usesHostingControllerAPI) {
                frame.size.width /= self.scaleRatio;
                frame.size.height /= self.scaleRatio;
            }
            if(UIInterfaceOrientationIsLandscape(settings.interfaceOrientation)) {
                CGSize size = frame.size;
                frame.size.width = size.height;
                frame.size.height = size.width;
            }
            settings.frame = frame;
            if(block) {
                block(settings);
            }
        }];
    };
    if(_shouldSkipDebounceOnce) {
        _shouldSkipDebounceOnce = NO;
        queueBlock();
    } else {
        dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC));
        dispatch_after(delay, dispatch_get_main_queue(), queueBlock);
    }
}
- (void)updateSettingsWithBlock:(void(^)(UIMutableApplicationSceneSettings *settings))updateSettingsBlock {
    if(_shouldIgnoreSceneUpdates) {
        // Ignore all updates when in PiP mode
        return;
    }
    
    if(!_hostingController && self.contentView) {
        // Legacy path
        [self.presenter.scene updateSettingsWithBlock:updateSettingsBlock];
        return;
    }
    
    /// iOS 18.0 path, most are automatically handled by setting values to _UISceneHostingViewController
    /// This is also reachable on legacy path when contentView is nil during early setup
    UIMutableApplicationSceneSettings *tempSettings = [self.presenter.scene.settings mutableCopy];
    if(!tempSettings) {
        tempSettings = [UIMutableApplicationSceneSettings new];
    }
    updateSettingsBlock(tempSettings);
    CGRect frame = tempSettings.frame;
    if(UIInterfaceOrientationIsLandscape(tempSettings.interfaceOrientation)) {
        frame = CGRectMake(frame.origin.x, frame.origin.y, frame.size.height, frame.size.width);
    }
    
    if (self.contentView) {
        BOOL isiOS26 = NO;
        if(@available(iOS 19.0, *)) { if(@available(iOS 27.0, *)) {} else isiOS26 = YES; }
        // Discard position
        frame.origin = CGPointZero;
        self.contentView.frame = frame;
    } else {
        // This method can be called while contentView is nil to set up initial frame
        self.view.frame = frame;
    }
}

- (BOOL)isAppRunning {
    return _pid > 0 && getpgid(_pid) > 0;
}

- (void)appTerminationCleanUp {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self appTerminationCleanUp]; });
        return;
    }
    if (_isAppTerminationCleanUpCalled) return;
    _isAppTerminationCleanUpCalled = true;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.accessedICloudURL) {
            [self.accessedICloudURL stopAccessingSecurityScopedResource];
            self.accessedICloudURL = nil;
        }
        if (self.accessedLogICloudURL) {
            [self.accessedLogICloudURL stopAccessingSecurityScopedResource];
            self.accessedLogICloudURL = nil;
        }
        if ([LCAppSceneControllers objectForKey:self.dataUUID] == self) {
            [LCAppSceneControllers removeObjectForKey:self.dataUUID];
        }
        if(self.sceneID) {
            [[PrivClass(FBSceneManager) sharedInstance] destroyScene:self.sceneID withTransitionContext:nil];
        }
        if(self.usesHostingControllerAPI) {
            if(@available(iOS 17.0, *)) {
                [self.hostingController invalidate];
                [self.hostingController.sceneViewController removeFromParentViewController];
                self.hostingController = nil;
            }
        } else if(self.presenter){
            [self.presenter deactivate];
            [self.presenter invalidate];
        }
        self.presenter = nil;
        
        if (self.identifier) {
            [MultitaskManager unregisterMultitaskContainerWithContainer:self.dataUUID];
        }
        [self.delegate appSceneVCAppDidExit:self];
    });
}

- (void)setBackgroundNotificationEnabled:(bool)enabled {
    if(self.usesHostingControllerAPI) {
        /// Issue with new API: FBSSceneObserver takes priority over to send UIApplicationWillResignActiveNotification regressed #942,
        /// so here we make it foreground (UIApplicationDidBecomeActiveNotification) again.
        [self.presenter.scene updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
            settings.foreground = YES;
            settings.deactivationReasons = 0;
        }];
        return;
    }
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    if(enabled) {
        // Re-add UIApplicationDidEnterBackgroundNotification
        [center addObserver:self.extension selector:@selector(_hostDidEnterBackgroundNote:) name:UIApplicationDidEnterBackgroundNotification object:UIApp];
        [center addObserver:self.extension selector:@selector(_hostWillResignActiveNote:) name:UIApplicationWillResignActiveNotification object:UIApp];
    } else {
        // Remove UIApplicationDidEnterBackgroundNotification so apps like YouTube can continue playing video
        [center removeObserver:self.extension name:UIApplicationDidEnterBackgroundNotification object:UIApp];
        [center removeObserver:self.extension name:UIApplicationWillResignActiveNotification object:UIApp];
    }
}

- (void)viewDidMoveToWindow:(UIWindow *)newWindow shouldAppearOrDisappear:(BOOL)appear {
    [super viewDidMoveToWindow:newWindow shouldAppearOrDisappear:appear];
    if(!newWindow) {
        if(self.sceneID) {
            [self.view.window.windowScene _unregisterSettingsDiffActionArrayForKey:self.sceneID];
        }
        self.delegate = nil;
    }
}

- (void)openURLScheme:(NSString *)urlString {
    [self.presenter.scene updateSettingsWithTransitionBlock:^(id settings) {
        UIApplicationSceneTransitionContext *context = [UIApplicationSceneTransitionContext new];
        NSURL *url = [NSURL URLWithString:urlString];
        context.payload = @{UIApplicationLaunchOptionsURLKey: urlString};
        context.actions = [NSSet setWithObject:[[UIOpenURLAction alloc] initWithURL:url]];
        return context;
    }];
}

- (void)handleStatusBarTapAction:(UIAction *)action {
    [self.presenter.scene updateSettingsWithTransitionBlock:^(id settings) {
        UIApplicationSceneTransitionContext *context = [UIApplicationSceneTransitionContext new];
        context.actions = [NSSet setWithObject:action];
        return context;
    }];
}

- (BOOL)usesHostingControllerAPI {
    return _hostingController != nil;
}

- (void)dealloc {
    if (_accessedICloudURL) {
        [_accessedICloudURL stopAccessingSecurityScopedResource];
        _accessedICloudURL = nil;
    }
    if (_accessedLogICloudURL) {
        [_accessedLogICloudURL stopAccessingSecurityScopedResource];
        _accessedLogICloudURL = nil;
    }
}

@end
 
