//
//  LCAppSortManager.swift
//  LiveContainer
//
//  Created by boa-z on 2025/6/22.
//

import Foundation
import SwiftUI
import Combine

enum AppSortType: String, CaseIterable {
    case defaultOrder = "default"
    case alphabetical = "alphabetical"
    case reverseAlphabetical = "reverse_alphabetical"
    case lastLaunched = "last_launched"
    case installationDate = "installationDate"
    case custom = "custom"
    
    var displayName: String {
        switch self {
        case .defaultOrder:
            return "lc.common.default".loc
        case .alphabetical:
            return "lc.appList.sort.alphabetical".loc
        case .reverseAlphabetical:
            return "lc.appList.sort.reverseAlphabetical".loc
        case .lastLaunched:
            return "lc.appList.sort.lastLaunched".loc
        case .installationDate:
            return "lc.appList.sort.installationDate".loc
        case .custom:
            return "lc.appList.sort.custom".loc
        }
    }
    
    var systemImage: String {
        switch self {
        case .defaultOrder:
            return "ellipsis"
        case .alphabetical:
            return "chevron.down"
        case .reverseAlphabetical:
            return "chevron.up"
        case .lastLaunched:
            return "clock"
        case .installationDate:
            if #available(iOS 18.0, *) {
                return "square.and.arrow.down.badge.clock"
            } else {
                return "square.and.arrow.down"
            }
        case .custom:
            return "list.bullet"
        }
    }
}

/// Manages the state and logic for sorting the list of applications.
class LCAppSortManager: ObservableObject {
    static let maxDockApps = 64

    // Non-@Published so SwiftUI body can sync the measured capacity without re-entrancy.
    private(set) var currentDockCapacity: Int = 4

    func updateDockCapacity(_ capacity: Int) {
        currentDockCapacity = max(1, min(Self.maxDockApps, capacity))
    }

    static func dockCapacity(availableWidth: CGFloat, iconSize: CGFloat, regular: Bool) -> Int {
        let spacing: CGFloat = regular ? 28 : 16
        let cellWidth = iconSize + (regular ? 18 : 12)
        return max(1, min(maxDockApps, Int((availableWidth + spacing) / (cellWidth + spacing))))
    }
    
    static var shared: LCAppSortManager = LCAppSortManager()
    
    @AppStorage("LCAppSortType", store: LCUtils.appGroupUserDefault) var appSortType: AppSortType = .defaultOrder {
        didSet {
            self.sortedApps = self.getSortedApps(DataManager.shared.model.apps, sortType: self.appSortType, customSortOrder: self.customSortOrder)
            if DataManager.shared.model.isHiddenAppUnlocked {
                self.sortedHiddenApps = self.getSortedApps(DataManager.shared.model.hiddenApps, sortType: self.appSortType, customSortOrder: self.customSortOrder)
            }
        }
    }

    @Published var customSortOrder: [String] {
        didSet {
            if !isSyncingFromDefaults {
                LCUtils.appGroupUserDefault.set(customSortOrder, forKey: "LCCustomSortOrder")
            }
        }
    }
    
    @Published var dockAppIds: [String] {
        didSet {
            if !isSyncingFromDefaults {
                LCUtils.appGroupUserDefault.set(dockAppIds, forKey: "LCSpringBoardDockApps")
            }
        }
    }
    
    @Published var springBoardPages: [[String]] {
        didSet {
            if !isSyncingFromDefaults {
                LCUtils.appGroupUserDefault.set(springBoardPages, forKey: "LCSpringBoardPages")
            }
        }
    }
    
    @Published var sortedApps : [LCAppModel] = []
    @Published var sortedHiddenApps : [LCAppModel] = []
    
    private var isSyncingFromDefaults = false
    private var cancellables = Set<AnyCancellable>()
    // MARK: - Initialization
    
