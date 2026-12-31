import Foundation


extension LCAppModel {

    @MainActor
    @objc
    func runFromObjectiveC(multitask: NSNumber?, containerFolderName: String?, bundleIdOverride: String?,
                           urlStr: String?, forceJIT: NSNumber?, completionHandler: @escaping (Error?) -> Void) {
        Task {
            do {
                try await runApp(multitask: multitask?.boolValue, containerFolderName: containerFolderName,
                                 bundleIdOverride: bundleIdOverride, urlStr: urlStr, forceJIT: forceJIT?.boolValue)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}

extension SharedModel {
    @MainActor
    func registerApp(_ app: LCAppModel, replacing previous: LCAppModel? = nil) {
        if let previous, let index = apps.firstIndex(of: previous), !app.uiIsHidden {
            apps[index] = app
        } else if let previous, let index = hiddenApps.firstIndex(of: previous), app.uiIsHidden {
            hiddenApps[index] = app
        } else {
            if let previous {
                removeFromAppLists(previous)
            }
            if app.uiIsHidden {
                hiddenApps.append(app)
            } else {
                apps.append(app)
            }
        }
        refreshAppIndexes()
    }

    @MainActor
    private func removeFromAppLists(_ app: LCAppModel) {
        if apps.contains(app) { apps.removeAll { $0 === app } }
        if hiddenApps.contains(app) { hiddenApps.removeAll { $0 === app } }
    }

    @MainActor
    func unregisterApp(_ app: LCAppModel) {
        removeFromAppLists(app)
        refreshAppIndexes()
    }

    @MainActor
    func updateVisibility(of app: LCAppModel) {
        guard apps.contains(app) || hiddenApps.contains(app) else { return }
        if app.uiIsHidden {
            apps.removeAll { $0 === app }
            if !hiddenApps.contains(app) { hiddenApps.append(app) }
        } else {
            hiddenApps.removeAll { $0 === app }
            if !apps.contains(app) { apps.append(app) }
        }
        refreshAppIndexes()
    }

    @MainActor
    func refreshAppIndexes() {
        let emulators = apps.filter(\.uiIs32bitEmulator) + hiddenApps.filter(\.uiIs32bitEmulator)
        if arm32EmuApps != emulators { arm32EmuApps = emulators }
        if multiLCStatus == 0 {
            var schemes = Set<String>()
            for app in apps {
                if let values = app.appInfo.urlSchemes() as? [String] {
                    schemes.formUnion(values)
                }
            }
            let defaults: UserDefaults = UserDefaults.lcShared()
            let saved = defaults.stringArray(forKey: "LCGuestURLSchemes")
            if saved?.count != schemes.count || saved.map({ Set($0) }) != schemes {
                defaults.set(Array(schemes), forKey: "LCGuestURLSchemes")
            }
        }
        NotificationCenter.default.post(name: .LCUIAppListDidChange, object: nil)
    }
}

@MainActor
extension LCUITweakHelper {
    @objc
    public static func apps() -> [LCAppModel] {
        return DataManager.shared.model.apps
    }
    
    @objc
    public static func hiddenApps() -> [LCAppModel] {
        return DataManager.shared.model.hiddenApps
    }
    
    @objc
    public static func arm32EmuApps() -> [LCAppModel] {
        return DataManager.shared.model.arm32EmuApps
    }
    
    // note on calling these 3 api: You are fully responsible for installing(signing) the app and seting up the LCAppModel right.
    // Call these 3 apis to make the app be (un)registered lc-wide so other part of lc can handle the app correctly
    public static func addApp(_ app: LCAppModel) {
        DataManager.shared.model.registerApp(app)
    }

    public static func removeApp(_ app: LCAppModel) {
        DataManager.shared.model.unregisterApp(app)
    }
    
    public static func updateVisibility(_ app: LCAppModel) {
        DataManager.shared.model.updateVisibility(of: app)
    }

}
