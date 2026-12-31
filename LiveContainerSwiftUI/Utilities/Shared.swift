//
//  Shared.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/22.
//

import SwiftUI
import UniformTypeIdentifiers
import SafariServices
import Security
import Combine

struct LCPath {
    public static let docPath = {
        let fm = FileManager()
        return fm.urls(for: .documentDirectory, in: .userDomainMask).last!
    }()
    public static let bundlePath = docPath.appendingPathComponent("Applications")
    public static let dataPath = docPath.appendingPathComponent("Data/Application")
    public static let appGroupPath = docPath.appendingPathComponent("Data/AppGroup")
    public static let tweakPath = docPath.appendingPathComponent("Tweaks")
    
    public static let lcGroupDocPath = {
        let fm = FileManager()
        // it seems that Apple don't want to create one for us, so we just borrow our Store's
        if let appGroupPathUrl = LCSharedUtils.appGroupPath() {
            return appGroupPathUrl.appendingPathComponent("LiveContainer")
        } else if let appGroupPathUrl =
                    FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.SideStore.SideStore") {
            return appGroupPathUrl.appendingPathComponent("LiveContainer")
        } else {
            return docPath
        }
    }()
    public static let lcGroupBundlePath = lcGroupDocPath.appendingPathComponent("Applications")
    public static let lcGroupDataPath = lcGroupDocPath.appendingPathComponent("Data/Application")
    public static let lcGroupAppGroupPath = lcGroupDocPath.appendingPathComponent("Data/AppGroup")
    public static let lcGroupTweakPath = lcGroupDocPath.appendingPathComponent("Tweaks")

    static func directoryNames(in root: URL) throws -> [String] {
        // Directory enumeration already returns URLs with the directory flag set.
        try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [])
            .compactMap { url in
                guard url.hasDirectoryPath else { return nil }
                let name = url.lastPathComponent
                // Another LC may be restoring a backup in this root.
                if name.hasPrefix(".LC"), let dash = name.firstIndex(of: "-") {
                    let prefix = name[..<dash]
                    if (prefix == ".LCPrevious" || prefix == ".LCRestore" || prefix == ".LCTweakRestore"),
                       UUID(uuidString: String(name[name.index(after: dash)...])) != nil {
                        return nil
                    }
                }
                return name
            }
    }
    
    public static func ensureAppGroupPaths() throws {
        let fm = FileManager()
        if !fm.fileExists(atPath: LCPath.lcGroupBundlePath.path) {
            try fm.createDirectory(at: LCPath.lcGroupBundlePath, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: LCPath.lcGroupDataPath.path) {
            try fm.createDirectory(at: LCPath.lcGroupDataPath, withIntermediateDirectories: true)
        }
        if !fm.fileExists(atPath: LCPath.lcGroupTweakPath.path) {
            try fm.createDirectory(at: LCPath.lcGroupTweakPath, withIntermediateDirectories: true)
        }
    }
}

class SharedModel: ObservableObject {
    @Published var selectedTab: String = "apps" {
        didSet {
            guard selectedTab != oldValue else { return }
            NotificationCenter.default.post(name: .LCUITabSelectionDidChange, object: selectedTab)
        }
    }

    enum AppRequest: Equatable {
        case open(URL)
        case install(URL)
    }

    @Published var appRequest: AppRequest?
    // The tab and presented app lists have separate SwiftUI state but write
    // to the same library. Reserve it before awaiting the installation URL.
    @MainActor var appInstallationInProgress = false
    @Published var deepLink: URL?
    @Published var settingsDeepLink: URL?
    
    @Published var isHiddenAppUnlocked = false
    @Published var developerMode = false
    // 0 = current liveContainer is the primary one,
    // 2 = current liveContainer is not the primary one
    @Published var multiLCStatus = 0
    @Published var tabLayout = LCTabLayout()
    @Published var tabBadges: [String: String] = [:]
    @Published var isJITModalOpen = false
    
    @Published var enableMultipleWindow = false

