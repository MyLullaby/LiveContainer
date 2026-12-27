import SwiftUI
import UIKit

struct LCCloudKitLogView: View {
    @State private var logs = ""
    @State private var clearFailed = false
    @State private var showingShare = false
    @State private var reloadID = UUID()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading) {
            Text("Guest App 调用暂不支持的 CloudKit API 时会自动记录在此（无需开启 Debug 模式），便于判断哪些应用需要后续针对性适配。同一进程内相同调用会自动去重。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding([.horizontal, .top])
            ScrollView {
                Text(logs.isEmpty ? "暂无 CloudKit 调用记录。" : logs)
                    .font(.system(.footnote, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding()
            }
        }
        .navigationTitle("CloudKit 调用日志")
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button("刷新") { reload() }
                Button {
                    UIPasteboard.general.string = logs
                } label: {
                    Label("复制全部日志", systemImage: "doc.on.doc")
                        .labelStyle(.iconOnly)
                }
                .disabled(logs.isEmpty)
                Button("分享") { showingShare = true }.disabled(logs.isEmpty)
                Button("清空", role: .destructive) {
                    clearFailed = !LCDebugLog.clearCloudKitLogs()
                    reload()
                }
            }
        }
        .sheet(isPresented: $showingShare) {
            ActivityViewController(activityItems: [logs], applicationActivities: nil)
        }
        .alert("无法清空日志", isPresented: $clearFailed) { Button("好", role: .cancel) {} }
        .onAppear { reload() }
        .onChange(of: scenePhase) { phase in if phase == .active { reload() } }
    }

    private func reload() {
        let id = UUID()
        reloadID = id
        Task {
            let contents = await Task.detached { LCDebugLog.readCloudKitLogs() }.value
            if reloadID == id { logs = contents }
        }
    }
}
