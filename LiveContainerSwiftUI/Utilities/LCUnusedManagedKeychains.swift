import Foundation

enum LCUnusedManagedKeychains {
    struct Store: Hashable, Sendable {
        let url: URL
        let app: String
        let container: String
    }

    private static let fileManager = FileManager.default
    private static let directoryKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]

    static func scan(documents: URL, shared: URL?) throws -> Set<Store> {
        let locations = [(documents.deletingLastPathComponent(), documents)]
            + (shared.map { [($0, $0)] } ?? [])
        var stores = Set<Store>()
        for (owner, _) in locations {
            let owner = owner.standardizedFileURL.resolvingSymlinksInPath()
            guard let root = LCSharedUtils.managedKeychainRoot(owner: owner.path),
                  root.resolvingSymlinksInPath().path == root.path else { continue }
            for appDirectory in try children(of: root) where try isDirectory(appDirectory) {
                guard let app = appDirectory.lastPathComponent.removingPercentEncoding, app.hasSuffix(".app"),
                      !app.contains("/") else { continue }
                for directory in try children(of: appDirectory) where try isDirectory(directory) {
                    guard let container = directory.lastPathComponent.removingPercentEncoding,
                          !container.isEmpty, container != ".", container != "..", !container.contains("/"),
                          let expected = LCSharedUtils.managedKeychainURL(app: app, container: container, owner: owner.path),
                          expected.path == directory.resolvingSymlinksInPath().path else { continue }
                    stores.insert(Store(url: expected, app: app, container: container))
                }
            }
        }
        guard !stores.isEmpty else { return [] }

        var dataFolders = Set<String>()
        var references = [String: Set<String>]()
        let apps = Set(stores.map(\.app))
        for (_, docs) in locations {
            // Unbound data folders can be attached again; keep their keychains too.
            dataFolders.formUnion(try children(of: docs.appendingPathComponent("Data/Application")).map(\.lastPathComponent))
            for bundle in try children(of: docs.appendingPathComponent("Applications")) where apps.contains(bundle.lastPathComponent) {
                let info = try appMetadata(in: bundle)
                let app = bundle.lastPathComponent
                if let container = info.LCDataUUID { references[app, default: []].insert(container) }
                references[app, default: []].formUnion(info.LCContainers?.map(\.folderName) ?? [])
            }
        }
        return stores.filter {
            !dataFolders.contains($0.container)
                && references[$0.app]?.contains($0.container) != true
                && LCSharedUtils.getContainerUsingLCScheme(withFolderName: $0.container) == nil
        }
    }

    static func remove(_ approved: Set<Store>, documents: URL, shared: URL?) throws -> Int {
        let current = try scan(documents: documents, shared: shared)
        var removed = 0
        for store in approved.intersection(current).sorted(by: { $0.url.path < $1.url.path }) {
            let url = store.url
            guard LCSharedUtils.getContainerUsingLCScheme(withFolderName: store.container) == nil,
                  url.resolvingSymlinksInPath().path == url.path, try isDirectory(url) else { continue }
            try fileManager.removeItem(at: url)
            removed += 1
        }
        return removed
    }

    private static func children(of directory: URL) throws -> [URL] {
        do {
            return try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(directoryKeys))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }
    }

    private static func isDirectory(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: directoryKeys)
        return values.isDirectory == true && values.isSymbolicLink == false
    }

    private struct AppMetadata: Decodable {
        struct Container: Decodable {
            let folderName: String
        }

        let LCDataUUID: String?
        let LCContainers: [Container]?
    }

    private static func appMetadata(in bundle: URL) throws -> AppMetadata {
        let data: Data
        do {
            data = try Data(contentsOf: bundle.appendingPathComponent("LCAppInfo.plist"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            data = try Data(contentsOf: bundle.appendingPathComponent("Info.plist"))
        }
        return try PropertyListDecoder().decode(AppMetadata.self, from: data)
    }
}
