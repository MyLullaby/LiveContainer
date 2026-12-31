//
//  LCUtilsExtensions.swift
//  LiveContainer
//
//  Created by s s on 2026/3/20.
//

import LocalAuthentication

enum LCGuestExportMode: Sendable {
    case standardSignable
    case lcFullBackup
}

struct LCGuestBackupContainerSnapshot: Sendable {
    let folderName: String
    let name: String
    let containerURL: URL
    let managedKeychainURL: URL?
    let appIdentifier: String
    let keychainGroupId: Int
    let isolateAppGroup: Bool
    let spoofIdentifierForVendor: Bool
    let spoofedIdentifier: String?
    let deviceSpoofingEnabled: Bool
    let deviceSpoofModelEnabled: Bool
    let deviceSpoofProfile: String
    let deviceSpoofIDFA: String
    let deviceSpoofDeviceName: String
    let deviceSpoofFingerprintExtras: Bool
}

struct LCGuestExportRequest: Sendable {
    let mode: LCGuestExportMode
    let bundleURL: URL
    let relativeBundlePath: String
    let isShared: Bool
    let defaultDataFolder: String?
    let tweakFolderName: String?
    let containers: [LCGuestBackupContainerSnapshot]
}

struct LCGuestBackupContainerEntry {
    let folderName: String
    let name: String
    let hasData: Bool
    let hasManagedKeychain: Bool
}

struct LCGuestBackupManifest {
    let formatVersion: Int
    let originalAppFolderName: String?
    let defaultDataFolder: String?
    let sourceLCBundleId: String?
    let tweakFolderName: String?
    let appGroupIDs: [String]
    let appInfo: [String: Any]
    let doUseLCBundleId: Bool
    let isShared: Bool
    let containers: [LCGuestBackupContainerEntry]
}

struct LCGuestBackupRestoreResult {
    let restoredContainerFolders: [String]
    let restoredTweakFolderName: String?
    let restoredTweakFolderURL: URL?
}

// Keep replaced directories on their original volume until the staged app is
// installed. A throwing copy or final bundle replacement unwinds in reverse order.
struct LCGuestRestoreTransaction {
    private struct Change {
        let target: URL
        let previous: URL?
        // A removal leaves the path vacant. Only a replacement owns an item here.
        let installedID: NSObjectProtocol?
    }
    private var changes: [Change] = []
    private let fm = FileManager.default

    private func previousURL(for target: URL) -> URL {
        target.deletingLastPathComponent().appendingPathComponent(".LCPrevious-\(UUID().uuidString)", isDirectory: true)
    }

    private func identifier(of item: URL) throws -> NSObjectProtocol {
        var url = item
        url.removeCachedResourceValue(forKey: .fileResourceIdentifierKey)
        guard let id = try url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        return id
    }

    mutating func replace(_ target: URL, with staged: URL) throws {
        let installedID = try identifier(of: staged)
        let original: URL?
        if fm.fileExists(atPath: target.path) {
            let previous = previousURL(for: target)
            _ = try fm.replaceItemAt(target, withItemAt: staged, backupItemName: previous.lastPathComponent,
                                     options: [.usingNewMetadataOnly, .withoutDeletingBackupItem])
            original = previous
        } else {
            try fm.moveItem(at: staged, to: target)
            original = nil
        }
        changes.append(Change(target: target, previous: original, installedID: installedID))
    }

    mutating func remove(_ target: URL) throws {
        let previous = previousURL(for: target)
        try fm.moveItem(at: target, to: previous)
        changes.append(Change(target: target, previous: previous, installedID: nil))
    }

