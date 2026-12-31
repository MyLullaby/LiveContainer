//
//  LCMultiLCManagementView.swift
//  LiveContainer
//
//  Created by s s on 2025/9/1.
//

import SwiftUI

protocol InstallAnotherLCButtonDelegate {
    func installAnotherLC(name: String) async
}

private let multiLCLaunchPriorityKey = "LCMultiLaunchPriority"

private struct LaunchPriorityLC: Identifiable, Hashable {
    let scheme: String
    let displayName: String

    var id: String { scheme }
}

private func makeLaunchPriorityLC(scheme: String) -> LaunchPriorityLC {
    let index = LCSharedUtils.lcSchemeIndex(scheme)
    if index <= 1 {
        return LaunchPriorityLC(scheme: "livecontainer", displayName: "LiveContainer")
    }
    let copyName = "LiveContainer\(index)"
    let friendly = LCUtils.displayName(forLCBundleName: copyName)
    return LaunchPriorityLC(scheme: scheme.lowercased(), displayName: "\(friendly) (LC\(index))")
}

struct InstallAnotherLCButton : View {
    @State var lcName : String
    @State var displayLabel : String
    @State var detected = false
    let delegate : InstallAnotherLCButtonDelegate
    
    init(lcName: String, delegate: InstallAnotherLCButtonDelegate) {
        self._lcName = State(initialValue: lcName)
        let friendly = LCUtils.displayName(forLCBundleName: lcName)
        let label = friendly == lcName ? lcName : "\(friendly) (\(lcName))"
        self._displayLabel = State(initialValue: label)
        self._detected = State(initialValue: LCSharedUtils.canOpenLCScheme(lcName.lowercased()))
        self.delegate = delegate
    }
    
    var body: some View {
        Button {
            Task { await delegate.installAnotherLC(name: lcName)}
        } label: {
            HStack {
                Text(displayLabel)
                Spacer()
                if detected {
                    Text("✓")
                        .foregroundStyle(.green)
                } else {
                    Text("✗")
                        .foregroundStyle(.gray)
                }

            }
        }
        .onForeground {
            updateInstallStatus()
        }
    }
    
    func updateInstallStatus() {
        detected = LCSharedUtils.canOpenLCScheme(lcName.lowercased())
    }
}

struct LCMultiLCManagementView : View, InstallAnotherLCButtonDelegate {
    @AppStorage("LCMultiAllowGameCategory") var useGameCategory = false
    @AppStorage("LCMultiAllowGameMode") var allowGameMode = false
    @State var errorShow = false
    @State var errorInfo = ""
    @State var successShow = false
    @State var successInfo = ""
    
    @State private var showShareSheet = false
    @State private var shareURL : URL? = nil
    @StateObject private var installLC2Alert = AlertHelper<Int>()
    @State private var launchPriorityItems: [LaunchPriorityLC] = []
    @State private var visibleMaxSlot: Int = 5

    let storeName = LCUtils.getStoreName()

    var body: some View {
        Form {
            Section {
                ForEach(2...visibleMaxSlot, id: \.self) { index in
                    InstallAnotherLCButton(lcName: "LiveContainer\(index)", delegate: self)
                }
                Button {
                    visibleMaxSlot += 5
                } label: {
                    Label("显示更多实例", systemImage: "plus.circle")
                }
            } header: {
                Text("lc.settings.multiLCInstall".loc)
            }

            Section {
                ForEach(launchPriorityItems) { item in
                    Text(item.displayName)
                }
                .onMove { source, destination in
                    launchPriorityItems.move(fromOffsets: source, toOffset: destination)
                    saveLaunchPriority()
                }
            } header: {
                Text("lc.settings.multiLCLaunchPriority".loc)
            } footer: {
                Text("lc.settings.multiLCLaunchPriorityDesc".loc)
            }
            Section {
                Toggle(isOn: $useGameCategory) {
                    Text("lc.settings.multiLCInstall.useGameCategory".loc)
                }
                Toggle(isOn: $allowGameMode) {
                    Text("lc.settings.multiLCInstall.allowGameMode".loc)
                }
            } header: {
                Text("lc.common.miscellaneous".loc)
            }
        }
        .environment(\.editMode, .constant(.active))
        .onAppear {
            reloadLaunchPriorityItems()
        }
        .alert("lc.common.error".loc, isPresented: $errorShow){
        } message: {
            Text(errorInfo)
        }
        .alert("lc.common.success".loc, isPresented: $successShow){
        } message: {
            Text(successInfo)
        }
        .alert("lc.settings.multiLCInstall".loc, isPresented: $installLC2Alert.show) {
            if(UserDefaults.sideStoreExist()) {
                Button {
                    installLC2Alert.close(result: 2)
                } label: {
                    Text("lc.settings.multiLCInstall.installWithBuiltInSideStore".loc)
                }
            }
            
            Button {
                installLC2Alert.close(result: 1)
            } label: {
                Text("lc.common.continue".loc)
            }
            
            Button("lc.common.cancel".loc, role: .cancel) {
                installLC2Alert.close(result: 0)
            }
        } message: {
            Text("lc.settings.multiLCInstallAlertDesc %@".localizeWithFormat(storeName))
        }
        .sheet(isPresented: $showShareSheet) {
            if let shareURL = shareURL {
                ActivityViewController(activityItems: [shareURL])
            }
        }
        .navigationTitle("lc.settings.multiLC".loc)
        .navigationBarTitleDisplayMode(.inline)
    }
    
