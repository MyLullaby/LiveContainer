import Foundation
import SwiftUI

struct LCStorageManagementView: View {
    private struct ScanRequest: Equatable {
        let unlocked: Bool
        let apps: [LCAppModel]
        let hiddenApps: [LCAppModel]

        init(_ model: SharedModel) {
            unlocked = model.isHiddenAppUnlocked
            apps = model.apps
            hiddenApps = unlocked ? model.hiddenApps : []
        }
    }

    @EnvironmentObject private var sharedModel: SharedModel
    @StateObject private var model = LCStorageManagementModel()
    @State private var completedRequest: ScanRequest?

    var body: some View {
        let request = ScanRequest(sharedModel)
        // Never show results for the previous visibility state while a new task is starting.
        let current = completedRequest == request
        let breakdown = current ? model.breakdown : nil
        Form {
            LCStorageSummarySection(
                breakdown: breakdown,
                isCalculating: !current || model.isCalculating,
                errorInfo: current ? model.errorInfo : nil
            )
            LCInstalledAppsSection(breakdown: breakdown)
        }
        .navigationTitle("lc.settings.storageManagement".loc)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: request) {
            guard !Task.isCancelled, completedRequest != request || model.errorInfo != nil else { return }
            completedRequest = nil
            await model.refresh(apps: request.apps, hiddenApps: request.hiddenApps)
            if !Task.isCancelled { completedRequest = request }
        }
    }
}
