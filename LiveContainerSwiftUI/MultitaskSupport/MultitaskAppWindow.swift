//
//  MultitaskAppWindow.swift
//  LiveContainer
//
//  Created by s s on 2025/5/17.
//
import SwiftUI

@available(iOS 16.1, *)
struct MultitaskAppInfo {
    let windowID = UUID().uuidString
    let displayName: String
    let dataUUID: String
    let bundleId: String
    let preferMinimalWindowControls: Bool
}

@available(iOS 16.1, *)
@objc class MultitaskWindowManager: NSObject {
    @Environment(\.openWindow) static var openWindow
    private struct Window {
        let app: MultitaskAppInfo
        var pendingURL: String?
        var pidCallback: ((NSNumber, Error?) -> Void)?
        var activationID: String?
        var initialized = false
    }
    @MainActor private static var windows: [String: Window] = [:]
    @TaskLocal private static var openingWindow: (app: MultitaskAppInfo, activationID: String)?

    // UIKit asks for the style before SwiftUI builds MultitaskAppWindow.
    // Carry this guest's choice on its own activation, including concurrent opens.
    @MainActor private static func openGuestWindow(_ app: MultitaskAppInfo) {
        let activationID = UUID().uuidString
        windows[app.windowID]?.activationID = activationID
        $openingWindow.withValue((app, activationID)) {
            openWindow(id: "appView", value: app.windowID)
        }
    }

    @objc static func prepareGuestWindowActivity(_ activity: NSUserActivity) -> String? {
        guard let openingWindow else { return nil }
        activity.addUserInfoEntries(from: [SceneDelegate.guestWindowControlsKey: openingWindow.app.preferMinimalWindowControls])
        return openingWindow.activationID
    }

    @MainActor @objc(guestWindowActivationFailed:error:)
    static func activationFailed(_ activationID: String, error: Error) {
        // A delayed failure of a previous focus request cannot discard a newer URL.
        guard let (id, window) = windows.first(where: { $0.value.activationID == activationID }) else { return }
        if window.initialized {
            windows[id]?.pendingURL = nil
            windows[id]?.activationID = nil
        } else {
            windows.removeValue(forKey: id)
            window.pidCallback?(0, error)
        }
    }
    
    @MainActor @objc class func openAppWindow(displayName: String, dataUUID: String, bundleId: String, launchURL: String?,
                                               preferMinimalWindowControls: Bool, pidCallback: ((NSNumber, Error?) -> Void)?) {
        guard !windows.values.contains(where: { $0.app.dataUUID == dataUUID }) else {
            pidCallback?(0, "lc.container.inUse".loc)
            return
        }
        DataManager.shared.model.enableMultipleWindow = true
        let app = MultitaskAppInfo(displayName: displayName, dataUUID: dataUUID, bundleId: bundleId,
                                   preferMinimalWindowControls: preferMinimalWindowControls)
        windows[app.windowID] = Window(app: app, pendingURL: launchURL, pidCallback: pidCallback)
        openGuestWindow(app)
    }

    @MainActor static func appInfo(for id: String) -> MultitaskAppInfo? {
        windows[id]?.app
    }

    @MainActor static func takeLaunchURL(for id: String) -> String? {
        let url = windows[id]?.pendingURL
        windows[id]?.pendingURL = nil
        return url
    }

    @MainActor static func didInitialize(_ app: MultitaskAppInfo, pid: Int32, error: Error?) {
        let callback = windows[app.windowID]?.pidCallback
        windows[app.windowID]?.pidCallback = nil
        windows[app.windowID]?.initialized = true
        windows[app.windowID]?.activationID = nil
        callback?(NSNumber(value: pid), error)
    }

    @MainActor static func didExit(_ app: MultitaskAppInfo) {
        let window = windows.removeValue(forKey: app.windowID)
        window?.pidCallback?(0, CancellationError())
    }

    @MainActor @objc class func openExistingAppWindow(dataUUID: String, urlScheme: String? = nil) -> Bool {
        guard MultitaskManager.isUsing(container: dataUUID),
              let app = windows.values.first(where: { $0.app.dataUUID == dataUUID })?.app else { return false }
        if let urlScheme { windows[app.windowID]?.pendingURL = urlScheme }
        openGuestWindow(app)
        return true
    }
}

@available(iOS 16.1, *)
struct AppSceneViewSwiftUI: UIViewControllerRepresentable {
    @Binding var show: Bool
    let app: MultitaskAppInfo
    let onAppInitialize: (Int32, Error?) -> Void
    let onExit: (Bool) -> Void
    
