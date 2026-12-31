//
//  LCSelectContainerView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/12/6.
//

import SwiftUI

protocol LCSelectContainerViewDelegate {
    func addContainers(containers: Set<String>)
}

struct LCSelectContainerView : View{
    @State private var multiSelection = Set<String>()
    @State private var unusedContainers : [LCContainer] = []
    @Binding var isPresent : Bool
    public var delegate : LCSelectContainerViewDelegate

    @EnvironmentObject private var sharedModel : SharedModel
    
    var body: some View {
        NavigationView {
            List(selection: $multiSelection) {
                ForEach(unusedContainers, id: \.folderName) { container in
                    VStack(alignment: .leading) {
                        Text(container.name)
                        Text("\(container.folderName) - \(container.appIdentifier ?? "lc.container.selectUnused.unknownApp".loc)")
                            .font(.footnote)
                            .foregroundStyle(.gray)
                    }
                }
                if unusedContainers.count == 0 {
                    Text("lc.container.selectUnused.noUnused".loc)
                }
            }
            .environment(\.editMode, .constant(.active))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        isPresent = false
                    } label: {
                        Text("lc.common.cancel".loc)
                    }
                }
                
                ToolbarItem(placement: .confirmationAction) {
                    if multiSelection.count > 0 {
                        Button {
                            isPresent = false
                            delegate.addContainers(containers: multiSelection)
                        } label: {
                            Text("lc.common.done".loc)
                        }
                    }
                }
                
            }
            .navigationTitle(Text("lc.container.selectUnused".loc))
            .navigationBarTitleDisplayMode(.inline)
        }
        .onAppear() {
            loadUnusedContainers()
        }
        
    }
    
    func loadUnusedContainers() {
        // load document folders
        var appDataFolderNames: [String] = []
        multiSelection.removeAll()
        unusedContainers = []
        do {
            let fm = FileManager.default
            try fm.createDirectory(at: LCPath.dataPath, withIntermediateDirectories: true)
            appDataFolderNames = try LCPath.directoryNames(in: LCPath.dataPath)
        } catch {
            
        }

        
        var used = Set<String>()
        for app in sharedModel.apps + sharedModel.hiddenApps {
            used.formUnion(app.uiContainers.map(\.folderName))
            if let folder = app.appInfo.dataUUID { used.insert(folder) }
        }
        let unusedFolders = appDataFolderNames.filter { !used.contains($0) }
        unusedContainers = unusedFolders.map { folder in
            let ans = LCContainer(folderName: folder, name: folder, isShared: false, spoofIdentifierForVendor: false)
            ans.loadName(migrateIDFV: false)
            return ans;
        }
        
    }
}
