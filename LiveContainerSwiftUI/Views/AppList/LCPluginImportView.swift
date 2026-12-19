import SwiftUI

final class LCPluginImportRequest: Identifiable {
    let id = UUID()
    let files: [URL]
    private let temporary: URL

    init(files: [URL], resolveShareBookmark: Bool) throws {
        let fm = FileManager.default
        temporary = fm.temporaryDirectory.appendingPathComponent("LCPluginShare-\(id.uuidString)")
        try fm.createDirectory(at: temporary, withIntermediateDirectories: true)
        do {
            var copies: [URL] = []
            for (index, file) in files.enumerated() {
                var url = file
                guard url.isFileURL, LCAppPlugins.extensions.contains(url.pathExtension.lowercased()) else {
                    throw LCPluginError("请选择 dylib、framework、bundle、deb 或 zip 插件文件。")
                }
                if resolveShareBookmark, !fm.isReadableFile(atPath: url.path),
                   let bookmark = LCUtils.appGroupUserDefault.data(forKey: "LCLaunchExtensionFileBookmark") {
                    var stale = false
                    let resolved = try URL(resolvingBookmarkData: bookmark, options: .init(rawValue: 1 << 10),
                                           relativeTo: nil, bookmarkDataIsStale: &stale)
                    guard resolved.lastPathComponent == url.lastPathComponent else { throw LCPluginError("分享文件书签不匹配，请重新分享。") }
                    url = resolved
                }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let folder = temporary.appendingPathComponent(String(index), isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: false)
                let copy = folder.appendingPathComponent(url.lastPathComponent)
                try fm.copyItem(at: url, to: copy)
                copies.append(copy)
                let inbox = LCPath.lcGroupDocPath.appendingPathComponent("PluginInbox").resolvingSymlinksInPath()
                let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
                if parent.deletingLastPathComponent() == inbox, UUID(uuidString: parent.lastPathComponent) != nil {
                    try? fm.removeItem(at: parent)
                }
            }
            self.files = copies
        } catch {
            try? fm.removeItem(at: temporary)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: temporary) }
}

struct LCPluginImportView: View {
    let request: LCPluginImportRequest
    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss
    @State private var importedTarget: LCAppModel?
    @State private var options = LCPluginPreparation.Options()
    @AppStorage("LCPluginLastTarget", store: LCUtils.appGroupUserDefault) private var lastTarget = ""
    @AppStorage("LCIconStyle", store: LCUtils.appGroupUserDefault) private var iconStyle = 0
    @Environment(\.colorScheme) private var colorScheme

    private var apps: [LCAppModel] {
        let installed = (sharedModel.apps + sharedModel.hiddenApps)
            .filter { !($0.appInfo is BuiltInSideStoreAppInfo) }
        return installed.filter { $0.appInfo.relativeBundlePath == lastTarget }
            + installed.filter { $0.appInfo.relativeBundlePath != lastTarget }
    }

    var body: some View {
        NavigationView {
            List {
                LCPluginImportOptionsView(options: $options)
                Section {
                    ForEach(apps, id: \.self) { app in
                        NavigationLink {
                            LCPluginImportTargetView(request: request, app: app, options: options) {
                                lastTarget = app.appInfo.relativeBundlePath ?? ""
                                importedTarget = app
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(uiImage: app.appInfo.iconIsDarkIcon(iconStyle == 1 || (iconStyle == 2 && colorScheme == .dark)) ?? UIImage())
                                    .resizable().scaledToFit().frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                Text(app.appInfo.displayName() ?? "App").foregroundColor(.primary)
                                Spacer()
                                if app.appInfo.relativeBundlePath == lastTarget {
                                    Text("上次选择").font(.caption).foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                } header: { Text("选择导入到哪个应用") }
                if let importedTarget {
                    NavigationLink("查看插件列表") { LCAppPluginsView(model: importedTarget) }
                }
            }
            .navigationTitle("导入插件")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("lc.common.close".loc) { dismiss() } } }
        }
        .navigationViewStyle(.stack)
    }
}

struct LCPluginImportTargetView: View {
    let request: LCPluginImportRequest
    @ObservedObject var app: LCAppModel
    let options: LCPluginPreparation.Options
    var onImport: () -> Void = {}

    @EnvironmentObject private var sharedModel: SharedModel
    @Environment(\.dismiss) private var dismiss
    @State private var paths: [String]?
    @State private var selection: Set<String> = []
    @State private var importing = false
    @State private var imported = false
    @State private var message: String?

    var body: some View {
        List {
            if let paths {
                Section {
                    ForEach(request.files, id: \.self) { file in
                        Text(file.lastPathComponent)
                    }
                    Button {
                        performImport(.add)
                    } label: {
                        Label("添加为新插件", systemImage: "plus")
                    }
                } header: {
                    Text("待导入")
                } footer: {
                    Text("保留已安装的插件。如果新文件与已有文件冲突，会停止导入。")
                }
                Section {
                    if paths.isEmpty {
                        Text("此应用没有可替换的插件").foregroundStyle(.secondary)
                    }
                    ForEach(paths, id: \.self) { path in
                        Toggle(isOn: Binding(
                            get: { selection.contains(path) },
                            set: { if $0 { selection.insert(path) } else { selection.remove(path) } }
                        )) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text((path as NSString).lastPathComponent)
                                Text(path).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !paths.isEmpty {
                        Button {
                            performImport(.replace(selection))
                        } label: {
                            Label("替换所选插件", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(selection.isEmpty)
                    }
                } header: {
                    Text("已安装的插件")
                } footer: {
                    if !paths.isEmpty {
                        Text("勾选要替换的旧库或资源。只替换所选项目，不比较版本号。")
                    }
                }
            } else {
                ProgressView("正在读取已安装的插件…")
            }
        }
        .navigationTitle(app.preferredDisplayName)
        .navigationBarTitleDisplayMode(.inline)
        .disabled(importing || imported || app.isAppRunning || app.isSigningInProgress)
        .navigationBarBackButtonHidden(importing)
        .interactiveDismissDisabled(importing)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if importing {
                LCPluginUpdateProgressView(model: app, pendingAction: "正在准备插件…")
            }
        }
        .task { await loadPlugins() }
        .alert("插件导入", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("lc.common.ok".loc) {
                message = nil
                if imported || paths == nil { dismiss() }
            }
        } message: {
            Text(message ?? "")
        }
    }

    @MainActor private func loadPlugins() async {
        guard paths == nil else { return }
        do {
            let authenticationEnabled = LCUtils.appGroupUserDefault.object(forKey: "LCRequireAuthenticationToShowHiddenApps") as? Bool ?? true
            if authenticationEnabled && app.appInfo.isLocked && !sharedModel.isHiddenAppUnlocked {
                guard try await LCUtils.authenticateUser() else { dismiss(); return }
            }
            let snapshot = LCAppPlugins.AppSnapshot(app.appInfo)
            paths = try await Task.detached(priority: .userInitiated) {
                try LCPluginPreparation.replacementPaths(for: snapshot)
            }.value
        } catch { message = error.localizedDescription }
    }

    private func performImport(_ action: LCPluginPreparation.ImportAction) {
        guard !importing, !imported else { return }
        importing = true
        Task { @MainActor in
            defer { importing = false }
            do {
                try await app.updatePlugins(importing: request.files, options: options, importAction: action)
                imported = true
                onImport()
                switch action {
                case .add: message = "已添加到 \(app.preferredDisplayName)。"
                case .replace: message = "已替换 \(app.preferredDisplayName) 中所选的插件。"
                }
            } catch { message = error.localizedDescription }
        }
    }
}