    class Coordinator: NSObject, AppSceneViewControllerDelegate {
        let onExit: (Bool) -> Void
        let onAppInitialize: (Int32, Error?) -> Void
        let windowID: String
        init(windowID: String, onAppInitialize: @escaping (Int32, Error?) -> Void, onExit: @escaping (Bool) -> Void) {
            self.windowID = windowID
            self.onAppInitialize = onAppInitialize
            self.onExit = onExit
        }
        
        func appSceneVCAppDidExit(_ vc: AppSceneViewController!) {
            onExit(vc.maintenanceStopRequested)
        }
        
        func appSceneVC(_ vc: AppSceneViewController!, didInitializeWithError error: (any Error)!) {
            DispatchQueue.main.async {
                self.onAppInitialize(vc.pid, error)
                if error != nil {
                    vc.appTerminationCleanUp()
                    return
                }
                (vc.view.window?.windowScene?.statusBarManager as? LCStatusBarManager)?.nativeWindowViewController = vc
            }
        }
        
        func appSceneVCWillActivateScene(_ vc: AppSceneViewController!) {
            vc.updateSettings { settings in
                guard let settings else { return }
                let defaultInsets = vc.view.window?.safeAreaInsets ?? .zero
                settings.peripheryInsets = defaultInsets
                settings.safeAreaInsetsPortrait = defaultInsets
                settings.deviceOrientation = UIDevice.current.orientation
                settings.setInterfaceOrientation(UIApplication.shared.statusBarOrientation)
                if(settings.interfaceOrientation().isLandscape) {
                    settings.setFrame(CGRect(x: 0, y: 0, width: vc.view.frame.size.height, height: vc.view.frame.size.width))
                } else {
                    settings.setFrame(CGRect(x: 0, y: 0, width: vc.view.frame.size.width, height: vc.view.frame.size.height))
                }
            }
            // fix live resize
            vc.contentView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        }
        
        func appSceneVC(_ vc: AppSceneViewController!, didUpdateFrom settings: UIMutableApplicationSceneSettings!, transitionContext context: Any!, lifecycleActionType actionType: UInt32) {
            settings.interruptionPolicy = 0
            //settings.peripheryInsets = vc.view.window?.safeAreaInsets ?? .zero
            vc.presenter.scene.updateSettings(settings, withTransitionContext: context, completion: nil)
            // Deliver a foreground request only to the window that was activated.
            if actionType == 2 {
                DispatchQueue.main.async {
                    if let url = MultitaskWindowManager.takeLaunchURL(for: self.windowID) {
                        vc.openURLScheme(url)
                    }
                }
            }
        }
    }
    
    func makeCoordinator() -> Coordinator {
        Coordinator(windowID: app.windowID, onAppInitialize: onAppInitialize, onExit: { maintenance in
            onExit(maintenance)
            show = false
        })
    }
    
    func makeUIViewController(context: Context) -> UIViewController {
        let url = MultitaskWindowManager.takeLaunchURL(for: app.windowID)
        return AppSceneViewController(bundleId: app.bundleId, dataUUID: app.dataUUID, launchURL: url, delegate: context.coordinator)
    }
    
    func updateUIViewController(_ vc: UIViewController, context _: Context) {
        if let vc = vc as? AppSceneViewController {
            if !show {
                vc.terminate()
            }
        }
    }

    static func dismantleUIViewController(_ controller: UIViewController, coordinator: Coordinator) {
        if let vc = controller as? AppSceneViewController, vc.pid == 0 {
            vc.appTerminationCleanUp()
        }
    }
}

