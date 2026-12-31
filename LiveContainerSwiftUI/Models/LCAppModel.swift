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
    private var observer : NSKeyValueObservation?
    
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
    @nonobjc
    func runApp(multitask: Bool? = nil, containerFolderName : String? = nil, bundleIdOverride : String? = nil, urlStr : String? = nil, forceJIT: Bool? = nil,
                stopMultitaskGuests: Bool = false) async throws{
        if isAppRunning {
            return
        }
        
        let timingEnabled = LCDebugLog.isEnabled()
        let launchStart = timingEnabled ? ProcessInfo.processInfo.systemUptime : 0
        if uiContainers.isEmpty {
            let newName = NSUUID().uuidString
            let newContainer = LCContainer(folderName: newName, name: newName, isShared: uiIsShared)
            uiContainers.append(newContainer)
            if uiSelectedContainer == nil {
                uiSelectedContainer = newContainer;
            }
            appInfo.containers = uiContainers;
            newContainer.makeLCContainerInfoPlist(appIdentifier: appInfo.bundleIdentifier()!, keychainGroupId: Int.random(in: 0..<SharedModel.keychainAccessGroupCount))
            appInfo.dataUUID = newName
            uiDefaultDataFolder = newName
        }
        if let containerFolderName {
            uiSelectedContainer = uiContainers.first { $0.folderName == containerFolderName } ?? uiSelectedContainer
        }
        let currentDataFolder = containerFolderName ?? uiSelectedContainer?.folderName
        
        let classicMode = appInfo.defaultClassicMode
        let multitask = classicMode == 0 ? (multitask ?? shouldLaunchInMultitaskMode) : false
        
        if MultitaskManager.isMultitasking() || multitask,
           let currentDataFolder {
            if await bringExistingMultitaskWindowIfNeeded(dataUUID: currentDataFolder, urlScheme: urlStr) {
                return
            }
            
        }
        
        // this is rerouted to bringing app to front, so not needed here?
//        if(MultitaskManager.isUsing(container: uiSelectedContainer!.folderName)) {
//            throw "lc.container.inUse".loc + "\n MultiTask"
//        }
        
        // if the selected container is in use (either other lc or multitask), open the host lc associated with it
        if
            let fn = uiSelectedContainer?.folderName,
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
                    LCUtils.appGroupUserDefault.set(uiSelectedContainer?.folderName, forKey: "LCLaunchExtensionContainerName")
                    if let urlStr {
                        LCUtils.appGroupUserDefault.set(urlStr, forKey: "LCLaunchExtensionLaunchURL")
                    }
                    LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                    var launchURLComp = URLComponents()
                    launchURLComp.scheme = freeScheme
                    launchURLComp.host = "livecontainer-launch"
                    var queryItems: [URLQueryItem] = []
                    if let bundlePath = self.appInfo.relativeBundlePath {
                        queryItems.append(URLQueryItem(name: "bundle-name", value: bundlePath))
                    }
                    if let folderName = uiSelectedContainer?.folderName {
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
        
        await MainActor.run {
            isAppRunning = true
        }
        defer {
            Task { await MainActor.run {
                isAppRunning = false
            }}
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
        
        if let bundleIdOverride {
            UserDefaults.standard.set(bundleIdOverride, forKey: "selected")
        } else {
            UserDefaults.standard.set(self.appInfo.relativeBundlePath, forKey: "selected")
        }
        if let urlStr {
            UserDefaults.standard.setValue(urlStr, forKey: "launchAppUrlScheme")
        }
        UserDefaults.standard.set(uiSelectedContainer?.folderName, forKey: "selectedContainer")
        
        var jitNeeded = appInfo.isJITNeeded || appInfo.is32bit
        if let forceJIT {
            jitNeeded = forceJIT
        }
#if targetEnvironment(simulator)
        jitNeeded = false
#endif
        if jitNeeded {
            if multitask, #available(iOS 17.4, *) {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    LCUtils.launchMultitaskGuestApp(appInfo.displayName(), preferMinimalWindowControls: appInfo.preferMinimalWindowControls) { pidNumber, error in
                        if let error {
                            continuation.resume(throwing: error)
                            return
                        }
                        guard let pidNumber = pidNumber else {
                            continuation.resume(throwing: "Failed to obtain PID from LiveProcess")
                            return
                        }
                        Task {
                            if let scriptData = self.jitLaunchScriptJs, !scriptData.isEmpty {
                                await self.delegate?.jitLaunch(withPID: pidNumber.intValue, withScript: scriptData, appName: self.appInfo.displayName())
                            } else {
                                await self.delegate?.jitLaunch(withPID: pidNumber.intValue, withScript: nil, appName: self.appInfo.displayName())
                            }
                            continuation.resume()
                        }
                    }
                }
            } else {
                // Non-multitask JIT flow remains unchanged
                if let scriptData = jitLaunchScriptJs, !scriptData.isEmpty {
                    await delegate?.jitLaunch(withScript: scriptData, appName: self.appInfo.displayName(), classicMode: classicMode)
                } else {
                    await delegate?.jitLaunch(appName: self.appInfo.displayName(), classicMode: classicMode)
                }
            }
        } else if multitask, #available(iOS 16.0, *) {
            try await LCUtils.launchMultitaskGuestApp(appInfo.displayName(), preferMinimalWindowControls: appInfo.preferMinimalWindowControls)
        } else {
            if #available(iOS 26.0, *), FileManager.default.fileExists(atPath: "\(appInfo.bundlePath()!)/Frameworks/MetalANGLE.framework/MetalANGLE") {
                let fileContents = "\(appInfo.bundlePath()!)/Frameworks/MetalANGLE.framework/MetalANGLE".data(using: .utf8)
                let fileURL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("preloadLibraries.txt")
                try fileContents?.write(to: fileURL)
            }
            LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
        }
        
        // Record the launch time
        appInfo.lastLaunched = Date()

        await MainActor.run {
            isAppRunning = false
        }
    }
    
    func forceResign() async throws {
        if isAppRunning {
            return
        }
        isAppRunning = true
        defer {
            Task{ await MainActor.run {
                self.isAppRunning = false
            }}

        }
        try await signApp(force: true)
    }
    
    func signApp(force: Bool = false) async throws {
        try await signApp(appInfo, force: force)

        guard !appInfo.dontInjectTweakLoader || !appInfo.dontLoadTweakLoader else { return }
        guard let tweakFolder = appInfo.tweakFolder else { return }
        let root = appInfo.isShared ? LCPath.lcGroupTweakPath : LCPath.tweakPath
        try await LCUtils.signTweaks(tweakFolderUrl: root.appendingPathComponent(tweakFolder), force: force) { _ in
            Task { await MainActor.run { self.isSigningInProgress = true } }
        }
        try await LCUtils.signTweaks(tweakFolderUrl: LCPath.tweakPath, force: force) { _ in
            Task { await MainActor.run { self.isSigningInProgress = true } }
        }
    }

    @MainActor @nonobjc func updatePlugins(importing urls: [URL] = [], removing paths: [String] = [], options: LCPluginPreparation.Options? = nil,
                                  importAction: LCPluginPreparation.ImportAction = .add) async throws {
        guard !(appInfo is BuiltInSideStoreAppInfo), !isAppRunning, !isSigningInProgress else {
            throw LCPluginError("应用正在处理中或不支持修改插件。")
        }
        for container in appInfo.containers where urls.isEmpty {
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
        var folders = Set(appInfo.containers.map(\.folderName))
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

    private func signApp(_ info: LCAppInfo, force: Bool) async throws {
        var signError : String? = nil
        var signSuccess = false
        LCDebugLog.record("sign start bundle=\(info.bundleIdentifier() ?? "unknown") path=\(info.bundlePath()) force=\(force) patch=\(info.info()["LCPatchRevision"] ?? "none")", category: "Signing")
        defer {
            Task{ await MainActor.run {
                self.isSigningInProgress = false
                self.observer?.invalidate()
                self.observer = nil
            }}
        }
        
        await withUnsafeContinuation({ c in
            info.patchExecAndSignIfNeed(completionHandler: { success, error in
                signError = error;
                signSuccess = success;
                LCDebugLog.record("sign callback bundle=\(info.bundleIdentifier() ?? "unknown") success=\(success) error=\(error ?? "none")", category: "Signing")
                c.resume()
            }, progressHandler: { signProgress in
                guard let signProgress else {
                    return
                }
                DispatchQueue.main.async {
                    self.isSigningInProgress = true
                }
                self.observer = signProgress.observe(\.fractionCompleted) { p, v in
                    DispatchQueue.main.async {
                        self.signProgress = signProgress.fractionCompleted
                    }
                }
            }, forceSign: force)
        })
        LCDebugLog.record("sign finished bundle=\(info.bundleIdentifier() ?? "unknown") success=\(signSuccess) error=\(signError ?? "none")", category: "Signing")
        if !signSuccess {
            throw signError?.loc ?? "应用签名失败，未返回错误详情。"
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
        supportedLanguages = []
        guard let bundlePath = appInfo.bundlePath() else {
            return
        }
        let fileURLs = try fm.contentsOfDirectory(at: URL(fileURLWithPath: bundlePath), includingPropertiesForKeys: nil)
        for fileURL in fileURLs {
            let attributes = try fm.attributesOfItem(atPath: fileURL.path)
            let fileType = attributes[.type] as? FileAttributeType
            if(fileType == .typeDirectory && fileURL.lastPathComponent.hasSuffix(".lproj")) {
                supportedLanguages?.append(fileURL.deletingPathExtension().lastPathComponent)
            }
        }
        
    }
    
    func bringExistingMultitaskWindowIfNeeded(dataUUID: String, urlScheme: String?) async -> Bool {
        guard #available(iOS 16.0, *) else { return false }
        return await MainActor.run {
            if let urlScheme {
                UserDefaults.standard.setValue(urlScheme, forKey: "launchAppUrlScheme")
            }
            var found = false
            if #available(iOS 16.1, *) {
                found = MultitaskWindowManager.openExistingAppWindow(dataUUID: dataUUID)
            }
            if !found {
                found = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: dataUUID)
            }
            if let urlScheme, !found  {
                UserDefaults.standard.removeObject(forKey: "launchAppUrlScheme")
            }
            return found
        }
    }
    
    @objc
    static func copy(fromApp: LCAppModel, toAppInfo: LCAppInfo) {
        // copy previous configration to new app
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
        toAppInfo.locationPermissionRequested = fromApp.appInfo.locationPermissionRequested
        toAppInfo.locationPermissionDenied = fromApp.appInfo.locationPermissionDenied
        toAppInfo.dontInjectTweakLoader = fromApp.appInfo.dontInjectTweakLoader
        toAppInfo.hideLiveContainer = fromApp.appInfo.hideLiveContainer
        toAppInfo.dontLoadTweakLoader = fromApp.appInfo.dontLoadTweakLoader
        toAppInfo.doUseLCBundleId = fromApp.appInfo.doUseLCBundleId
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

        toAppInfo.lastLaunched = fromApp.appInfo.lastLaunched

        toAppInfo.autoSaveDisabled = false
        toAppInfo.save()
    }
}
