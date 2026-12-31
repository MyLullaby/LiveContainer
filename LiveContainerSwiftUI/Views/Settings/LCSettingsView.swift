//
//  LCSettingsView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import CoreImage
import ImageIO
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

enum JITEnablerType : Int, CaseIterable, Identifiable {
    var id: Int { rawValue }
    case SideJITServer = 0
    case StikJIT = 1
    case JITStreamerEBLegacy = 2
    case StikJITLC = 3
    case SideStore = 4
    case StosDebug = 5
    case StosDebugLC = 6
    
    var displayName: String {
        switch self {
        case .StikJIT: "StikDebug"
        case .StikJITLC: "StikDebug (Another LiveContainer/Multitask)"
        case .StosDebug: "StosDebug"
        case .StosDebugLC: "StosDebug (Another LiveContainer/Multitask)"
        case .SideStore: "SideStore"
        case .JITStreamerEBLegacy: "JitStreamer-EB (Relaunch)"
        case .SideJITServer: "SideJITServer/JITStreamer 2.0"
        }
    }
}

struct LCSettingsView: View {
    @State var errorShow = false
    @State var errorInfo = ""
    @State var successShow = false
    @State var successInfo = ""

    @State private var certificateDataFound = false
    
    @StateObject private var certificateImportAlert = YesNoHelper()
    @StateObject private var certificateImportFromBuiltInSideStoreAlert = YesNoHelper()
    @StateObject private var certificateRemoveAlert = YesNoHelper()
    @StateObject private var certificateImportFileAlert = AlertHelper<URL>()
    @StateObject private var certificateImportPasswordAlert = InputHelper()
    
    @AppStorage("LCFrameShortcutIcons") var frameShortIcon = false
    @AppStorage("LCSwitchAppWithoutAsking") var silentSwitchApp = false
    @AppStorage("LCOpenWebPageWithoutAsking") var silentOpenWebPage = false
    @AppStorage("LCDontSignApp", store: LCUtils.appGroupUserDefault) var dontSignApp = false
    @AppStorage("LCStrictHiding", store: LCUtils.appGroupUserDefault) var strictHiding = false
    @AppStorage("LCRequireAuthenticationToShowHiddenApps", store: LCUtils.appGroupUserDefault) var requireAuthenticationToShowHiddenApps = true
    @AppStorage("dynamicColors", store: LCUtils.appGroupUserDefault) var dynamicColors = true
    @AppStorage("LCIconStyle", store: LCUtils.appGroupUserDefault) var iconStyle = 0
    @AppStorage("LCShowTweaksTab", store: LCUtils.appGroupUserDefault) var showTweaksTab = false
    @AppStorage("LCSpringBoardMode", store: LCUtils.appGroupUserDefault) var springBoardMode = true
    
    @AppStorage("LCSideJITServerAddress", store: LCUtils.appGroupUserDefault) var sideJITServerAddress : String = ""
    @AppStorage("LCDeviceUDID", store: LCUtils.appGroupUserDefault) var deviceUDID: String = ""
    @AppStorage("LCJITEnablerType", store: LCUtils.appGroupUserDefault) var JITEnabler: JITEnablerType = .SideJITServer
    
    @State var store : Store = .Unknown
    
    @AppStorage("LCLoadTweaksToSelfv2") var injectToLCItelf = false
    @AppStorage("LCIgnoreJITOnLaunch") var ignoreJITOnLaunch = false
    @AppStorage("LCSelected32BitEmulator", store: LCUtils.appGroupUserDefault) var selected32BitEmulator : String = ""
    @AppStorage("LCKeepSelectedWhenQuit") var keepSelectedWhenQuit = false
    @AppStorage("LCWaitForDebugger") var waitForDebugger = false
    @AppStorage("LCSharePrivateDataWithLiveProcess") var sharePrivateDataWithLiveProcess = false
    @AppStorage("BKNoWatchdogs") var disableLiveProcessWatchdog = false
    
    @EnvironmentObject private var sharedModel : SharedModel
    
    @State private var isViewAppeared = false
    @State private var choosingICloudFolder = false
    @State private var iCloudFolderStatus: LCICloudStorageConfig.FolderStatus = .localDefault
    
    let storeName = LCUtils.getStoreName()
    
    init() {
        _certificateDataFound = State(initialValue: LCSharedUtils.certificatePassword() != nil)
        _store = State(initialValue: LCUtils.store())
    }
    
