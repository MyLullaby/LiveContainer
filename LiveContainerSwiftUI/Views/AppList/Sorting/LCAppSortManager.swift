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

    struct SpringBoardItem: Identifiable {
        let id: String
        let app: LCAppModel
    }

    struct SpringBoardLayout {
        let pages: [[SpringBoardItem]]
        let dock: [SpringBoardItem]
        let ids: Set<String>
    }

    // Only the current window size and model identities are reusable. This cache
    // is never persisted or used as the source of installed applications.
    private var cachedLayout: (apps: [LCAppModel], pageCapacity: Int, dockCapacity: Int, layout: SpringBoardLayout)?

    private var privateCopyKeys = Set<String>()
    private var occupiedDockSlots: Int?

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
            cachedLayout = nil
            occupiedDockSlots = nil
            if !isSyncingFromDefaults {
                LCUtils.appGroupUserDefault.set(dockAppIds, forKey: "LCSpringBoardDockApps")
            }
        }
    }
    
    @Published var springBoardPages: [[String]] {
        didSet {
            cachedLayout = nil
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
        
        let model = DataManager.shared.model
        model.$apps.combineLatest(model.$hiddenApps)
            .sink { [weak self] apps, hiddenApps in
                guard let self else { return }
                self.indexPrivateCopies(apps, hiddenApps, customOrder: self.customSortOrder)
                let visible = self.getSortedApps(apps, sortType: self.appSortType, customSortOrder: self.customSortOrder)
                let hidden = self.getSortedApps(hiddenApps, sortType: self.appSortType, customSortOrder: self.customSortOrder)
                if self.sortedApps != visible { self.sortedApps = visible }
                if self.sortedHiddenApps != hidden { self.sortedHiddenApps = hidden }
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
                guard let self else { return }
                self.cachedLayout = nil
                guard newValue else { return }
                self.sortedHiddenApps = self.getSortedApps(DataManager.shared.model.hiddenApps, sortType: self.appSortType, customSortOrder: self.customSortOrder)
            }
            .store(in: &cancellables)
    }
    
    // MARK: - Internal Logic
    
    func reloadFromDefaults() {
        let savedCustomSortOrder = LCUtils.appGroupUserDefault.array(forKey: "LCCustomSortOrder") as? [String] ?? []
        let savedDockAppIds = LCUtils.appGroupUserDefault.array(forKey: "LCSpringBoardDockApps") as? [String] ?? []
        let savedSpringBoardPages = LCUtils.appGroupUserDefault.array(forKey: "LCSpringBoardPages") as? [[String]] ?? []
        guard customSortOrder != savedCustomSortOrder || dockAppIds != savedDockAppIds ||
              springBoardPages != savedSpringBoardPages else { return }
        isSyncingFromDefaults = true
        defer { isSyncingFromDefaults = false }
        if dockAppIds != savedDockAppIds {
            dockAppIds = savedDockAppIds
        }
        if springBoardPages != savedSpringBoardPages {
            springBoardPages = savedSpringBoardPages
        }
        let model = DataManager.shared.model
        let previousKeys = privateCopyKeys
        indexPrivateCopies(model.apps, model.hiddenApps, customOrder: savedCustomSortOrder)
        if customSortOrder != savedCustomSortOrder {
            customSortOrder = savedCustomSortOrder
        } else if previousKeys != privateCopyKeys && appSortType == .custom {
            sortedApps = getSortedApps(model.apps, sortType: .custom, customSortOrder: customSortOrder)
            sortedHiddenApps = getSortedApps(model.hiddenApps, sortType: .custom, customSortOrder: customSortOrder)
        }
    }
    
    // Shared copies keep the existing key used by other LC instances. Only
    // disambiguate a private copy with the very same identifier and folder.
    // Keep its saved position if the shared copy goes away in another LC.
    private func indexPrivateCopies(_ apps: [LCAppModel], _ hiddenApps: [LCAppModel], customOrder: [String]) {
        cachedLayout = nil
        occupiedDockSlots = nil
        privateCopyKeys.removeAll(keepingCapacity: true)
        for list in [dockAppIds, customOrder] + springBoardPages {
            for id in list where id.hasPrefix("private:") {
                privateCopyKeys.insert(String(id.dropFirst("private:".count)))
            }
        }
        var sharedByFolder: [String: LCAppModel] = [:]
        for list in [apps, hiddenApps] {
            for app in list where app.uiIsShared {
                if let folder = app.appInfo.relativeBundlePath { sharedByFolder[folder] = app }
            }
        }
        guard !sharedByFolder.isEmpty else { return }
        for list in [apps, hiddenApps] {
            for app in list where !app.uiIsShared {
                if let folder = app.appInfo.relativeBundlePath, let shared = sharedByFolder[folder],
                   let bundleID = app.appInfo.bundleIdentifier(), bundleID == shared.appInfo.bundleIdentifier() {
                    privateCopyKeys.insert("\(bundleID):\(folder)")
                }
            }
        }
    }

    func getUniqueIdentifier(for app: LCAppModel) -> String? {
        guard let bundleId = app.appInfo.bundleIdentifier(),
              let relativePath = app.appInfo.relativeBundlePath else {
            return nil
        }
        let key = "\(bundleId):\(relativePath)"
        return !privateCopyKeys.isEmpty && !app.uiIsShared && privateCopyKeys.contains(key) ? "private:" + key : key
    }
    
    func matches(uniqueId: String, app: LCAppModel) -> Bool {
        guard let appUniqueId = getUniqueIdentifier(for: app) else {
            return false
        }
        return uniqueId == appUniqueId
    }
    
    func hasDockSpace(maxCount: Int? = nil) -> Bool {
        let capacity = maxCount ?? currentDockCapacity
        if dockAppIds.count < capacity { return true }
        if let occupiedDockSlots { return occupiedDockSlots < capacity }
        // A pin belonging to another LC's private app must not block this LC.
        let pinned = Set(dockAppIds)
        let model = DataManager.shared.model
        var installed = Set<String>()
        for list in [model.apps, model.hiddenApps] {
            for app in list {
                if let id = getUniqueIdentifier(for: app), pinned.contains(id) { installed.insert(id) }
            }
        }
        occupiedDockSlots = installed.count
        return installed.count < capacity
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
        } else if !hasDockSpace(maxCount: maxCount) {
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
        if springBoardPages != pages { springBoardPages = pages }
        if dockAppIds != updated { dockAppIds = updated }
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
        let target = max(0, pageIndex ?? pages.count - 1)
        while pages.count <= target {
            pages.append([])
        }
        pages[target].append(uid)
        springBoardPages = pages
    }
    
    func removeFromSpringBoard(_ app: LCAppModel) {
        guard let uid = getUniqueIdentifier(for: app) else { return }
        if dockAppIds.contains(uid) { dockAppIds.removeAll { $0 == uid } }
        var pages = springBoardPages
        for index in pages.indices {
            pages[index].removeAll { $0 == uid }
        }
        pages.removeAll { $0.isEmpty }
        if pages != springBoardPages { springBoardPages = pages }
    }

    func reconciledSpringBoardLayout(for allApps: [LCAppModel], pageCapacity: Int, dockCapacity: Int) -> SpringBoardLayout {
        let capacity = max(1, pageCapacity)
        if let cached = cachedLayout, cached.pageCapacity == capacity, cached.dockCapacity == dockCapacity,
           cached.apps.elementsEqual(allApps, by: { $0 === $1 }) {
            return cached.layout
        }

        var items: [SpringBoardItem] = []
        var byID: [String: LCAppModel] = [:]
        items.reserveCapacity(allApps.count)
        byID.reserveCapacity(allApps.count)
        for app in allApps {
            guard let uid = getUniqueIdentifier(for: app) else { continue }
            byID[uid] = app
            items.append(SpringBoardItem(id: uid, app: app))
        }

        var seen = Set<String>()
        seen.reserveCapacity(items.count)
        var dock: [SpringBoardItem] = []
        for uid in dockAppIds {
            if dock.count >= dockCapacity { break }
            if let app = byID[uid], seen.insert(uid).inserted {
                dock.append(SpringBoardItem(id: uid, app: app))
            }
        }

        // Split oversized saved pages when the window shrinks, without rewriting
        // their boundaries or unpinning the part of the Dock that no longer fits.
        var pages: [[SpringBoardItem]] = []
        for page in springBoardPages {
            var startPage = true
            for uid in page {
                guard let app = byID[uid], seen.insert(uid).inserted else { continue }
                if startPage || pages[pages.count - 1].count == capacity {
                    pages.append([])
                    startPage = false
                }
                pages[pages.count - 1].append(SpringBoardItem(id: uid, app: app))
            }
        }
        for item in items where seen.insert(item.id).inserted {
            if pages.isEmpty || pages[pages.count - 1].count == capacity { pages.append([]) }
            pages[pages.count - 1].append(item)
        }
        let layout = SpringBoardLayout(pages: pages, dock: dock, ids: seen)
        cachedLayout = (allApps, capacity, dockCapacity, layout)
        return layout
    }

    func moveSpringBoardApp(sourceId: String, toPage pageIndex: Int, at position: Int, layout: SpringBoardLayout) {
        guard layout.ids.contains(sourceId), pageIndex >= 0, pageIndex <= layout.pages.count else { return }
        var pages = layout.pages.map { $0.map(\.id) }
        if pageIndex == pages.count { pages.append([]) }
        for index in pages.indices {
            pages[index].removeAll { $0 == sourceId }
        }
        let destination = min(max(0, position), pages[pageIndex].count)
        pages[pageIndex].insert(sourceId, at: destination)

        if dockAppIds.contains(sourceId) { dockAppIds.removeAll { $0 == sourceId } }
        let pinned = Set(dockAppIds)
        for index in pages.indices {
            pages[index].removeAll { pinned.contains($0) }
        }
        pages.removeAll { $0.isEmpty }

        // Keep the positions of locked apps and private apps from another LC.
        for (index, original) in springBoardPages.enumerated() {
            let unseen = original.enumerated().filter { !layout.ids.contains($0.element) && !pinned.contains($0.element) }
            if unseen.isEmpty { continue }
            let page = min(index, pages.count)
            if page == pages.count || unseen.count == original.count { pages.insert([], at: page) }
            for (offset, uid) in unseen {
                let slot = min(offset, pages[page].count)
                pages[page].insert(uid, at: slot)
            }
        }
        if springBoardPages != pages { springBoardPages = pages }
    }

    func moveDockApp(sourceId: String, to targetId: String) {
        guard sourceId != targetId, let from = dockAppIds.firstIndex(of: sourceId),
              let to = dockAppIds.firstIndex(of: targetId) else { return }
        var updated = dockAppIds
        updated.remove(at: from)
        updated.insert(sourceId, at: to)
        dockAppIds = updated
    }

    func getSortedApps(_ appList: [LCAppModel], sortType: AppSortType, customSortOrder: [String]) -> [LCAppModel] {
        switch sortType {
        case .defaultOrder:
            return appList
        case .alphabetical, .reverseAlphabetical:
            let order: ComparisonResult = sortType == .alphabetical ? .orderedAscending : .orderedDescending
            return sortedByName(appList, order: order)
        case .lastLaunched, .installationDate:
            var dated: [(LCAppModel, Date)] = []
            var undated: [LCAppModel] = []
            dated.reserveCapacity(appList.count)
            for app in appList {
                if let date = sortType == .lastLaunched ? app.appInfo.lastLaunched : app.appInfo.installationDate {
                    dated.append((app, date))
                } else {
                    undated.append(app)
                }
            }
            dated.sort { $0.1 > $1.1 }
            return dated.map { $0.0 } + undated
        case .custom:
            return sortByCustomOrder(appList, customSortOrder: customSortOrder)
        }
    }
    
    private func sortedByName(_ apps: [LCAppModel], order: ComparisonResult = .orderedAscending) -> [LCAppModel] {
        var names = apps.map { (app: $0, name: $0.appInfo.displayName() as String) }
        names.sort { $0.name.localizedStandardCompare($1.name) == order }
        return names.map { $0.app }
    }

    private func sortByCustomOrder(_ appList: [LCAppModel], customSortOrder: [String]) -> [LCAppModel] {
        if customSortOrder.isEmpty {
            return sortedByName(appList)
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
        
        let remainingApps = appList.filter { !placedSet.contains(ObjectIdentifier($0)) }
        sortedApps.append(contentsOf: sortedByName(remainingApps))
        
        return sortedApps
    }
    
}
