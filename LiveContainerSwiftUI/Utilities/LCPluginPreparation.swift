// SPDX-License-Identifier: GPL-3.0-only
// Dependency rewriting reuses IPAWorkshop's Mach-O editing workflow.
import Foundation

struct LCPluginPreparation {
    enum LoadPath: String, Codable, CaseIterable, Sendable {
        case automatic, rpath, executable, loader
    }

    struct Options: Codable, Sendable {
        var loadPath: LoadPath = .automatic
        var installAtRoot = false
        var weak = true
        var includeExtensions = false
        var replaceSubstrateWithElleKit = false
    }

    enum ImportAction: Sendable {
        case add
        case replace(Set<String>)
    }

    struct Manifest: Codable {
        let revision: Int
        let executable: String
        let injectedFiles: [String]
        let images: [String]
        let options: Options?
    }

    private static let stateDirectory = ".LCPluginPreparation"
    private static let manifestName = "LCPluginManifest.plist"
    private static let pathRedirectsName = "LCPluginPathRedirects.plist"
    private static let substrateAliases: Set<String> = [
        "CydiaSubstrate",
        "libsubstrate.dylib",
        "libsubstitute.dylib",
        "libhooker.dylib",
        "libellekit.dylib"
    ]

    static func manifest(in bundle: URL) throws -> Manifest? {
        let url = bundle.appendingPathComponent(manifestName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try PropertyListDecoder().decode(Manifest.self, from: Data(contentsOf: url))
    }

    static func replacementPaths(for app: LCAppPlugins.AppSnapshot) throws -> [String] {
        let bundle = app.bundle.resolvingSymlinksInPath()
        let inspection = try LCAppPlugins.inspect(app: app)
        return try replacementPaths(in: bundle, inspection: inspection).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    private static func replacementPaths(in bundle: URL, inspection: LCAppPlugins.Inspection) throws -> Set<String> {
        let libraries = inspection.images.filter { $0.isPlugin && $0.exists }.map { LCAppPlugins.pluginPath(for: $0.id) }
        return try Set(libraries + inspection.injectedFiles).filter { path in
            let file = try contained(path, in: bundle)
            return file.lastPathComponent != LCPluginMachO.tweakLoaderName &&
                ["dylib", "framework", "bundle"].contains(file.pathExtension.lowercased()) &&
                FileManager.default.fileExists(atPath: file.path)
        }
    }

    private static func loadPathRedirects(in bundle: URL) -> [String: String] {
        let url = bundle.appendingPathComponent(pathRedirectsName)
        guard let data = try? Data(contentsOf: url),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String] else {
            return [:]
        }
        return dict
    }

    private static func redirectsForItem(_ item: URL, destinationRelative: String, archiveRoot: URL?) -> [String: String] {
        let ext = item.pathExtension.lowercased()
        guard ext == "bundle" || ext == "framework" else { return [:] }
        var map: [String: String] = [:]
        if let archiveRoot {
            var rel = relativePath(from: archiveRoot, to: item)
            while rel.hasPrefix("./") { rel.removeFirst(2) }
            while rel.hasPrefix("/") { rel.removeFirst() }
            if rel.hasPrefix("private/") { rel.removeFirst("private/".count) }
            if rel.hasPrefix("var/jb/") { rel.removeFirst("var/jb/".count) }
            if rel.contains("/"), !rel.hasPrefix("..") {
                map["/" + rel] = destinationRelative
                map["/var/jb/" + rel] = destinationRelative
            }
        }
        let infoURL = item.appendingPathComponent("Info.plist")
        if let data = try? Data(contentsOf: infoURL),
           let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let bundleID = info["CFBundleIdentifier"] as? String, !bundleID.isEmpty {
            map["id:" + bundleID] = destinationRelative
        }
        return map
    }

    // Modify a disposable copy; only publish it after signing succeeds.
    static func stage(app: LCAppInfo, inheriting oldApp: LCAppInfo) throws -> URL {
        try stage(app: LCAppPlugins.AppSnapshot(app), is32bit: app.is32bit, inheriting: URL(fileURLWithPath: oldApp.bundlePath()))
    }

    static func stage(app: LCAppPlugins.AppSnapshot, is32bit: Bool, importing urls: [URL] = [], removing paths: [String] = [],
                      inheriting oldAppBundle: URL? = nil, options requestedOptions: Options? = nil,
                      importAction: ImportAction = .add) throws -> URL {
        let fm = FileManager.default
        let bundle = app.bundle.resolvingSymlinksInPath()
        let previous = try manifest(in: bundle)
        let migrateTweakLoader = !urls.isEmpty || oldAppBundle != nil
        let tweakLoaderName = LCPluginMachO.tweakLoaderName
        var options = requestedOptions ?? previous?.options ?? Options()
        var items: [(url: URL, path: String)] = []
        var pathRedirects = loadPathRedirects(in: bundle)
        var newRedirects: [String: String] = [:]
        if let oldAppBundle {
            let oldBundle = oldAppBundle.resolvingSymlinksInPath()
            let oldManifest = try manifest(in: oldBundle)
            let oldRedirects = loadPathRedirects(in: oldBundle)
            if requestedOptions == nil, let oldManifest {
                options = oldManifest.options ?? Options(loadPath: .loader, weak: false)
            }
            var inheritedPaths = Set<String>()
            for path in oldManifest?.injectedFiles ?? [] {
                if (path as NSString).lastPathComponent == tweakLoaderName { continue }
                let file = try contained(path, in: oldBundle)
                let expected = (file.pathExtension.lowercased() == "bundle" ? "" : "Frameworks/") + file.lastPathComponent
                let rootDylib = file.pathExtension.lowercased() == "dylib" && path == file.lastPathComponent
                guard ["dylib", "framework", "bundle"].contains(file.pathExtension.lowercased()), path == expected || rootDylib else {
                    throw LCPluginError("旧应用的插件或资源缺失、路径无效：\(path)，已停止覆盖安装。")
                }
                // The incoming IPA owns conflicts; inherit only files it does not contain.
                if fm.fileExists(atPath: try contained(path, in: bundle).path) { continue }
                guard fm.fileExists(atPath: file.path) else {
                    throw LCPluginError("旧应用的插件或资源缺失：\(path)，已停止覆盖安装。")
                }
                items.append((file, path))
                inheritedPaths.insert(path)
            }
            for (key, target) in oldRedirects where inheritedPaths.contains(target) {
                newRedirects[key] = target
            }
        }
        guard !is32bit else { throw LCPluginError("直接注入插件暂不支持 32 位 Guest。") }
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: bundle.appendingPathComponent("Info.plist")), format: nil) as? [String: Any]
        guard let executable = info?["CFBundleExecutable"] as? String, !executable.isEmpty,
              executable == (executable as NSString).lastPathComponent else { throw LCPluginError("主程序文件名无效。") }
        let inspection = try LCAppPlugins.inspect(app: app)
        var removalPaths = paths
        let compatibilityRuntime = "Frameworks/CydiaSubstrate.framework"
        if !paths.isEmpty, previous?.injectedFiles.contains(compatibilityRuntime) == true,
           !paths.contains(compatibilityRuntime) {
            let runtimeIsNeeded = inspection.images.contains { image in
                guard image.exists, !image.id.hasPrefix(compatibilityRuntime + "/"),
                      !paths.contains(where: { image.id == $0 || image.id.hasPrefix($0 + "/") }) else { return false }
                // Preserve the runtime when a remaining image cannot be inspected safely.
                guard let dependencies = try? LCPluginMachO(url: contained(image.id, in: bundle)).dependencies else { return true }
                return dependencies.contains { substrateAliases.contains(($0 as NSString).lastPathComponent) }
            }
            if !runtimeIsNeeded { removalPaths.append(compatibilityRuntime) }
        }
        let workspace = fm.temporaryDirectory.appendingPathComponent("LCPluginImport-\(UUID().uuidString)")
        try fm.createDirectory(at: workspace, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workspace) }
        for (index, url) in urls.enumerated() {
            guard url.isFileURL, LCAppPlugins.extensions.contains(url.pathExtension.lowercased()), !url.lastPathComponent.hasPrefix(".") else {
                throw LCPluginError("请选择 dylib、framework、bundle、deb 或 zip 插件文件。")
            }
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let package = workspace.appendingPathComponent(String(index))
            let isArchive = !["dylib", "framework", "bundle"].contains(url.pathExtension.lowercased())
            if !isArchive {
                try fm.createDirectory(at: package, withIntermediateDirectories: true)
                try fm.copyItem(at: url, to: package.appendingPathComponent(url.lastPathComponent))
            } else { try LCUtils.extractPluginArchive(url.path, toPath: package.path) }
            let contents = try pluginItems(in: package, recursive: true)
            guard !contents.isEmpty else { throw LCPluginError("\(url.lastPathComponent) 内未找到可导入的库或资源。") }
            for item in contents {
                let ext = item.pathExtension.lowercased()
                let atRoot = ext == "bundle" || (ext == "dylib" && options.installAtRoot)
                let path = (atRoot ? "" : "Frameworks/") + item.lastPathComponent
                items.append((item, path))
                for (key, target) in redirectsForItem(item, destinationRelative: path, archiveRoot: isArchive ? package : nil) {
                    newRedirects[key] = target
                }
            }
        }
        let replacements: Set<String>
        switch importAction {
        case .add:
            replacements = []
        case .replace(let selection):
            guard !urls.isEmpty, !selection.isEmpty, try selection.isSubset(of: replacementPaths(in: bundle, inspection: inspection)) else {
                throw LCPluginError("所选插件已不存在或不能替换，请重新选择。")
            }
            replacements = selection
            removalPaths.append(contentsOf: selection.subtracting(items.map { $0.path }))
        }
        var destinations = Set<String>()
        for (item, path) in items {
            guard destinations.insert(path.lowercased()).inserted else { throw LCPluginError("插件包包含重名文件：\(item.lastPathComponent)") }
            _ = try regularFiles(in: item)
            guard !urls.isEmpty else { continue }
            var checkedPaths = [path]
            if item.pathExtension.lowercased() == "dylib" {
                checkedPaths.append(path.hasPrefix("Frameworks/") ? item.lastPathComponent : "Frameworks/" + item.lastPathComponent)
            }
            for checkedPath in checkedPaths where !replacements.contains(checkedPath) {
                let file = try contained(checkedPath, in: bundle)
                guard !fm.fileExists(atPath: file.path), (try? fm.destinationOfSymbolicLink(atPath: file.path)) == nil else {
                    throw LCPluginError("已存在 \(checkedPath)。请在替换列表中选中它，或更换要导入的文件。")
                }
            }
        }
        removalPaths = Array(Set(removalPaths)).sorted()
        let changedPaths = Set(removalPaths).union(replacements)
        let staged = bundle.deletingLastPathComponent().appendingPathComponent(".LCPlugin-\(UUID().uuidString)")
        do {
            try fm.copyItem(at: bundle, to: staged)
            // Legacy source copies and backups are never needed by this workflow.
            for name in [".LCPlugins", stateDirectory] {
                let old = staged.appendingPathComponent(name)
                if fm.fileExists(atPath: old.path) { try fm.removeItem(at: old) }
            }
            var injectedFiles = previous?.injectedFiles ?? []
            var images = previous?.images ?? []
            let main = try contained(executable, in: staged)
            let extensions = try extensionExecutables(in: staged)
            let executables = [main] + extensions
            let executablePaths = Set(executables.map { String($0.path.dropFirst(staged.path.count + 1)) })
            var removedLoads: [String: Set<String>] = [:]
            var renamedReplacementLoaders = Set<String>()
            if !removalPaths.isEmpty {
                guard removalPaths.allSatisfy({ path in
                    previous?.injectedFiles.contains(path) == true || inspection.images.contains { $0.id == path || $0.id.hasPrefix(path + "/") }
                }) else { throw LCPluginError("所选库不存在，请刷新列表。") }
                let removed = try removalPaths.map { try contained($0, in: staged) }
                for reference in inspection.references where removalPaths.contains(where: { reference.target == $0 || reference.target.hasPrefix($0 + "/") }) {
                    if executablePaths.contains(reference.loader) {
                        removedLoads[reference.loader, default: []].insert(reference.load)
                        if replacements.contains(where: { reference.target == $0 || reference.target.hasPrefix($0 + "/") }) {
                            renamedReplacementLoaders.insert(reference.loader)
                        }
                    } else if !changedPaths.contains(where: { reference.loader == $0 || reference.loader.hasPrefix($0 + "/") }) {
                        throw LCPluginError("\(reference.loader) 仍依赖 \(reference.target)，请先移除依赖它的插件。")
                    }
                }
                for file in removed where fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
                injectedFiles.removeAll { path in removalPaths.contains { path == $0 || path.hasPrefix($0 + "/") } }
                images.removeAll { image in removalPaths.contains { image == $0 || image.hasPrefix($0 + "/") } }
            }
            let frameworks = staged.appendingPathComponent("Frameworks")
            try fm.createDirectory(at: frameworks, withIntermediateDirectories: true)
            if migrateTweakLoader {
                if let reference = inspection.references.first(where: {
                    !executablePaths.contains($0.loader) &&
                        (($0.load as NSString).lastPathComponent == tweakLoaderName || ($0.target as NSString).lastPathComponent == tweakLoaderName)
                }) {
                    throw LCPluginError("\(reference.loader) 仍依赖 TweakLoader，无法自动迁移。")
                }
                for directory in Set(executables.map { $0.deletingLastPathComponent() }) {
                    for parent in [directory, directory.appendingPathComponent("Frameworks")] where fm.fileExists(atPath: parent.path) {
                        let loader = parent.appendingPathComponent(tweakLoaderName)
                        if (try? fm.destinationOfSymbolicLink(atPath: loader.path)) != nil || fm.fileExists(atPath: loader.path) {
                            let relativeParent = String(parent.path.dropFirst(staged.path.count + 1))
                            if parent.path != staged.path { _ = try contained(relativeParent, in: staged) }
                            let values = try loader.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                            guard values.isSymbolicLink == true || values.isRegularFile == true else {
                                throw LCPluginError("无法安全移除 \(loader.lastPathComponent)：它不是 dylib 文件。")
                            }
                            try fm.removeItem(at: loader)
                        }
                    }
                }
                injectedFiles.removeAll { ($0 as NSString).lastPathComponent == tweakLoaderName }
                images.removeAll { ($0 as NSString).lastPathComponent == tweakLoaderName }
            }
            var binaries: [URL] = []
            var previousTargets: [String: Set<String>] = [:]
            for (item, relative) in items {
                guard !executablePaths.contains(relative) else { throw LCPluginError("插件路径与应用可执行文件冲突：\(relative)") }
                let destination = try contained(relative, in: staged)
                for reference in inspection.references where executablePaths.contains(reference.loader) &&
                    (reference.target == relative || reference.target.hasPrefix(relative + "/")) {
                    removedLoads[reference.loader, default: []].insert(reference.load)
                    previousTargets[reference.loader, default: []].insert(reference.target)
                }
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                images.removeAll { $0 == relative || $0.hasPrefix(relative + "/") }
                try fm.copyItem(at: item, to: destination)
                if replacements.contains(relative) {
                    for reference in inspection.references where reference.target == relative || reference.target.hasPrefix(relative + "/") {
                        if fm.fileExists(atPath: try contained(reference.target, in: staged).path) { continue }
                        if executablePaths.contains(reference.loader) {
                            renamedReplacementLoaders.insert(reference.loader)
                        } else if !changedPaths.contains(where: { reference.loader == $0 || reference.loader.hasPrefix($0 + "/") }) {
                            throw LCPluginError("\(reference.loader) 仍依赖新版不再提供的 \(reference.target)，未替换插件。")
                        }
                    }
                }
                if !injectedFiles.contains(relative) { injectedFiles.append(relative) }
                if item.pathExtension.lowercased() != "bundle" { binaries.append(try binaryURL(destination)) }
            }
            let aliases = substrateAliases
            let needsRuntime = try binaries.contains { binary in
                try LCPluginMachO(url: binary).dependencies.contains { aliases.contains(($0 as NSString).lastPathComponent) }
            }
            let runtime = Bundle.main.bundleURL.appendingPathComponent("Frameworks/CydiaSubstrate.framework")
            let embeddedRuntime = frameworks.appendingPathComponent("CydiaSubstrate.framework")
            if !items.isEmpty, options.replaceSubstrateWithElleKit || (needsRuntime && !fm.fileExists(atPath: embeddedRuntime.path)) {
                if fm.fileExists(atPath: embeddedRuntime.path) { try fm.removeItem(at: embeddedRuntime) }
                try fm.copyItem(at: runtime, to: embeddedRuntime)
                if !injectedFiles.contains(compatibilityRuntime) { injectedFiles.append(compatibilityRuntime) }
                let runtimeBinary = try binaryURL(embeddedRuntime)
                if !binaries.contains(runtimeBinary) { binaries.insert(runtimeBinary, at: 0) }
            }
            let available = try pluginItems(in: frameworks, recursive: true)
                .filter { $0.pathExtension.lowercased() != "bundle" }.map { try binaryURL($0) }
            let byName = Dictionary(grouping: available, by: \.lastPathComponent)
            for binary in binaries {
                var macho = try LCPluginMachO(url: binary)
                try macho.requireARM64()
                try macho.requireDecrypted()
                let searchPaths = try macho.runtimeSearchPaths
                var replacements: [String: String] = [:]
                for dependency in try macho.dependencies {
                    let name = (dependency as NSString).lastPathComponent
                    if dependency.hasPrefix("/System/Library/") || (dependency.hasPrefix("/usr/lib/") && !aliases.contains(name)) { continue }
                    if dependency.hasPrefix("@rpath/libswift"), searchPaths.contains("/usr/lib/swift") { continue }
                    let matches = aliases.contains(name) && fm.fileExists(atPath: embeddedRuntime.path)
                        ? [try binaryURL(embeddedRuntime)] : byName[name] ?? []
                    let target: URL
                    if matches.count == 1 {
                        target = matches[0]
                    } else if matches.isEmpty, fm.fileExists(atPath: staged.appendingPathComponent(name).path) {
                        target = staged.appendingPathComponent(name)
                    } else {
                        throw LCPluginError("\(binary.lastPathComponent) 的依赖\(matches.isEmpty ? "缺失" : "存在重名")：\(dependency)")
                    }
                    replacements[dependency] = "@loader_path/" + relativePath(from: binary.deletingLastPathComponent(), to: target)
                }
                do { try macho.edit(replacements: replacements) }
                catch { throw LCPluginError("\(binary.lastPathComponent)：\(error.localizedDescription)") }
                try macho.write(to: binary)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
            }
            let addedImages = binaries.map { String($0.path.dropFirst(staged.path.count + 1)) }
            images = Array(Set(images + addedImages)).sorted()
            for target in executables {
                let relative = String(target.path.dropFirst(staged.path.count + 1))
                let remove = removedLoads[relative] ?? []
                let previouslyLinked = previousTargets[relative] ?? []
                // Keep a replacement attached to extensions that loaded the old plugin.
                let add = target == main || options.includeExtensions || renamedReplacementLoaders.contains(relative)
                    ? addedImages : addedImages.filter(previouslyLinked.contains)
                if add.isEmpty && remove.isEmpty && !migrateTweakLoader { continue }
                do {
                    var macho = try LCPluginMachO(url: target)
                    try macho.requireARM64()
                    try macho.requireDecrypted()
                    let loads = try loadPaths(for: add, in: staged, executable: target, macho: macho, style: options.loadPath)
                    if try macho.edit(add: loads, remove: remove, weak: options.weak, removeTweakLoader: migrateTweakLoader) {
                        try macho.write(to: target)
                        macho = try LCPluginMachO(url: target)
                    }
                    guard try macho.containsLoads(loads, absent: remove.subtracting(loads), weak: options.weak),
                          try !migrateTweakLoader || !macho.dependencies.contains(where: { ($0 as NSString).lastPathComponent == tweakLoaderName }) else {
                        throw LCPluginError("插件加载项修改回读校验失败。")
                    }
                } catch {
                    throw LCPluginError("\(relative)：\(error.localizedDescription)")
                }
            }
            let manifest = Manifest(revision: 4, executable: executable,
                                    injectedFiles: injectedFiles.sorted(), images: images, options: options)
            try PropertyListEncoder().encode(manifest).write(to: staged.appendingPathComponent(manifestName), options: .atomic)
            if !removalPaths.isEmpty {
                pathRedirects = pathRedirects.filter { _, target in
                    !removalPaths.contains { target == $0 || target.hasPrefix($0 + "/") }
                }
            }
            for (key, target) in newRedirects {
                pathRedirects[key] = target
            }
            pathRedirects = pathRedirects.filter { _, target in
                guard let resolved = try? contained(target, in: staged) else { return false }
                return fm.fileExists(atPath: resolved.path)
            }
            let redirectsURL = staged.appendingPathComponent(pathRedirectsName)
            if pathRedirects.isEmpty {
                if fm.fileExists(atPath: redirectsURL.path) { try fm.removeItem(at: redirectsURL) }
            } else {
                let data = try PropertyListSerialization.data(fromPropertyList: pathRedirects, format: .binary, options: 0)
                try data.write(to: redirectsURL, options: .atomic)
            }
            if migrateTweakLoader {
                guard let stagedInfo = LCAppInfo(bundlePath: staged.path) else { throw LCPluginError("无法保存插件迁移设置。") }
                stagedInfo.dontInjectTweakLoader = true
                stagedInfo.dontLoadTweakLoader = true
                stagedInfo.info().removeObject(forKey: "LCTweakLoaderCantInject")
                stagedInfo.save()
            }
            return staged
        } catch {
            try? fm.removeItem(at: staged)
            throw error
        }
    }

    static func commit(staged: URL, to bundle: URL) throws {
        // Preserve the old app until signing and the final replacement both succeed.
        _ = try FileManager.default.replaceItemAt(bundle, withItemAt: staged, backupItemName: nil, options: [])
    }

    static func extensionExecutables(in bundle: URL) throws -> [URL] {
        let fm = FileManager.default
        var result = Set<URL>()
        for directory in ["PlugIns", "Extensions"] {
            let root = try contained(directory, in: bundle)
            guard fm.fileExists(atPath: root.path) else { continue }
            for extensionBundle in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])
            where extensionBundle.pathExtension.lowercased() == "appex" {
                guard try extensionBundle.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
                let infoURL = try contained("Info.plist", in: extensionBundle)
                let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), format: nil) as? [String: Any]
                guard let name = info?["CFBundleExecutable"] as? String, !name.isEmpty, name != ".", name != "..",
                      name == (name as NSString).lastPathComponent else {
                    throw LCPluginError("扩展缺少有效的 CFBundleExecutable：\(extensionBundle.lastPathComponent)")
                }
                result.insert(try contained(name, in: extensionBundle).resolvingSymlinksInPath())
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    static func expandLoadPath(_ path: String, executableDirectory: URL, loaderDirectory: URL) -> URL? {
        for (token, directory) in [("@loader_path", loaderDirectory), ("@executable_path", executableDirectory)] {
            if path == token { return directory.resolvingSymlinksInPath() }
            if path.hasPrefix(token + "/") {
                return directory.appendingPathComponent(String(path.dropFirst(token.count + 1))).standardizedFileURL.resolvingSymlinksInPath()
            }
        }
        if path.hasPrefix("/") { return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath() }
        return nil
    }

    static func loadPaths(for images: [String], in bundle: URL, executable: URL, macho: LCPluginMachO, style: LoadPath) throws -> [String] {
        let directory = executable.deletingLastPathComponent()
        let search = style == .rpath || style == .automatic ? try macho.sliceSearchPaths : []
        let fm = FileManager.default
        return try images.map { image in
            let target = try contained(image, in: bundle).resolvingSymlinksInPath()
            let relative = relativePath(from: directory, to: target)
            let loaderPath = "@loader_path/" + relative
            if style == .loader { return loaderPath }
            if style == .executable { return "@executable_path/" + relative }

            // Use a short path only when all slices resolve it to this image.
            let directories = search.map { $0.map { expandLoadPath($0, executableDirectory: directory, loaderDirectory: directory) } }
            let suffixes = Set(directories.first?.compactMap { root -> String? in
                guard let root, target.path.hasPrefix(root.path + "/") else { return nil }
                return String(target.path.dropFirst(root.path.count + 1))
            } ?? []).sorted { ($0.utf8.count, $0) < ($1.utf8.count, $1) }
            if let suffix = suffixes.first(where: { suffix in
                directories.allSatisfy { roots in
                    for root in roots {
                        guard let root else { return false }
                        let candidate = root.appendingPathComponent(suffix).standardizedFileURL.resolvingSymlinksInPath()
                        if fm.fileExists(atPath: candidate.path) { return candidate.path == target.path }
                    }
                    return false
                }
            }) {
                let rpath = "@rpath/" + suffix
                if style == .rpath || rpath.utf8.count < loaderPath.utf8.count { return rpath }
            }
            if style == .automatic { return loaderPath }
            throw LCPluginError("现有 rpath 无法解析到插件：\(image)。请选择其他加载路径。")
        }
    }

    static func pluginItems(in root: URL, recursive: Bool) throws -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }
        var result: [URL] = []
        for item in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey]).sorted(by: { $0.path < $1.path }) {
            let name = item.lastPathComponent
            if name.hasPrefix(".") || name == "__MACOSX" || name.hasSuffix(".disabled") || name == LCPluginMachO.tweakLoaderName { continue }
            let values = try item.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            guard values.isSymbolicLink != true else { continue }
            if ["dylib", "framework", "bundle"].contains(item.pathExtension.lowercased()) {
                result.append(item)
            } else if recursive, values.isDirectory == true {
                result += try pluginItems(in: item, recursive: true)
            }
        }
        return result
    }

    private static func regularFiles(in root: URL) throws -> [URL] {
        let values = try root.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
        guard values.isSymbolicLink != true else { throw LCPluginError("插件包内含符号链接：\(root.lastPathComponent)") }
        if values.isRegularFile == true { return [root] }
        guard values.isDirectory == true else { throw LCPluginError("不支持的插件文件：\(root.lastPathComponent)") }
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .sorted(by: { $0.path < $1.path }).flatMap { try regularFiles(in: $0) }
    }

    private static func contained(_ relative: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(relative).standardizedFileURL
        guard !relative.hasPrefix("/"), url.path.hasPrefix(root.standardizedFileURL.path + "/"),
              url.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path + "/") else {
            throw LCPluginError("插件路径越界：\(relative)")
        }
        return url
    }

    static func binaryURL(_ url: URL) throws -> URL {
        guard url.pathExtension.lowercased() == "framework" else { return url }
        let data = try Data(contentsOf: url.appendingPathComponent("Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        guard let name = info?["CFBundleExecutable"] as? String, !name.isEmpty,
              name == (name as NSString).lastPathComponent, name != ".", name != ".." else {
            throw LCPluginError("Framework 缺少有效的 CFBundleExecutable：\(url.lastPathComponent)")
        }
        return try contained(name, in: url)
    }

    private static func relativePath(from: URL, to: URL) -> String {
        let a = from.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let b = to.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        var common = 0
        while common < min(a.count, b.count), a[common] == b[common] { common += 1 }
        return (Array(repeating: "..", count: a.count - common) + b.dropFirst(common)).joined(separator: "/")
    }
}
