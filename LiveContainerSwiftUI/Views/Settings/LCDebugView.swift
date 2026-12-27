import SwiftUI
import UIKit

enum LCLogFilter: String, CaseIterable, Identifiable {
    case all
    case issues
    case cloudKit
    case keychain
    case iCloud
    case launch

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .issues: return "异常 & 崩溃"
        case .cloudKit: return "CloudKit"
        case .keychain: return "Keychain"
        case .iCloud: return "iCloud"
        case .launch: return "启动 & 路由"
        }
    }

    func matches(_ line: String) -> Bool {
        switch self {
        case .all:
            return true
        case .issues:
            let lower = line.lowercased()
            return line.contains("[Crash]") ||
                line.contains("[CloudKit]") ||
                line.contains("[LCKeychain]") ||
                lower.contains("failed") ||
                (lower.contains("error=") && !lower.contains("error=none")) ||
                lower.contains("reject") ||
                (lower.contains("denied") && !lower.contains("denied=0")) ||
                lower.contains("invalid") ||
                lower.contains("unavailable") ||
                lower.contains("mismatch")
        case .cloudKit:
            return line.contains("[CloudKit]")
        case .keychain:
            return line.contains("[LCKeychain]") || line.contains("[Keychain]") || line.contains("[KeychainShadow]")
        case .iCloud:
            return line.contains("[iCloud]")
        case .launch:
            return line.contains("[Launch]") ||
                line.contains("[Signing]") ||
                line.contains("[GuestURL]") ||
                line.contains("[ReturnToLibrary]") ||
                line.contains("[Dyld]") ||
                line.contains("[Crash]")
        }
    }
}

struct LCDebugView: View {
    private nonisolated static let previewMaxBytes: UInt = 512 * 1024

    @State private var filter: LCLogFilter
    @State private var rawLogs = ""
    @State private var logSize: UInt64 = 0
    @State private var syncTarget: String? = nil
    @State private var lastSyncDate: Date? = nil
    @State private var lastSyncError: String? = nil
    @State private var error = ""
    @State private var loading = false
    @State private var syncing = false
    @State private var showingShare = false
    @State private var reloadID = UUID()
    @Environment(\.scenePhase) private var scenePhase

    init(initialFilter: LCLogFilter = .all) {
        _filter = State(initialValue: initialFilter)
    }

    private var displayedLogs: String {
        guard !rawLogs.isEmpty else { return "" }
        if filter == .all { return rawLogs }
        let lines = rawLogs.components(separatedBy: .newlines).filter { !$0.isEmpty && filter.matches($0) }
        return lines.joined(separator: "\n")
    }

    private var formattedSize: String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        let current = formatter.string(fromByteCount: Int64(logSize))
        let maxText = formatter.string(fromByteCount: Int64(LCDebugLog.maxLogFileSize()))
        return "\(current) / \(maxText)"
    }

    private var formattedSyncDate: String? {
        guard let date = lastSyncDate else { return nil }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("本地容量：\(formattedSize)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if syncing {
                        ProgressView()
                            .scaleEffect(0.75)
                    }
                }
                if let target = syncTarget {
                    Text("iCloud 同步：\(target)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let err = lastSyncError, !err.isEmpty {
                        Text("最近同步失败：\(err)")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    } else if let dateText = formattedSyncDate {
                        Text("最近同步：\(dateText)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("未绑定外部 iCloud 文件夹（可在「设置 → 模拟 iCloud 文件存储」中选择后自动同步）。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Text("日志默认常驻记录，超过 50 MB 自动清理最早记录。\(logSize > UInt64(Self.previewMaxBytes) ? "当前仅预览最新 512 KB，完整文件可通过分享或 iCloud 查看。" : "")")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Picker("筛选", selection: $filter) {
                    ForEach(LCLogFilter.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.menu)
            }
            .padding(.horizontal)
            .padding(.top, 8)

            Divider()

            ScrollView {
                Text(displayedLogs.isEmpty ? "暂无日志记录。" : displayedLogs)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding()
            }
        }
        .navigationTitle("诊断日志")
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button("同步") { syncNow() }
                    .disabled(syncTarget == nil || syncing)
                Button("刷新") { reload() }
                    .disabled(loading)
                Button("复制") { UIPasteboard.general.string = displayedLogs }
                    .disabled(loading || displayedLogs.isEmpty)
                Button("分享") { showingShare = true }
                    .disabled(loading || (logSize == 0 && displayedLogs.isEmpty))
                Button("清空", role: .destructive) {
                    if LCDebugLog.clearLogs() {
                        reload()
                    } else {
                        error = "无法清空诊断日志。"
                    }
                }
            }
        }
        .sheet(isPresented: $showingShare) {
            if let url = LCDebugLog.logFileURL(), FileManager.default.fileExists(atPath: url.path) {
                ActivityViewController(activityItems: [url], applicationActivities: nil)
            } else {
                ActivityViewController(activityItems: [displayedLogs], applicationActivities: nil)
            }
        }
        .alert("诊断日志", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
            Button("好", role: .cancel) { error = "" }
        } message: { Text(error) }
        .onAppear {
            LCDebugLog.refreshICloudSyncFromHostDefaults()
            reload()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active {
                LCDebugLog.refreshICloudSyncFromHostDefaults()
                reload()
            }
        }
    }

    private func reload() {
        let id = UUID()
        reloadID = id
        loading = true
        Task {
            let snapshot = await Task.detached { () -> (String, UInt64, String?, Date?, String?) in
                let text = LCDebugLog.readLogs(withMaxBytes: Self.previewMaxBytes)
                let size = LCDebugLog.logFileSize()
                let target = LCDebugLog.iCloudSyncTargetDescription()
                let date = LCDebugLog.lastICloudSyncDate()
                let err = LCDebugLog.lastICloudSyncError()
                return (text, size, target, date, err)
            }.value
            guard reloadID == id else { return }
            rawLogs = snapshot.0
            logSize = snapshot.1
            syncTarget = snapshot.2
            lastSyncDate = snapshot.3
            lastSyncError = snapshot.4
            loading = false
        }
    }

    private func syncNow() {
        syncing = true
        Task {
            let syncError = await Task.detached { () -> String? in
                LCDebugLog.refreshICloudSyncFromHostDefaults()
                do {
                    try LCDebugLog.syncToICloudNow()
                    return nil
                } catch {
                    return error.localizedDescription
                }
            }.value
            syncing = false
            if let syncError {
                error = syncError
            }
            reload()
        }
    }
}
