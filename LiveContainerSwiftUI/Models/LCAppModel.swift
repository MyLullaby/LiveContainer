import Foundation
import Combine

@MainActor
protocol LCAppModelDelegate {
    func closeNavigationView()
    func jitLaunch(appName: String, classicMode: UInt) async
    func jitLaunch(withScript script: String, appName: String, classicMode: UInt) async
    func jitLaunch(withPID pid: Int, withScript script: String?, appName: String) async
    func showRunWhenMultitaskAlert() async -> Bool
}

@objc(LCAppModel)
@objcMembers
public class LCAppModel: NSObject, ObservableObject {
    enum PluginUpdatePhase: Equatable {
        case preparing, signing, applying
    }
    
    @Published dynamic var appInfo : LCAppInfo
    
    @Published dynamic var isAppRunning = false
    @Published dynamic var isSigningInProgress = false
    @Published dynamic var signProgress = 0.0
    @Published private(set) var pluginUpdatePhase: PluginUpdatePhase?
    private var observer: NSKeyValueObservation?
    private var observedProgress: Progress?
    private var signingID: UUID?
    
    @Published dynamic var uiIsJITNeeded : Bool {
        didSet {
            appInfo.isJITNeeded = uiIsJITNeeded
        }
    }
    @Published dynamic var uiHelperProcessesSupport: Bool {
        didSet {
            appInfo.helperProcessesSupport = uiHelperProcessesSupport
        }
    }
    @Published dynamic var uiClassicMode : Bool {
        didSet {
            appInfo.classicMode = uiClassicMode
        }
    }
    @Published dynamic var uiIsHidden : Bool
    @Published dynamic var uiIsLocked : Bool
    @Published dynamic var uiIsShared : Bool
    @Published dynamic var uiDefaultDataFolder : String?
    @Published dynamic var uiContainers : [LCContainer]
    @Published dynamic var uiSelectedContainer : LCContainer?
    @Published dynamic var uiIs32bit : Bool
    @Published dynamic var uiIs32bitEmulator : Bool
    @Published dynamic var uiTweakFolder : String? {
        didSet {
            appInfo.tweakFolder = uiTweakFolder
        }
    }
    @Published dynamic var uiDoSymlinkInbox : Bool {
        didSet {
            appInfo.doSymlinkInbox = uiDoSymlinkInbox
        }
    }
    @Published dynamic var uiUseLCBundleId : Bool {
        didSet {
            appInfo.doUseLCBundleId = uiUseLCBundleId
        }
    }
    
    @Published dynamic var uiFixFilePickerNew : Bool {
        didSet {
            appInfo.fixFilePickerNew = uiFixFilePickerNew
        }
    }
    @Published dynamic var uiFixLocalNotification : Bool {
        didSet {
            appInfo.fixLocalNotification = uiFixLocalNotification
        }
    }
    @Published dynamic var uiFixCommonSectionAlignment : Bool {
        didSet {
            appInfo.fixCommonSectionAlignment = uiFixCommonSectionAlignment
        }
    }
    @Published dynamic var uiReplayThreadInitialization: Bool {
        didSet {
            appInfo.replayThreadInitialization = uiReplayThreadInitialization
        }
    }
    @Published dynamic var uiFixBackgroundTaskIdentifiers : Bool {
        didSet {
            appInfo.fixBackgroundTaskIdentifiers = uiFixBackgroundTaskIdentifiers
        }
    }
    