    init() {
        self.customSortOrder = LCUtils.appGroupUserDefault.array(forKey: "LCCustomSortOrder") as? [String] ?? []
        self.dockAppIds = LCUtils.appGroupUserDefault.array(forKey: "LCSpringBoardDockApps") as? [String] ?? []
        self.springBoardPages = LCUtils.appGroupUserDefault.array(forKey: "LCSpringBoardPages") as? [[String]] ?? []
        
        DataManager.shared.model.$apps
            .sink { [weak self] newValue in
                guard let self else { return }
                self.sortedApps = self.getSortedApps(newValue, sortType: self.appSortType, customSortOrder: self.customSortOrder)
            }
            .store(in: &cancellables)
        
        DataManager.shared.model.$hiddenApps
            .sink { [weak self] newValue in
                guard let self else { return }
                self.sortedHiddenApps = self.getSortedApps(newValue, sortType: self.appSortType, customSortOrder: self.customSortOrder)
            }
            .store(in: &cancellables)
        
        $customSortOrder
            .sink { [weak self] newValue in
                guard let self else { return }
                if self.appSortType == .custom {
                    self.sortedApps = self.getSortedApps(DataManager.shared.model.apps, sortType: self.appSortType, customSortOrder: newValue)
                    if DataManager.shared.model.isHiddenAppUnlocked {
                        self.sortedHiddenApps = self.getSortedApps(DataManager.shared.model.hiddenApps, sortType: self.appSortType, customSortOrder: newValue)
                    }
                }
            }
            .store(in: &cancellables)
        DataManager.shared.model.$isHiddenAppUnlocked
            .sink { [weak self] newValue in
                guard let self, newValue else { return }
                self.sortedHiddenApps = self.getSortedApps(DataManager.shared.model.hiddenApps, sortType: self.appSortType, customSortOrder: self.customSortOrder)
            }
            .store(in: &cancellables)
    }
    
    // MARK: - Internal Logic
    
    func reloadFromDefaults() {
        let savedCustomSortOrder = LCUtils.appGroupUserDefault.array(forKey: "LCCustomSortOrder") as? [String] ?? []
        let savedDockAppIds = LCUtils.appGroupUserDefault.array(forKey: "LCSpringBoardDockApps") as? [String] ?? []
        let savedSpringBoardPages = LCUtils.appGroupUserDefault.array(forKey: "LCSpringBoardPages") as? [[String]] ?? []
        isSyncingFromDefaults = true
        defer { isSyncingFromDefaults = false }
        if customSortOrder != savedCustomSortOrder {
            customSortOrder = savedCustomSortOrder
        }
        if dockAppIds != savedDockAppIds {
            dockAppIds = savedDockAppIds
        }
        if springBoardPages != savedSpringBoardPages {
            springBoardPages = savedSpringBoardPages
        }
    }
    
    func getUniqueIdentifier(for app: LCAppModel) -> String? {
        guard let bundleId = app.appInfo.bundleIdentifier(),
              let relativePath = app.appInfo.relativeBundlePath else {
            return nil
        }
        return "\(bundleId):\(relativePath)"
    }
    
    func matches(uniqueId: String, app: LCAppModel) -> Bool {
        guard let appUniqueId = getUniqueIdentifier(for: app) else {
            return false
        }
        return uniqueId == appUniqueId
    }
    
    func isInDock(_ app: LCAppModel) -> Bool {
        guard let uid = getUniqueIdentifier(for: app) else { return false }
        return dockAppIds.contains(uid)
    }
    
    @discardableResult
    func pinToDock(_ app: LCAppModel, at index: Int? = nil, maxCount: Int? = nil) -> Bool {
        guard let uid = getUniqueIdentifier(for: app) else { return false }
        return pinToDock(uniqueId: uid, at: index, maxCount: maxCount)
    }
    
    @discardableResult
    func pinToDock(uniqueId uid: String, at index: Int? = nil, maxCount: Int? = nil) -> Bool {
        var updated = dockAppIds
        if let existingIdx = updated.firstIndex(of: uid) {
            updated.remove(at: existingIdx)
        } else if updated.count >= (maxCount ?? currentDockCapacity) {
            return false
        }
        if let index, index >= 0, index <= updated.count {
            updated.insert(uid, at: index)
        } else {
            updated.append(uid)
        }
        // Remove from pages when pinned to dock
        var pages = springBoardPages
        for i in pages.indices {
            pages[i].removeAll { $0 == uid }
        }
        pages.removeAll { $0.isEmpty }
        springBoardPages = pages
        dockAppIds = updated
        return true
    }
    