    var body: some View {
        NavigationView {
            Form {
                // Keep the App Group diagnostic available in LiveContainer2/3.
                // Those copies intentionally have multiLCStatus == 2 and do
                // not show the certificate/JIT-less section below.
                if sharedModel.multiLCStatus == 2 {
                    Section {
                        NavigationLink {
                            LCJITLessDiagnoseView()
                        } label: {
                            Text("lc.settings.jitlessDiagnose".loc)
                        }
                    } header: {
                        Text("lc.settings.jitLess".loc)
                    }
                }
                if sharedModel.multiLCStatus != 2 {
                    Section{
                        if !certificateDataFound {
                            Button {
                                Task{ await importCertificate() }
                            } label: {
                                Text("lc.settings.importCertificate".loc)
                            }
                        } else {
                            Button {
                                Task{ await removeCertificate() }
                            } label: {
                                Text("lc.settings.removeCertificate".loc)
                            }
                        }
                        if store == .AltStore || store == .SideStore {
                            Button {
                                Task{ await importCertificateFromSideStore() }
                            } label: {
                                if certificateDataFound {
                                    Text("lc.settings.refreshCertificateFromStore %@".localizeWithFormat(storeName))
                                } else {
                                    Text("lc.settings.importCertificateFromStore %@".localizeWithFormat(storeName))
                                }
                            }
                        }
                        
                        NavigationLink {
                            LCJITLessDiagnoseView()
                        } label: {
                            Text("lc.settings.jitlessDiagnose".loc)
                        }

                    } header: {
                        Text("lc.settings.jitLess".loc)
                    } footer: {
                        Text("lc.settings.jitLessDesc".loc)
                    }
                }
                if LCSharedUtils.appGroupID() != nil {
                    Section{
                        NavigationLink {
                            LCMultiLCManagementView()
                        } label: {
                            if sharedModel.multiLCStatus == 0 {
                                Text("lc.settings.multiLC".loc)
                            } else if sharedModel.multiLCStatus == 2 {
                                Text("lc.settings.multiLCIsSecond".loc)
                            }
                            
                        }
                        .disabled(sharedModel.multiLCStatus == 2)
                        
                        if(sharedModel.multiLCStatus == 2) {
                            NavigationLink {
                                LCJITLessDiagnoseView()
                            } label: {
                                Text("lc.settings.jitlessDiagnose".loc)
                            }
                        }
                    } footer: {
                        Text("lc.settings.multiLCDesc".loc)
                    }
                }
                
                if #available(iOS 16.1, *) {
                    Section {
                        NavigationLink {
                            LCMultitaskSettingView()
                        } label: {
                            Text("lc.appBanner.multitask".loc)
                        }
                    } footer: {
                        Text("lc.settings.multitaskDesc".loc)
                    }
                }
                
                Section {
                    if JITEnabler == .SideJITServer || JITEnabler == .JITStreamerEBLegacy {
                        HStack {
                            Text("lc.settings.JitAddress".loc)
                            Spacer()
                            TextField(JITEnabler == .SideJITServer ? "http://x.x.x.x:8080" : "http://[fd00::]:9172", text: $sideJITServerAddress)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    if JITEnabler == .SideJITServer {
                        HStack {
                            Text("lc.settings.JitUDID".loc)
                            Spacer()
                            TextField("", text: $deviceUDID)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    Picker(selection: $JITEnabler) {
                        ForEach(JITEnablerType.allCases) { enablerType in
                            Text(enablerType.displayName).tag(enablerType)
                        }
                    } label: {
                        Text("lc.settings.jitEnabler".loc)
                    }

                } header: {
                    Text("JIT")
                } footer: {
                    Text("lc.settings.JitDesc".loc)
                }
                
                Section {
                    Picker(selection: $selected32BitEmulator) {
                        Text("lc.common.none".loc).tag("")
                        ForEach(sharedModel.arm32EmuApps, id: \.self) { app in
                            if let relPath = app.appInfo.relativeBundlePath {
                                Text(app.appInfo.displayName()).tag(relPath)
                            }
                        }
                    } label: {
                        Text("lc.settings.selected32BitEmulator".loc)
                    }
                    NavigationLink("lc.addOns.title".loc) {
                        LCAddOnsView()
                    }
                    
                }
                
                Section{
                    NavigationLink("lc.addOns.tabs".loc) {
                        LCTabManagementView()
                    }
                    Toggle(isOn: $springBoardMode) {
                        Text("lc.settings.springBoardMode".loc)
                    }
                    NavigationLink {
                        LCWallpaperSettingsView()
                    } label: {
                        Text("lc.wallpaper.title".loc)
                    }
                    Toggle(isOn: $dynamicColors) {
                        Text("lc.settings.dynamicColors".loc)
                    }
                    Picker(selection: $iconStyle) {
                        Text("lc.settings.iconStyle.light".loc).tag(0)
                        Text("lc.settings.iconStyle.dark".loc).tag(1)
                        Text("lc.settings.iconStyle.automatic".loc).tag(2)
                    } label: {
                        Text("lc.settings.iconStyle".loc)
                    }
                    if sharedModel.multiLCStatus != 2 && !springBoardMode {
                        Toggle(isOn: $showTweaksTab) {
                            Text("lc.settings.showTweaksTab".loc)
                        }
                    }
                    
                } header: {
                    Text("lc.settings.interface".loc)
                } footer: {
                    Text("lc.settings.dynamicColors.desc".loc)
                }
                
                Section {
                    NavigationLink {
                        LCAppIconPickerView()
                    } label: {
                        HStack {
                            Text("lc.settings.appIcon".loc)
                            Spacer()
                            Text(currentAppIconDisplayName())
                                .foregroundColor(.secondary)
                        }
                    }
                }
                Section{
                    Toggle(isOn: $frameShortIcon) {
                        Text("lc.settings.FrameIcon".loc)
                    }
                } header: {
                    Text("lc.common.miscellaneous".loc)
                } footer: {
                    Text("lc.settings.FrameIconDesc".loc)
                }
                
                Section {
                    Toggle(isOn: $silentSwitchApp) {
                        Text("lc.settings.silentSwitchApp".loc)
                    }
                } footer: {
                    Text("lc.settings.silentSwitchAppDesc".loc)
                }
                
                Section {
                    Toggle(isOn: $silentOpenWebPage) {
                        Text("lc.settings.silentOpenWebPage".loc)
                    }
                } footer: {
                    Text("lc.settings.silentOpenWebPageDesc".loc)
                }
                
                Section {
                    Toggle(isOn: $requireAuthenticationToShowHiddenApps) {
                        Text("lc.settings.requireAuthenticationToShowHiddenApps".loc)
                    }
                    .onChange(of: requireAuthenticationToShowHiddenApps) { enabled in
                        if enabled {
                            sharedModel.isHiddenAppUnlocked = false
                        }
                    }
                } footer: {
                    Text("lc.settings.requireAuthenticationToShowHiddenAppsDesc".loc)
                }

                if sharedModel.isHiddenAppUnlocked {
                    Section {
                        Toggle(isOn: $strictHiding) {
                            Text("lc.settings.strictHiding".loc)
                        }
                    } footer: {
                        Text("lc.settings.strictHidingDesc".loc)
                    }
                }
                
                Section {
                    Toggle(isOn: $dontSignApp) {
                        Text("lc.settings.dontSign".loc)
                    }
                } footer: {
                    Text("lc.settings.dontSignDesc".loc)
                }

                Section {
                    Button {
                        clearNotifications()
                    } label: {
                        Text("lc.settings.clearNotifications".loc)
                    }
                }

                Section {
                    HStack {
                        Text("存储位置")
                        Spacer()
                        switch iCloudFolderStatus {
                        case .localDefault:
                            Text("本地磁盘（容器内）")
                                .foregroundStyle(.secondary)
                        case .authorized(let name):
                            Text(name)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        case .staleOrUnavailable(let name):
                            Text("已失效（\(name)），请重新选择")
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Button("选择外部文件夹（支持 iCloud Drive）") {
                        choosingICloudFolder = true
                    }
                    if iCloudFolderStatus != .localDefault {
                        Button("恢复默认本地磁盘", role: .destructive) {
                            LCICloudStorageConfig.clearGlobalFolder()
                            iCloudFolderStatus = LCICloudStorageConfig.globalStatus()
                            LCDebugLog.refreshICloudSyncFromHostDefaults()
                        }
                    }
                } header: {
                    Text("模拟 iCloud 文件存储")
                } footer: {
                    Text("默认存储在应用容器本地磁盘内；也可选择「文件」App 中的 iCloud Drive 文件夹作为底层目录以实现跨设备同步，统一诊断日志也会自动同步至其中的 _LCLogs/ 目录。LC1 / LC2 需各自授权一次。")
                }

                Section {
                    if sharedModel.multiLCStatus != 2 {
                        NavigationLink {
                            LCStorageManagementView()
                        } label: {
                            Text("lc.settings.storageManagement".loc)
                        }
                    }
                    NavigationLink {
                        LCDataManagementView()
                    } label: {
                        Text("lc.settings.dataManagement".loc)
                    }
                    NavigationLink("诊断日志") { LCDebugView() }
                }
                
                Section {
                    HStack {
                        Image("GitHub")
                        Button("LiveContainer/LiveContainer") {
                            openGitHub()
                        }
                    }
                    HStack {
                        Image("Twitter")
                        Button("khanhduytran0") {
                            openTwitter()
                        }
                    }
                    HStack {
                        Image("GitHub")
                        Button("Huge_Black") {
                            openGitHub2()
                        }
                    }
                } header: {
                    Text("lc.settings.about".loc)
                } footer: {
                    Text("lc.settings.warning".loc)
                }
                
                VStack{
                    Text(LCUtils.getVersionInfo())
                        .foregroundStyle(.gray)
                        .onTapGesture(count: 5) {
                            sharedModel.developerMode = true
                        }
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    .background(Color(UIColor.systemGroupedBackground))
                    .listRowInsets(EdgeInsets())
                
                if sharedModel.developerMode {
                    Section {
                        Toggle(isOn: $injectToLCItelf) {
                            Text("lc.settings.injectLCItself".loc)
                        }
                        Toggle(isOn: $ignoreJITOnLaunch) {
                            Text("Ignore JIT on Launching App")
                        }
                        Toggle(isOn: $keepSelectedWhenQuit) {
                            Text("Keep Selected App when Quit")
                        }
                        Toggle(isOn: $waitForDebugger) {
                            Text("Wait For Debugger")
                        }
                        Toggle(isOn: $sharePrivateDataWithLiveProcess) {
                            Text("Allow Private Data access from LiveProcess")
                        }
                        Toggle(isOn: $disableLiveProcessWatchdog) {
                            Text("Disable LiveProcess watchdog termination")
                        }
                        Button {
                            export()
                        } label: {
                            Text("Export Cert")
                        }
                        Button {
                            exportDyld()
                        } label: {
                            Text("Export Dyld")
                        }
                        Button {
                            Task { await nukeSideStore() }
                        } label: {
                            Text("Nuke SideStore")
                        }
                        Button {
                            exportMainBundle()
                        } label: {
                            Text("Export Main Bundle")
                        }
                        Button {
                            resetSymbolOffsets()
                        } label: {
                            Text("Reset Symbol Offsets")
                        }
                        Button {
                            presentFLEXOverlay()
                        } label: {
                            Text("Show FLEX Overlay")
                        }
                        .disabled(NSClassFromString("FLEXManager") == nil)
                    } header: {
                        Text("Developer Settings")
                    } footer: {
                        Text("lc.settings.injectLCItselfDesc".loc)
                    }
                }
            }
            .navigationBarTitle("lc.tabView.settings".loc)
            .alert("lc.common.error".loc, isPresented: $errorShow){
            } message: {
                Text(errorInfo)
            }
            .alert("lc.common.success".loc, isPresented: $successShow){
            } message: {
                Text(successInfo)
            }
            .alert("lc.settings.importCertificate".loc, isPresented: $certificateImportAlert.show) {
                Button {
                    certificateImportAlert.close(result: true)
                } label: {
                    Text("lc.common.ok".loc)
                }

                Button("lc.common.cancel".loc, role: .cancel) {
                    certificateImportAlert.close(result: false)
                }
            } message: {
                Text("lc.settings.importCertificateDesc".loc)
            }
            .alert("lc.settings.removeCertificate".loc, isPresented: $certificateRemoveAlert.show) {
                Button(role: .destructive) {
                    certificateRemoveAlert.close(result: true)
                } label: {
                    Text("lc.common.ok".loc)
                }

                Button("lc.common.cancel".loc, role: .cancel) {
                    certificateRemoveAlert.close(result: false)
                }
            } message: {
                Text("lc.settings.removeCertificateDesc".loc)
            }
            .alert("lc.settings.importCertFromBuiltinSideStore".loc, isPresented: $certificateImportFromBuiltInSideStoreAlert.show) {
                Button {
                    certificateImportFromBuiltInSideStoreAlert.close(result: true)
                } label: {
                    Text("lc.common.ok".loc)
                }
                Button("lc.common.cancel".loc, role: .cancel) {
                    certificateImportFromBuiltInSideStoreAlert.close(result: false)
                }
            } message: {
                Text("lc.settings.importCertFromBuiltinSideStoreDesc".loc)
            }
            .betterFileImporter(isPresented: $certificateImportFileAlert.show, types: [.p12], multiple: false, callback: { fileUrls in
                certificateImportFileAlert.close(result: fileUrls.first)
            }, onDismiss: {
                certificateImportFileAlert.close(result: nil)
            })
            .fileImporter(isPresented: $choosingICloudFolder, allowedContentTypes: [.folder]) { result in
                do {
                    let url = try result.get()
                    _ = try LCICloudStorageConfig.saveGlobalFolder(url: url)
                    iCloudFolderStatus = LCICloudStorageConfig.globalStatus()
                    LCDebugLog.refreshICloudSyncFromHostDefaults()
                } catch {
                    errorInfo = error.localizedDescription
                    errorShow = true
                    iCloudFolderStatus = LCICloudStorageConfig.globalStatus()
                }
            }
            .textFieldAlert(
                isPresented: $certificateImportPasswordAlert.show,
                title: "lc.settings.importCertificateInputPassword".loc,
                text: $certificateImportPasswordAlert.initVal,
                placeholder: "",
                action: { newText in
                    certificateImportPasswordAlert.close(result: newText)
                },
                actionCancel: {_ in
                    certificateImportPasswordAlert.close(result: nil)
                    certificateImportPasswordAlert.show = false
                }
            )
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear() {
            iCloudFolderStatus = LCICloudStorageConfig.globalStatus()
            if !isViewAppeared {
                guard sharedModel.selectedTab == "settings", let link = sharedModel.settingsDeepLink else { return }
                sharedModel.settingsDeepLink = nil
                handleURL(url: link)
                isViewAppeared = true
            }
        }
        .onChange(of: sharedModel.settingsDeepLink) { link in
            guard sharedModel.selectedTab == "settings", let link else { return }
            sharedModel.settingsDeepLink = nil
            handleURL(url: link)
        }
    }
    
    func currentAppIconDisplayName() -> String {
        switch UIApplication.shared.alternateIconName ?? (Bundle.main.infoDictionary?["CFBundleIconName"] as? String) {
        case "AppIconBooks":
            return "Books"
        case "AppIconCalendar":
            return "Calendar"
        case "AppIconSparkles":
            return "Sparkles"
        case "AppIconCompass":
            return "Compass"
        case "AppIconMoon":
            return "Moon"
        case "AppIconCloud":
            return "Cloud"
        case "AppIconWave":
            return "Wave"
        case "AppIconPrism":
            return "Prism"
        case "AppIconLeaf":
            return "Leaf"
        case "AppIconOrbit":
            return "Orbit"
        default:
            return "Books"
        }
    }
    
    func openGitHub() {
        if let url = URL(string: "https://github.com/LiveContainer/LiveContainer") {
            UIApplication.shared.open(url)
        }
    }
    
    func openGitHub2() {
        if let url = URL(string: "https://github.com/hugeBlack") {
            UIApplication.shared.open(url)
        }
    }
    
    func openTwitter() {
        if let url = URL(string: "https://twitter.com/khanhduytran0") {
            UIApplication.shared.open(url)
        }
    }

    func clearNotifications() {
        let notificationCenter = UNUserNotificationCenter.current()
        notificationCenter.removeAllDeliveredNotifications()
        notificationCenter.removeAllPendingNotificationRequests()
        if #available(iOS 16.0, *) {
            notificationCenter.setBadgeCount(0)
        } else {
            UIApplication.shared.applicationIconBadgeNumber = 0
        }
    }

    func export() {
        let fileManager = FileManager.default
        guard let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        
        // 1. Copy embedded.mobileprovision from the main bundle to Documents
        if let embeddedURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            let destinationURL = documentsURL.appendingPathComponent("embedded.mobileprovision")
            do {
                try fileManager.copyItem(at: embeddedURL, to: destinationURL)
                print("Successfully copied embedded.mobileprovision to Documents.")
            } catch {
                print("Error copying embedded.mobileprovision: \(error)")
            }
        } else {
            print("embedded.mobileprovision not found in the main bundle.")
        }
        
        // 2. Read "certData" from UserDefaults and save to cert.p12 in Documents
        if let certData = LCUtils.certificateData() {
            let certFileURL = documentsURL.appendingPathComponent("cert.p12")
            do {
                try certData.write(to: certFileURL)
                print("Successfully wrote certData to cert.p12 in Documents.")
            } catch {
                print("Error writing certData to cert.p12: \(error)")
            }
        } else {
            print("certData not found in UserDefaults.")
        }
        
        // 3. Read "certPassword" from UserDefaults and save to pass.txt in Documents
        if let certPassword = LCSharedUtils.certificatePassword() {
            let passwordFileURL = documentsURL.appendingPathComponent("pass.txt")
            do {
                try certPassword.write(to: passwordFileURL, atomically: true, encoding: .utf8)
                print("Successfully wrote certPassword to pass.txt in Documents.")
            } catch {
                print("Error writing certPassword to pass.txt: \(error)")
            }
        } else {
            print("certPassword not found in UserDefaults.")
        }
    }
    
    func exportMainBundle() {
        let url = Bundle.main.bundleURL
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let destinationURL = documentsURL.appendingPathComponent(url.lastPathComponent)
            try fileManager.copyItem(at: url, to: destinationURL)
            print("Successfully copied main bundle to Documents.")
        } catch {
            print("Error copying main bundle \(error)")
        }
    }
    
    func resetSymbolOffsets() {
        LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
    }
    
    func presentFLEXOverlay() {
        let manager = (NSClassFromString("FLEXManager") as? NSObject.Type)?.perform(NSSelectorFromString("sharedManager"))
            .takeUnretainedValue() as? NSObject
        manager?.perform(NSSelectorFromString("showExplorer"))
    }
    
    func importCertificate() async {
        guard let doImport = await certificateImportAlert.open(), doImport else {
            return
        }
        guard let certificateURL = await certificateImportFileAlert.open() else {
            return
        }
        guard let certificatePassword = await certificateImportPasswordAlert.open() else {
            return
        }
        let certificateData : Data
        do {
            certificateData = try Data(contentsOf: certificateURL)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
        
        guard let certTeamId = LCUtils.getCertTeamId(withKeyData: certificateData, password: certificatePassword),
              certTeamId == LCSharedUtils.teamIdentifier() else {
            errorInfo = "lc.settings.invalidCertError".loc
            errorShow = true
            return
        }

        LCUtils.appGroupUserDefault.set(certificateData, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(certificatePassword, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        certificateDataFound = true

        UserDefaults.standard.set(LCSharedUtils.appGroupID(), forKey: "LCAppGroupID")
    }
    
    func importCertificateFromSideStore() async {
        if UserDefaults.sideStoreExist() {
            if let ans = await certificateImportFromBuiltInSideStoreAlert.open(), ans {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: "signingCertificate",
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecAttrService as String: "com.kdt.livecontainer",
                    kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
                ]
                
                var item: CFTypeRef?
                let status = SecItemCopyMatching(query as CFDictionary, &item)
                
                guard status == errSecSuccess else {
                    if status == errSecItemNotFound {
                        errorInfo = "lc.settings.importCertFromBuiltinSideStore.certNotFounndErr".loc
                        errorShow = true
                    } else {
                        errorInfo = "Keychain read error: \(status)"
                        errorShow = true
                    }
                    return
                }
                
                guard let data = item as? Data else {
                    errorInfo = "Failed to decode certificate data"
                    errorShow = true
                    return
                }
                
                let passwordQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrAccount as String: "signingCertificatePassword",
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecAttrService as String: "com.kdt.livecontainer",
                    kSecAttrSynchronizable as String: kSecAttrSynchronizableAny
                ]
                
                var passwordItem: CFTypeRef?
                let passwordStatus = SecItemCopyMatching(passwordQuery as CFDictionary, &passwordItem)
                var password = ""
                if passwordStatus == errSecSuccess,
                   let passwordData = passwordItem as? Data,
                   let pwd = String(data: passwordData, encoding: .utf8) {
                    password = pwd
                }
                
                onSideStoreCertificateCallback(certificateData: data, password: password)
                
                return
            }
        }
        
        let storeScheme : String
        if store == .AltStore {
            storeScheme = "altstore-classic"
        } else {
            storeScheme = "sidestore"
        }
        
        guard let url = URL(string: "\(storeScheme.lowercased())://certificate?callback_template=livecontainer%3A%2F%2Fcertificate%3Fcert%3D%24%28BASE64_CERT%29%26password%3D%24%28PASSWORD%29") else {
            errorInfo = "Failed to initialize certificate import URL."
            errorShow = true
            return
        }
        await UIApplication.shared.open(url)
    }
    func onSideStoreCertificateCallback(certificateData: Data, password: String) {
        LCUtils.appGroupUserDefault.set(certificateData, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(password, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(NSDate.now, forKey: "LCCertificateUpdateDate")
        certificateDataFound = true
    }
    
    func removeCertificate() async {
        guard let doRemove = await certificateRemoveAlert.open(), doRemove else {
            return
        }

        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificateData")
        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificatePassword")
        LCUtils.appGroupUserDefault.set(nil, forKey: "LCCertificateUpdateDate")
        certificateDataFound = false

        UserDefaults.standard.set(nil, forKey: "LCAppGroupID")
    }
    
    func nukeSideStore() async {
        guard let doRemove = await certificateRemoveAlert.open(), doRemove else {
            return
        }
        do {
            let fm = FileManager.default
            let sidestoreAppGroupURL = LCPath.lcGroupDocPath.deletingLastPathComponent()
            try fm.removeItem(at: sidestoreAppGroupURL.appendingPathComponent("Database"))
            try fm.removeItem(at: sidestoreAppGroupURL.appendingPathComponent("Apps"))
        } catch {
            print("wtf \(error)")
        }
    }
    
    func exportDyld() {
        let url = URL(fileURLWithPath: "/usr/lib/dyld")
        let fileManager = FileManager.default
        let documentsURL = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first!
        do {
            let destinationURL = documentsURL.appendingPathComponent(url.lastPathComponent)
            try fileManager.copyItem(at: url, to: destinationURL)
            print("Successfully copied dyld to Documents.")
        } catch {
            print("Error copying dyld \(error)")
        }
    }
    
    func handleURL(url: URL) {
        if url.host == "certificate" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                let queryItems = components.queryItems?.reduce(into: [String: String]()) { $0[$1.name.lowercased()] = $1.value } ?? [:]
                guard let encodedCert = queryItems["cert"]?.removingPercentEncoding,
                      let password = queryItems["password"],
                      let certData = Data(base64Encoded: encodedCert)
                else { return }
                
                onSideStoreCertificateCallback(certificateData: certData, password: password)
                
            }
        }
    }
}

enum LCWallpaperPreset: String, CaseIterable, Identifiable {
    case aurora
    case sunset
    case ocean
    case dark
    case light
    case system
    case custom
    
    var id: String { rawValue }
    
    var displayName: String {
        switch self {
        case .aurora: return "lc.wallpaper.preset.aurora".loc
        case .sunset: return "lc.wallpaper.preset.sunset".loc
        case .ocean: return "lc.wallpaper.preset.ocean".loc
        case .dark: return "深色"
        case .light: return "lc.wallpaper.preset.light".loc
        case .system: return "lc.wallpaper.preset.system".loc
        case .custom: return "lc.wallpaper.preset.custom".loc
        }
    }
    
    var defaultLightText: Bool {
        switch self {
        case .aurora, .sunset, .ocean, .dark, .custom: return true
        case .light, .system: return false
        }
    }
}

final class LCWallpaperStore: ObservableObject {
    static let shared = LCWallpaperStore()
    private static let maxPixelSize = 2400
    
    private let defaults = LCUtils.appGroupUserDefault
    
    @Published var preset: LCWallpaperPreset {
        didSet {
            defaults.set(preset.rawValue, forKey: "LCWallpaperPreset")
            if preset != .custom {
                useLightText = preset.defaultLightText
            }
        }
    }
    
    @Published var blurRadius: Double {
        didSet { defaults.set(blurRadius, forKey: "LCWallpaperBlur") }
    }
    
    @Published var dimOpacity: Double {
        didSet { defaults.set(dimOpacity, forKey: "LCWallpaperDim") }
    }
    
    @Published var useLightText: Bool {
        didSet { defaults.set(useLightText, forKey: "LCWallpaperLightText") }
    }
    
    @Published var customImage: UIImage?
    @Published var customLightImage: UIImage?
    @Published var customDarkImage: UIImage?
    private var cachedLightTextForLight = false
    private var cachedLightTextForDark = true

    var hasAnyCustomImage: Bool {
        customLightImage != nil || customDarkImage != nil || customImage != nil
    }

    func activeCustomImage(darkMode: Bool) -> UIImage? {
        darkMode
            ? (customDarkImage ?? customLightImage ?? customImage)
            : (customLightImage ?? customDarkImage ?? customImage)
    }

    func automaticLightText(darkMode: Bool) -> Bool {
        switch preset {
        case .system: return darkMode
        case .light: return false
        case .dark, .aurora, .sunset, .ocean: return true
        case .custom: return darkMode ? cachedLightTextForDark : cachedLightTextForLight
        }
    }

    private func recalculateTextColorCache() {
        let light = activeCustomImage(darkMode: false)
        let dark = activeCustomImage(darkMode: true)
        cachedLightTextForLight = calculateLightText(for: light)
        cachedLightTextForDark = light === dark ? cachedLightTextForLight : calculateLightText(for: dark)
    }

    private func calculateLightText(for image: UIImage?) -> Bool {
        guard let cg = image?.cgImage else { return useLightText }
        let ci = CIImage(cgImage: cg)
        let extent = ci.extent
        let filter = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: ci, kCIInputExtentKey: CIVector(cgRect: extent)])
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        var pixel = [UInt8](repeating: 0, count: 4)
        if let output = filter?.outputImage {
            context.render(output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)
        }
        return (0.299 * Double(pixel[0]) + 0.587 * Double(pixel[1]) + 0.114 * Double(pixel[2])) < 145
    }
    
    private var customImageURL: URL {
        let base = LCPath.lcGroupDocPath.path.isEmpty ? LCPath.docPath : LCPath.lcGroupDocPath
        return base.appendingPathComponent("LCWallpaper.jpg")
    }
    private var customLightImageURL: URL { customImageURL.deletingLastPathComponent().appendingPathComponent("LCWallpaper-light.jpg") }
    private var customDarkImageURL: URL { customImageURL.deletingLastPathComponent().appendingPathComponent("LCWallpaper-dark.jpg") }
    
    private init() {
        let savedPreset = LCWallpaperPreset(rawValue: defaults.string(forKey: "LCWallpaperPreset") ?? "") ?? .aurora
        self.preset = savedPreset
        self.blurRadius = defaults.object(forKey: "LCWallpaperBlur") as? Double ?? 0
        self.dimOpacity = defaults.object(forKey: "LCWallpaperDim") as? Double ?? 0.12
        self.useLightText = defaults.object(forKey: "LCWallpaperLightText") as? Bool ?? savedPreset.defaultLightText
        self.customLightImage = Self.loadImage(from: customLightImageURL)
        self.customDarkImage = Self.loadImage(from: customDarkImageURL)
        if customLightImage == nil && customDarkImage == nil {
            self.customImage = Self.loadImage(from: customImageURL)
        }
        recalculateTextColorCache()
    }
    
    private static func loadImage(from url: URL) -> UIImage? {
        // Older versions rendered the 2400-point image at the screen scale.
        // Decode those files at the display limit without rewriting them.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: thumbnail)
    }

    private static func targetSize(points: CGSize, imageScale: CGFloat) -> CGSize {
        let scale = min(imageScale, CGFloat(maxPixelSize) / max(points.width, points.height))
        return CGSize(width: points.width * scale, height: points.height * scale)
    }

    func saveCustomImage(_ image: UIImage, dark: Bool) throws {
        let targetSize = Self.targetSize(points: image.size, imageScale: image.scale)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let resized = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        guard let data = resized.jpegData(compressionQuality: 0.85) else { throw CocoaError(.fileWriteUnknown) }
        try FileManager.default.createDirectory(at: customImageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let url = dark ? customDarkImageURL : customLightImageURL
        try data.write(to: url, options: .atomic)
        DispatchQueue.main.async {
            self.customImage = nil
            if dark { self.customDarkImage = resized } else { self.customLightImage = resized }
            self.recalculateTextColorCache()
            self.preset = .custom
        }
    }
    
    func clearCustomImage() {
        try? FileManager.default.removeItem(at: customImageURL)
        try? FileManager.default.removeItem(at: customLightImageURL)
        try? FileManager.default.removeItem(at: customDarkImageURL)
        customImage = nil; customLightImage = nil; customDarkImage = nil
        recalculateTextColorCache()
        if preset == .custom {
            preset = .aurora
        }
    }
}

struct LCWallpaperBackgroundView: View {
    @ObservedObject var store = LCWallpaperStore.shared
    @Environment(\.colorScheme) private var colorScheme
    
    var body: some View {
        ZStack {
            wallpaperLayer
                .blur(radius: store.blurRadius)
                .scaleEffect(store.blurRadius > 0 ? 1.06 : 1.0)
            
            if store.preset != .system && store.dimOpacity > 0 {
                (store.preset == .light ? Color.white : Color.black)
                    .opacity(store.dimOpacity)
            }
        }
        .ignoresSafeArea()
    }
    
    @ViewBuilder
    private var wallpaperLayer: some View {
        switch store.preset {
        case .aurora:
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.06, green: 0.09, blue: 0.18), Color(red: 0.12, green: 0.11, blue: 0.30), Color(red: 0.05, green: 0.10, blue: 0.18)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(colors: [Color(red: 0.51, green: 0.55, blue: 0.97).opacity(0.75), .clear], center: UnitPoint(x: 0.2, y: 0.18), startRadius: 10, endRadius: 360)
                RadialGradient(colors: [Color(red: 0.93, green: 0.28, blue: 0.60).opacity(0.62), .clear], center: UnitPoint(x: 0.85, y: 0.3), startRadius: 10, endRadius: 340)
                RadialGradient(colors: [Color(red: 0.06, green: 0.65, blue: 0.91).opacity(0.68), .clear], center: UnitPoint(x: 0.5, y: 0.88), startRadius: 10, endRadius: 380)
            }
        case .sunset:
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.18, green: 0.07, blue: 0.20), Color(red: 0.29, green: 0.10, blue: 0.21), Color(red: 0.10, green: 0.06, blue: 0.17)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                RadialGradient(colors: [Color(red: 0.98, green: 0.57, blue: 0.24).opacity(0.82), .clear], center: UnitPoint(x: 0.8, y: 0.2), startRadius: 10, endRadius: 350)
                RadialGradient(colors: [Color(red: 0.96, green: 0.25, blue: 0.37).opacity(0.68), .clear], center: UnitPoint(x: 0.22, y: 0.45), startRadius: 10, endRadius: 360)
                RadialGradient(colors: [Color(red: 0.55, green: 0.36, blue: 0.96).opacity(0.60), .clear], center: UnitPoint(x: 0.6, y: 0.9), startRadius: 10, endRadius: 360)
            }
        case .ocean:
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.02, green: 0.09, blue: 0.15), Color(red: 0.04, green: 0.17, blue: 0.24), Color(red: 0.03, green: 0.10, blue: 0.13)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(colors: [Color(red: 0.22, green: 0.74, blue: 0.97).opacity(0.65), .clear], center: UnitPoint(x: 0.22, y: 0.2), startRadius: 10, endRadius: 360)
                RadialGradient(colors: [Color(red: 0.18, green: 0.83, blue: 0.75).opacity(0.55), .clear], center: UnitPoint(x: 0.82, y: 0.72), startRadius: 10, endRadius: 360)
            }
        case .dark:
            LinearGradient(
                colors: [Color(red: 0.015, green: 0.02, blue: 0.04), Color(red: 0.07, green: 0.09, blue: 0.14), Color(red: 0.01, green: 0.015, blue: 0.03)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .light:
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.93, green: 0.95, blue: 1.0), Color(red: 0.99, green: 0.95, blue: 0.97), Color(red: 0.88, green: 0.95, blue: 1.0)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                RadialGradient(colors: [Color(red: 0.75, green: 0.86, blue: 1.0).opacity(0.85), .clear], center: UnitPoint(x: 0.2, y: 0.15), startRadius: 10, endRadius: 360)
                RadialGradient(colors: [Color(red: 0.98, green: 0.81, blue: 0.91).opacity(0.8), .clear], center: UnitPoint(x: 0.82, y: 0.3), startRadius: 10, endRadius: 360)
            }
        case .system:
            if colorScheme == .dark {
                LinearGradient(
                    colors: [Color(red: 0.06, green: 0.08, blue: 0.14), Color(red: 0.12, green: 0.12, blue: 0.20), Color(red: 0.04, green: 0.07, blue: 0.12)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            } else {
                LinearGradient(
                    colors: [Color(red: 0.94, green: 0.96, blue: 1.0), Color(red: 1.0, green: 0.97, blue: 0.98), Color(red: 0.90, green: 0.96, blue: 1.0)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        case .custom:
            if let image = store.activeCustomImage(darkMode: colorScheme == .dark) {
                GeometryReader { geo in
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                }
            } else {
                Color(UIColor.systemBackground)
            }
        }
    }
}

struct LCWallpaperSettingsView: View {
    @ObservedObject private var store = LCWallpaperStore.shared
    @State private var showingPhotoPicker = false
    @State private var choosingDarkWallpaper = false
    @State private var errorShow = false
    @State private var errorInfo = ""
    @Environment(\.colorScheme) private var colorScheme

    private var usesLightText: Bool {
        store.automaticLightText(darkMode: colorScheme == .dark)
    }
    
    var body: some View {
        Form {
            Section {
                ZStack {
                    LCWallpaperBackgroundView()
                    VStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(LinearGradient(colors: [.purple, .pink], startPoint: .topLeading, endPoint: .bottomTrailing))
                            .frame(width: 52, height: 52)
                            .shadow(radius: 4)
                        Text("LiveContainer")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(usesLightText ? .white : .primary)
                            .shadow(color: usesLightText ? .black.opacity(0.55) : .clear, radius: 2, y: 1)
                    }
                }
                .frame(height: 160)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            }
            
            Section {
                Picker("lc.wallpaper.preset".loc, selection: $store.preset) {
                    ForEach(LCWallpaperPreset.allCases.filter { $0 != .custom || store.hasAnyCustomImage }) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                
                Button {
                    choosingDarkWallpaper = false; showingPhotoPicker = true
                } label: {
                    Label("lc.wallpaper.choosePhoto".loc, systemImage: "photo.on.rectangle")
                }

                Button { choosingDarkWallpaper = true; showingPhotoPicker = true } label: {
                    Label("设置暗色壁纸", systemImage: "moon.fill")
                }
                
                if store.hasAnyCustomImage {
                    Button(role: .destructive) {
                        store.clearCustomImage()
                    } label: {
                        Label("lc.wallpaper.removePhoto".loc, systemImage: "trash")
                    }
                }
            }
            
            Section {
                VStack(alignment: .leading) {
                    HStack {
                        Text("lc.wallpaper.blur".loc)
                        Spacer()
                        Text("\(Int(store.blurRadius))")
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $store.blurRadius, in: 0...20, step: 1)
                }
                
                VStack(alignment: .leading) {
                    HStack {
                        Text("lc.wallpaper.dim".loc)
                        Spacer()
                        Text("\(Int(store.dimOpacity * 100))%")
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $store.dimOpacity, in: 0...0.6, step: 0.05)
                }
                
                // Text color is chosen automatically from the active wallpaper
                // brightness. The legacy preference remains stored for upgrade
                // compatibility, but is no longer exposed as a manual switch.
            }
        }
        .navigationTitle("lc.wallpaper.title".loc)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingPhotoPicker) {
            LCPhotoLibraryPicker { [choosingDarkWallpaper] image in
                do {
                    try store.saveCustomImage(image, dark: choosingDarkWallpaper)
                } catch {
                    DispatchQueue.main.async {
                        errorInfo = error.localizedDescription
                        errorShow = true
                    }
                }
            }
        }
        .alert("lc.common.error".loc, isPresented: $errorShow) {} message: {
            Text(errorInfo)
        }
    }
}

struct LCPhotoLibraryPicker: UIViewControllerRepresentable {
    var onPick: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss
    
    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }
    
    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    
    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}
    
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let parent: LCPhotoLibraryPicker
        init(_ parent: LCPhotoLibraryPicker) {
            self.parent = parent
        }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.dismiss()
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else { return }
            provider.loadObject(ofClass: UIImage.self) { object, _ in
                if let image = object as? UIImage {
                    self.parent.onPick(image)
                }
            }
        }
    }
}
