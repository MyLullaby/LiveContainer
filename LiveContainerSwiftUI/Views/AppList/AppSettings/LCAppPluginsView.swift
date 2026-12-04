import SwiftUI
import UniformTypeIdentifiers

struct LCAppPluginsView: View {
    @ObservedObject var model: LCAppModel
    @State private var choosingFiles = false
    @State private var importRequest: LCPluginImportRequest?
    @State private var pendingAction: String?
    @State private var message: String?
    @State private var inspection: LCAppPlugins.Inspection?
    @State private var removal: [String] = []
    @State private var confirmingRemoval = false
    @State private var launchDiagnostic: [String: Any] = [:]
    @State private var classifications: [String: Bool] = [:]
    @State private var classificationChanged = false
    @State private var importOptions = LCPluginPreparation.Options()

    private var busy: Bool { pendingAction != nil }

    var body: some View {
        List {
            if let stage = launchDiagnostic["stage"] as? String {
                Section {
                    Text(launchStageDescription(stage))
                    if let date = launchDiagnostic["date"] as? Date { Text(date, style: .date); Text(date, style: .time) }
                    if let error = launchDiagnostic["error"] as? String {
                        Text(error).font(.footnote).foregroundColor(.red).textSelection(.enabled)
                    }
                } header: { Text("上次启动记录") } footer: {
                    Text("记录最后到达的启动阶段，用于缩小黑屏范围；不能仅凭这一项确定是哪个插件出错。进入主程序也不代表界面已正常显示。")
                }
            }
            if let inspection {
                Section {
                    Text("第三方插件：\(inspection.images.filter { $0.isPlugin && $0.exists }.count) 个")
                    ForEach(inspection.images.filter { $0.isPlugin && $0.exists }) { image in
                        libraryRow(image)
                    }
                    DisclosureGroup("其他库（\(inspection.images.filter { !$0.isPlugin && $0.exists }.count)）") {
                        ForEach(inspection.images.filter { !$0.isPlugin && $0.exists }) { image in
                            libraryRow(image)
                        }
                    }
                } header: { Text("插件管理") } footer: {
                    Text("包含 LC 导入和根据注入特征识别的插件，未识别的默认归入应用原有库。可在“其他库”中手动纳入管理；长按插件可标记为应用原有库。调整后点击“确认并隐藏插件”，下次启动生效；分类不会改变加载方式。")
                }
            }
            Section {
                LCPluginImportOptionsView(options: $importOptions)
                Button(classificationChanged ? "确认并隐藏插件（有未保存修改）" : "确认并隐藏插件", systemImage: "checkmark.shield") { confirmVisibility() }
                    .disabled(inspection == nil)
                Button("导入插件", systemImage: "square.and.arrow.down") { choosingFiles = true }
                Button("刷新列表", systemImage: "arrow.clockwise") { refreshList() }
                Button("移除全部插件", role: .destructive) {
                    do {
                        let bundle = URL(fileURLWithPath: model.appInfo.bundlePath())
                        let resources = try LCPluginPreparation.manifest(in: bundle)?.injectedFiles ?? []
                        removal = Array(Set(resources + (inspection?.images.filter { $0.isPlugin && $0.exists }.map { LCAppPlugins.pluginPath(for: $0.id) } ?? []))).sorted()
                        if removal.isEmpty { message = "没有可移除的插件。" }
                        else { confirmingRemoval = true }
                    } catch { message = error.localizedDescription }
                }
            } footer: {
                Text("支持 dylib、framework、bundle、deb 和 zip。选取文件后可以添加新插件，或选择要替换的旧插件。")
            }
        }
        .disabled(busy || model.isAppRunning || model.isSigningInProgress)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let pendingAction {
                LCPluginUpdateProgressView(model: model, pendingAction: pendingAction)
            }
        }
        .navigationTitle("应用插件")
        .onAppear {
            let bundle = URL(fileURLWithPath: model.appInfo.bundlePath())
            if let saved = try? LCPluginPreparation.manifest(in: bundle)?.options { importOptions = saved }
            refreshList()
        }
        .betterFileImporter(isPresented: $choosingFiles, types: UTType.lcPluginFileTypes, multiple: true) { urls in
            do { importRequest = try LCPluginImportRequest(files: urls, resolveShareBookmark: false) }
            catch { message = error.localizedDescription }
        } onDismiss: { choosingFiles = false }
        .sheet(item: $importRequest, onDismiss: { refreshList() }) { request in
            NavigationView {
                LCPluginImportTargetView(request: request, app: model, options: importOptions)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("lc.common.close".loc) { importRequest = nil }
                                .disabled(model.isAppRunning || model.isSigningInProgress)
                        }
                    }
            }
            .navigationViewStyle(.stack)
        }
        .alert("插件处理", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("lc.common.ok".loc) { message = nil }
        } message: { Text(message ?? "") }
        .confirmationDialog("确认从 App 中移除所选库或资源？", isPresented: $confirmingRemoval, titleVisibility: .visible) {
            Button("移除并修改 App", role: .destructive) {
                update(removing: removal)
            }
        } message: { Text("\(removal.joined(separator: "\n"))\n移除应用自带依赖可能导致应用无法启动。") }
    }

    private func libraryRow(_ image: LCAppPlugins.Image) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(image.id).font(.footnote).textSelection(.enabled)
                Spacer()
                if image.isPlugin {
                    Button(role: .destructive) {
                    removal = [LCAppPlugins.pluginPath(for: image.id)]
                        confirmingRemoval = true
                    } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless).accessibilityLabel("移除 \(image.id)")
                } else {
                    Button("纳入插件管理") { classify(image, asPlugin: true) }
                        .font(.caption).buttonStyle(.borderless)
                }
            }
            Text("\(image.managed ? "LC 导入" : image.isPlugin ? "IPA 内第三方插件" : "应用原有库") · \(image.linked ? "在静态加载链中" : "文件存在")")
                .font(.caption).foregroundColor(.secondary)
        }
        .contextMenu {
            if image.isPlugin && !image.managed {
                Button("标记为应用原有库") { classify(image, asPlugin: false) }
            }
        }
    }

    private func classify(_ image: LCAppPlugins.Image, asPlugin: Bool) {
        classifications[image.id] = asPlugin
        classificationChanged = true
        refreshList()
    }

    private func confirmVisibility() {
        guard !busy, !model.isAppRunning, !model.isSigningInProgress else { return }
        for container in model.appInfo.containers {
            if LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil {
                message = "请先退出正在运行的应用，再确认隐藏插件。"
                return
            }
        }
        pendingAction = "正在保存插件隐藏设置…"
        model.isAppRunning = true
        let app = LCAppPlugins.AppSnapshot(model.appInfo)
        let draft = classifications
        Task { @MainActor in
            defer { pendingAction = nil; model.isAppRunning = false }
            do {
                let count = try await Task.detached(priority: .userInitiated) {
                    try LCAppPlugins.confirmVisibility(app: app, classifications: draft)
                }.value
                model.uiHideLiveContainer = true
                classificationChanged = false
                pendingAction = "正在更新插件列表…"
                await reload()
                if message == nil {
                    message = "已确认隐藏 \(count) 个插件库，下次启动应用生效。插件仍会正常加载。"
                }
            } catch { message = error.localizedDescription }
        }
    }

    private func refreshList() {
        guard !busy else { return }
        pendingAction = "正在扫描插件…"
        Task { @MainActor in
            defer { pendingAction = nil }
            await reload()
        }
    }

    @MainActor private func reload() async {
        let app = LCAppPlugins.AppSnapshot(model.appInfo)
        let draft = classificationChanged ? classifications : nil
        launchDiagnostic = NSDictionary(contentsOfFile: app.bundle.appendingPathComponent("LCPluginLaunch.plist").path) as? [String: Any] ?? [:]
        do {
            let (saved, result) = try await Task.detached(priority: .userInitiated) {
                let saved = try draft ?? LCAppPlugins.savedClassifications(app: app)
                return (saved, try LCAppPlugins.inspect(app: app, classifications: saved))
            }.value
            classifications = saved
            inspection = result
        } catch {
            inspection = nil
            message = error.localizedDescription
        }
    }

    private func launchStageDescription(_ stage: String) -> String {
        switch stage {
        case "loadingImages": return "停在加载主程序、依赖库或执行初始化代码期间。"
        case "loadFailed": return "动态加载失败，错误如下。"
        case "imagesLoaded": return "动态库加载已返回，停在后续启动准备阶段。"
        case "bundleFailed": return "应用 Bundle 加载失败。"
        case "entryPointMissing": return "未找到应用主程序入口。"
        case "enteringMain": return "已准备进入 Guest 主程序。"
        case "mainReturned": return "Guest 主程序已返回。"
        default: return stage
        }
    }

    private func update(removing paths: [String]) {
        guard !busy else { return }
        pendingAction = "正在准备插件…"
        Task { @MainActor in
            defer { pendingAction = nil }
            do {
                try await model.updatePlugins(removing: paths)
                pendingAction = "正在更新插件列表…"
                await reload()
            } catch { message = "\(error.localizedDescription)\n原 App 未被替换，请调整文件后重新导入或移除。" }
        }
    }
}