    func unpinFromDock(_ app: LCAppModel, toPage pageIndex: Int? = nil) {
        guard let uid = getUniqueIdentifier(for: app) else { return }
        unpinFromDock(uniqueId: uid, toPage: pageIndex)
    }
    
    func unpinFromDock(uniqueId uid: String, toPage pageIndex: Int? = nil) {
        dockAppIds.removeAll { $0 == uid }
        var pages = springBoardPages
        for i in pages.indices {
            pages[i].removeAll { $0 == uid }
        }
        let target = pageIndex ?? max(0, pages.count - 1)
        while pages.count <= target {
            pages.append([])
        }
        pages[target].append(uid)
        springBoardPages = pages
    }
    
    /// Reconcile saved SpringBoard pages & dock with the currently installed visible apps.
    func reconciledSpringBoardLayout(for allApps: [LCAppModel], pageCapacity: Int, dockCapacity: Int = LCAppSortManager.maxDockApps) -> (pages: [[LCAppModel]], dock: [LCAppModel]) {
        var appById: [String: LCAppModel] = [:]
        var orderedIds: [String] = []
        for app in allApps {
            if let uid = getUniqueIdentifier(for: app) {
                appById[uid] = app
                orderedIds.append(uid)
            }
        }
        
        var seen = Set<String>()
        var dock: [LCAppModel] = []
        for uid in dockAppIds {
            if dock.count < dockCapacity, let app = appById[uid], seen.insert(uid).inserted {
                dock.append(app)
            }
        }
        
        var pages: [[LCAppModel]] = []
        for pageIds in springBoardPages {
            var pageApps: [LCAppModel] = []
            for uid in pageIds {
                if let app = appById[uid], seen.insert(uid).inserted {
                    pageApps.append(app)
                }
            }
            if !pageApps.isEmpty {
                pages.append(pageApps)
            }
        }
        
        let cap = max(1, pageCapacity)
        let unassigned = orderedIds.filter { !seen.contains($0) }.compactMap { appById[$0] }
        for app in unassigned {
            if let lastIdx = pages.indices.last, pages[lastIdx].count < cap {
                pages[lastIdx].append(app)
            } else {
                pages.append([app])
            }
        }
        return (pages, dock)
    }
    
    func syncSpringBoardPagesIfNeeded(for allApps: [LCAppModel], pageCapacity: Int) {
        let layout = reconciledSpringBoardLayout(for: allApps, pageCapacity: pageCapacity)
        let pageIds = layout.pages.map { $0.compactMap { getUniqueIdentifier(for: $0) } }
        let validDockIds = layout.dock.compactMap { getUniqueIdentifier(for: $0) }
        if pageIds != springBoardPages {
            springBoardPages = pageIds
        }
        if validDockIds != dockAppIds {
            dockAppIds = validDockIds
        }
    }
    
    func moveSpringBoardApp(sourceId: String, beforeTargetId targetId: String, onPage pageIndex: Int, allApps: [LCAppModel], pageCapacity: Int) {
        guard sourceId != targetId else { return }
        syncSpringBoardPagesIfNeeded(for: allApps, pageCapacity: pageCapacity)
        var pages = springBoardPages
        dockAppIds.removeAll { $0 == sourceId }
        for i in pages.indices {
            pages[i].removeAll { $0 == sourceId }
        }
        while pages.count <= pageIndex {
            pages.append([])
        }
        if let toIdx = pages[pageIndex].firstIndex(of: targetId) {
            pages[pageIndex].insert(sourceId, at: toIdx)
        } else {
            pages[pageIndex].append(sourceId)
        }
        pages.removeAll { $0.isEmpty }
        springBoardPages = pages
    }
    