    func rollback() throws {
        var failures: [String] = []
        for change in changes.reversed() {
            do {
                // Another LC may have recreated this path. Never replace or remove its item.
                let installed = change.installedID != nil && fm.fileExists(atPath: change.target.path)
                if installed, let id = change.installedID, !id.isEqual(try identifier(of: change.target)) {
                    throw CocoaError(.fileWriteFileExists, userInfo: [NSFilePathErrorKey: change.target.path])
                }
                if let previous = change.previous {
                    if installed {
                        _ = try fm.replaceItemAt(change.target, withItemAt: previous, options: .usingNewMetadataOnly)
                    } else {
                        try fm.moveItem(at: previous, to: change.target)
                    }
                } else if installed {
                    try fm.removeItem(at: change.target)
                }
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        if !failures.isEmpty {
            throw LCPluginError("恢复失败，部分目录未能回滚。\(failures.joined(separator: "\n"))")
        }
    }

    func finish() throws {
        var failures: [String] = []
        for change in changes {
            guard let previous = change.previous else { continue }
            do { try fm.removeItem(at: previous) }
            catch { failures.append(error.localizedDescription) }
        }
        if !failures.isEmpty {
            throw LCPluginError("应用已安装，但未能清理部分恢复临时目录。\(failures.joined(separator: "\n"))")
        }
    }
}

extension LCUtils {
    public static let appGroupUserDefault = UserDefaults.init(suiteName: LCSharedUtils.appGroupID()) ?? UserDefaults.standard
    private static let backupDirectoryName = "LCBackup"
    private static let backupManifestName = "manifest.plist"

    private static let transientAppInfoKeys: Set<String> = [
        "LCPatchRevision", "LCExpirationDate", "LCTeamId", "cachedColor", "cachedColorDark",
        "LCClassicModeCache", "LCContainers", "LCDataUUID", "LCOrignalBundleIdentifier",
        "doUseLCBundleId", "LCTweakFolder"
    ]

    static func isSafeSinglePathComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\0")
    }

    /// Recursively copies regular files, directories, and in-root symlinks while skipping
    /// special files (sockets/FIFOs) and symlinks escaping the source root.
    private static func copyDirectorySafely(
        from sourceDir: URL,
        to destDir: URL,
        skipTransientKeychainFiles: Bool = false
    ) throws {
        let fm = FileManager.default
        let resolvedSourceRoot = sourceDir.resolvingSymlinksInPath()
        let rootPrefix = resolvedSourceRoot.path.hasSuffix("/") ? resolvedSourceRoot.path : resolvedSourceRoot.path + "/"
        // FileManager.enumerator(at:) returns /private/var/... paths while
        // URL.resolvingSymlinksInPath() strips /private, so match against realpath too.
        let realSourceRootPath = resolvedSourceRoot.withUnsafeFileSystemRepresentation { ptr -> String in
            guard let ptr, let resolved = realpath(ptr, nil) else { return resolvedSourceRoot.path }
            defer { free(resolved) }
            return String(cString: resolved)
        }
        let realRootPrefix = realSourceRootPath.hasSuffix("/") ? realSourceRootPath : realSourceRootPath + "/"
        let enumerationRoot = URL(fileURLWithPath: realSourceRootPath, isDirectory: true)
        let merging = fm.fileExists(atPath: destDir.path)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        var enumerationError: Error?
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let enumerator = fm.enumerator(at: enumerationRoot, includingPropertiesForKeys: Array(keys),
                                              options: [], errorHandler: { _, error in
            enumerationError = error
            return false
        }) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: sourceDir])
        }

        // The enumerator visits each directory before its children. The staging
        // tree is normally new, so avoid two filesystem operations per file.
        for case let itemURL as URL in enumerator {
            let values = try itemURL.resourceValues(forKeys: keys)
            let itemPath = itemURL.path
            let relativePath: String
            if itemPath.hasPrefix(realRootPrefix) {
                relativePath = String(itemPath.dropFirst(realRootPrefix.count))
            } else if itemPath.hasPrefix(rootPrefix) {
                relativePath = String(itemPath.dropFirst(rootPrefix.count))
            } else {
                continue
            }
            guard !relativePath.isEmpty else { continue }
            if skipTransientKeychainFiles, values.isRegularFile == true {
                let name = itemURL.lastPathComponent
                if name.hasSuffix(".lock") || name.hasSuffix("-shm") {
                    continue
                }
                if name.hasSuffix("-wal"), (values.fileSize ?? 0) == 0 {
                    continue
                }
            }
            let targetURL = destDir.appendingPathComponent(relativePath, isDirectory: values.isDirectory == true)

            if values.isSymbolicLink == true {
                let resolvedTarget = itemURL.resolvingSymlinksInPath().path
                if resolvedTarget == resolvedSourceRoot.path || resolvedTarget.hasPrefix(rootPrefix) {
                    let rawDest = try fm.destinationOfSymbolicLink(atPath: itemPath)
                    if merging { try? fm.removeItem(at: targetURL) }
                    try fm.createSymbolicLink(atPath: targetURL.path, withDestinationPath: rawDest)
                }
            } else if values.isDirectory == true {
                try fm.createDirectory(at: targetURL, withIntermediateDirectories: true)
            } else if values.isRegularFile == true {
                if merging { try? fm.removeItem(at: targetURL) }
                try fm.copyItem(at: itemURL, to: targetURL)
            }
        }
        if let enumerationError { throw enumerationError }
    }

    private static func unpatchExecutable(at url: URL, originalAlignments: NSMutableDictionary?) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        if let err = LCParseMachO(url.path, false, { _, header, _, _, _ in
            guard let header else { return }
            if header.pointee.cputype == CPU_TYPE_ARM64 {
                LCUnpatchExecSlice(header)
                if let originalAlignments, originalAlignments.count > 0 {
                    LCPatchCommonSectionAlignment(header, false, originalAlignments)
                }
            }
        }) {
            throw LCPluginError("还原可执行文件失败（\(url.lastPathComponent)）：\(err)")
        }
    }

    private static func restoreOriginalBundleIdentifierIfNeeded(in appURL: URL, lcAppInfo: [String: Any]?) throws {
        guard let lcAppInfo,
              (lcAppInfo["doUseLCBundleId"] as? Bool) == true,
              let originalBundleID = lcAppInfo["LCOrignalBundleIdentifier"] as? String,
              !originalBundleID.isEmpty else {
            return
        }
        let infoURL = appURL.appendingPathComponent("Info.plist")
        guard var infoDict = try PropertyListSerialization.propertyList(
            from: Data(contentsOf: infoURL),
            format: nil
        ) as? [String: Any] else {
            return
        }
        infoDict["CFBundleIdentifier"] = originalBundleID
        let data = try PropertyListSerialization.data(fromPropertyList: infoDict, format: .binary, options: 0)
        try data.write(to: infoURL, options: .atomic)
    }

    private static func extractAppGroupIdentifiers(in appURL: URL, executableName: String, bundleIdentifier: String?) -> [String] {
        let fm = FileManager.default
        let hostAppGroup = LCSharedUtils.appGroupID()
        var found = Set<String>()

        func collectFromEntitlements(of binaryURL: URL) {
            guard fm.fileExists(atPath: binaryURL.path),
                  let xml = getExecutableEntitlementXML(binaryURL.path),
                  xml.contains("<plist"),
                  let data = xml.data(using: .utf8),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let groups = plist["com.apple.security.application-groups"] as? [String] else {
                return
            }
            for group in groups where isSafeSinglePathComponent(group) && group != hostAppGroup {
                found.insert(group)
            }
        }

        func collectFromCachedPlist(_ plistURL: URL) {
            guard let data = try? Data(contentsOf: plistURL),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  let entitlements = plist["LCOriginalEntitlements"] as? [String: Any],
                  let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
                return
            }
            for group in groups where isSafeSinglePathComponent(group) && group != hostAppGroup {
                found.insert(group)
            }
        }

        collectFromEntitlements(of: appURL.appendingPathComponent(executableName))
        collectFromCachedPlist(appURL.appendingPathComponent("LCAppInfo.plist"))
        let pluginsDir = appURL.appendingPathComponent("PlugIns")
        if let plugins = try? fm.contentsOfDirectory(at: pluginsDir, includingPropertiesForKeys: nil) {
            for plugin in plugins where plugin.pathExtension == "appex" {
                let extInfoURL = plugin.appendingPathComponent("Info.plist")
                if let data = try? Data(contentsOf: extInfoURL),
                   let extInfo = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   let extExec = extInfo["CFBundleExecutable"] as? String,
                   isSafeSinglePathComponent(extExec) {
                    collectFromEntitlements(of: plugin.appendingPathComponent(extExec))
                }
                collectFromCachedPlist(plugin.appendingPathComponent("LCAppExtension.plist"))
            }
        }

        // Fallback for decrypted IPAs whose entitlements were stripped: match group.<bundleID>* directories on disk.
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            let exactGroup = "group.\(bundleIdentifier)"
            let prefixGroup = exactGroup + "."
            let searchRoots = Array(Set([LCPath.lcGroupAppGroupPath, LCPath.appGroupPath]))
            for root in searchRoots {
                guard let dirs = try? fm.contentsOfDirectory(atPath: root.path) else { continue }
                for name in dirs where isSafeSinglePathComponent(name) && name != hostAppGroup {
                    if name == exactGroup || name.hasPrefix(prefixGroup) {
                        found.insert(name)
                    }
                }
            }
        }

        return found.sorted()
    }

    private static func existingSharedAppGroupURL(for groupID: String) -> URL? {
        let fm = FileManager.default
        let primary = LCPath.lcGroupAppGroupPath.appendingPathComponent(groupID)
        if fm.fileExists(atPath: primary.path) { return primary }
        let fallback = LCPath.appGroupPath.appendingPathComponent(groupID)
        if fm.fileExists(atPath: fallback.path) { return fallback }
        return nil
    }

    static func exportGuestIPA(bundleURL: URL) throws -> URL {
        try exportGuestIPA(request: LCGuestExportRequest(
            mode: .standardSignable,
            bundleURL: bundleURL,
            relativeBundlePath: bundleURL.lastPathComponent,
            isShared: false,
            defaultDataFolder: nil,
            tweakFolderName: nil,
            containers: []
        ))
    }

    static func exportGuestIPA(request: LCGuestExportRequest) throws -> URL {
        let fm = FileManager.default
        let source = request.bundleURL.resolvingSymlinksInPath()
        let infoURL = source.appendingPathComponent("Info.plist")
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: Any]
        guard let executable = info?["CFBundleExecutable"] as? String, !executable.isEmpty,
              executable == (executable as NSString).lastPathComponent else {
            throw LCPluginError("应用缺少有效的主程序，无法导出 IPA。")
        }
        let lcAppInfoURL = source.appendingPathComponent("LCAppInfo.plist")
        let lcAppInfo = (try? Data(contentsOf: lcAppInfoURL)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }

        let workspace = fm.temporaryDirectory.appendingPathComponent("LCExport-\(UUID().uuidString)")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        do {
            let archiveRoot = workspace.appendingPathComponent("Archive")
            let payload = archiveRoot.appendingPathComponent("Payload")
            try fm.createDirectory(at: payload, withIntermediateDirectories: true)
            let sanitizedAppDirName = executable.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)).joined(separator: "_")
            let appDirName = (sanitizedAppDirName.isEmpty ? "App" : sanitizedAppDirName) + ".app"
            let app = payload.appendingPathComponent(appDirName)
            try fm.copyItem(at: source, to: app)

            // Always restore real CFBundleIdentifier in exported Info.plist if doUseLCBundleId was enabled.
            try restoreOriginalBundleIdentifierIfNeeded(in: app, lcAppInfo: lcAppInfo)

            let realBundleID: String? = {
                if (lcAppInfo?["doUseLCBundleId"] as? Bool) == true,
                   let orig = lcAppInfo?["LCOrignalBundleIdentifier"] as? String, !orig.isEmpty {
                    return orig
                }
                return info?["CFBundleIdentifier"] as? String
            }()

            switch request.mode {
            case .standardSignable:
                // Restore main executable and embedded app extensions back to standard MH_EXECUTE binaries
                // while keeping any injected in-bundle plugins intact.
                let originalAlignments = (lcAppInfo?["LCOriginalCommonSectionAlignments"] as? [String: NSNumber]).map {
                    NSMutableDictionary(dictionary: $0)
                }
                try unpatchExecutable(at: app.appendingPathComponent(executable), originalAlignments: originalAlignments)

                let pluginsDir = app.appendingPathComponent("PlugIns")
                if let plugins = try? fm.contentsOfDirectory(at: pluginsDir, includingPropertiesForKeys: nil) {
                    for plugin in plugins where plugin.pathExtension == "appex" {
                        let extInfoURL = plugin.appendingPathComponent("Info.plist")
                        if let extData = try? Data(contentsOf: extInfoURL),
                           let extInfo = try? PropertyListSerialization.propertyList(from: extData, format: nil) as? [String: Any],
                           let extExec = extInfo["CFBundleExecutable"] as? String,
                           isSafeSinglePathComponent(extExec) {
                            try unpatchExecutable(at: plugin.appendingPathComponent(extExec), originalAlignments: nil)
                        }
                        let extMeta = plugin.appendingPathComponent("LCAppExtension.plist")
                        if fm.fileExists(atPath: extMeta.path) { try? fm.removeItem(at: extMeta) }
                    }
                }

                // Strip LC-only metadata & cache files; keep injected plugins in Frameworks/ or bundle root.
                for name in ["LCAppInfo.plist", "LCContainerInfo.plist", "LCThreadInitialization.plist", "LCPluginLaunch.plist",
                             "LCAppIconDark.png", "LCAppIconLight.png", "LCAppIconSBDark.png", "LCAppIconSBLight.png",
                             ".LCPlugins", ".LCPluginPreparation", "LCPluginManifest.plist", "LCPluginPathRedirects.plist",
                             "LCLocationAsked", "LCLocationDenied",
                             executable + "_LiveContainerPatchBackUp"] {
                    let file = app.appendingPathComponent(name)
                    if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
                }

            case .lcFullBackup:
                // Keep LC-patched binaries and plugin manifests; strip only transient/cache files from the .app.
                for name in ["LCAppInfo.plist", "LCContainerInfo.plist", "LCThreadInitialization.plist", "LCPluginLaunch.plist",
                             "LCAppIconDark.png", "LCAppIconLight.png", "LCAppIconSBDark.png", "LCAppIconSBLight.png",
                             ".LCPluginPreparation", executable + "_LiveContainerPatchBackUp"] {
                    let file = app.appendingPathComponent(name)
                    if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
                }

                // Package containers (including LCContainerInfo.plist with IDFV/IDFA/DeviceSpoofing) + LCManagedKeychain.
                let backupRoot = payload.appendingPathComponent(backupDirectoryName)
                let containersRoot = backupRoot.appendingPathComponent("Containers")
                let keychainsRoot = backupRoot.appendingPathComponent("ManagedKeychains")
                try fm.createDirectory(at: containersRoot, withIntermediateDirectories: true)
                try fm.createDirectory(at: keychainsRoot, withIntermediateDirectories: true)

                var containerManifestEntries: [[String: Any]] = []
                var hasNonIsolatedContainer = false
                for container in request.containers {
                    guard isSafeSinglePathComponent(container.folderName) else { continue }
                    if !container.isolateAppGroup { hasNonIsolatedContainer = true }
                    let destContainer = containersRoot.appendingPathComponent(container.folderName)
                    if fm.fileExists(atPath: container.containerURL.path) {
                        try copyDirectorySafely(from: container.containerURL, to: destContainer)
                    } else {
                        try fm.createDirectory(at: destContainer, withIntermediateDirectories: true)
                    }

                    // Ensure LCContainerInfo.plist is present and up-to-date with IDFV/IDFA/DeviceSpoofing settings.
                    let containerPlistURL = destContainer.appendingPathComponent("LCContainerInfo.plist")
                    var containerPlist: [String: Any] = (try? Data(contentsOf: containerPlistURL)).flatMap {
                        try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
                    } ?? [:]
                    containerPlist["appIdentifier"] = container.appIdentifier
                    containerPlist["name"] = container.name
                    containerPlist["keychainGroupId"] = container.keychainGroupId
                    containerPlist["isolateAppGroup"] = container.isolateAppGroup
                    containerPlist["spoofIdentifierForVendor"] = container.spoofIdentifierForVendor
                    if let spoofedIDFV = container.spoofedIdentifier, !spoofedIDFV.isEmpty {
                        containerPlist["spoofedIdentifierForVendor"] = spoofedIDFV
                    }
                    containerPlist["deviceSpoofingEnabled"] = container.deviceSpoofingEnabled
                    containerPlist["deviceSpoofModelEnabled"] = container.deviceSpoofModelEnabled
                    containerPlist["deviceSpoofProfile"] = container.deviceSpoofProfile
                    containerPlist["deviceSpoofIDFA"] = container.deviceSpoofIDFA
                    containerPlist["deviceSpoofDeviceName"] = container.deviceSpoofDeviceName
                    containerPlist["deviceSpoofFingerprintExtras"] = container.deviceSpoofFingerprintExtras
                    let containerPlistData = try PropertyListSerialization.data(fromPropertyList: containerPlist, format: .binary, options: 0)
                    try containerPlistData.write(to: containerPlistURL, options: .atomic)

                    var hasManagedKeychain = false
                    if let keychainURL = container.managedKeychainURL, fm.fileExists(atPath: keychainURL.path) {
                        LCManagedKeychainCheckpoint(keychainURL)
                        let destKeychain = keychainsRoot.appendingPathComponent(container.folderName)
                        try copyDirectorySafely(from: keychainURL, to: destKeychain, skipTransientKeychainFiles: true)
                        hasManagedKeychain = true
                    }

                    containerManifestEntries.append([
                        "folderName": container.folderName,
                        "name": container.name,
                        "hasData": true,
                        "hasManagedKeychain": hasManagedKeychain
                    ])
                }

                // Package non-isolated shared AppGroup data (Data/AppGroup/<groupId>) if any container uses it.
                var backedUpAppGroupIDs: [String] = []
                if hasNonIsolatedContainer {
                    let candidateGroups = extractAppGroupIdentifiers(in: source, executableName: executable, bundleIdentifier: realBundleID)
                    let appGroupsRoot = backupRoot.appendingPathComponent("AppGroups")
                    for groupID in candidateGroups {
                        guard let sourceGroupURL = existingSharedAppGroupURL(for: groupID) else { continue }
                        try fm.createDirectory(at: appGroupsRoot, withIntermediateDirectories: true)
                        try copyDirectorySafely(from: sourceGroupURL, to: appGroupsRoot.appendingPathComponent(groupID))
                        backedUpAppGroupIDs.append(groupID)
                    }
                }

                // Package external Tweak folder (LCTweakFolder) if bound.
                var backedUpTweakFolder: String? = nil
                if let tweakFolder = request.tweakFolderName, isSafeSinglePathComponent(tweakFolder) {
                    let tweakBase = request.isShared ? LCPath.lcGroupTweakPath : LCPath.tweakPath
                    let sourceTweakURL = tweakBase.appendingPathComponent(tweakFolder)
                    if fm.fileExists(atPath: sourceTweakURL.path) {
                        let tweaksRoot = backupRoot.appendingPathComponent("TweakFolder")
                        try copyDirectorySafely(from: sourceTweakURL, to: tweaksRoot.appendingPathComponent(tweakFolder))
                        backedUpTweakFolder = tweakFolder
                    }
                }

                var sanitizedAppInfo: [String: Any] = [:]
                if let lcAppInfo {
                    for (key, value) in lcAppInfo where !transientAppInfoKeys.contains(key) {
                        sanitizedAppInfo[key] = value
                    }
                }
                let doUseLCBundleId = (lcAppInfo?["doUseLCBundleId"] as? Bool) ?? false
                var manifest: [String: Any] = [
                    "formatVersion": 1,
                    "originalAppFolderName": request.relativeBundlePath,
                    "appInfo": sanitizedAppInfo,
                    "doUseLCBundleId": doUseLCBundleId,
                    "isShared": request.isShared,
                    "containers": containerManifestEntries,
                    "appGroupIDs": backedUpAppGroupIDs
                ]
                if doUseLCBundleId, let hostBundleID = Bundle.main.bundleIdentifier, !hostBundleID.isEmpty {
                    manifest["sourceLCBundleId"] = hostBundleID
                }
                if let defaultDataFolder = request.defaultDataFolder, !defaultDataFolder.isEmpty {
                    manifest["defaultDataFolder"] = defaultDataFolder
                }
                if let backedUpTweakFolder {
                    manifest["tweakFolderName"] = backedUpTweakFolder
                }
                let manifestData = try PropertyListSerialization.data(fromPropertyList: manifest, format: .binary, options: 0)
                try manifestData.write(to: backupRoot.appendingPathComponent(backupManifestName), options: .atomic)
            }

            // A symlink inside the .app pointing outside the bundle must not bring external files into the archive.
            if let entries = fm.enumerator(at: app, includingPropertiesForKeys: [.isSymbolicLinkKey]) {
                let root = app.resolvingSymlinksInPath().path + "/"
                for case let file as URL in entries {
                    if try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true,
                       !file.resolvingSymlinksInPath().path.hasPrefix(root) {
                        throw LCPluginError("应用包含指向包外的链接，无法安全导出：\(file.lastPathComponent)")
                    }
                }
            }
            let title = (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String) ?? "App"
            let baseFilename = title.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)).joined(separator: "_")
            let trimmedName = baseFilename.isEmpty ? "App" : String(baseFilename.prefix(90))
            let suffix = request.mode == .lcFullBackup ? "_LCBackup.ipa" : ".ipa"
            let output = workspace.appendingPathComponent(trimmedName + suffix)
            var coordinationError: NSError?
            var archiveError: Error?
            var written = false
            NSFileCoordinator().coordinate(readingItemAt: payload, options: .forUploading, error: &coordinationError) { archive in
                do {
                    try fm.copyItem(at: archive, to: output)
                    written = true
                } catch { archiveError = error }
            }
            if let coordinationError { throw coordinationError }
            if let archiveError { throw archiveError }
            guard written else { throw LCPluginError("IPA 打包失败。") }
            try fm.removeItem(at: archiveRoot)
            return output
        } catch {
            try? fm.removeItem(at: workspace)
            throw error
        }
    }

    static func readGuestBackupManifest(in payloadURL: URL) throws -> LCGuestBackupManifest? {
        let backup = payloadURL.appendingPathComponent(backupDirectoryName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: backup.path) else { return nil }
        let data = try Data(contentsOf: backup.appendingPathComponent(backupManifestName, isDirectory: false))
        guard let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let formatVersion = dict["formatVersion"] as? Int, formatVersion >= 1 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        func requireDirectory(_ parent: String, _ name: String) throws {
            let url = backup.appendingPathComponent(parent, isDirectory: true).appendingPathComponent(name, isDirectory: true)
            guard try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        guard let rawContainers = dict["containers"] as? [[String: Any]] else { throw CocoaError(.fileReadCorruptFile) }
        var folders = Set<String>()
        let containers = try rawContainers.map { entry -> LCGuestBackupContainerEntry in
            guard let folderName = entry["folderName"] as? String,
                  isSafeSinglePathComponent(folderName), folders.insert(folderName).inserted else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let name = (entry["name"] as? String) ?? folderName
            let hasData = (entry["hasData"] as? Bool) ?? true
            let hasManagedKeychain = (entry["hasManagedKeychain"] as? Bool) ?? false
            if hasData { try requireDirectory("Containers", folderName) }
            if hasManagedKeychain { try requireDirectory("ManagedKeychains", folderName) }
            return LCGuestBackupContainerEntry(
                folderName: folderName,
                name: name,
                hasData: hasData,
                hasManagedKeychain: hasManagedKeychain
            )
        }
        let appGroupIDs = (dict["appGroupIDs"] as? [String] ?? []).filter {
            isSafeSinglePathComponent($0) && $0 != LCSharedUtils.appGroupID()
        }
        for id in appGroupIDs { try requireDirectory("AppGroups", id) }
        if let name = dict["tweakFolderName"] as? String {
            guard isSafeSinglePathComponent(name) else { throw CocoaError(.fileReadCorruptFile) }
            try requireDirectory("TweakFolder", name)
        }
        if let sourceID = dict["sourceLCBundleId"] as? String, !isSafeSinglePathComponent(sourceID) {
            throw CocoaError(.fileReadCorruptFile)
        }
        return LCGuestBackupManifest(
            formatVersion: formatVersion,
            originalAppFolderName: dict["originalAppFolderName"] as? String,
            defaultDataFolder: dict["defaultDataFolder"] as? String,
            sourceLCBundleId: dict["sourceLCBundleId"] as? String,
            tweakFolderName: dict["tweakFolderName"] as? String,
            appGroupIDs: appGroupIDs,
            appInfo: (dict["appInfo"] as? [String: Any]) ?? [:],
            doUseLCBundleId: (dict["doUseLCBundleId"] as? Bool) ?? false,
            isShared: (dict["isShared"] as? Bool) ?? false,
            containers: containers
        )
    }

    static func applyGuestBackupAppSettings(from manifest: LCGuestBackupManifest, to appInfo: LCAppInfo) {
        if let info = appInfo.info() {
            for (key, value) in manifest.appInfo where !transientAppInfoKeys.contains(key) {
                info[key] = value
            }
            // Force re-verify & re-sign with the receiving LiveContainer's certificate.
            info["LCPatchRevision"] = -1
        }
        appInfo.save()
        if manifest.doUseLCBundleId {
            appInfo.doUseLCBundleId = true
        }
    }

    static func restoreGuestBackup(
        from payloadURL: URL,
        manifest: LCGuestBackupManifest,
        to appInfo: LCAppInfo,
        replacing appToReplace: LCAppModel?,
        hasOtherSameBundleIdApp: Bool,
        transaction: inout LCGuestRestoreTransaction
    ) throws -> LCGuestBackupRestoreResult {
        let fm = FileManager.default
        let backupRoot = payloadURL.appendingPathComponent(backupDirectoryName)
        let containersSourceRoot = backupRoot.appendingPathComponent("Containers")
        let keychainsSourceRoot = backupRoot.appendingPathComponent("ManagedKeychains")
        let appGroupsSourceRoot = backupRoot.appendingPathComponent("AppGroups")
        let tweakFolderSourceRoot = backupRoot.appendingPathComponent("TweakFolder")

        let dataRoot = appInfo.isShared ? LCPath.lcGroupDataPath : LCPath.dataPath
        let keychainOwner = appInfo.isShared
            ? LCPath.lcGroupDocPath.path
            : LCPath.docPath.deletingLastPathComponent().path
        try fm.createDirectory(at: dataRoot, withIntermediateDirectories: true)

        let ownedFolders = appToReplace.map(LCAppDataRemoval.privateFolders(of:)) ?? []
        var folderNameMap: [String: String] = [:]
        var restoredContainerDicts: [[String: Any]] = []

        // If installing as a second copy alongside an existing app with the same bundle ID,
        // isolate restored AppGroups per container instead of overwriting the existing app's shared AppGroup.
        let isolateBackedUpAppGroups = hasOtherSameBundleIdApp && appToReplace == nil && !manifest.appGroupIDs.isEmpty

        for entry in manifest.containers {
            guard isSafeSinglePathComponent(entry.folderName) else { continue }
            var targetFolderName = entry.folderName
            let candidateURL = dataRoot.appendingPathComponent(targetFolderName)
            if fm.fileExists(atPath: candidateURL.path) {
                let canReplaceInPlace = ownedFolders.contains(targetFolderName)
                    && LCSharedUtils.getContainerUsingLCScheme(withFolderName: targetFolderName) == nil
                if !canReplaceInPlace {
                    targetFolderName = UUID().uuidString
                }
            }

            let targetContainerURL = dataRoot.appendingPathComponent(targetFolderName)
            let sourceContainerURL = containersSourceRoot.appendingPathComponent(entry.folderName)
            if entry.hasData || !fm.fileExists(atPath: targetContainerURL.path) {
                let stagedContainer = dataRoot.appendingPathComponent(".LCRestore-\(UUID().uuidString)", isDirectory: true)
                defer { try? fm.removeItem(at: stagedContainer) }
                if entry.hasData {
                    try copyDirectorySafely(from: sourceContainerURL, to: stagedContainer)
                } else {
                    try fm.createDirectory(at: stagedContainer, withIntermediateDirectories: false)
                }
                try transaction.replace(targetContainerURL, with: stagedContainer)
            }

            // Align NSUserDefaults plist filename when doUseLCBundleId is enabled across different LC bundle IDs.
            if entry.hasData, manifest.doUseLCBundleId,
               let sourceLCBundleId = manifest.sourceLCBundleId, !sourceLCBundleId.isEmpty,
               let targetLCBundleId = Bundle.main.bundleIdentifier, !targetLCBundleId.isEmpty,
               sourceLCBundleId != targetLCBundleId {
                let prefsDir = targetContainerURL.appendingPathComponent("Library/Preferences")
                let oldPrefs = prefsDir.appendingPathComponent("\(sourceLCBundleId).plist")
                let newPrefs = prefsDir.appendingPathComponent("\(targetLCBundleId).plist")
                if fm.fileExists(atPath: oldPrefs.path) {
                    if fm.fileExists(atPath: newPrefs.path) {
                        try fm.removeItem(at: newPrefs)
                    }
                    try fm.moveItem(at: oldPrefs, to: newPrefs)
                }
            }

            // Strictly bind this container's simulated keychain 1:1 to targetFolderName.
            if let targetKeychainURL = LCSharedUtils.managedKeychainURL(
                app: appInfo.relativeBundlePath,
                container: targetFolderName,
                owner: keychainOwner
            ) {
                let sourceKeychainURL = keychainsSourceRoot.appendingPathComponent(entry.folderName)
                if entry.hasManagedKeychain {
                    try fm.createDirectory(at: targetKeychainURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let stagedKeychain = targetKeychainURL.deletingLastPathComponent()
                        .appendingPathComponent(".LCKeychainRestore-\(UUID().uuidString)")
                    defer { try? fm.removeItem(at: stagedKeychain) }
                    try copyDirectorySafely(from: sourceKeychainURL, to: stagedKeychain, skipTransientKeychainFiles: true)
                    try transaction.replace(targetKeychainURL, with: stagedKeychain)
                    LCManagedKeychainAdaptAfterRestore(targetKeychainURL)
                } else if fm.fileExists(atPath: targetKeychainURL.path) {
                    // Prevent stale credentials from an overwritten container leaking into this container.
                    try transaction.remove(targetKeychainURL)
                }
            }

            if isolateBackedUpAppGroups {
                let containerPlistURL = targetContainerURL.appendingPathComponent("LCContainerInfo.plist")
                var containerPlist: [String: Any] = (try? Data(contentsOf: containerPlistURL)).flatMap {
                    try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
                } ?? [:]
                if (containerPlist["isolateAppGroup"] as? Bool) != true {
                    let localAppGroupRoot = targetContainerURL.appendingPathComponent("LCAppGroup")
                    for groupID in manifest.appGroupIDs {
                        let sourceGroupURL = appGroupsSourceRoot.appendingPathComponent(groupID)
                        guard fm.fileExists(atPath: sourceGroupURL.path) else { continue }
                        let destGroupURL = localAppGroupRoot.appendingPathComponent(groupID)
                        try copyDirectorySafely(from: sourceGroupURL, to: destGroupURL)
                    }
                    containerPlist["isolateAppGroup"] = true
                    let data = try PropertyListSerialization.data(fromPropertyList: containerPlist, format: .binary, options: 0)
                    try data.write(to: containerPlistURL, options: .atomic)
                }
            }

            folderNameMap[entry.folderName] = targetFolderName
            restoredContainerDicts.append([
                "folderName": targetFolderName,
                "name": entry.name
            ])
        }

        // Restore non-isolated shared AppGroups into Data/AppGroup/<groupId>.
        if !isolateBackedUpAppGroups, !manifest.appGroupIDs.isEmpty {
            let targetAppGroupRoot = LCPath.lcGroupAppGroupPath
            try fm.createDirectory(at: targetAppGroupRoot, withIntermediateDirectories: true)
            for groupID in manifest.appGroupIDs {
                let sourceGroupURL = appGroupsSourceRoot.appendingPathComponent(groupID)
                guard fm.fileExists(atPath: sourceGroupURL.path) else { continue }
                let targetGroupURL = targetAppGroupRoot.appendingPathComponent(groupID)
                let stagedGroup = targetAppGroupRoot.appendingPathComponent(".LCAppGroupRestore-\(UUID().uuidString)")
                defer { try? fm.removeItem(at: stagedGroup) }
                try copyDirectorySafely(from: sourceGroupURL, to: stagedGroup)
                try transaction.replace(targetGroupURL, with: stagedGroup)
            }
        }

        // Restore bound external Tweak folder if present in backup.
        var restoredTweakFolderName: String? = nil
        var restoredTweakFolderURL: URL? = nil
        if let tweakFolder = manifest.tweakFolderName, isSafeSinglePathComponent(tweakFolder) {
            let sourceTweakURL = tweakFolderSourceRoot.appendingPathComponent(tweakFolder)
            if fm.fileExists(atPath: sourceTweakURL.path) {
                let tweakBase = appInfo.isShared ? LCPath.lcGroupTweakPath : LCPath.tweakPath
                try fm.createDirectory(at: tweakBase, withIntermediateDirectories: true)
                var targetTweakName = tweakFolder
                let candidateTweakURL = tweakBase.appendingPathComponent(targetTweakName)
                if fm.fileExists(atPath: candidateTweakURL.path) && appToReplace?.appInfo.tweakFolder != tweakFolder {
                    targetTweakName = "\(tweakFolder)_\(String(UUID().uuidString.prefix(8)))"
                }
                let targetTweakURL = tweakBase.appendingPathComponent(targetTweakName)
                let stagedTweak = tweakBase.appendingPathComponent(".LCTweakRestore-\(UUID().uuidString)")
                defer { try? fm.removeItem(at: stagedTweak) }
                try copyDirectorySafely(from: sourceTweakURL, to: stagedTweak)
                try transaction.replace(targetTweakURL, with: stagedTweak)
                restoredTweakFolderName = targetTweakName
                restoredTweakFolderURL = targetTweakURL
            }
        }

        if !restoredContainerDicts.isEmpty || restoredTweakFolderName != nil {
            let wasDisabled = appInfo.autoSaveDisabled
            appInfo.autoSaveDisabled = true
            if let restoredTweakFolderName { appInfo.tweakFolder = restoredTweakFolderName }
            if !restoredContainerDicts.isEmpty {
                appInfo.containerInfo = restoredContainerDicts
                if let defaultFolder = manifest.defaultDataFolder,
                   let mappedDefault = folderNameMap[defaultFolder] {
                    appInfo.dataUUID = mappedDefault
                } else if let firstFolder = restoredContainerDicts.first?["folderName"] as? String {
                    appInfo.dataUUID = firstFolder
                }
            }
            appInfo.autoSaveDisabled = wasDisabled
            try appInfo.writeAppInfo()
        }

        return LCGuestBackupRestoreResult(
            restoredContainerFolders: restoredContainerDicts.compactMap { $0["folderName"] as? String },
            restoredTweakFolderName: restoredTweakFolderName,
            restoredTweakFolderURL: restoredTweakFolderURL
        )
    }
    
    public static func signTweaks(tweakFolderUrl: URL, force : Bool = false, progressHandler : ((Progress) -> Void)? = nil) async throws {
        guard LCSharedUtils.certificatePassword() != nil else {
            return
        }
        let fm = FileManager.default
        var isFolder :ObjCBool = false
        // a disabled folder is renamed to .disabled; skip it, it gets signed again once re-enabled
        if !fm.fileExists(atPath: tweakFolderUrl.path, isDirectory: &isFolder) {
            let disabledUrl = tweakFolderUrl.deletingLastPathComponent().appendingPathComponent(tweakFolderUrl.lastPathComponent + ".disabled")
            if fm.fileExists(atPath: disabledUrl.path, isDirectory: &isFolder) {
                return
            }
        }
        
        // check if re-sign is needed
        // if signature is invalid, we need to re-sign. dylib and framework's main binary are supported
        let fileURLs : [URL]
        if isFolder.boolValue {
            fileURLs = try fm.contentsOfDirectory(at: tweakFolderUrl, includingPropertiesForKeys: nil)
        } else {
            fileURLs = [tweakFolderUrl]
        }

        var filesToSign: [URL] = []
        
        for fileURL in fileURLs {
            var fileURL = fileURL
            let attributes = try fm.attributesOfItem(atPath: fileURL.path)
            let fileType = attributes[.type] as? FileAttributeType
            if(fileType != FileAttributeType.typeDirectory && fileType != FileAttributeType.typeRegular) {
                continue
            }
            let name = fileURL.lastPathComponent
            let baseName = name.hasSuffix(".disabled") ? String(name.dropLast(".disabled".count)) : name
            if(fileType == FileAttributeType.typeDirectory) {
                if(!baseName.hasSuffix(".framework")) {
                    continue
                }
                guard let frameworkBundle = Bundle(url: fileURL), let executableURL = frameworkBundle.executableURL else {
                    continue
                }
                fileURL = executableURL
            } else if (fileType == FileAttributeType.typeRegular && !baseName.hasSuffix(".dylib")) {
                continue
            }

            if !force, checkCodeSignature((fileURL.path as NSString).utf8String) {
                continue;
            }
            
            filesToSign.append(fileURL)
        }
        
        if filesToSign.isEmpty {
            return
        }
        
        for fileURL in filesToSign {
            LCPatchAppBundleFixupARM64eSlice(fileURL)
        }
        
        try await withUnsafeThrowingContinuation({ c in
            let progress = signFiles(with: filesToSign) { success, error in
                if(success) {
                    c.resume()
                    return
                }
                
                guard let error else {
                    c.resume()
                    return
                }
                c.resume(throwing: error)
            }
            if let progress {
                progressHandler?(progress)
            }
        })
    }
        
    private static func authenticateUser(completion: @escaping (Bool, Error?) -> Void) {
        // Create a context for authentication
        let context = LAContext()
        var error: NSError?

        // Check if the device supports biometric authentication
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            // Determine the reason for the authentication request
            let reason = "lc.utils.requireAuthentication".loc

            // Evaluate the authentication policy
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, evaluationError in
                DispatchQueue.main.async {
                    if success {
                        // Authentication successful
                        completion(true, nil)
                    } else {
                        if let evaluationError = evaluationError as? LAError, evaluationError.code == LAError.userCancel || evaluationError.code == LAError.appCancel {
                            completion(false, nil)
                        } else {
                            // Authentication failed
                            completion(false, evaluationError)
                        }

                    }
                }
            }
        } else {
            // Biometric authentication is not available
            DispatchQueue.main.async {
                if let evaluationError = error as? LAError, evaluationError.code == LAError.passcodeNotSet {
                    // No passcode set, we also define this as successful Authentication
                    completion(true, nil)
                } else {
                    completion(false, error)
                }

            }
        }
    }
    
    public static func authenticateUser() async throws -> Bool {
        if LCUtils.appGroupUserDefault.object(forKey: "LCRequireAuthenticationToShowHiddenApps") as? Bool == false {
            return true
        }
        if DataManager.shared.model.isHiddenAppUnlocked {
            return true
        }
        
        var success = false
        var error : Error? = nil
        await withUnsafeContinuation { c in
            LCUtils.authenticateUser { success1, error1 in
                success = success1
                error = error1
                c.resume()
            }
        }
        if let error = error {
            throw error
        }
        if !success {
            return false
        }
        DispatchQueue.main.async {
            DataManager.shared.model.isHiddenAppUnlocked = true
        }
        return true
    }
    
    public static func getStoreName() -> String {
        switch LCUtils.store() {
        case .AltStore:
            return "AltStore"
        case .SideStore:
            return "SideStore"
        case .ADP:
            return "ADP"
        default:
            return "Unknown Store"
        }
    }
    
    public static func removeAppKeychain(dataUUID label: String) {
        [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassCertificate, kSecClassKey, kSecClassIdentity].forEach {
          let status = SecItemDelete([
            kSecClass as String: $0,
            "alis": label,
          ] as CFDictionary)
          if status != errSecSuccess && status != errSecItemNotFound {
              //Error while removing class $0
              NSLog("[LC] Failed to find keychain items: \(status)")
          }
        }
    }
    
    public static func forEachInstalledLC(isFree: Bool, block: (String, inout Bool) -> Void) {
        for scheme in LCSharedUtils.lcUrlSchemes() {
            if scheme == UserDefaults.lcAppUrlScheme() {
                continue
            }
            
            // Check if the app is installed
            guard LCSharedUtils.canOpenLCScheme(scheme) else {
                continue
            }
            
            // Check shared utility logic
            if isFree && LCSharedUtils.isLCScheme(inUse: scheme) {
                continue
            }
            
            var shouldBreak = false
            block(scheme, &shouldBreak)
            
            if shouldBreak {
                break
            }
        }
    }
    
    public static func askForJIT(withScript script: String? = nil, appName: String? = nil, classicMode: UInt = 0, onServerMessage: ((String) -> Void)? = nil) async -> Bool {
        // if LiveContainer is installed by TrollStore
        let tsPath = "\(Bundle.main.bundlePath)/../_TrollStore"
        if (access((tsPath as NSString).utf8String, 0) == 0) {
            LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)
            return true
        }
        
        guard let groupUserDefaults = UserDefaults(suiteName: LCSharedUtils.appGroupID()),
              let jitEnabler = JITEnablerType(rawValue: groupUserDefaults.integer(forKey: "LCJITEnablerType")) else {
            return false
        }
        
        if(jitEnabler == .SideJITServer){
            guard
                  let sideJITServerAddress = groupUserDefaults.string(forKey: "LCSideJITServerAddress"),
                  let deviceUDID = groupUserDefaults.string(forKey: "LCDeviceUDID"),
                  !sideJITServerAddress.isEmpty && !deviceUDID.isEmpty else {
                return false
            }
            
            onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")
            
            do {
                let launchJITUrlStr = "\(sideJITServerAddress)/\(deviceUDID)/\(Bundle.main.bundleIdentifier ?? "")"
                guard let launchJITUrl = URL(string: launchJITUrlStr) else { return false }
                let session = URLSession.shared
                
                onServerMessage?("Contacting SideJITServer at \(sideJITServerAddress)...")
                let request = URLRequest(url: launchJITUrl)
                let (data, _) = try await session.data(for: request)
                onServerMessage?(String(decoding: data, as: UTF8.self))
                
            } catch {
                onServerMessage?("Failed to contact SideJITServer: \(error)")
            }
            
            return false
        } else if (jitEnabler == .JITStreamerEBLegacy) {
            var JITStresmerEBAddress = groupUserDefaults.string(forKey: "LCSideJITServerAddress") ?? ""
            if JITStresmerEBAddress.isEmpty {
                JITStresmerEBAddress = "http://[fd00::]:9172"
            }
            
            onServerMessage?("Please make sure the VPN is connected if the server is not in your local network.")
            
            do {
                
                onServerMessage?("Contacting JitStreamer-EB server at \(JITStresmerEBAddress)...")
                
                let session = URLSession.shared
                let decoder = JSONDecoder()
                
                let mountStatusUrlStr = "\(JITStresmerEBAddress)/mount"
                guard let mountStatusUrl = URL(string: mountStatusUrlStr) else { return false }
                let mountRequest = URLRequest(url: mountStatusUrl)
                
                // check mount status
                onServerMessage?("Checking mount status...")
                let (mountData, _) = try await session.data(for: mountRequest)
                let mountResponseObj = try decoder.decode(JITStreamerEBMountResponse.self, from: mountData)
                guard mountResponseObj.ok else {
                    onServerMessage?(mountResponseObj.error ?? "Mounting failed with unknown error.")
                    return false
                }
                if mountResponseObj.mounting {
                    onServerMessage?("Your device is currently mounting the developer disk image. Leave your device on and connected. Once this finishes, you can run JitStreamer again.")
                    onServerMessage?("Check \(JITStresmerEBAddress)/mount_status for mounting status.")
                    if let mountStatusUrl = URL(string: "\(JITStresmerEBAddress)/mount_status") {
                        await UIApplication.shared.open(mountStatusUrl)
                    }
                    return false
                }
                
                // open safari to use /launch_app api
                if let mountStatusUrl = URL(string: "\(JITStresmerEBAddress)/launch_app/\(Bundle.main.bundleIdentifier!)") {
                    onServerMessage?("JIT acquisition will continue in the default browser.")
                    await UIApplication.shared.open(mountStatusUrl)
                }
                return false
                
                
            } catch {
                onServerMessage?("Failed to contact JitStreamer-EB server: \(error)")
            }
        } else if jitEnabler == .StosDebug || jitEnabler == .StosDebugLC {
            guard let appName else { onServerMessage?("Unable to get App Name, Please try again."); return false }
            var launchURLStr = "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(appName)"
            
            if let script = script, !script.isEmpty {
                launchURLStr += "&script=\(script)"
            }
            
            if jitEnabler == .StosDebugLC {
                let encodedStr = Data(launchURLStr.utf8).base64EncodedString()


                var appToLaunch: LCAppModel? = nil
                // find an app that can respond to stikjit://
                appLoop:
                for app in DataManager.shared.model.apps {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == "stosdebug" {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
                guard let appToLaunch else {
                    onServerMessage?("StosDebug is not installed in LiveContainer.")
                    return false
                }
                
                if !appToLaunch.uiIsShared {
                    onServerMessage?("StosDebug is installed in LiveContainer, but is not a shared app. Convert it to a shared app to continue.")
                    return false
                }
                // check if stosdebug is already running
                var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
                
                if(freeScheme == nil) {
                    // if not, try to find a free lc
                    forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                        freeScheme = scheme
                        shouldBreak = true
                    }
                }
                guard let freeScheme else {
                    onServerMessage?("No free LiveContainer is available. Please either: \n(1)close one, \n(2)install a new one, \n(3)choose another method to enable JIT.")
                    return false
                }
                
                let launchURL = URL(string: "\(freeScheme)://open-url?url=\(encodedStr)")!
                LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                onServerMessage?("JIT acquisition will continue in another LiveContainer.")
                
                await UIApplication.shared.open(launchURL)
            } else {
                onServerMessage?("JIT acquisition will continue in StosDebug.")
                
                await UIApplication.shared.open(URL(string: launchURLStr)!)
            }
            
        } else if jitEnabler == .StikJIT || jitEnabler == .StikJITLC {
            var launchURLStr = "stikjit://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)"

            if let script = script, !script.isEmpty {
                launchURLStr += "&script-data=\(script)"
            }
            let launchURL : URL
            if jitEnabler == .StikJITLC {
                let encodedStr = Data(launchURLStr.utf8).base64EncodedString()


                var appToLaunch: LCAppModel? = nil
                // find an app that can respond to stikjit://
                appLoop:
                for app in DataManager.shared.model.apps {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == "stikjit" {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
                guard let appToLaunch else {
                    onServerMessage?("StikDebug is not installed in LiveContainer.")
                    return false
                }
                
                if !appToLaunch.uiIsShared {
                    onServerMessage?("StikDebug is installed in LiveContainer, but is not a shared app. Convert it to a shared app to continue.")
                    return false
                }
                // check if stikdebug is already running
                var freeScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: appToLaunch.uiDefaultDataFolder)
                
                if(freeScheme == nil) {
                    // if not, try to find a free lc
                    forEachInstalledLC(isFree: true) { scheme, shouldBreak in
                        freeScheme = scheme
                        shouldBreak = true
                    }
                }
                guard let freeScheme else {
                    onServerMessage?("No free LiveContainer is available. Please either: \n(1)close one, \n(2)install a new one, \n(3)choose another method to enable JIT.")
                    return false
                }
                
                launchURL = URL(string: "\(freeScheme)://open-url?url=\(encodedStr)")!
                LCUtils.appGroupUserDefault.set(freeScheme, forKey: "LCLaunchExtensionScheme")
                LCUtils.appGroupUserDefault.set(appToLaunch.appInfo.relativeBundlePath, forKey: "LCLaunchExtensionBundleID")
                LCUtils.appGroupUserDefault.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
                onServerMessage?("JIT acquisition will continue in another LiveContainer.")
                
            } else {
                launchURL = URL(string: launchURLStr)!
                onServerMessage?("JIT acquisition will continue in StikDebug.")
            }
            await UIApplication.shared.open(launchURL)
        } else if jitEnabler == .SideStore {
            onServerMessage?("JIT acquisition will continue in SideStore.")
            let launchURL = URL(string: "sidestore://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)")!
            await UIApplication.shared.open(launchURL)
        }
        return false
    }

    static func moveFilesAtomicallyAfterPreflight(_ moves: [(URL, URL)]) throws {
        let fileManager = FileManager.default

        var seenSources = Set<URL>()
        var seenDestinations = Set<URL>()

        let normalizedMoves = moves.map { source, destination in
            (
                source.standardizedFileURL,
                destination.standardizedFileURL
            )
        }

        // MARK: - Preflight

        for (source, destination) in normalizedMoves {
            guard !source.path.isEmpty else {
                throw BatchMoveError.emptySource(source)
            }

            guard source != destination else {
                throw BatchMoveError.sourceEqualsDestination(source)
            }

            guard seenSources.insert(source).inserted else {
                throw BatchMoveError.duplicateSource(source)
            }
            
            guard fileManager.isWritableFile(atPath: source.deletingLastPathComponent().path) else {
                throw BatchMoveError.sourceParentIsNotWritable(source.deletingLastPathComponent())
            }

            guard seenDestinations.insert(destination).inserted else {
                throw BatchMoveError.duplicateDestination(destination)
            }

            var isDirectory: ObjCBool = false

            guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
                throw BatchMoveError.sourceDoesNotExist(source)
            }

            do {
                _ = try source.checkResourceIsReachable()
            } catch {
                throw BatchMoveError.sourceIsNotReachable(source, underlying: error)
            }

            guard !fileManager.fileExists(atPath: destination.path) else {
                throw BatchMoveError.destinationAlreadyExists(destination)
            }

            let parent = destination.deletingLastPathComponent()

            var parentIsDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: parent.path, isDirectory: &parentIsDirectory) else {
                throw BatchMoveError.destinationParentDoesNotExist(parent)
            }

            guard parentIsDirectory.boolValue else {
                throw BatchMoveError.destinationParentIsNotDirectory(parent)
            }

            guard fileManager.isWritableFile(atPath: parent.path) else {
                throw BatchMoveError.destinationParentIsNotWritable(parent)
            }

            if isDirectory.boolValue {
                let sourcePath = source.path.hasSuffix("/") ? source.path : source.path + "/"
                let destinationPath = destination.path.hasSuffix("/") ? destination.path : destination.path + "/"

                if destinationPath.hasPrefix(sourcePath) {
                    throw BatchMoveError.moveWouldPlaceDirectoryInsideItself(
                        source: source,
                        destination: destination
                    )
                }
            }
        }

        // MARK: - Execute only after all preflight checks pass

        var completed: [(URL, URL)] = []
        for (source, destination) in normalizedMoves {
            do {
                try fileManager.moveItem(at: source, to: destination)
                completed.append((source, destination))
            } catch {
                var rollbackFailures: [URL] = []
                for (original, moved) in completed.reversed() {
                    do {
                        try fileManager.moveItem(at: moved, to: original)
                    } catch {
                        rollbackFailures.append(moved)
                    }
                }
                if !rollbackFailures.isEmpty {
                    throw BatchMoveError.rollbackFailed(rollbackFailures, underlying: error)
                }
                throw BatchMoveError.moveFailed(
                    source: source,
                    destination: destination,
                    underlying: error
                )
            }
        }
    }
    
    @MainActor private static var openingSideStore = false

    @MainActor
    static func openSideStore(delegate: LCAppModelDelegate? = nil, urlStr: String? = nil) async throws {
        guard !openingSideStore else { throw LCPluginError("SideStore 正在启动中。") }
        openingSideStore = true
        defer { openingSideStore = false }
        let sideStoreApp = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared, delegate: delegate)
        try await sideStoreApp.runApp(multitask: false, bundleIdOverride: "builtinSideStore", urlStr: urlStr)
    }
}