struct LCPluginUpdateProgressView: View {
    @ObservedObject var model: LCAppModel
    let pendingAction: String

    private var title: String {
        switch model.pluginUpdatePhase {
        case .preparing: return "正在准备插件…"
        case .signing: return "正在重新签名 App…"
        case .applying: return "正在应用插件更改…"
        case nil: return pendingAction
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.pluginUpdatePhase == .signing && model.isSigningInProgress {
                ProgressView(value: model.signProgress) { Text(title) }
            } else {
                ProgressView { Text(title) }
            }
        }
        .progressViewStyle(.linear)
        .font(.footnote)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(.regularMaterial)
    }
}

struct LCPluginImportOptionsView: View {
    @Binding var options: LCPluginPreparation.Options

    var body: some View {
        DisclosureGroup("导入选项") {
            Picker("dylib 安装位置", selection: $options.installAtRoot) {
                Text("Frameworks").tag(false)
                Text("App 根目录").tag(true)
            }
            Picker("加载路径", selection: $options.loadPath) {
                Text("自动（推荐）").tag(LCPluginPreparation.LoadPath.automatic)
                Text("@executable_path").tag(LCPluginPreparation.LoadPath.executable)
                Text("@loader_path").tag(LCPluginPreparation.LoadPath.loader)
                Text("@rpath").tag(LCPluginPreparation.LoadPath.rpath)
            }
            Toggle("弱加载", isOn: $options.weak)
            Toggle("同时注入 App 扩展", isOn: $options.includeExtensions)
            Toggle("使用 LC 内置 ElleKit 替换 Substrate", isOn: $options.replaceSubstrateWithElleKit)
        }
    }
}
