import Foundation

enum LCAppDataRemoval {
    static func remove(container: LCContainer, appFolder: String?, isSharedApp: Bool, fileManager: FileManager = .default) throws {
        let containerURL = container.containerURL
        var targets = [containerURL.appendingPathComponent("Library/LCManagedKeychain", isDirectory: true)]
        if let appFolder {
            let owner = isSharedApp
                ? LCPath.lcGroupDocPath.path
                : LCPath.docPath.deletingLastPathComponent().path
            if let store = LCSharedUtils.managedKeychainURL(app: appFolder, container: container.folderName, owner: owner) {
                targets.append(store)
            }
        }
        for url in targets where fileManager.fileExists(atPath: url.path) {
            try fileManager.removeItem(at: url)
        }
        try fileManager.removeItem(at: containerURL)
        LCUtils.removeAppKeychain(dataUUID: container.folderName)
    }

    static func removeUnusedOwnedKeychainStores(folder: String, fileManager: FileManager = .default) throws {
        for owner in [LCPath.docPath.deletingLastPathComponent().path, LCPath.lcGroupDocPath.path] {
            guard let root = LCSharedUtils.managedKeychainRoot(owner: owner) else { continue }
            guard fileManager.fileExists(atPath: root.path) else { continue }
            for app in try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                guard let appFolder = app.lastPathComponent.removingPercentEncoding,
                      let store = LCSharedUtils.managedKeychainURL(app: appFolder, container: folder, owner: owner),
                      fileManager.fileExists(atPath: store.path) else { continue }
                try fileManager.removeItem(at: store)
            }
        }
    }
}
