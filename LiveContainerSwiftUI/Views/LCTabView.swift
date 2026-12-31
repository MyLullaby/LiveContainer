//
//  TabView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI

struct LCTabView: View {
    @State private var showHiddenAppsPage = false
    @State var errorShow = false
    @State var crashReportShow = false
    @State var errorInfo = ""
    
    @EnvironmentObject var sharedModel : SharedModel
    @EnvironmentObject var sceneDelegate: SceneDelegate
    @State var shouldToggleMainWindowOpen = false
    @Environment(\.scenePhase) var scenePhase
    @StateObject var downloadHelper = DownloadHelper()
    @StateObject private var addOnControllers = LCTabControllerStore()
    @AppStorage("LCShowTweaksTab", store: LCUtils.appGroupUserDefault) private var showTweaksTab = false
    @AppStorage("LCSpringBoardMode", store: LCUtils.appGroupUserDefault) private var springBoardMode = true
    @State private var springBoardModalTab: String? = nil

    let pub = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification)
    
    var body: some View {
        tabRoot

        .onChange(of: springBoardMode) { isSB in
            if isSB {
                springBoardModalTab = nil
                sharedModel.selectedTab = "apps"
            }
        }
        .downloadAlert(helper: downloadHelper)
        .environmentObject(downloadHelper)
        .sheet(isPresented: $showHiddenAppsPage) {
            LCAppListView()
                .downloadAlert(helper: downloadHelper)
                .environmentObject(downloadHelper)
        }
        .alert("lc.common.error".loc, isPresented: $errorShow){
            Button("lc.common.ok".loc, action: {
            })
            Button("lc.common.copy".loc, action: {
                copyError()
            })
        } message: {
            Text(errorInfo)
        }
        .sheet(isPresented: $crashReportShow) {
            NavigationView {
                ScrollView {
                    Text(errorInfo)
                        .font(.system(size: 12).monospaced())
                        .fixedSize(horizontal: false, vertical: false)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        if #available(iOS 16.0, *) {
                            if let log = UserDefaults.lcShared().url(forKey: "LC32BitTranslationLayerLogFile") {
                                ShareLink(item: log)
                            } else {
                                ShareLink(item: errorInfo)
                            }
                        } else {
                            Button("lc.common.copy".loc) {
                                copyError()
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("lc.common.ok".loc, action: {
                            crashReportShow = false
                        })
                    }
                }
                .navigationTitle("lc.common.error".loc)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .task {
            closeDuplicatedWindow()
            checkLastLaunchError()
            checkTeamId()
            checkAndSaveBundleId()
            checkGetTaskAllow()
            checkPrivateContainerBookmark()
        }
        .onReceive(pub) { out in
            if let scene1 = sceneDelegate.window?.windowScene, let scene2 = out.object as? UIWindowScene, scene1 == scene2 {
                if shouldToggleMainWindowOpen {
                    DataManager.shared.model.mainWindowOpened = false
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.InstallAppNotification)) { notification in
            if let info = notification.object as? [String: Any], let url = info["url"] as? URL {
                openAppsPage(.install(url))
            }
        }
        .onOpenURL { url in
            NSLog("[LC][RTL] onOpenURL fired: %@", url.absoluteString)
            dispatchURL(url: url)
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                Task.detached {
                    LCDebugLog.refreshICloudSyncFromHostDefaults()
                }
            case .inactive, .background:
                Task.detached {
                    try? LCDebugLog.syncToICloudNow()
                }
            @unknown default:
                break
            }
        }
    }

    @ViewBuilder
    private var tabRoot: some View {
        Group {
            if springBoardMode {
                LCAppListView()
                    .onChange(of: sharedModel.selectedTab) { newTab in
                        if newTab == "sources" || newTab == "settings" || newTab == "tweaks" {
                            springBoardModalTab = newTab
                        } else if newTab == "apps" {
                            springBoardModalTab = nil
                        }
                    }
                    .sheet(isPresented: Binding(
                        get: { springBoardModalTab != nil },
                        set: { presented in
                            if !presented { springBoardModalTab = nil }
                        }
                    ), onDismiss: {
                        if sharedModel.selectedTab != "apps" {
                            sharedModel.selectedTab = "apps"
                        }
                    }) {
                        if let tab = springBoardModalTab {
                            Group {
                                switch tab {
                            case "sources":
                                LCSourcesView()
                            case "tweaks":
                                LCTweaksView()
                            case "settings":
                                LCSettingsView()
                            case "apps":
                                EmptyView()
                                default:
                                    EmptyView()
                                }
                            }
                            .environmentObject(sharedModel)
                            .environmentObject(downloadHelper)
                        }
                    }
            } else {
                TabView(selection: $sharedModel.selectedTab) {
                    ForEach(sharedModel.visibleTabs) { tab in
                        tabContent(tab)
                            .tabItem {
                                Label(tab.title, systemImage: tab.systemImage)
                            }
                            .badge(sharedModel.tabBadges[tab.id].map { Text(verbatim: $0) })
                            .tag(tab.id)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func tabContent(_ tab: LCTab) -> some View {
        switch tab.id {
        case "apps":
            LCAppListView()
        case "tweaks":
            LCTweaksView()
        case "settings":
            LCSettingsView()
        default:
            if let item = tab.addOnItem {
                LCTabBarItemView(item: item, controllers: addOnControllers)
                    .ignoresSafeArea(.container)
            }
        }
    }
    
    func dispatchURL(url: URL) {
        if url.host == "stop-guest" {
            if let request = LCSharedUtils.takeGuestStopRequest(url), let source = request["source"],
               let container = request["container"] {
                if #available(iOS 16.0, *) {
                    _ = AppSceneViewController.stopForMaintenance(container: container)
                }
                if let returnURL = URL(string: "\(source)://resume-guest-maintenance") {
                    UIApplication.shared.open(returnURL)
                }
            }
            return
        }
        let returnResult = LCSharedUtils.handleReturnToLibraryURL(url)
        NSLog("[LC][RTL] dispatchURL result=%@ url=%@", String(describing: returnResult), url.absoluteString)
        if returnResult != .notHandled {
            sharedModel.selectedTab = "apps"
            if returnResult == .showAppList, sharedModel.multiLCStatus != 2,
               let value = LCUtils.appGroupUserDefault.string(forKey: "LCPluginPendingImportURL") {
                var components = URLComponents(string: "livecontainer://import-plugin")!
                components.queryItems = [URLQueryItem(name: "url", value: value)]
                sharedModel.deepLink = components.url
                LCUtils.appGroupUserDefault.removeObject(forKey: "LCPluginPendingImportURL")
            } else if returnResult == .showAppList, LCSharedUtils.pendingShareURL() != nil {
                sharedModel.deepLink = url
            }
            if #available(iOS 16.0, *) {
                MultitaskDockManager.shared.minimizeAllWindows()
            }
            NSLog("[LC][RTL] switched to apps tab")
            // .restart terminates this process, so nothing is left to update.
            return
        }
        repeat {
            if url.isFileURL {
                openAppsPage(.open(url))
                break
            }
            if url.scheme?.lowercased() == "sidestore" {
                openAppsPage(.open(url))
                break
            }
            
            guard let host = url.host?.lowercased() else {
                return
            }
            
            switch host {
            case "livecontainer-launch", "guest-route", "install", "import-plugin", "open-web-page", "open-url":
                openAppsPage(.open(url))
            case "certificate":
                sharedModel.selectedTab = "settings"
                sharedModel.settingsDeepLink = url
            case "source":
                sharedModel.selectedTab = "sources"
            default:
                return
            }
            
        } while(false)

        sharedModel.deepLink = url
    }

    private func openAppsPage(_ request: SharedModel.AppRequest) {
        sharedModel.appRequest = request
        if sharedModel.tabLayout.isVisible("apps") {
            sharedModel.selectedTab = "apps"
        } else {
            showHiddenAppsPage = true
        }
    }
    
    func closeDuplicatedWindow() {
        if let session = sceneDelegate.window?.windowScene?.session, DataManager.shared.model.mainWindowOpened {
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { e in
                print(e)
            }
        } else {
            shouldToggleMainWindowOpen = true
        }
        DataManager.shared.model.mainWindowOpened = true
    }
    
    func checkLastLaunchError() {
        var errorStr = UserDefaults.standard.string(forKey: "error")
        
        if errorStr == nil && UserDefaults.standard.bool(forKey: "SigningInProgress") {
            errorStr = "lc.signer.crashDuringSignErr".loc
            UserDefaults.standard.removeObject(forKey: "SigningInProgress")
        }
        
        guard let errorStr else {
            return
        }
        LCDebugLog.record("launch-error: \(errorStr)", category: "Crash")
        UserDefaults.standard.removeObject(forKey: "error")
        errorInfo = errorStr
        crashReportShow = true
    }
    
    func copyError() {
        UIPasteboard.general.string = errorInfo
    }
    
    func checkTeamId() {
        if let certificateTeamId = UserDefaults.standard.string(forKey: "LCCertificateTeamId") {
            if DataManager.shared.model.multiLCStatus != 2 {
                return
            }
            
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if certificateTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
            return
        }
        
        guard let currentTeamId = LCSharedUtils.teamIdentifier() else {
            print("Failed to determine team id.")
            return
        }
        
        if DataManager.shared.model.multiLCStatus == 2 {
            guard let primaryLCTeamId = Bundle.main.infoDictionary?["PrimaryLiveContainerTeamId"] as? String else {
                print("Unable to find PrimaryLiveContainerTeamId")
                return
            }
            if currentTeamId != primaryLCTeamId {
                errorInfo = "lc.settings.multiLC.teamIdMismatch".loc
                errorShow = true
                return
            }
        }
        UserDefaults.standard.set(currentTeamId, forKey: "LCCertificateTeamId")
    }
    
    func checkAndSaveBundleId() {
        let scheme = UserDefaults.lcAppUrlScheme() ?? ""
        if !scheme.isEmpty {
            LCUtils.appGroupUserDefault.set(Bundle.main.bundleIdentifier, forKey: "LCBundleID.\(scheme)")
        }

        if UserDefaults.standard.bool(forKey: "LCBundleIdChecked") {
            return
        }
        
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "application-identifier" as CFString, nil), let appIdentifier = value.takeRetainedValue() as? String else {
            errorInfo = "Unable to determine application-identifier"
            errorShow = true
            return
        }
        
        guard let bundleId = Bundle.main.bundleIdentifier else {
            return
        }
        
        var correctBundleId = ""
        if appIdentifier.count > 11 {
            let startIndex = appIdentifier.index(appIdentifier.startIndex, offsetBy: 11)
            correctBundleId = String(appIdentifier[startIndex...])
        }
        
        if(bundleId != correctBundleId) {
            errorInfo = "lc.settings.bundleIdMismatch %@ %@".localizeWithFormat(bundleId, correctBundleId)
            errorShow = true
        }
        UserDefaults.standard.set(true, forKey: "LCBundleIdChecked")
    }
    
    func checkGetTaskAllow() {
        let task = SecTaskCreateFromSelf(nil)
        guard let value = SecTaskCopyValueForEntitlement(task, "get-task-allow" as CFString, nil), (value.takeRetainedValue() as? NSNumber)?.boolValue ?? false else {
            errorInfo = "lc.settings.notDevCert".loc
            errorShow = true
            return
        }
    }
    
    func checkPrivateContainerBookmark() {
        if sharedModel.multiLCStatus == 2 {
            return
        }
        if LCUtils.appGroupUserDefault.object(forKey: "LCLaunchExtensionPrivateDocBookmark") != nil {
            return
        }
        
        guard let bookmark = LCUtils.bookmark(for: LCPath.docPath) else {
            errorInfo = "Failed to create bookmark for Documents folder?"
            errorShow = true
            return
        }
        LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionPrivateDocBookmark")
    }
}
