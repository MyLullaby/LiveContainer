//
//  LCContainerView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/12/6.
//

import SwiftUI
import UniformTypeIdentifiers

protocol LCContainerViewDelegate {
    func unbindContainer(container: LCContainer)
    func setDefaultContainer(container: LCContainer)
    func saveContainer(container: LCContainer)
    
    func getSettingsBundle() -> Bundle?
    func getContainerURL(container: LCContainer) -> URL
    func getManagedKeychainURL(container: LCContainer) -> URL?
    func getBundleId() -> String
}

struct LCContainerView : View {
    @ObservedObject var container : LCContainer
    let delegate : LCContainerViewDelegate
    @Binding var uiDefaultDataFolder : String?
    @State var settingsBundle : Bundle? = nil
    
    @StateObject private var removeContainerAlert = YesNoHelper()
    @StateObject private var deleteDataAlert = YesNoHelper()
    @StateObject private var removeKeychainAlert = YesNoHelper()
    @StateObject private var removeManagedKeychainAlert = YesNoHelper()
    @StateObject private var regenerateIDFVAlert = YesNoHelper()
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var sharedModel : SharedModel
    @State private var typingContainerName : String = ""
    @State private var typingIDFV: String = ""
    @State private var inUse = false
    @State private var runningLC : String? = nil
    
    @State private var errorShow = false
    @State private var errorInfo = ""
    @State private var successShow = false
    @State private var successInfo = ""
    @State private var choosingCustomICloudFolder = false
    @State private var customICloudStatus: LCICloudStorageConfig.FolderStatus = .localDefault
    
    init(container: LCContainer, uiDefaultDataFolder : Binding<String?>, delegate: LCContainerViewDelegate) {
        self._container = ObservedObject(initialValue: container)
        self.delegate = delegate
        self._typingContainerName = State(initialValue: container.name)
        self._uiDefaultDataFolder = Binding(projectedValue: uiDefaultDataFolder)
    }
    