    private func isInstalled(scheme: String) -> Bool {
        if scheme == "livecontainer" {
            return true
        }
        return LCSharedUtils.canOpenLCScheme(scheme)
    }

    private func reloadLaunchPriorityItems() {
        let allKnown = (LCSharedUtils.lcUnorderedUrlSchemes() ?? ["livecontainer", "livecontainer2", "livecontainer3"])
            .map { makeLaunchPriorityLC(scheme: $0) }
        let installedItems = allKnown.filter { isInstalled(scheme: $0.scheme) }
        let maxInstalledIndex = installedItems.map { LCSharedUtils.lcSchemeIndex($0.scheme) }.max() ?? 1
        if maxInstalledIndex + 1 > visibleMaxSlot {
            visibleMaxSlot = maxInstalledIndex + 1
        }
        let installedByScheme = Dictionary(uniqueKeysWithValues: installedItems.map { ($0.scheme, $0) })
        let installedSchemes = Set(installedItems.map(\.scheme))
        let savedSchemes = LCUtils.appGroupUserDefault.array(forKey: multiLCLaunchPriorityKey) as? [String] ?? []
        var orderedSchemes: [String] = []

        for rawScheme in savedSchemes {
            let scheme = rawScheme.lowercased()
            guard installedSchemes.contains(scheme), !orderedSchemes.contains(scheme) else {
                continue
            }
            orderedSchemes.append(scheme)
        }

        for item in installedItems {
            if !orderedSchemes.contains(item.scheme) {
                orderedSchemes.append(item.scheme)
            }
        }

        launchPriorityItems = orderedSchemes.compactMap { installedByScheme[$0] }
        saveLaunchPriority()
    }

    private func saveLaunchPriority() {
        LCUtils.appGroupUserDefault.set(launchPriorityItems.map(\.scheme), forKey: multiLCLaunchPriorityKey)
    }

    func installAnotherLC(name: String) async {
        if LCSharedUtils.appGroupID() == nil {
            errorInfo = "lc.settings.unsupportedInstallMethod".loc
            errorShow = true
            return;
        }
        
        guard let result = await installLC2Alert.open(), result != 0 else {
            return
        }
        
        do {
            var extraInfo: [String : Any] = [:]
            if useGameCategory {
                extraInfo["LSApplicationCategoryType"] = "public.app-category.games"
            }
            if allowGameMode {
                extraInfo["GCSupportsGameMode"] = true
                extraInfo["LSSupportsGameMode"] = true
            }
            let packedIpaUrl = try LCUtils.archiveIPA(withBundleName: name, includingExtraInfoDict: extraInfo)
            
            shareURL = packedIpaUrl
            
            if(result == 2) {
                let launchURLStr = packedIpaUrl.absoluteString
                let bookmark = try packedIpaUrl.bookmarkData(
                    options: URL.BookmarkCreationOptions(rawValue: 1 << 11),
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                LCUtils.appGroupUserDefault.set(bookmark, forKey: "LCLaunchExtensionFileBookmark")
                try await LCUtils.openSideStore(urlStr: launchURLStr)
                return
            }
            
            showShareSheet = true
            
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
}