@available(iOS 16.1, *)
struct MultitaskAppWindow: View {
    @State var show = true
    @State var pid = 0
    @State var appInfo: MultitaskAppInfo? = nil
    @State var errorMessage: String? = nil
    @State private var hasScheduledAutoClose = false
    @State private var didRequestManualClose = false
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @Environment(\.openWindow) var openWindow
    @AppStorage("LCMultitaskMode", store: LCUtils.appGroupUserDefault) var multitaskMode: MultitaskMode = .virtualWindow
    @AppStorage("LCSkipTerminatedScreen", store: LCUtils.appGroupUserDefault) var skipTerminatedScreen = false
    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)
    init(id: String) {
        guard let appInfo = MultitaskWindowManager.appInfo(for: id) else {
            return
        }
        _appInfo = State(initialValue: appInfo)
    }
    
    var body: some View {
        let isVirtualWindowMode = multitaskMode == .virtualWindow
        if show, let appInfo {
            GeometryReader { _ in
                AppSceneViewSwiftUI(show: $show, app: appInfo, onAppInitialize: { pid, error in
                    if let error {
                        self.errorMessage = error.localizedDescription
                    } else {
                        self.pid = Int(pid)
                    }
                    MultitaskWindowManager.didInitialize(appInfo, pid: pid, error: error)
                }, onExit: { maintenance in
                    MultitaskWindowManager.didExit(appInfo)
                    if maintenance { requestSceneDestruction(isManual: true) }
                })
                .background(.black)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea(.all, edges: .all)
            .navigationTitle(Text("\(appInfo.displayName) - \(String(pid))"))
            .onReceive(pub) { out in
                if let scene1 = sceneDelegate.windowScene, let scene2 = out.object as? UIWindowScene, scene1 === scene2 {
                    MultitaskWindowManager.didExit(appInfo)
                    show = false
                }
            }
            
        } else if skipTerminatedScreen && isVirtualWindowMode, appInfo != nil {
            Color.clear
                .ignoresSafeArea(.all, edges: .all)
                .onAppear {
                    guard !didRequestManualClose else { return }
                    if let appInfo {
                        MultitaskRelaunchManager.scheduleRelaunchIfNeeded(bundleId: appInfo.bundleId, dataUUID: appInfo.dataUUID, isManualTermination: false)
                    }
                    if !hasScheduledAutoClose {
                        hasScheduledAutoClose = true
                        DispatchQueue.main.async {
                            requestSceneDestruction(isManual: false)
                        }
                    }
                }
        } else {
            VStack {
                Text("lc.multitaskAppWindow.appTerminated".loc)
                    .font(.largeTitle)
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(.body, design: .monospaced))
                    Button("lc.common.copy".loc) {
                        UIPasteboard.general.string = errorMessage
                        requestSceneDestruction(isManual: true)
                    }
                    .buttonStyle(.bordered)
                }
                Button("lc.common.close".loc) {
                    requestSceneDestruction(isManual: true)
                }
                .buttonStyle(.bordered)
            }.onAppear {
                // appInfo == nil indicates this is the first scene opened in this launch. We don't want this so we open lc's main scene and close this view
                // however lc's main view may already be starting in another scene so we wait a bit before opening the main view
                // also we have to keep the view open for a little bit otherwise lc will be killed by iOS
                if appInfo == nil {
                    if SceneDelegate.mainWindowScene != nil {
                        requestSceneDestruction()
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                            if SceneDelegate.mainWindowScene == nil {
                                openWindow(id: "Main")
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                requestSceneDestruction()
                            }
                        }
                    }
                }
            }
        }
    }
    
    private func requestSceneDestruction(isManual: Bool = false) {
        if isManual {
            didRequestManualClose = true
        }
        guard let session = sceneDelegate.windowScene?.session else { return }
        UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { error in
            print(error)
        }
    }
}

@objcMembers
class MultitaskRelaunchManager: NSObject {
    private static var pendingKeys: Set<String> = []
    private static let pendingLock = NSLock()
    
    static func scheduleRelaunchIfNeeded(bundleId: String, dataUUID: String, isManualTermination: Bool) {
        let defaults = LCUtils.appGroupUserDefault
        let multitaskMode = MultitaskMode(rawValue: defaults.integer(forKey: "LCMultitaskMode")) ?? .virtualWindow
        guard defaults.bool(forKey: "LCSkipTerminatedScreen"),
              defaults.bool(forKey: "LCRestartTerminatedApp"),
              multitaskMode == .virtualWindow,
              !isManualTermination else { return }
        
        let key = "\(bundleId)#\(dataUUID)"
        guard markPendingIfNeeded(key: key) else { return }
        
        Task {
            defer { clearPending(key: key) }
            try? await Task.sleep(nanoseconds: 500_000_000)
            await relaunchApp(bundleId: bundleId, dataUUID: dataUUID)
        }
    }
    
    private static func markPendingIfNeeded(key: String) -> Bool {
        pendingLock.lock()
        defer { pendingLock.unlock() }
        if pendingKeys.contains(key) {
            return false
        }
        pendingKeys.insert(key)
        return true
    }
    
    private static func clearPending(key: String) {
        pendingLock.lock()
        pendingKeys.remove(key)
        pendingLock.unlock()
    }
    
    @MainActor private static func relaunchApp(bundleId: String, dataUUID: String) async {
        guard let appModel = lookupAppModel(bundleId: bundleId, dataUUID: dataUUID),
              let lastLaunch = appModel.appInfo.lastLaunched, lastLaunch.distance(to: .now) > 2
        else {
            return
        }
        
        do {
            try await appModel.runApp(multitask: true, containerFolderName: dataUUID)
        } catch {
            print("Failed to restart \(bundleId): \(error)")
        }
    }
    
    @MainActor private static func lookupAppModel(bundleId: String, dataUUID: String) -> LCAppModel? {
        let sharedModel = DataManager.shared.model
        let matches: (LCAppModel) -> Bool = { app in
            app.appInfo.relativeBundlePath == bundleId && app.uiContainers.contains { $0.folderName == dataUUID }
        }
        return sharedModel.apps.first(where: matches) ?? sharedModel.hiddenApps.first(where: matches)
    }
}
