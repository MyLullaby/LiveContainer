import Foundation

enum LCAppDataRemoval {
    static func privateFolders(of app: LCAppModel) -> Set<String> {
        // A failed bookmark resolution can leave containerURL pointing at a local namesake.
        let external = Set(app.uiContainers.filter {
            $0.storageBookMark != nil || $0.resolvedContainerURL != nil
        }.map(\.folderName))
        return Set(app.uiContainers.map(\.folderName)).subtracting(external)
    }

    static func unusedFolders(in model: SharedModel) -> Set<String> {
        var folders = Set(model.appDataFolderNames)
        for app in model.apps + model.hiddenApps {
            folders.subtract(app.uiContainers.map(\.folderName))
            if let folder = app.appInfo.dataUUID { folders.remove(folder) }
        }
        return folders
    }

    private static func requireIdle(_ folder: String) throws {
        if let host = LCSharedUtils.getContainerUsingLCScheme(withFolderName: folder) {
            throw "lc.container.inUseBy %@".localizeWithFormat(host)
        }
        if MultitaskManager.isUsing(container: folder) {
            throw "lc.container.inUse".loc
        }
    }

    // A previous attempt may already have removed this target before a later step failed.
    private static func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            if FileManager.default.fileExists(atPath: url.path) { throw error }
        }
    }

    static func removeFolder(_ folder: String, in model: SharedModel) throws {
        guard LCUtils.isSafeSinglePathComponent(folder), !folder.contains("\0") else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try requireIdle(folder)
        let root = LCPath.docPath.resolvingSymlinksInPath().appendingPathComponent("Data/Application")
        let url = root.appendingPathComponent(folder)
        guard url.resolvingSymlinksInPath().path == url.path else { throw CocoaError(.fileWriteNoPermission) }
        try removeIfPresent(url)
        model.appDataFolderNames.removeAll { $0 == folder }
        LCUtils.removeAppKeychain(dataUUID: folder)
    }

    static func uninstall(_ app: LCAppModel, deleteData: Bool, in model: SharedModel) throws {
        let info = app.appInfo
        let installed = model.apps + model.hiddenApps
        guard installed.contains(app), !info.isShared, !(info is BuiltInSideStoreAppInfo),
              let name = info.relativeBundlePath, name.hasSuffix(".app"), LCUtils.isSafeSinglePathComponent(name),
              info.bundlePath() == LCPath.bundlePath.appendingPathComponent(name).path else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let bundle = LCPath.docPath.resolvingSymlinksInPath().appendingPathComponent("Applications").appendingPathComponent(name)
        guard bundle.resolvingSymlinksInPath().path == bundle.path,
              FileManager.default.fileExists(atPath: bundle.path) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        if app.isAppRunning || app.isSigningInProgress { throw "lc.container.inUse".loc }
        let folders = privateFolders(of: app)
        for container in app.uiContainers { try requireIdle(container.folderName) }
        if deleteData {
            for other in installed where other !== app {
                if other.uiContainers.contains(where: { folders.contains($0.folderName) }) ||
                    other.appInfo.dataUUID.map(folders.contains) == true {
                    throw "lc.container.inUse".loc
                }
            }
            let owner = LCPath.docPath.deletingLastPathComponent().resolvingSymlinksInPath()
            for folder in folders.sorted() {
                guard let store = LCSharedUtils.managedKeychainURL(app: name, container: folder, owner: owner.path),
                      store.resolvingSymlinksInPath().path == store.path else {
                    throw CocoaError(.fileWriteNoPermission)
                }
                // The legacy store is inside the data folder. Keep the separate store until
                // folder removal succeeds, and keep the bundle available for a retry on failure.
                try removeFolder(folder, in: model)
                try removeIfPresent(store)
            }
        }
        try FileManager.default.removeItem(at: bundle)
    }
}
