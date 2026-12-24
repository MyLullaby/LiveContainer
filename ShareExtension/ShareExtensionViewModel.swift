import Combine
import Foundation
import LocalAuthentication
import UIKit

@MainActor
final class ShareExtensionViewModel: ObservableObject {
    @Published var payload = SharePayload()
    @Published private(set) var allApps: [ShareApp] = []
    @Published var recommendedBundleIDs: [String] = []
    @Published var isLaunching = false
    @Published var errorMessage: String?

    var sharedDefaults: UserDefaults?
    var privateDocURL: URL?
    var privateDocAccessing = false
    var appGroupRootURL: URL?
    weak var currentContext: NSExtensionContext?

    init() {
        sharedDefaults = UserDefaults(suiteName: LCSharedUtils.appGroupID())
        appGroupRootURL = LCSharedUtils.appGroupPath()?.appendingPathComponent("LiveContainer")
        privateDocURL = Self.resolvePrivateDocURL(sharedDefaults: sharedDefaults)
        privateDocAccessing = privateDocURL != nil
        reloadApps()
    }

    deinit {
        if privateDocAccessing {
            privateDocURL?.stopAccessingSecurityScopedResource()
        }
    }

    func loadPayload(from context: NSExtensionContext?) {
        if let context {
            currentContext = context
        }
        Task {
            do {
                let loaded = try await SharePayload.load(from: context)
                await MainActor.run {
                    self.payload.kind = loaded
                }
                if let url = await MainActor.run(body: { self.payload.sharedURL }) {
                    await refreshRecommendation(for: url)
                } else {
                    await MainActor.run {
                        self.recommendedBundleIDs = []
                    }
                }
            } catch {
                await MainActor.run {
                    self.payload.kind = .failed(error.localizedDescription)
                }
            }
        }
    }

    func cancelRequest() {
        currentContext?.cancelRequest(withError: ShareExtensionError("Cancelled"))
    }

    func recommendedApps() -> [ShareApp] {
        guard !recommendedBundleIDs.isEmpty else {
            return []
        }

        var rank: [String: Int] = [:]
        for bundleID in recommendedBundleIDs {
            let normalizedID = bundleID.lowercased()
            if rank[normalizedID] == nil {
                rank[normalizedID] = rank.count
            }
        }
        return allApps
            .filter { rank[$0.bundleIdentifier.lowercased()] != nil }
            .sorted { (rank[$0.bundleIdentifier.lowercased()] ?? Int.max) < (rank[$1.bundleIdentifier.lowercased()] ?? Int.max) }
    }

    func suggestedApps() -> [ShareApp] {
        var apps = recommendedApps()
        if shouldShowInstallAction(),
           let sideStoreApp = allApps.first(where: { $0.isBuiltInSideStore }),
           !apps.contains(where: { $0.id == sideStoreApp.id }) {
            apps.append(sideStoreApp)
        }
        return apps
    }

    private func refreshRecommendation(for url: URL) async {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else {
            recommendedBundleIDs = []
            return
        }
        let bundleIDs = await AssociatedDomainResolver.bundleIDs(for: host)
        await MainActor.run {
            self.recommendedBundleIDs = bundleIDs
        }
    }