    @Published dynamic var uiHideLiveContainer : Bool {
        didSet {
            appInfo.hideLiveContainer = uiHideLiveContainer
        }
    }
    @Published dynamic var uiTweakLoaderInjectFailed : Bool
    @Published dynamic var uiDontInjectTweakLoader : Bool {
        didSet {
            appInfo.dontInjectTweakLoader = uiDontInjectTweakLoader
        }
    }
    @Published dynamic var uiDontLoadTweakLoader : Bool {
        didSet {
            appInfo.dontLoadTweakLoader = uiDontLoadTweakLoader
        }
    }
    @Published dynamic var uiOrientationLock : LCOrientationLock {
        didSet {
            appInfo.orientationLock = uiOrientationLock
        }
    }
    @Published dynamic var uiPreferMinimalWindowControls: Bool {
        didSet {
            appInfo.preferMinimalWindowControls = uiPreferMinimalWindowControls
        }
    }
    @Published dynamic var uiFullscreenBackGesture: Bool {
        didSet {
            appInfo.fullscreenBackGesture = uiFullscreenBackGesture
        }
    }
    @Published dynamic var uiLocationPermissionDenied : Bool {
        didSet {
            appInfo.locationPermissionDenied = uiLocationPermissionDenied
        }
    }
    @Published dynamic var uiSelectedLanguage : String {
        didSet {
            appInfo.selectedLanguage = uiSelectedLanguage
        }
    }
    
    @Published dynamic var uiDontSign : Bool {
        didSet {
            appInfo.dontSign = uiDontSign
        }
    }
    
    @Published dynamic var jitLaunchScriptJs: String? {
        didSet {
            appInfo.jitLaunchScriptJs = jitLaunchScriptJs
        }
    }
    
    @Published dynamic var uiSelected32BitEmulator : String {
        didSet {
            appInfo.selected32BitEmulator = uiSelected32BitEmulator
        }
    }
    
    @Published dynamic var uiSpoofSDKVersion : Bool {
        didSet {
            appInfo.spoofSDKVersion = uiSpoofSDKVersion
        }
    }
    
    @Published dynamic var uiRemark : String {
        didSet {
            appInfo.remark = uiRemark
        }
    }
    
    @Published dynamic var uiIsMultitaskModeSpecificed : MultitaskSpecified {
        didSet {
            appInfo.multitaskSpecified = uiIsMultitaskModeSpecificed;
        }
    }
    
    public var bundleIdentifier: String {
        get {
            return appInfo.bundleIdentifier() ?? "?"
        }
    }
    
    public var version: String {
        get {
            return appInfo.version() ?? "?"
        }
    }
    
    public var displayName: String {
        get {
            return appInfo.displayName() ?? "?"
        }
    }
    
    public var preferredDisplayName: String {
        let trimmed = uiRemark.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? displayName : trimmed
    }
    