    @Published var appDataFolderNames: [String] = []
    @Published var tweakFolderNames: [String] = []
    
    @Published var apps : [LCAppModel] = []
    @Published var arm32EmuApps : [LCAppModel] = []
    @Published var hiddenApps : [LCAppModel] = []
    
    
    static let isPhone: Bool = {
        UIDevice.current.userInterfaceIdiom == .phone
    }()
    
    static let isLiquidGlassEnabled: Bool = {
        if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern:-2), "_UISolariumEnabled") {
            return unsafeBitCast(symbol, to: (@convention(c) () -> Bool).self)()
        }
        return false
    }()
    
    public static let keychainAccessGroupCount = 128

    @MainActor
    func reloadApps(delegate: LCAppModelDelegate? = nil) throws {
        let fm = FileManager.default
        // Only active operations must keep their model. Always reread idle apps
        // so an install or settings change in another LC is visible on refresh.
        var activeByPath: [String: LCAppModel] = [:]
        for app in apps + hiddenApps where app.isAppRunning || app.isSigningInProgress {
            if let path = app.appInfo.bundlePath(), activeByPath[path] == nil {
                activeByPath[path] = app
            }
        }
        var visible: [LCAppModel] = []
        var hidden: [LCAppModel] = []
        var directories = [(LCPath.bundlePath, false)]
        if LCPath.lcGroupDocPath != LCPath.docPath {
            directories.append((LCPath.lcGroupBundlePath, true))
        }

        for (directory, isShared) in directories {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            for appDir in try fm.contentsOfDirectory(atPath: directory.path) where appDir.hasSuffix(".app") {
                let path = directory.appendingPathComponent(appDir, isDirectory: true).path
                let app: LCAppModel
                if let active = activeByPath[path] {
                    app = active
                } else {
                    guard let info = LCAppInfo(bundlePath: path), info.bundleIdentifier() != nil else {
                        continue
                    }
                    info.relativeBundlePath = appDir
                    info.isShared = isShared
                    app = LCAppModel(appInfo: info, delegate: delegate)
                }
                if app.uiIsHidden {
                    hidden.append(app)
                } else {
                    visible.append(app)
                }
            }
        }

        apps = visible
        hiddenApps = hidden
        refreshAppIndexes()
    }
    
    func updateMultiLCStatus() {
        if LCUtils.appUrlScheme()?.lowercased() != "livecontainer" {
            multiLCStatus = 2
        } else {
            multiLCStatus = 0
        }
    }
    
    init() {
        updateMultiLCStatus()
    }
}

class DataManager {
    static let shared = DataManager()
    let model = SharedModel()
}

extension LCUITweakHelper: LCUITabSelection {
    public static var selectedTab: String {
        DataManager.shared.model.selectedTab
    }

    @discardableResult
    public static func setBadge(_ text: String?, forTab tag: String) -> Bool {
        let model = DataManager.shared.model
        guard model.tabs.contains(where: { $0.id == tag }) else { return false }
        if model.tabBadges[tag] != text {
            model.tabBadges[tag] = text
        }
        return true
    }

    @discardableResult
    public static func selectTab(_ tag: String) -> Bool {
        let model = DataManager.shared.model
        guard model.visibleTabs.contains(where: { $0.id == tag }) else { return false }
        if model.selectedTab != tag {
            model.selectedTab = tag
        }
        return true
    }
}

@MainActor
class AlertHelper<T>: ObservableObject {
    private struct Request {
        let id: UUID
        let prepare: () -> Void
        let continuation: CheckedContinuation<T?, Never>
    }

    @Published var show = false
    private var current: Request?
    private var waiting: [Request] = []
    private var dismissing = false

    func open() async -> T? {
        await enqueue {}
    }

    fileprivate func enqueue(prepare: @escaping () -> Void) async -> T? {
        let id = UUID()
        return await withTaskCancellationHandler {
            guard !Task.isCancelled else { return nil }
            return await withCheckedContinuation { continuation in
                waiting.append(Request(id: id, prepare: prepare, continuation: continuation))
                presentNext()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.current?.id == id {
                    self.close(result: nil)
                } else if let index = self.waiting.firstIndex(where: { $0.id == id }) {
                    self.waiting.remove(at: index).continuation.resume(returning: nil)
                }
            }
        }
    }