    static func authenticateUser() async throws -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            if let error = error as? LAError, error.code == .passcodeNotSet {
                return true
            }
            if let error {
                throw error
            }
            return false
        }

        return try await withCheckedThrowingContinuation { continuation in
            context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "lc.utils.requireAuthentication".loc) { success, evaluationError in
                if let evaluationError = evaluationError as? LAError, evaluationError.code == .userCancel || evaluationError.code == .appCancel {
                    continuation.resume(returning: false)
                } else if let evaluationError {
                    continuation.resume(throwing: evaluationError)
                } else {
                    continuation.resume(returning: success)
                }
            }
        }
    }
    
    func reloadApps() {
        var apps: [ShareApp] = []
        if let privateDocURL {
            apps.append(contentsOf: loadApps(root: privateDocURL, isShared: false))
        }
        if let appGroupRootURL {
            apps.append(contentsOf: loadApps(root: appGroupRootURL, isShared: true))
        }
        if let builtInSideStore = loadBuiltInSideStoreApp() {
            apps.append(builtInSideStore)
        }

        allApps = sortApps(apps)
    }

    private func sortApps(_ apps: [ShareApp]) -> [ShareApp] {
        let regularApps = apps.filter { !$0.isBuiltInSideStore }
        let sideStoreApps = apps.filter { $0.isBuiltInSideStore }
        let sortType = sharedDefaults?.string(forKey: "LCAppSortType") ?? "default"
        let sorted: [ShareApp]

        switch sortType {
        case "alphabetical":
            sorted = regularApps.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case "reverse_alphabetical":
            sorted = regularApps.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedDescending }
        case "last_launched":
            let dated = regularApps.compactMap { app -> (ShareApp, Date)? in
                guard let lastLaunched = app.lastLaunched else {
                    return nil
                }
                return (app, lastLaunched)
            }
            .sorted { $0.1 > $1.1 }
            .map { $0.0 }
            let undated = regularApps.filter { $0.lastLaunched == nil }
            sorted = dated + undated
        case "installationDate":
            let dated = regularApps.compactMap { app -> (ShareApp, Date)? in
                guard let installationDate = app.installationDate else {
                    return nil
                }
                return (app, installationDate)
            }
            .sorted { $0.1 > $1.1 }
            .map { $0.0 }
            let undated = regularApps.filter { $0.installationDate == nil }
            sorted = dated + undated
        case "custom":
            sorted = sortByCustomOrder(regularApps)
        default:
            sorted = regularApps
        }

        return sorted + sideStoreApps
    }

    private func sortByCustomOrder(_ apps: [ShareApp]) -> [ShareApp] {
        guard let customSortOrder = sharedDefaults?.array(forKey: "LCCustomSortOrder") as? [String],
              !customSortOrder.isEmpty else {
            return apps.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        }

        var appsByIdentifier: [String: ShareApp] = [:]
        for app in apps {
            appsByIdentifier[uniqueIdentifier(for: app)] = app
        }

        var sortedApps: [ShareApp] = []
        var consumed = Set<String>()
        for uniqueID in customSortOrder {
            if let app = appsByIdentifier[uniqueID], consumed.insert(uniqueID).inserted {
                sortedApps.append(app)
            }
        }

        let remainingApps = apps
            .filter { !consumed.contains(uniqueIdentifier(for: $0)) }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        sortedApps.append(contentsOf: remainingApps)
        return sortedApps
    }

    private func uniqueIdentifier(for app: ShareApp) -> String {
        "\(app.bundleIdentifier):\(app.relativeBundlePath)"
    }

    private func loadApps(root: URL, isShared: Bool) -> [ShareApp] {
        let applicationsURL = root.appendingPathComponent("Applications")
        guard let appDirs = try? FileManager.default.contentsOfDirectory(at: applicationsURL, includingPropertiesForKeys: nil) else {
            return []
        }

        return appDirs.compactMap { appURL in
            guard appURL.pathExtension == "app" else {
                return nil
            }
            return loadApp(appURL: appURL, root: root, isShared: isShared)
        }
    }

    private func loadApp(appURL: URL, root: URL, isShared: Bool) -> ShareApp? {
        guard
            let infoPlist = NSDictionary(contentsOf: appURL.appendingPathComponent("Info.plist")) as? [String: Any]
        else {
            return nil
        }
        let appInfo = (NSDictionary(contentsOf: appURL.appendingPathComponent("LCAppInfo.plist")) as? [String: Any]) ?? [:]
        let relativeBundlePath = appURL.lastPathComponent
        let displayName = (infoPlist["CFBundleDisplayName"] as? String)
            ?? (infoPlist["CFBundleName"] as? String)
            ?? (infoPlist["CFBundleExecutable"] as? String)
            ?? relativeBundlePath
        let bundleIdentifier: String
        if appInfo["doUseLCBundleId"] as? Bool == true, let original = appInfo["LCOrignalBundleIdentifier"] as? String {
            bundleIdentifier = original
        } else {
            bundleIdentifier = (infoPlist["CFBundleIdentifier"] as? String) ?? "Unknown"
        }

        let containers = loadContainers(appInfo: appInfo, root: root, isShared: isShared)
        let usableContainers = containers.isEmpty ? fallbackContainers(appInfo: appInfo, root: root, isShared: isShared) : containers
        return ShareApp(
            id: "\(isShared ? "shared" : "private")|\(relativeBundlePath)",
            relativeBundlePath: relativeBundlePath,
            displayName: displayName,
            bundleIdentifier: bundleIdentifier,
            isShared: isShared,
            isHidden: appInfo["isHidden"] as? Bool ?? false,
            isLocked: appInfo["isLocked"] as? Bool ?? false,
            containers: usableContainers,
            iconURL: iconURL(for: appURL),
            lastLaunched: appInfo["lastLaunched"] as? Date,
            installationDate: appInfo["installationDate"] as? Date,
            isBuiltInSideStore: false
        )
    }

    private func loadBuiltInSideStoreApp() -> ShareApp? {
        let sideStoreFrameworkURL = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Frameworks/SideStoreApp.framework")
        guard FileManager.default.fileExists(atPath: sideStoreFrameworkURL.path) else {
            return nil
        }

        let container = ShareContainer(
            id: "builtinSideStore",
            folderName: "builtinSideStore",
            name: "SideStore",
            isShared: false,
        )

        return ShareApp(
            id: "builtinSideStore",
            relativeBundlePath: "builtinSideStore",
            displayName: "SideStore",
            bundleIdentifier: "builtinSideStore",
            isShared: false,
            isHidden: false,
            isLocked: false,
            containers: [container],
            iconURL: builtInSideStoreIconURL(),
            lastLaunched: nil,
            installationDate: nil,
            isBuiltInSideStore: true
        )
    }

    private func builtInSideStoreIconURL() -> URL? {
        guard let privateDocURL else {
            return nil
        }
        let iconCacheURL = privateDocURL
            .appendingPathComponent("SideStore/Library/Caches", isDirectory: true)
            .appendingPathComponent("BuiltInSideStoreIconCache", isDirectory: true)
        return preferredIconURL(in: iconCacheURL)
    }

    private func iconURL(for appURL: URL) -> URL? {
        preferredIconURL(in: appURL)
    }

    private func preferredIconURL(in directory: URL) -> URL? {
        let lightIconURL = directory.appendingPathComponent("LCAppIconLight.png")
        let darkIconURL = directory.appendingPathComponent("LCAppIconDark.png")

        let preferredIconURL: URL
        let fallbackIconURL: URL
        let iconStyle = sharedDefaults?.integer(forKey: "LCIconStyle") ?? 0
        let isDark = iconStyle == 1 || (iconStyle == 2 && UITraitCollection.current.userInterfaceStyle == UIUserInterfaceStyle.dark)
        if #available(iOS 18.0, *), isDark {
            preferredIconURL = darkIconURL
            fallbackIconURL = lightIconURL
        } else {
            preferredIconURL = lightIconURL
            fallbackIconURL = darkIconURL
        }

        if FileManager.default.fileExists(atPath: preferredIconURL.path) {
            return preferredIconURL
        }
        if FileManager.default.fileExists(atPath: fallbackIconURL.path) {
            return fallbackIconURL
        }
        return nil
    }

    private func loadContainers(appInfo: [String: Any], root: URL, isShared: Bool) -> [ShareContainer] {
        guard let containerInfo = appInfo["LCContainers"] as? [[String: Any]] else {
            return []
        }
        return containerInfo.compactMap { dict in
            guard let folderName = dict["folderName"] as? String else {
                return nil
            }
            let name = (dict["name"] as? String) ?? folderName
            return ShareContainer(
                id: "\(isShared ? "shared" : "private")|\(folderName)",
                folderName: folderName,
                name: name,
                isShared: isShared,
            )
        }
    }

    private func fallbackContainers(appInfo: [String: Any], root: URL, isShared: Bool) -> [ShareContainer] {
        guard let folderName = appInfo["LCDataUUID"] as? String else {
            return []
        }
        return [
            ShareContainer(
                id: "\(isShared ? "shared" : "private")|\(folderName)",
                folderName: folderName,
                name: folderName,
                isShared: isShared,
            )
        ]
    }
    
    func launch(app: ShareApp, context: NSExtensionContext?) async {
        await launch(app: app, container: app.primaryContainer, context: context)
    }

    func launch(app: ShareApp, container: ShareContainer?, context: NSExtensionContext?) async {
        if isLaunching {
            return
        }
        isLaunching = true
        defer { isLaunching = false }

        do {
            let authenticationEnabled = sharedDefaults?.object(forKey: "LCRequireAuthenticationToShowHiddenApps") as? Bool ?? true
            if authenticationEnabled && (app.isLocked || app.isHidden) {
                guard try await Self.authenticateUser() else {
                    return
                }
            }

            if app.isBuiltInSideStore {
                try launchBuiltInSideStore(context: context)
                return
            }

            let launchURLString = try preparePayloadForLaunch()
            let running = container.flatMap { LCSharedUtils.runningShareHost(container: $0.folderName) }
            let scheme = running.map { ($0 as NSString).deletingPathExtension } ?? (app.isShared ? hostForNewGuest() : "livecontainer")
            var components = URLComponents()
            components.scheme = scheme
            components.host = "livecontainer-launch"
            var queryItems = [
                URLQueryItem(name: "bundle-name", value: app.relativeBundlePath),
                URLQueryItem(name: "storage", value: app.isShared ? "shared" : "private")
            ]
            if let container {
                queryItems.append(URLQueryItem(name: "container-folder-name", value: container.folderName))
            }
            if let launchURLString {
                queryItems.append(URLQueryItem(name: "open-url", value: Data(launchURLString.utf8).base64EncodedString()))
            }
            components.queryItems = queryItems
            guard let launchURL = components.url else {
                throw ShareExtensionError("无法创建分享启动链接。")
            }

            if let running, !running.hasSuffix(".liveprocess") {
                guard LCShareExtensionLauncher.openURL(fromShareExtension: launchURL) else {
                    throw ShareExtensionError("无法打开正在运行的应用。")
                }
            } else {
                try openInLibrary(launchURL, scheme: scheme)
            }
            (context ?? currentContext)?.completeRequest(returningItems: nil, completionHandler: nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func shouldShowInstallAction() -> Bool {
        guard case .file(let fileURL) = payload.kind else {
            return false
        }
        let ext = fileURL.pathExtension.lowercased()
        return ext == "ipa" || ext == "tipa"
    }

    func shouldShowPluginImportAction() -> Bool {
        guard case .file(let url) = payload.kind else { return false }
        return ["dylib", "deb", "zip"].contains(url.pathExtension.lowercased())
    }

    func importSharedPlugin(context: NSExtensionContext?) async {
        guard !isLaunching, case .file(let fileURL) = payload.kind else { return }
        isLaunching = true
        defer { isLaunching = false }
        do {
            guard let root = appGroupRootURL else { throw ShareExtensionError("无法访问共享目录。") }
            let fm = FileManager.default
            let folder = root.appendingPathComponent("PluginInbox/\(UUID().uuidString)")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let accessed = fileURL.startAccessingSecurityScopedResource()
            defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
            let copy = folder.appendingPathComponent(fileURL.lastPathComponent)
            do { try fm.copyItem(at: fileURL, to: copy) }
            catch { try? fm.removeItem(at: folder); throw error }
            guard var components = URLComponents(string: "livecontainer://return-to-library") else { return }
            components.queryItems = [URLQueryItem(name: "plugin-url", value: copy.absoluteString)]
            guard let url = components.url else { throw ShareExtensionError("无法创建插件导入链接。") }
            sharedDefaults?.set(copy.absoluteString, forKey: "LCPluginPendingImportURL")
            sharedDefaults?.synchronize()
            LCShareExtensionLauncher.openURL(fromShareExtension: url)
            (context ?? currentContext)?.completeRequest(returningItems: nil, completionHandler: nil)
        } catch { errorMessage = error.localizedDescription }
    }

    func installSharedFileInLiveContainer(context: NSExtensionContext?) async {
        if isLaunching {
            return
        }
        guard case .file(let fileURL) = payload.kind else {
            return
        }
        isLaunching = true
        defer { isLaunching = false }

        do {
            guard let root = LCSharedUtils.appGroupPath() else { throw ShareExtensionError("无法访问共享目录。") }
            let copy = try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let folder = root.appendingPathComponent("Library/Caches/LCSharedIPAInbox/\(UUID().uuidString)")
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let accessed = fileURL.startAccessingSecurityScopedResource()
                defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
                let copy = folder.appendingPathComponent(fileURL.lastPathComponent)
                do { try fm.copyItem(at: fileURL, to: copy) }
                catch { try? fm.removeItem(at: folder); throw error }
                return copy
            }.value
            var components = URLComponents(string: "livecontainer://install")!
            components.queryItems = [
                URLQueryItem(name: "url", value: copy.absoluteString)
            ]
            do { try openInLibrary(components.url!, scheme: "livecontainer") }
            catch { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()); throw error }
            (context ?? currentContext)?.completeRequest(returningItems: nil, completionHandler: nil)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func preparePayloadForLaunch() throws -> String? {
        switch payload.kind {
        case .url(let url):
            return url.absoluteString
        case .file(let fileURL):
            try storeBookmark(for: fileURL)
            return fileURL.absoluteString
        case .empty:
            return nil
        case .loading:
            throw ShareExtensionError("The shared item is still loading.")
        case .failed(let message):
            throw ShareExtensionError(message)
        }
    }

    private func launchBuiltInSideStore(context: NSExtensionContext?) throws {
        let launchURLString = try preparePayloadForLaunch()

        guard var components = URLComponents(string: "livecontainer://livecontainer-launch") else {
            throw ShareExtensionError("Unable to build SideStore launch URL.")
        }
        var queryItems = [
            URLQueryItem(name: "bundle-name", value: "builtinSideStore")
        ]
        if let launchURLString {
            queryItems.append(URLQueryItem(name: "open-url", value: Data(launchURLString.utf8).base64EncodedString()))
        }
        components.queryItems = queryItems
        guard let launchURL = components.url else {
            throw ShareExtensionError("Unable to build SideStore launch URL.")
        }

        try openInLibrary(launchURL, scheme: "livecontainer")
        (context ?? currentContext)?.completeRequest(returningItems: nil, completionHandler: nil)
    }

    private func storeBookmark(for fileURL: URL) throws {
        let accessed = fileURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                fileURL.stopAccessingSecurityScopedResource()
            }
        }

        let bookmark = try fileURL.bookmarkData(
            options: URL.BookmarkCreationOptions(rawValue: 1 << 11),
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        sharedDefaults?.set(bookmark, forKey: "LCLaunchExtensionFileBookmark")
    }

    private func openInLibrary(_ url: URL, scheme: String) throws {
        do {
            try LCSharedUtils.queueShareURL(url, forHost: scheme)
        } catch {
            let underlying = error as NSError
            throw ShareExtensionError("无法保存分享请求：\(underlying.localizedDescription)（\(underlying.domain) \(underlying.code)）")
        }
        guard LCShareExtensionLauncher.openURL(fromShareExtension: URL(string: "\(scheme)://return-to-library")!) else {
            LCSharedUtils.cancelShareURL(url, forHost: scheme)
            throw ShareExtensionError("无法打开 LiveContainer。")
        }
    }

    private var hostScheme: String? {
        let appBundleURL = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        guard let info = NSDictionary(contentsOf: appBundleURL.appendingPathComponent("Info.plist")) as? [String: Any],
              let urlTypes = info["CFBundleURLTypes"] as? [[String: Any]],
              let schemes = urlTypes.first?["CFBundleURLSchemes"] as? [String],
              let scheme = schemes.first?.lowercased() else {
            return nil
        }
        return scheme
    }

    private func hostForNewGuest() -> String {
        let ownScheme = hostScheme
        let installed = (LCSharedUtils.lcUrlSchemes() ?? []).filter { scheme in
            scheme == ownScheme ||
                LCShareExtensionLauncher.canOpenURL(fromShareExtension: URL(string: "\(scheme)://")!)
        }
        let free = installed.filter {
            !LCSharedUtils.isLCScheme(inUse: $0) && !LCSharedUtils.isLCScheme(inUse: $0 + ".liveprocess")
        }
        if let ownScheme, free.contains(ownScheme) {
            return ownScheme
        }
        return free.first
            ?? installed.first { LCSharedUtils.isLCScheme(inUse: $0 + ".standalone") }
            ?? installed.first
            ?? ownScheme
            ?? "livecontainer"
    }
    
    static func resolvePrivateDocURL(sharedDefaults: UserDefaults?) -> URL? {
        guard let bookmarkData = sharedDefaults?.data(forKey: "LCLaunchExtensionPrivateDocBookmark") else {
            return nil
        }
        guard let url = resolveBookmarkURL(bookmarkData) else {
            sharedDefaults?.set(nil, forKey: "LCLaunchExtensionPrivateDocBookmark")
            return nil
        }
        _ = url.startAccessingSecurityScopedResource()
        return url
    }

    private static func resolveBookmarkURL(_ bookmarkData: Data) -> URL? {
        do {
            var isStale = false
            return try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)
        } catch {
            return nil
        }
    }
}