    public var shouldLaunchInMultitaskMode : Bool {
        get {
            if #available(iOS 16.0, *) {
                return uiIsMultitaskModeSpecificed == .yes ||
                (uiIsMultitaskModeSpecificed == .default && UserDefaults.standard.bool(forKey: "LCLaunchInMultitaskMode"))
            } else {
                return false
            }
        }
    }
    
    @Published dynamic var supportedLanguages : [String]?
    
    @nonobjc var delegate : LCAppModelDelegate?
    
    @nonobjc
    init(appInfo : LCAppInfo, delegate: LCAppModelDelegate? = nil) {
        self.appInfo = appInfo
        self.delegate = delegate

        if !appInfo.isLocked && appInfo.isHidden {
            appInfo.isLocked = true
        }
        
        self.uiIsJITNeeded = appInfo.isJITNeeded
        self.uiHelperProcessesSupport = appInfo.helperProcessesSupport
        self.uiClassicMode = appInfo.classicMode
        self.uiIsHidden = appInfo.isHidden
        self.uiIsLocked = appInfo.isLocked
        self.uiIsShared = appInfo.isShared
        self.uiSelectedLanguage = appInfo.selectedLanguage ?? ""
        self.uiDefaultDataFolder = appInfo.dataUUID
        self.uiContainers = appInfo.containers
        self.uiTweakFolder = appInfo.tweakFolder
        self.uiDoSymlinkInbox = appInfo.doSymlinkInbox
        self.uiOrientationLock = appInfo.orientationLock
        self.uiPreferMinimalWindowControls = appInfo.preferMinimalWindowControls
        self.uiFullscreenBackGesture = appInfo.fullscreenBackGesture
        self.uiLocationPermissionDenied = appInfo.locationPermissionDenied
        self.uiIsMultitaskModeSpecificed = appInfo.multitaskSpecified
        self.uiUseLCBundleId = appInfo.doUseLCBundleId
        self.uiFixFilePickerNew = appInfo.fixFilePickerNew
        self.uiFixLocalNotification = appInfo.fixLocalNotification
        self.uiFixCommonSectionAlignment = appInfo.fixCommonSectionAlignment
        self.uiReplayThreadInitialization = appInfo.replayThreadInitialization
        self.uiFixBackgroundTaskIdentifiers = appInfo.fixBackgroundTaskIdentifiers
        self.uiHideLiveContainer = appInfo.hideLiveContainer
        self.uiDontInjectTweakLoader = appInfo.dontInjectTweakLoader
        self.uiTweakLoaderInjectFailed = appInfo.info()["LCTweakLoaderCantInject"] as? Bool ?? false
        self.uiDontLoadTweakLoader = appInfo.dontLoadTweakLoader
        self.uiDontSign = appInfo.dontSign
        self.jitLaunchScriptJs = appInfo.jitLaunchScriptJs
        self.uiSelected32BitEmulator = appInfo.selected32BitEmulator ?? ""
        self.uiSpoofSDKVersion = appInfo.spoofSDKVersion
        self.uiRemark = appInfo.remark ?? ""
        self.uiIs32bit = appInfo.is32bit
        self.uiIs32bitEmulator = appInfo.is32bitEmulator
        super.init()
        for container in uiContainers {
            if container.folderName == uiDefaultDataFolder {
                self.uiSelectedContainer = container;
                break
            }
        }
    }
    
    // You should let LCAppModel.runApp to decide whether to run in multitask mode, but you may override the multitask parameter if necessary
    @MainActor @nonobjc
    func runApp(multitask: Bool? = nil, containerFolderName : String? = nil, bundleIdOverride : String? = nil, urlStr : String? = nil, forceJIT: Bool? = nil,
                stopMultitaskGuests: Bool = false) async throws{
        guard !isAppRunning && !isSigningInProgress else { return }
        // Reserve the launch before the first suspension (including window lookup).
        isAppRunning = true
        defer { isAppRunning = false }

        let timingEnabled = LCDebugLog.isEnabled()
        let launchStart = timingEnabled ? ProcessInfo.processInfo.systemUptime : 0
        if let containerFolderName {
            guard let requested = uiContainers.first(where: { $0.folderName == containerFolderName }) else {
                throw LCPluginError("未找到指定的数据容器，请重新选择。")
            }
            uiSelectedContainer = requested
        } else if uiContainers.isEmpty {
            let newName = NSUUID().uuidString
            let newContainer = LCContainer(folderName: newName, name: newName, isShared: uiIsShared)
            uiContainers.append(newContainer)
            if uiSelectedContainer == nil {
                uiSelectedContainer = newContainer;
            }
            newContainer.makeLCContainerInfoPlist(appIdentifier: appInfo.bundleIdentifier()!, keychainGroupId: Int.random(in: 0..<SharedModel.keychainAccessGroupCount))
            // Publish the first container and its default selection in one atomic app-info write.
            let wasDisabled = appInfo.autoSaveDisabled
            appInfo.autoSaveDisabled = true
            appInfo.containers = uiContainers
            appInfo.autoSaveDisabled = wasDisabled
            appInfo.dataUUID = newName
            uiDefaultDataFolder = newName
            if !uiIsShared {
                DataManager.shared.model.appDataFolderNames.append(newName)
            }
        }
        let currentDataFolder = uiSelectedContainer?.folderName

        let classicMode = appInfo.defaultClassicMode
        let multitask = classicMode == 0 ? (multitask ?? shouldLaunchInMultitaskMode) : false
        
        if MultitaskManager.isMultitasking() || multitask,
           let currentDataFolder {
            if await bringExistingMultitaskWindowIfNeeded(dataUUID: currentDataFolder, urlScheme: urlStr) {
                return
            }
            
        }
        
        // if the selected container is in use (either other lc or multitask), open the host lc associated with it
        if
            let fn = currentDataFolder,
            var runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: fn)
        {
            runningLC = (runningLC as NSString).deletingPathExtension
            
            var openURLComp = URLComponents()
            openURLComp.scheme = runningLC
            if let urlStr {
                openURLComp.host = "open-url"
                openURLComp.queryItems = [
                    URLQueryItem(name: "url", value: Data(urlStr.utf8).base64EncodedString())
                ]
            }
            if LCSharedUtils.canOpenLCScheme(runningLC) {
                await UIApplication.shared.open(openURLComp.url!)
                return
            }
        }
        
        // find a free lc to run non-multitasking shared app. If none, ask user if they want to terminate all multitasking apps
        if stopMultitaskGuests && !multitask {
            try await MultitaskManager.stopAllForStandaloneLaunch()
        }
        if !stopMultitaskGuests && MultitaskManager.isMultitasking() && !multitask {
            if self.uiIsShared {
                var freeScheme: String? = nil
                LCUtils.forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                    freeScheme = scheme
                    shouldBreak = true
                }
                if let freeScheme {
                    LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                    LCUtils.appGroupUserDefault.set(self.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                    LCUtils.appGroupUserDefault.set(currentDataFolder, forKey: "LCLaunchExtensionContainerName")
                    LCUtils.appGroupUserDefault.set(urlStr, forKey: "LCLaunchExtensionLaunchURL")
                    LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                    var launchURLComp = URLComponents()
                    launchURLComp.scheme = freeScheme
                    launchURLComp.host = "livecontainer-launch"
                    var queryItems: [URLQueryItem] = []
                    if let bundlePath = self.appInfo.relativeBundlePath {
                        queryItems.append(URLQueryItem(name: "bundle-name", value: bundlePath))
                    }
                    if let folderName = currentDataFolder {
                        queryItems.append(URLQueryItem(name: "container-folder-name", value: folderName))
                    }
                    
                    launchURLComp.queryItems = queryItems
                    
                    if let url = launchURLComp.url {
                        await UIApplication.shared.open(url)
                    } else {
                        throw "Unable to build URL from launchURLComp???"
                    }
                    return
                }
            }
            
            guard let ans = await delegate?.showRunWhenMultitaskAlert(), ans else {
                return
            }
        }
        
        let signStart = timingEnabled ? ProcessInfo.processInfo.systemUptime : 0
        try await signApp(force: false)
        if timingEnabled {
            let ready = ProcessInfo.processInfo.systemUptime
            LCDebugLog.record(String(format: "app=%@ multitask=%d startMs=%.1f prepareMs=%.1f signMs=%.1f readyMs=%.1f",
                                     appInfo.relativeBundlePath ?? "", multitask ? 1 : 0, launchStart * 1000,
                                     (signStart - launchStart) * 1000, (ready - signStart) * 1000, ready * 1000),
                              category: "LaunchTiming")
        }
        
        let selected = bundleIdOverride ?? appInfo.relativeBundlePath
        var jitNeeded = appInfo.isJITNeeded || appInfo.is32bit
        if let forceJIT {
            jitNeeded = forceJIT
        }
