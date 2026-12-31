import Foundation
import Combine

struct LCAppStorageItem: Identifiable {
    let id: UUID

    let appModel: LCAppModel
    let bundleSize: Int64?
    let containersSize: Int64

    let totalSize: Int64

    let containerDetails: [LCAppStorageContainerItem]
}

struct LCAppStorageContainerItem: Identifiable {
    let id: UUID
    let name: String
    let size: Int64
    let isExternalContainer: Bool
}

struct LCStorageBreakdown {
    let totalSize: Int64
    let appBundleSize: Int64
    let containersSize: Int64
    let temporaryFilesSize: Int64
    let appGroupSize: Int64
    let tweaksSize: Int64
    let otherSize: Int64

    let appItems: [LCAppStorageItem]
}

@MainActor
final class LCStorageManagementModel: ObservableObject {
    @Published var breakdown: LCStorageBreakdown?
    @Published var isCalculating = false
    @Published var errorInfo: String?

    private var refreshID: UUID?

    func refresh(apps: [LCAppModel], hiddenApps: [LCAppModel]) async {
        let id = UUID()
        refreshID = id
        isCalculating = true
        defer {
            if refreshID == id {
                isCalculating = false
                refreshID = nil
            }
        }
        errorInfo = nil
        breakdown = nil

        var allApps = apps
        if DataManager.shared.model.isHiddenAppUnlocked {
            allApps += hiddenApps
        }
        if UserDefaults.sideStoreExist() {
            allApps.append(LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared))
        }
        do {
            let result = try await Self.calculateBreakdown(apps: allApps)
            guard refreshID == id, !Task.isCancelled else { return }
            breakdown = result
        } catch {
            guard refreshID == id, !Task.isCancelled else { return }
            errorInfo = error.localizedDescription
        }
    }

    private struct Directory {
        let url: URL
        let scopedURL: URL?
    }

    private struct ScanPlan {
        var directories: [Directory] = []
        private var localIndices: [String: Int] = [:]

        mutating func add(_ url: URL, scopedURL: URL? = nil, external: Bool = false) -> Int {
            // Keep each external bookmark paired with its own security scope.
            if !external {
                let path = url.standardized.path
                if let index = localIndices[path] { return index }
                localIndices[path] = directories.count
            }
            directories.append(Directory(url: url, scopedURL: scopedURL))
            return directories.count - 1
        }
    }

    private struct AppScan {
        let app: LCAppModel
        let bundle: Int?
        let containers: [(name: String, index: Int, external: Bool)]
    }

    private static func calculateBreakdown(apps: [LCAppModel]) async throws -> LCStorageBreakdown {
        // Snapshot the UI models on the main actor. Workers only receive directory URLs.
        var plan = ScanPlan()
        var bundles = Set<Int>()
        var localContainers = Set<Int>()
        var scans: [AppScan] = []
        for app in apps {
            try Task.checkCancellation()
            let bundle = app.appInfo.bundlePath().map { plan.add(URL(fileURLWithPath: $0, isDirectory: true)) }
            if let bundle, !(app.appInfo is BuiltInSideStoreAppInfo) {
                bundles.insert(bundle)
            }
            var containers: [(String, Int, Bool)] = []
            for container in app.uiContainers {
                let external = container.storageBookMark != nil
                if external && container.resolvedContainerURL == nil { continue }
                let index = plan.add(container.containerURL, scopedURL: container.resolvedContainerURL, external: external)
                if !external { localContainers.insert(index) }
                containers.append((container.name, index, external))
            }
            scans.append(AppScan(app: app, bundle: bundle, containers: containers))
        }

        let temp = plan.add(FileManager.default.temporaryDirectory)
        let appGroups = Set([plan.add(LCPath.appGroupPath), plan.add(LCPath.lcGroupAppGroupPath)])
        let tweaks = Set([plan.add(LCPath.tweakPath), plan.add(LCPath.lcGroupTweakPath)])
        let sizes = try await scanDirectories(plan.directories)
        let consumedPaths = Set(localContainers.map { plan.directories[$0].url.standardized.path })
        let otherSize = try await calculateOtherSize(excluding: consumedPaths)
        try Task.checkCancellation()

        func total(_ indices: Set<Int>) -> Int64 {
            indices.reduce(0) { $0 + sizes[$1] }
        }
        let appItems = scans.map { scan in
            let details = scan.containers.map {
                LCAppStorageContainerItem(id: UUID(), name: $0.name, size: sizes[$0.index], isExternalContainer: $0.external)
            }
            let localSize = total(Set(scan.containers.compactMap { $0.external ? nil : $0.index }))
            let bundleSize = scan.bundle.map { sizes[$0] }
            let totalSize = scan.app.appInfo is BuiltInSideStoreAppInfo ? localSize : localSize + (bundleSize ?? 0)
            return LCAppStorageItem(id: UUID(), appModel: scan.app, bundleSize: bundleSize, containersSize: localSize,
                                    totalSize: totalSize, containerDetails: details)
        }.sorted {
            if $0.totalSize == $1.totalSize {
                return $0.appModel.displayName.localizedCaseInsensitiveCompare($1.appModel.displayName) == .orderedAscending
            }
            return $0.totalSize > $1.totalSize
        }

        let appBundleSize = total(bundles)
        let containersSize = total(localContainers)
        let temporaryFilesSize = sizes[temp]
        let appGroupSize = total(appGroups)
        let tweaksSize = total(tweaks)
        return LCStorageBreakdown(
            totalSize: appBundleSize + containersSize + temporaryFilesSize + appGroupSize + tweaksSize + otherSize,
            appBundleSize: appBundleSize,
            containersSize: containersSize,
            temporaryFilesSize: temporaryFilesSize,
            appGroupSize: appGroupSize,
            tweaksSize: tweaksSize,
            otherSize: otherSize,
            appItems: appItems
        )
    }

    nonisolated private static func scanDirectories(_ directories: [Directory]) async throws -> [Int64] {
        try await withThrowingTaskGroup(of: (Int, Int64).self) { group in
            var sizes = Array(repeating: Int64(0), count: directories.count)
            var pending = directories.enumerated().makeIterator()
            func enqueueNext() {
                guard let (index, directory) = pending.next() else { return }
                group.addTask(priority: .utility) {
                    try Task.checkCancellation()
                    let accessed = directory.scopedURL?.startAccessingSecurityScopedResource() == true
                    defer {
                        if accessed { directory.scopedURL?.stopAccessingSecurityScopedResource() }
                    }
                    return (index, try calculateSize(at: directory.url))
                }
            }
            // Limit concurrent file enumerators even with hundreds of installed apps.
            let workers = min(directories.count, ProcessInfo.processInfo.activeProcessorCount, 8)
            for _ in 0..<workers { enqueueNext() }
            while let (index, size) = try await group.next() {
                sizes[index] = size
                enqueueNext()
            }
            return sizes
        }
    }

    nonisolated private static func calculateOtherSize(excluding consumedPaths: Set<String>) async throws -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        if let libraryPath = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first {
            total = (try? calculateSize(at: libraryPath)) ?? 0
        }
        let excludedDirNames: Set<String> = ["Applications", "Data", "Tweaks"]
        var seen = Set<String>()
        for root in [LCPath.docPath, LCPath.lcGroupDocPath] where seen.insert(root.standardized.path).inserted {
            try Task.checkCancellation()
            guard let contents = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: []) else { continue }
            for item in contents {
                try Task.checkCancellation()
                if excludedDirNames.contains(item.lastPathComponent) || consumedPaths.contains(item.standardized.path) {
                    continue
                }
                total += (try? calculateSize(at: item)) ?? 0
            }
        }
        return total
    }

    nonisolated private static func calculateSize(at url: URL) throws -> Int64 {
        let fileManager = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ]
        if !url.hasDirectoryPath, let rootValues = try? url.resourceValues(forKeys: resourceKeys),
           rootValues.isRegularFile == true {
            let fileSize = rootValues.totalFileAllocatedSize
                ?? rootValues.fileAllocatedSize
                ?? rootValues.fileSize
                ?? 0
            return Int64(fileSize)
        }
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return 0
        }

        var totalSize: Int64 = 0
        // Read the prefetched values directly without constructing a Swift
        // URLResourceValues dictionary for every file in a large container.
        for case let fileURL as NSURL in enumerator {
            try Task.checkCancellation()
            var regular: AnyObject?
            try fileURL.getResourceValue(&regular, forKey: .isRegularFileKey)
            guard (regular as? NSNumber)?.boolValue == true else { continue }

            var bytes: AnyObject?
            try fileURL.getResourceValue(&bytes, forKey: .totalFileAllocatedSizeKey)
            if bytes == nil { try fileURL.getResourceValue(&bytes, forKey: .fileAllocatedSizeKey) }
            if bytes == nil { try fileURL.getResourceValue(&bytes, forKey: .fileSizeKey) }
            totalSize += (bytes as? NSNumber)?.int64Value ?? 0
        }

        return totalSize
    }
}