    var body: some View {
        Form {
            if !(container.storageBookMark != nil && container.resolvedContainerURL == nil) {
                
                Section {
                    HStack {
                        Text("lc.container.containerName".loc)
                        Spacer()
                        TextField("lc.container.containerName".loc, text: $typingContainerName)
                            .multilineTextAlignment(.trailing)
                            .onSubmit {
                                container.name = typingContainerName
                                saveContainer()
                            }
                    }
                    HStack {
                        Text("lc.container.containerFolderName".loc)
                        Spacer()
                        Text(container.folderName)
                            .foregroundStyle(.gray)
                    }
                    Toggle(isOn: $container.isolateAppGroup) {
                        Text("lc.container.isolateAppGroup".loc)
                    }
                    .onChange(of: container.isolateAppGroup) { newValue in
                        saveContainer()
                    }
                    
                    if let settingsBundle {
                        NavigationLink {
                            AppPreferenceView(bundleId: delegate.getBundleId(), settingsBundle: settingsBundle, containerURL: delegate.getContainerURL(container: container))
                        } label: {
                            Text("lc.container.preferences".loc)
                        }
                    }
                    if container.folderName == uiDefaultDataFolder {
                        Text("lc.container.alreadyDefaultContainer".loc)
                            .foregroundStyle(.gray)
                    } else {
                        Button {
                            setAsDefault()
                        } label: {
                            Text("lc.container.setDefaultContainer".loc)
                        }
                    }
                } footer: {
                    Text("lc.container.defaultContainerDesc".loc)
                }
                
                Section {
                    Toggle(isOn: $container.spoofIdentifierForVendor) {
                        Text("lc.container.spoofIdentifierForVendor".loc)
                    }
                    .onChange(of: container.spoofIdentifierForVendor) { newValue in
                        if newValue, let spoofedIDFV = container.spoofedIdentifier {
                            typingIDFV = spoofedIDFV
                        }
                        saveContainer()
                    }
                    
                    if container.spoofIdentifierForVendor {
                        HStack {
                            Text("UUID")
                            TextField("lc.common.auto".loc, text: $typingIDFV)
                                .multilineTextAlignment(.trailing)
                                .onSubmit {
                                    saveIDFV()
                                }
                            Button {
                                Task { await regenerateIDFV() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("lc.container.regenerateIDFV".loc)
                        }
                    }
                }
                
                Section {
                    Toggle("机型伪装", isOn: $container.deviceSpoofModelEnabled)
                        .onChange(of: container.deviceSpoofModelEnabled) { _ in
                            saveContainer()
                        }
                    if container.deviceSpoofModelEnabled {
                        Picker("伪装机型", selection: $container.deviceSpoofProfile) {
                            ForEach(LCContainer.availableDeviceProfiles, id: \.self) { profile in
                                Text(profile).tag(profile)
                            }
                        }
                        .onChange(of: container.deviceSpoofProfile) { _ in
                            saveContainer()
                        }
                        HStack {
                            Text("设备名称")
                            TextField("自动跟随机型", text: $container.deviceSpoofDeviceName)
                                .multilineTextAlignment(.trailing)
                                .onSubmit {
                                    saveContainer()
                                }
                        }
                    }
                } footer: {
                    Text("按当前容器独立伪装机型标识、硬件型号、系统版本、内存 / CPU 与屏幕尺寸。")
                }

                Section {
                    Toggle("设备指纹伪装", isOn: $container.deviceSpoofingEnabled)
                        .onChange(of: container.deviceSpoofingEnabled) { _ in
                            saveContainer()
                        }
                    if container.deviceSpoofingEnabled {
                        HStack {
                            Text("IDFA")
                            Spacer()
                            Text(container.deviceSpoofIDFA.isEmpty ? "自动" : container.deviceSpoofIDFA)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                container.deviceSpoofIDFA = UUID().uuidString
                                saveContainer()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.borderless)
                        }
                        Toggle("伪装电量 / 传感器 / WebView 指纹", isOn: $container.deviceSpoofFingerprintExtras)
                            .onChange(of: container.deviceSpoofFingerprintExtras) { _ in
                                saveContainer()
                            }
                    }
                } footer: {
                    Text("按当前容器独立伪装 IDFA 及运行指纹，配合随机 IDFV 与独立模拟钥匙串实现多账号防关联隔离。")
                }

                Section {
                    Picker("存储方式", selection: $container.iCloudStorageMode) {
                        Text("跟随全局设置").tag("global")
                        Text("仅本地磁盘").tag("local")
                        Text("独立外部文件夹").tag("custom")
                    }
                    .onChange(of: container.iCloudStorageMode) { _ in
                        saveContainer()
                    }
                    if container.iCloudStorageMode == "custom" {
                        HStack {
                            Text("文件夹")
                            Spacer()
                            switch customICloudStatus {
                            case .localDefault:
                                Text("未设置（暂用本地磁盘）")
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
                        Button("选择文件夹（支持 iCloud Drive）") {
                            choosingCustomICloudFolder = true
                        }
                        if customICloudStatus != .localDefault {
                            Button("清除文件夹授权", role: .destructive) {
                                LCICloudStorageConfig.clearContainerFolder(folderName: container.folderName)
                                customICloudStatus = LCICloudStorageConfig.containerStatus(folderName: container.folderName)
                            }
                        }
                    }
                } header: {
                    Text("模拟 iCloud 存储")
                } footer: {
                    Text("可按容器独立隔离或绑定不同的外部文件夹（支持 iCloud Drive）；在 LC1 与 LC2 中需分别授权一次。")
                }

                Section {
                    if inUse {
                        Text("lc.container.inUse".loc)
                            .foregroundStyle(.gray)
                        
                    } else {
                        if !container.isShared || container.storageBookMark != nil {
                            Button {
                                openDataFolder()
                            } label: {
                                Text("lc.appBanner.openDataFolder".loc)
                            }
                            Button {
                                unbindContainer()
                            } label: {
                                Text("lc.container.unbind".loc)
                            }
                        }
                        Button(role:.destructive) {
                            Task { await deleteData() }
                        } label: {
                            Text("lc.container.deleteData".loc)
                        }
                        
                        Button(role:.destructive) {
                            Task { await cleanUpKeychain() }
                        } label: {
                            Text("lc.settings.cleanKeychain".loc)
                        }
                        
                        Button(role:.destructive) {
                            Task { await cleanUpManagedKeychain() }
                        } label: {
                            Text("lc.container.removeManagedKeychain".loc)
                        }
                        
                        if(container.storageBookMark == nil) {
                            Button(role:.destructive) {
                                Task { await removeContainer() }
                            } label: {
                                Text("lc.container.removeContainer".loc)
                            }
                        }
                        
                    }
                }
            } else {
                Section {
                    if container.bookmarkResolved {
                        Text("lc.container.externalStorageUnavailable".loc)
                    } else {
                        Text("lc.container.bookmarkResolveInProgress".loc)
                    }

                }
                
                Section {
                    Button {
                        unbindContainer()
                    } label: {
                        Text("lc.container.unbind".loc)
                    }
                }
            }
        }
        .navigationTitle(container.name)
        .navigationBarTitleDisplayMode(.inline)
        .alert("lc.common.error".loc, isPresented: $errorShow){
        } message: {
            Text(errorInfo)
        }
        .alert("lc.common.success".loc, isPresented: $successShow){
        } message: {
            Text(successInfo)
        }
        
        .alert("lc.container.removeContainer".loc, isPresented: $removeContainerAlert.show) {
            Button(role: .destructive) {
                removeContainerAlert.close(result: true)
            } label: {
                Text("lc.common.delete".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                removeContainerAlert.close(result: false)
            }
        } message: {
            Text("lc.container.removeContainerDesc".loc)
        }
        
        .alert("lc.container.deleteData".loc, isPresented: $deleteDataAlert.show) {
            Button(role: .destructive) {
                deleteDataAlert.close(result: true)
            } label: {
                Text("lc.common.delete".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                deleteDataAlert.close(result: false)
            }
        } message: {
            Text("lc.container.deleteDataDesc".loc)
        }
        
        .alert("lc.settings.cleanKeychain".loc, isPresented: $removeKeychainAlert.show) {
            Button(role: .destructive) {
                removeKeychainAlert.close(result: true)
            } label: {
                Text("lc.common.delete".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                removeKeychainAlert.close(result: false)
            }
        } message: {
            Text("lc.container.removeKeychainDesc".loc)
        }
        
        .alert("lc.container.removeManagedKeychain".loc, isPresented: $removeManagedKeychainAlert.show) {
            Button(role: .destructive) {
                removeManagedKeychainAlert.close(result: true)
            } label: {
                Text("lc.common.delete".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                removeManagedKeychainAlert.close(result: false)
            }
        } message: {
            Text("lc.container.removeManagedKeychainDesc".loc)
        }
        
        .alert("lc.container.regenerateIDFV".loc, isPresented: $regenerateIDFVAlert.show) {
            Button(role: .destructive) {
                regenerateIDFVAlert.close(result: true)
            } label: {
                Text("lc.container.regenerateIDFVConfirm".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                regenerateIDFVAlert.close(result: false)
            }
        } message: {
            Text("lc.container.regenerateIDFVDesc".loc)
        }
        .onAppear() {
            container.reloadInfoPlist()
            if let spoofedIDFV = container.spoofedIdentifier {
                typingIDFV = spoofedIDFV
            }
            customICloudStatus = LCICloudStorageConfig.containerStatus(folderName: container.folderName)
            settingsBundle = delegate.getSettingsBundle()
            runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName)
            inUse = runningLC != nil
        }
        .fileImporter(isPresented: $choosingCustomICloudFolder, allowedContentTypes: [.folder]) { result in
            do {
                let url = try result.get()
                _ = try LCICloudStorageConfig.saveContainerFolder(folderName: container.folderName, url: url)
                customICloudStatus = LCICloudStorageConfig.containerStatus(folderName: container.folderName)
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
                customICloudStatus = LCICloudStorageConfig.containerStatus(folderName: container.folderName)
            }
        }
        
    }
    
    func saveIDFV() {
        guard let newIDFV = UUID(uuidString: typingIDFV) else {
            errorInfo = "lc.container.invalidIDFV".loc
            errorShow = true
            return
        }
        container.spoofedIdentifier = newIDFV.uuidString
        saveContainer()
    }
    
    func regenerateIDFV() async {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            errorInfo = "lc.container.inUseBy %@".localizeWithFormat(usingLC)
            errorShow = true
            return
        }
        guard let confirmed = await regenerateIDFVAlert.open(), confirmed else {
            return
        }
        let newIDFV = UUID().uuidString
        container.spoofedIdentifier = newIDFV
        typingIDFV = newIDFV
        delegate.saveContainer(container: container)
    }

    func saveContainer() {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            errorInfo = "lc.container.inUseBy %@".localizeWithFormat(usingLC)
            errorShow = true
            return
        }
        
        delegate.saveContainer(container: container)
    }
    
    func openDataFolder() {
        let url = URL(string:"shareddocuments://\(LCPath.dataPath.path)/\(container.folderName)")
        UIApplication.shared.open(url!)
    }
    
    func setAsDefault() {
        delegate.setDefaultContainer(container: container)
    }
    
    func removeContainer() async {
        guard container.storageBookMark == nil, container.resolvedContainerURL == nil else { return }
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            errorInfo = "lc.container.inUseBy %@".localizeWithFormat(usingLC)
            errorShow = true
            return
        }
        guard let ans = await removeContainerAlert.open(), ans else {
            return
        }
        do {
            let fm = FileManager.default
            try fm.removeItem(at: container.containerURL)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
        
        LCICloudStorageConfig.clearContainerFolder(folderName: container.folderName)
        dismiss()
        delegate.unbindContainer(container: container)
    }
    
    func unbindContainer() {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            errorInfo = "lc.container.inUseBy %@".localizeWithFormat(usingLC)
            errorShow = true
            return
        }
        
        LCICloudStorageConfig.clearContainerFolder(folderName: container.folderName)
        dismiss()
        delegate.unbindContainer(container: container)
    }
    
    func cleanUpKeychain() async {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            errorInfo = "lc.container.inUseBy %@".localizeWithFormat(usingLC)
            errorShow = true
            return
        }
        guard let ans = await removeKeychainAlert.open(), ans else {
            return
        }
        
        LCUtils.removeAppKeychain(dataUUID: container.folderName)
    }
    
    func cleanUpManagedKeychain() async {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            errorInfo = "lc.container.inUseBy %@".localizeWithFormat(usingLC)
            errorShow = true
            return
        }
        guard let ans = await removeManagedKeychainAlert.open(), ans else {
            return
        }
        
        do {
            let fm = FileManager.default
            var targets: [URL] = []
            if let managedURL = delegate.getManagedKeychainURL(container: container) {
                targets.append(managedURL)
            }
            targets.append(container.containerURL.appendingPathComponent("Library/LCManagedKeychain", isDirectory: true))
            for url in targets where fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
            successInfo = "lc.container.removeManagedKeychainSuccess".loc
            successShow = true
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
    
    func deleteData() async {
        if let usingLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) {
            errorInfo = "lc.container.inUseBy %@".localizeWithFormat(usingLC)
            errorShow = true
            return
        }
        guard let ans = await deleteDataAlert.open(), ans else {
            return
        }
        do {
            let fm = FileManager.default
            for file in try fm.contentsOfDirectory(at: container.containerURL, includingPropertiesForKeys: nil) {
                if file.lastPathComponent == "LCContainerInfo.plist" {
                    continue
                }
                try fm.removeItem(at: file)
            }
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
}