#if targetEnvironment(simulator)
        jitNeeded = false
#endif
        var useWindow = multitask
        if #unavailable(iOS 17.4), jitNeeded { useWindow = false }
        if useWindow, #available(iOS 16.0, *) {
            guard let selected, let currentDataFolder else { throw LCPluginError("未找到目标应用或数据容器。") }
            let pid: NSNumber? = try await LCUtils.launchMultitaskGuestApp(
                appInfo.displayName(), bundleId: selected, dataUUID: currentDataFolder, launchURL: urlStr,
                preferMinimalWindowControls: appInfo.preferMinimalWindowControls)
            if jitNeeded {
                guard let pid else { throw "Failed to obtain PID from LiveProcess" }
                let script = jitLaunchScriptJs.flatMap { $0.isEmpty ? nil : $0 }
                await delegate?.jitLaunch(withPID: pid.intValue, withScript: script, appName: appInfo.displayName())
            }
        } else {
            UserDefaults.standard.set(selected, forKey: "selected")
            UserDefaults.standard.set(urlStr, forKey: "launchAppUrlScheme")
            UserDefaults.standard.set(currentDataFolder, forKey: "selectedContainer")
            if jitNeeded {
                if let scriptData = jitLaunchScriptJs, !scriptData.isEmpty {
                    await delegate?.jitLaunch(withScript: scriptData, appName: self.appInfo.displayName(), classicMode: classicMode)
                } else {
                    await delegate?.jitLaunch(appName: self.appInfo.displayName(), classicMode: classicMode)
                }
            } else {
                if #available(iOS 26.0, *), FileManager.default.fileExists(atPath: "\(appInfo.bundlePath()!)/Frameworks/MetalANGLE.framework/MetalANGLE") {
                    let fileContents = "\(appInfo.bundlePath()!)/Frameworks/MetalANGLE.framework/MetalANGLE".data(using: .utf8)
                    let fileURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("preloadLibraries.txt")
                    try fileContents?.write(to: fileURL)
                }
                LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
            }
        }

        // Record the launch time
        appInfo.lastLaunched = Date()
    }

    @MainActor
    func forceResign() async throws {
        guard !isAppRunning && !isSigningInProgress else { return }
        isAppRunning = true
        defer { isAppRunning = false }
        try await signApp(force: true)
    }

    @MainActor
    func signApp(force: Bool = false) async throws {
        try await signApp(appInfo, force: force, includeTweaks: true)
    }

    @MainActor @nonobjc func updatePlugins(importing urls: [URL] = [], removing paths: [String] = [], options: LCPluginPreparation.Options? = nil,
                                  importAction: LCPluginPreparation.ImportAction = .add) async throws {
        guard !(appInfo is BuiltInSideStoreAppInfo), !isAppRunning, !isSigningInProgress else {
            throw LCPluginError("应用正在处理中或不支持修改插件。")
        }
        for container in uiContainers where urls.isEmpty {
            if LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil {
                throw LCPluginError("请先退出正在运行的应用，再修改插件。")
            }
        }
        isAppRunning = true
        pluginUpdatePhase = .preparing
        defer {
            pluginUpdatePhase = nil
            isAppRunning = false
        }
        let app = LCAppPlugins.AppSnapshot(appInfo)
        let is32bit = appInfo.is32bit
        let staged = try await Task.detached(priority: .userInitiated) {
            try LCPluginPreparation.stage(app: app, is32bit: is32bit, importing: urls, removing: paths, options: options,
                                          importAction: importAction)
        }.value
        defer {
            Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: staged) }
        }
        guard let stagedInfo = LCAppInfo(bundlePath: staged.path) else { throw LCPluginError("无法读取修改后的应用。") }
        stagedInfo.info()["LCPatchRevision"] = -1
        stagedInfo.info().removeObject(forKey: "LCPluginsDisabled")
        stagedInfo.save()
        signProgress = 0
        pluginUpdatePhase = .signing
        try await signApp(stagedInfo, force: true)
        pluginUpdatePhase = .applying
        if !urls.isEmpty {
            try await stopGuestsForInstallation()
        }
        let bundle = app.bundle
        try await Task.detached(priority: .userInitiated) {
            try LCPluginPreparation.commit(staged: staged, to: bundle)
        }.value
        guard let updatedInfo = LCAppInfo(bundlePath: bundle.path) else { throw LCPluginError("无法读取修改后的应用。") }
        updatedInfo.relativeBundlePath = appInfo.relativeBundlePath
        updatedInfo.isShared = appInfo.isShared
        appInfo = updatedInfo
        if uiDontInjectTweakLoader != updatedInfo.dontInjectTweakLoader {
            uiDontInjectTweakLoader = updatedInfo.dontInjectTweakLoader
        }
        if uiDontLoadTweakLoader != updatedInfo.dontLoadTweakLoader {
            uiDontLoadTweakLoader = updatedInfo.dontLoadTweakLoader
        }
        uiTweakLoaderInjectFailed = updatedInfo.info()["LCTweakLoaderCantInject"] as? Bool ?? false
    }

    @MainActor @nonobjc func stopGuestsForInstallation() async throws {
        var folders = Set(uiContainers.map(\.folderName))
        if let defaultFolder = appInfo.dataUUID { folders.insert(defaultFolder) }
        for folder in folders.sorted() {
            let runningHost = LCSharedUtils.getContainerUsingLCScheme(withFolderName: folder)
            if MultitaskManager.isUsing(container: folder) {
                if #available(iOS 16.0, *) {
                    _ = AppSceneViewController.stopForMaintenance(container: folder)
                }
            } else if let runningHost {
                let host = (runningHost as NSString).deletingPathExtension
                guard let url = LCSharedUtils.guestStopURL(container: folder, host: host),
                      await UIApplication.shared.open(url) else {
                    throw LCPluginError("无法通知运行中的应用退出，未修改应用。")
                }
            } else {
                continue
            }

            let deadline = ProcessInfo.processInfo.systemUptime + 15
            while LCSharedUtils.getContainerUsingLCScheme(withFolderName: folder) != nil ||
                    MultitaskManager.isUsing(container: folder) {
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw LCPluginError("未能确认应用已退出，未修改应用。")
                }
                try await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        guard folders.allSatisfy({
            LCSharedUtils.getContainerUsingLCScheme(withFolderName: $0) == nil && !MultitaskManager.isUsing(container: $0)
        }) else {
            throw LCPluginError("应用在安装过程中重新启动，未修改应用。")
        }
    }

    @MainActor
    private func signApp(_ info: LCAppInfo, force: Bool, includeTweaks: Bool = false) async throws {
        let id = UUID()
        signingID = id
        defer {
            signingID = nil
            observer?.invalidate()
            observer = nil
            observedProgress = nil
            if isSigningInProgress { isSigningInProgress = false }
        }

        let trackProgress: (Progress) -> Void = { [weak self] progress in
            DispatchQueue.main.async {
                guard let self, self.signingID == id else { return }
                self.observer?.invalidate()
                self.observedProgress = progress
                self.isSigningInProgress = true
                self.observer = progress.observe(\.fractionCompleted, options: [.initial, .new]) { [weak self] progress, _ in
                    DispatchQueue.main.async {
                        guard let self, self.observedProgress === progress else { return }
                        let value = progress.fractionCompleted
                        if self.signProgress != value { self.signProgress = value }
                    }
                }
            }
        }
        try await Self.prepareApp(info, force: force, trackProgress: trackProgress)
        guard includeTweaks, !info.dontInjectTweakLoader || !info.dontLoadTweakLoader,
              let tweakFolder = info.tweakFolder else { return }
        let root = info.isShared ? LCPath.lcGroupTweakPath : LCPath.tweakPath
        try await LCUtils.signTweaks(tweakFolderUrl: root.appendingPathComponent(tweakFolder), force: force,
                                     progressHandler: trackProgress)
        try await LCUtils.signTweaks(tweakFolderUrl: LCPath.tweakPath, force: force, progressHandler: trackProgress)
    }

    private static func prepareApp(_ info: LCAppInfo, force: Bool, trackProgress: @escaping (Progress) -> Void) async throws {
        let logging = LCDebugLog.isEnabled()
        if logging {
            LCDebugLog.record("sign start bundle=\(info.bundleIdentifier() ?? "unknown") path=\(info.bundlePath() ?? "") force=\(force) patch=\(info.info()["LCPatchRevision"] ?? "none")", category: "Signing")
        }
        let (success, error): (Bool, String?) = await withCheckedContinuation { continuation in
            info.patchExecAndSignIfNeed(completionHandler: { success, error in
                continuation.resume(returning: (success, error))
            }, progressHandler: { progress in
                if let progress { trackProgress(progress) }
            }, forceSign: force)
        }
        if logging {
            LCDebugLog.record("sign finished bundle=\(info.bundleIdentifier() ?? "unknown") success=\(success) error=\(error ?? "none")", category: "Signing")
        }
        if !success {
            throw error?.loc ?? "应用签名失败，未返回错误详情。"
        }
    }

    @MainActor
    func setLocked(newLockState: Bool) async {
        let bundle = appInfo.bundleIdentifier() ?? "unknown"
        LCDebugLog.record("lock request bundle=\(bundle) requested=\(newLockState) app=\(appInfo.isLocked) ui=\(uiIsLocked) hidden=\(appInfo.isHidden)", category: "AppVisibility")

        // Keep the published UI state synchronized even when the persisted state already matches.
        if appInfo.isLocked == newLockState {
            uiIsLocked = newLockState
            LCDebugLog.record("lock unchanged bundle=\(bundle) locked=\(appInfo.isLocked) ui=\(uiIsLocked)", category: "AppVisibility")
            return
        }
        
        if newLockState {
            appInfo.isLocked = true
            uiIsLocked = true
        } else {
            // authenticate before cancelling locked state
            do {
                let result = try await LCUtils.authenticateUser()
                if !result {
                    uiIsLocked = true
                    LCDebugLog.record("lock rejected bundle=\(bundle) reason=authentication-failed locked=\(appInfo.isLocked) ui=\(uiIsLocked)", category: "AppVisibility")
                    return
                }
            } catch {
                uiIsLocked = true
                LCDebugLog.record("lock rejected bundle=\(bundle) reason=authentication-error locked=\(appInfo.isLocked) ui=\(uiIsLocked)", category: "AppVisibility")
                return
            }
            
            // auth pass, we need to cancel app's lock and hidden state
            appInfo.isLocked = false
            uiIsLocked = false
            if appInfo.isHidden {
                applyVisibility(hidden: false)
            }
        }

        LCDebugLog.record("lock applied bundle=\(bundle) locked=\(appInfo.isLocked) ui=\(uiIsLocked) hidden=\(appInfo.isHidden)", category: "AppVisibility")
    }
    
    @MainActor
    func setHidden(_ hidden: Bool) async {
        let bundle = appInfo.bundleIdentifier() ?? "unknown"
        LCDebugLog.record("hidden request bundle=\(bundle) requested=\(hidden) app=\(appInfo.isHidden) ui=\(uiIsHidden) locked=\(appInfo.isLocked)", category: "AppVisibility")

        guard appInfo.isHidden != hidden else {
            uiIsHidden = hidden
            LCDebugLog.record("hidden unchanged bundle=\(bundle) hidden=\(appInfo.isHidden) ui=\(uiIsHidden)", category: "AppVisibility")
            return
        }
        if hidden {
            await setLocked(newLockState: true)
        } else {
            guard (try? await LCUtils.authenticateUser()) == true else {
                LCDebugLog.record("hidden rejected bundle=\(bundle) reason=authentication-failed hidden=\(appInfo.isHidden) ui=\(uiIsHidden)", category: "AppVisibility")
                return
            }
        }
        applyVisibility(hidden: hidden)
        LCDebugLog.record("hidden applied bundle=\(bundle) hidden=\(appInfo.isHidden) ui=\(uiIsHidden) locked=\(appInfo.isLocked)", category: "AppVisibility")
    }

    @MainActor
    func toggleHidden() async {
        await setHidden(!appInfo.isHidden)
    }

    @MainActor
    private func applyVisibility(hidden: Bool) {
        delegate?.closeNavigationView()
        appInfo.isHidden = hidden
        uiIsHidden = hidden
        DataManager.shared.model.updateVisibility(of: self)
    }
    
    func loadSupportedLanguages() throws {
        let fm = FileManager.default
        if supportedLanguages != nil {
            return
        }
        guard let bundlePath = appInfo.bundlePath() else { return }
        let bundle = URL(fileURLWithPath: bundlePath, isDirectory: true)
        let files = try fm.contentsOfDirectory(at: bundle, includingPropertiesForKeys: [])
        var languages: [String] = []
        for file in files where file.hasDirectoryPath && file.lastPathComponent.hasSuffix(".lproj") {
            languages.append(file.deletingPathExtension().lastPathComponent)
        }
        supportedLanguages = languages
    }

    @MainActor
    func bringExistingMultitaskWindowIfNeeded(dataUUID: String, urlScheme: String?) async -> Bool {
        guard #available(iOS 16.0, *) else { return false }
        if #available(iOS 16.1, *), MultitaskWindowManager.openExistingAppWindow(dataUUID: dataUUID, urlScheme: urlScheme) {
            return true
        }
        return MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: dataUUID, urlScheme: urlScheme)
    }

    @objc
    static func copy(fromApp: LCAppModel, toAppInfo: LCAppInfo) {
        let wasDisabled = toAppInfo.autoSaveDisabled
        toAppInfo.autoSaveDisabled = true
        toAppInfo.isLocked = fromApp.appInfo.isLocked
        toAppInfo.isHidden = fromApp.appInfo.isHidden
        toAppInfo.isShared = fromApp.appInfo.isShared

        toAppInfo.containerInfo = fromApp.appInfo.containerInfo
        toAppInfo.tweakFolder = fromApp.appInfo.tweakFolder
        toAppInfo.dataUUID = fromApp.appInfo.dataUUID

        toAppInfo.spoofSDKVersion = fromApp.appInfo.spoofSDKVersion
        toAppInfo.doSymlinkInbox = fromApp.appInfo.doSymlinkInbox

        toAppInfo.selectedLanguage = fromApp.appInfo.selectedLanguage

        toAppInfo.orientationLock = fromApp.appInfo.orientationLock
        toAppInfo.preferMinimalWindowControls = fromApp.appInfo.preferMinimalWindowControls
        toAppInfo.fullscreenBackGesture = fromApp.appInfo.fullscreenBackGesture
        toAppInfo.locationPermissionRequested = fromApp.appInfo.locationPermissionRequested
        toAppInfo.locationPermissionDenied = fromApp.appInfo.locationPermissionDenied
        toAppInfo.dontInjectTweakLoader = fromApp.appInfo.dontInjectTweakLoader
        toAppInfo.hideLiveContainer = fromApp.appInfo.hideLiveContainer
        toAppInfo.dontLoadTweakLoader = fromApp.appInfo.dontLoadTweakLoader
        if toAppInfo.doUseLCBundleId != fromApp.appInfo.doUseLCBundleId {
            toAppInfo.doUseLCBundleId = fromApp.appInfo.doUseLCBundleId
        }
        toAppInfo.fixFilePickerNew = fromApp.appInfo.fixFilePickerNew
        toAppInfo.fixLocalNotification = fromApp.appInfo.fixLocalNotification
        toAppInfo.fixCommonSectionAlignment = fromApp.appInfo.fixCommonSectionAlignment
        toAppInfo.replayThreadInitialization = fromApp.appInfo.replayThreadInitialization
        toAppInfo.fixBackgroundTaskIdentifiers = fromApp.appInfo.fixBackgroundTaskIdentifiers
        toAppInfo.useLCKeychain = true

        toAppInfo.isJITNeeded = fromApp.appInfo.isJITNeeded
        toAppInfo.jitLaunchScriptJs = fromApp.appInfo.jitLaunchScriptJs
        toAppInfo.helperProcessesSupport = fromApp.appInfo.helperProcessesSupport

        toAppInfo.multitaskSpecified = fromApp.appInfo.multitaskSpecified
        toAppInfo.classicMode = fromApp.appInfo.classicMode

        toAppInfo.remark = fromApp.appInfo.remark
        toAppInfo.selected32BitEmulator = fromApp.appInfo.selected32BitEmulator
        toAppInfo.lastLaunched = fromApp.appInfo.lastLaunched

        toAppInfo.autoSaveDisabled = wasDisabled
        if !wasDisabled { toAppInfo.save() }
    }
}