    func moveSpringBoardAppToPage(sourceId: String, pageIndex: Int, allApps: [LCAppModel], pageCapacity: Int) {
        syncSpringBoardPagesIfNeeded(for: allApps, pageCapacity: pageCapacity)
        var pages = springBoardPages
        dockAppIds.removeAll { $0 == sourceId }
        for i in pages.indices {
            pages[i].removeAll { $0 == sourceId }
        }
        let targetIdx = max(0, pageIndex)
        while pages.count <= targetIdx {
            pages.append([])
        }
        pages[targetIdx].append(sourceId)
        pages.removeAll { $0.isEmpty }
        springBoardPages = pages
    }
    
    func moveDockApp(sourceId: String, beforeTargetId targetId: String) {
        guard sourceId != targetId else { return }
        var updated = dockAppIds
        guard let toIdx = updated.firstIndex(of: targetId) else { return }
        if let fromIdx = updated.firstIndex(of: sourceId) {
            updated.remove(at: fromIdx)
            let clamped = min(toIdx, updated.count)
            updated.insert(sourceId, at: clamped)
            dockAppIds = updated
        } else if updated.count < 4 {
            var pages = springBoardPages
            for i in pages.indices {
                pages[i].removeAll { $0 == sourceId }
            }
            pages.removeAll { $0.isEmpty }
            springBoardPages = pages
            updated.insert(sourceId, at: toIdx)
            dockAppIds = updated
        }
    }
    
    func getSortedApps(_ appList: [LCAppModel], sortType: AppSortType, customSortOrder: [String]) -> [LCAppModel] {
        switch sortType {
        case .defaultOrder:
            return appList
        case .alphabetical:
            return appList.sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedAscending }
            
        case .reverseAlphabetical:
            return appList.sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedDescending }
            
        case .lastLaunched:
            let appsWithLaunchDate = appList.compactMap { app -> (LCAppModel, Date)? in
                guard let launchDate = app.appInfo.lastLaunched else { return nil }
                return (app, launchDate)
            }
            .sorted { $0.1 > $1.1 } // Sort by date, newest first
            .map { $0.0 } // Extract just the app models

            let appsWithoutLaunchDate = appList.filter { app in
                return app.appInfo.lastLaunched == nil
            }
            
            return appsWithLaunchDate + appsWithoutLaunchDate
            
        case .installationDate:
            let appsWithinstallationDate = appList.compactMap { app -> (LCAppModel, Date)? in
                guard let installationDate = app.appInfo.installationDate else { return nil }
                return (app, installationDate)
            }
            .sorted { $0.1 > $1.1 } // Sort by date, newest first
            .map { $0.0 } // Extract just the app models

            let appsWithoutInstallationDate = appList.filter { app in
                return app.appInfo.installationDate == nil
            }
            
            return appsWithinstallationDate + appsWithoutInstallationDate
        case .custom:
            return sortByCustomOrder(appList, customSortOrder: customSortOrder)
        }
    }
    
    private func sortByCustomOrder(_ appList: [LCAppModel], customSortOrder: [String]) -> [LCAppModel] {
        if customSortOrder.isEmpty {
            return appList.sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedAscending }
        }
        
        var appDict: [String: LCAppModel] = [:]
        for app in appList {
            if let id = getUniqueIdentifier(for: app) {
                appDict[id] = app
            }
        }
        
        var sortedApps: [LCAppModel] = []
        var placedSet = Set<ObjectIdentifier>()
        
        for uniqueId in customSortOrder {
            if let app = appDict[uniqueId], placedSet.insert(ObjectIdentifier(app)).inserted {
                sortedApps.append(app)
            }
        }
        
        let remainingApps = appList
            .filter { !placedSet.contains(ObjectIdentifier($0)) }
            .sorted { $0.appInfo.displayName().localizedStandardCompare($1.appInfo.displayName()) == .orderedAscending }
        sortedApps.append(contentsOf: remainingApps)
        
        return sortedApps
    }
    
}
