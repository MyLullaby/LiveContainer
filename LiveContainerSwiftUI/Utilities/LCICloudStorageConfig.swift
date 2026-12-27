import Foundation

enum LCICloudStorageConfig {
    static let globalBookmarkKey = "LCICloudStorageBookmark"
    static let globalDisplayNameKey = "LCICloudStorageDisplayName"

    enum FolderStatus: Equatable {
        case localDefault
        case authorized(name: String)
        case staleOrUnavailable(name: String)
    }

    private static func containerBookmarkKey(_ folderName: String) -> String {
        "LCICloudContainerBookmark.\(folderName)"
    }

    private static func containerDisplayNameKey(_ folderName: String) -> String {
        "LCICloudContainerDisplayName.\(folderName)"
    }

    static func globalStatus() -> FolderStatus {
        checkStatus(bookmarkKey: globalBookmarkKey, nameKey: globalDisplayNameKey)
    }

    static func saveGlobalFolder(url: URL) throws -> String {
        try saveFolder(url: url, bookmarkKey: globalBookmarkKey, nameKey: globalDisplayNameKey)
    }

    static func clearGlobalFolder() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: globalBookmarkKey)
        defaults.removeObject(forKey: globalDisplayNameKey)
    }

    static func containerStatus(folderName: String) -> FolderStatus {
        checkStatus(
            bookmarkKey: containerBookmarkKey(folderName),
            nameKey: containerDisplayNameKey(folderName)
        )
    }

    static func saveContainerFolder(folderName: String, url: URL) throws -> String {
        try saveFolder(
            url: url,
            bookmarkKey: containerBookmarkKey(folderName),
            nameKey: containerDisplayNameKey(folderName)
        )
    }

    static func clearContainerFolder(folderName: String) {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: containerBookmarkKey(folderName))
        defaults.removeObject(forKey: containerDisplayNameKey(folderName))
    }

    private static func checkStatus(bookmarkKey: String, nameKey: String) -> FolderStatus {
        let defaults = UserDefaults.standard
        guard let bookmarkData = defaults.data(forKey: bookmarkKey), !bookmarkData.isEmpty else {
            return .localDefault
        }
        let savedName = defaults.string(forKey: nameKey)
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return .staleOrUnavailable(name: savedName ?? "外部文件夹")
        }
        let displayName = savedName ?? url.lastPathComponent
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard accessed, FileManager.default.fileExists(atPath: url.path) else {
            return .staleOrUnavailable(name: displayName)
        }
        return .authorized(name: displayName)
    }

    private static func saveFolder(url: URL, bookmarkKey: String, nameKey: String) throws -> String {
        let accessed = url.startAccessingSecurityScopedResource()
        guard accessed else {
            throw "无法访问所选文件夹，请重新授权。"
        }
        defer {
            url.stopAccessingSecurityScopedResource()
        }
        _ = try FileManager.default.contentsOfDirectory(atPath: url.path)
        guard let bookmarkData = LCUtils.bookmark(for: url), !bookmarkData.isEmpty else {
            throw "无法为所选文件夹生成访问书签。"
        }
        let displayName = url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
        let defaults = UserDefaults.standard
        defaults.set(bookmarkData, forKey: bookmarkKey)
        defaults.set(displayName, forKey: nameKey)
        return displayName
    }
}