    private func presentNext() {
        guard current == nil, !dismissing, !waiting.isEmpty else { return }
        let request = waiting.removeFirst()
        current = request
        request.prepare()
        show = true
    }

    func close(result: T?) {
        guard let request = current else { return }
        current = nil
        dismissing = true
        show = false
        request.continuation.resume(returning: result)
        // An alert button and its dismissal callback can both report completion.
        // Finish the current update before presenting another request.
        DispatchQueue.main.async {
            self.dismissing = false
            self.presentNext()
        }
    }
}

typealias YesNoHelper = AlertHelper<Bool>

final class InputHelper: AlertHelper<String> {
    @Published var initVal = ""

    func open(initVal: String) async -> String? {
        await enqueue { [weak self] in self?.initVal = initVal }
    }

    override func open() async -> String? {
        await open(initVal: "")
    }
}

extension String: @retroactive Error {}
extension String: @retroactive LocalizedError {
    public var errorDescription: String? { return self }
        
    private static var enBundle : Bundle? = {
        let language = "en"
        let path = Bundle.main.path(forResource:language, ofType: "lproj")
        let bundle = Bundle(path: path!)
        return bundle
    }()
    
    var loc: String {
        let message = NSLocalizedString(self, comment: "")
        if message != self {
            return message
        }

        if let forcedString = String.enBundle?.localizedString(forKey: self, value: nil, table: nil){
            return forcedString
        }else {
            return self
        }
    }
    
    func localizeWithFormat(_ arguments: CVarArg...) -> String{
        String.localizedStringWithFormat(self.loc, arguments)
    }
    
    func sanitizeNonACSII() -> String  {
        filter { $0.isASCII }
    }
}

extension UTType {
    static let ipa = UTType(filenameExtension: "ipa")!
    static let tipa = UTType(filenameExtension: "tipa")!
    static let dylib = UTType(filenameExtension: "dylib")!
    static let deb = UTType(filenameExtension: "deb")!
    static let lcFramework = UTType(filenameExtension: "framework", conformingTo: .package)!
    static let lcResourceBundle = UTType(filenameExtension: "bundle", conformingTo: .package)!
    static let lcPluginFileTypes: [UTType] = [.dylib, .lcFramework, .lcResourceBundle, .deb, .zip]
    static let p12 = UTType(filenameExtension: "p12")!
}

extension Color {
    func readableTextColor() -> Color {
        let color = Color(.systemBackground)
        let percentage = 0.5
        
        // https://stackoverflow.com/a/78649412
        let components1 = UIColor(self).cgColor.components!
        var bgR: CGFloat = 0, bgG: CGFloat = 0, bgB: CGFloat = 0, bgA: CGFloat = 0
        UIColor(color).getRed(&bgR, green: &bgG, blue: &bgB, alpha: &bgA)
        var red = (1.0 - percentage) * components1[0] + percentage * bgR
        var green = (1.0 - percentage) * components1[1] + percentage * bgG
        var blue = (1.0 - percentage) * components1[2] + percentage * bgB
        //var alpha = (1.0 - percentage) * components1[3] + percentage * bgA
        //UIColor(mix(with: Color(.systemBackground), by: 0.5)).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        
        let brightness = (0.2126*red + 0.7152*green + 0.0722*blue);
        let brightnessOffset = brightness < 0.5 ? 0.4 : -0.4
        red = min(Double(red) + brightnessOffset, 1.0)
        green = min(Double(green) + brightnessOffset, 1.0)
        blue = min(Double(blue) + brightnessOffset, 1.0)
        return Color(red: red, green: green, blue: blue)
    }
}

struct ImageDocument: FileDocument {
    var data: Data
    
    static var readableContentTypes: [UTType] {
        [UTType.image] // Specify that the document supports image files
    }
    
