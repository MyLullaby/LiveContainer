//
//  LiveContainerSwiftUIApp.swift
//  LiveContainer
//
//  Created by s s on 2025/5/16.
//
import SwiftUI

@main
struct LiveContainerSwiftUIApp : SwiftUI.App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    init() {
        DataManager.shared.model.selectStartupTab()
        do {
            try DataManager.shared.model.reloadApps()
        } catch {
            NSLog("[LC] error:\(error)")
        }
        Task.detached {
            LCDebugLog.refreshICloudSyncFromHostDefaults()
            await Self.initMiscellaneous()
        }
    }

    nonisolated private static func initMiscellaneous() async {
        let fm = FileManager()
        var tempAppDataFolderNames: [String] = []
        var tempTweakFolderNames: [String] = []

        do {
            // load document folders
            try fm.createDirectory(at: LCPath.dataPath, withIntermediateDirectories: true)
            tempAppDataFolderNames = try LCPath.directoryNames(in: LCPath.dataPath)
            
            // load tweak folders
            try fm.createDirectory(at: LCPath.tweakPath, withIntermediateDirectories: true)
            for tweakDir in try LCPath.directoryNames(in: LCPath.tweakPath) {
                let folderName = tweakDir.hasSuffix(".disabled") ? String(tweakDir.dropLast(".disabled".count)) : tweakDir
                if folderName.caseInsensitiveCompare(LCAddOn.folderName) != .orderedSame {
                    tempTweakFolderNames.append(folderName)
                }
            }
        } catch {
            NSLog("[LC] error:\(error)")
        }
        
        await MainActor.run { [tempAppDataFolderNames, tempTweakFolderNames] in
            let model = DataManager.shared.model
            // A guest may have created a container while the startup scan was running.
            var known = Set(tempAppDataFolderNames)
            let createdDuringScan = model.appDataFolderNames.filter { known.insert($0).inserted }
            model.appDataFolderNames = tempAppDataFolderNames + createdDuringScan
            model.tweakFolderNames = tempTweakFolderNames
        }
    }
    
    var body: some Scene {
        WindowGroup(id: "Main") {
            LCTabView()
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .environmentObject(DataManager.shared.model)
                .environmentObject(LCAppSortManager.shared)
        }
        
        if UIApplication.shared.supportsMultipleScenes, #available(iOS 16.1, *) {
            WindowGroup(id: "appView", for: String.self) { $id in
                if let id {
                    MultitaskAppWindow(id: id)
                }
            }

        }
    }
    
}