    // Initialize with data
    init(uiImage: UIImage) {
        self.data = uiImage.pngData()!
    }
    
    // Function to read the data from the file
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }
    
    // Write data to the file
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        return FileWrapper(regularFileWithContents: data)
    }
}


struct SiteAssociationDetailItem : Codable {
    var appID: String?
    var appIDs: [String]?
    
    func getBundleIds() -> [String] {
        var ans : [String] = []
        // get rid of developer id
        if let appID = appID, appID.count > 11 {
            let index = appID.index(appID.startIndex, offsetBy: 11)
            let modifiedString = String(appID[index...])
            ans.append(modifiedString)
        }
        if let appIDs = appIDs {
            for appID in appIDs {
                if appID.count > 11 {
                    let index = appID.index(appID.startIndex, offsetBy: 11)
                    let modifiedString = String(appID[index...])
                    ans.append(modifiedString)
                }
            }
        }
        return ans
    }
}

struct AppLinks : Codable {
    var details : [SiteAssociationDetailItem]?
}

struct SiteAssociation : Codable {
    var applinks: AppLinks?
}


struct JITStreamerEBLaunchAppResponse : Codable {
    let ok: Bool
    let launching: Bool
    let position: Int?
    let error: String?
}

struct JITStreamerEBStatusResponse : Codable {
    let ok: Bool
    let done: Bool
    let position: Int?
    let error: String?
}

struct JITStreamerEBMountResponse : Codable {
    let ok: Bool
    let mounting: Bool
    let error: String?
}



extension NSNotification {
    static let InstallAppNotification = Notification.Name.init("InstallAppNotification")
}

enum BatchMoveError: LocalizedError {
    case emptySource(URL)
    case sourceDoesNotExist(URL)
    case sourceIsNotReachable(URL, underlying: Error)
    case sourceParentIsNotWritable(URL)
    case destinationAlreadyExists(URL)
    case destinationParentDoesNotExist(URL)
    case destinationParentIsNotDirectory(URL)
    case destinationParentIsNotWritable(URL)
    case duplicateSource(URL)
    case duplicateDestination(URL)
    case sourceEqualsDestination(URL)
    case moveWouldPlaceDirectoryInsideItself(source: URL, destination: URL)
    case moveFailed(source: URL, destination: URL, underlying: Error)
    case rollbackFailed([URL], underlying: Error)

    var errorDescription: String? {
        switch self {
        case .emptySource(let url):
            return "Source URL is invalid: \(url)"
        case .sourceDoesNotExist(let url):
            return "Source does not exist: \(url.path)"
        case .sourceIsNotReachable(let url, let error):
            return "Source is not reachable: \(url.path). \(error)"
        case .sourceParentIsNotWritable(let url):
            return "Source parent is not writable: : \(url.path)"
        case .destinationAlreadyExists(let url):
            return "Destination already exists: \(url.path). Delete or rename this file/folder to continue."
        case .destinationParentDoesNotExist(let url):
            return "Destination parent directory does not exist: \(url.path)"
        case .destinationParentIsNotDirectory(let url):
            return "Destination parent is not a directory: \(url.path)"
        case .destinationParentIsNotWritable(let url):
            return "Destination parent is not writable: \(url.path)"
        case .duplicateSource(let url):
            return "Duplicate source URL in move list: \(url.path)"
        case .duplicateDestination(let url):
            return "Duplicate destination URL in move list: \(url.path)"
        case .sourceEqualsDestination(let url):
            return "Source and destination are the same: \(url.path)"
        case .moveWouldPlaceDirectoryInsideItself(let source, let destination):
            return "Cannot move directory \(source.path) inside itself at \(destination.path)"
        case .moveFailed(let source, let destination, let error):
            return "Failed to move \(source.path) to \(destination.path). \(error)"
        case .rollbackFailed(let urls, let error):
            return "Move failed and these items could not be restored: \(urls.map(\.path).joined(separator: ", ")). \(error)"
        }
    }

}
