//
//  ContentView.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Combine
import SwiftUI
import UniformTypeIdentifiers

class SearchContext: ObservableObject {
    @Published var query: String = ""
    @Published var debouncedQuery: String = ""
    @Published var isTyping: Bool = false

    private var cancellables = Set<AnyCancellable>()

    init() {
        $query
            .debounce(for: .seconds(0.2), scheduler: DispatchQueue.main)
            .sink { [weak self] value in
                self?.isTyping = true
                self?.debouncedQuery = value
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    self?.isTyping = false
                }
            }
            .store(in: &cancellables)
    }
}

struct AppReplaceOption : Hashable {
    var isReplace: Bool
    var nameOfFolderToInstall: String
    var appToReplace: LCAppModel?
}

struct LCAppListView : View, LCAppBannerDelegate, LCAppModelDelegate {
    @State var didAppear = false
    // ipa choosing stuff
    @State var choosingIPA = false
    @State private var choosingPlugin = false
    @State private var pluginImport: LCPluginImportRequest?
    @State private var receivedPluginURL: URL?
    @State var errorShow = false
    @State var errorInfo = ""
    
    // ipa installing stuff
    @State var installprogressVisible = false
    @State var installProgressPercentage : Float = 0.0
    @State var installObserver : NSKeyValueObservation?
    
    @State var installOptions: [AppReplaceOption]
    @StateObject var installReplaceAlert = AlertHelper<AppReplaceOption>()
    
    @State var webViewOpened = false
    @State var webViewURL : URL = URL(string: "about:blank")!
    @StateObject private var webViewUrlInput = InputHelper()
    
    @EnvironmentObject var downloadHelper: DownloadHelper
    @StateObject private var installUrlInput = InputHelper()
    
    @State private var jitLog = ""
    @StateObject private var jitAlert = YesNoHelper()
    
    @StateObject private var runWhenMultitaskAlert = YesNoHelper()
    
    @StateObject private var generatedIconStyleSelector = AlertHelper<GeneratedIconStyle>()
    
    @State var safariViewOpened = false
    @State var safariViewURL = URL(string: "https://google.com")!
    
    @State private var navigateTo : AnyView?
    @State private var isNavigationActive = false
    
    @State private var helpPresent = false
    
    @State private var customSortViewPresent = false
    
    @EnvironmentObject private var sharedModel : SharedModel
    @EnvironmentObject private var sharedAppSortManager : LCAppSortManager
    
    @AppStorage("LCMultitaskMode", store: LCUtils.appGroupUserDefault) var multitaskMode: MultitaskMode = .virtualWindow
    @AppStorage("LCIconStyle", store: LCUtils.appGroupUserDefault) private var iconStyle = 0
    @AppStorage("LCAppListGridMode", store: LCUtils.appGroupUserDefault) private var isGridMode = true
    @AppStorage("LCSpringBoardMode", store: LCUtils.appGroupUserDefault) private var springBoardMode = true
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    
    private static let springBoardRefreshTriggerOffset: CGFloat = 64
    private static let springBoardRefreshingOffset: CGFloat = 52
    @ObservedObject private var wallpaperStore = LCWallpaperStore.shared
    @State private var springBoardPage = 0
    @State private var draggingAppId: String? = nil
    @State private var isHoveringDock = false
    @State private var springBoardCellFrames: [String: CGRect] = [:]
    @State private var lastEdgeFlipTime: Date = .distantPast
    @State private var lastSwapTime: Date = .distantPast
    @State private var launchingAppId: String? = nil
    @State private var nativeMenuRequest: LCSpringBoardMenuRequest? = nil
    @State private var springBoardRemarkApp: LCAppModel? = nil
    @State private var springBoardRemarkText: String = ""
    @State private var springBoardUninstallApp: LCAppModel? = nil
    @State private var springBoardDeleteDataApp: LCAppModel? = nil
    @State private var springBoardWallpaperSheet = false
    @State private var springBoardNavItem: LCSpringBoardNavItem? = nil
    @State private var springBoardPullOffset: CGFloat = 0
    @State private var isSpringBoardRefreshing = false
    @State private var isSpringBoardContextMenuActive = false
    
    @State private var isViewAppeared = false

    private var usesLightText: Bool {
        wallpaperStore.automaticLightText(darkMode: colorScheme == .dark)
    }
    
    @StateObject var searchContext = SearchContext()
    
    private var gridColumns: [GridItem] {
        let isRegular = horizontalSizeClass == .regular
        return [GridItem(.adaptive(minimum: isRegular ? 92 : 74, maximum: isRegular ? 120 : 104), spacing: isRegular ? 16 : 12, alignment: .top)]
    }
    
    private var gridRowSpacing: CGFloat {
        horizontalSizeClass == .regular ? 20 : 14
    }
    
    var sortedApps: [LCAppModel] {
        return sharedAppSortManager.sortedApps
    }
    
    var sortedHiddenApps: [LCAppModel] {
        return sharedAppSortManager.sortedHiddenApps
    }
    
    var filteredApps: [LCAppModel] {
        let apps = sortedApps
        if searchContext.debouncedQuery.isEmpty {
            return apps
        } else {
            return apps.filter { app in
                app.preferredDisplayName.localizedCaseInsensitiveContains(searchContext.debouncedQuery) ||
                app.appInfo.displayName().localizedCaseInsensitiveContains(searchContext.debouncedQuery) ||
                (app.appInfo.bundleIdentifier() ?? "").localizedCaseInsensitiveContains(searchContext.debouncedQuery)
            }
        }
    }
    
    var filteredHiddenApps: [LCAppModel] {
        let apps = sortedHiddenApps
        if searchContext.debouncedQuery.isEmpty || !sharedModel.isHiddenAppUnlocked {
            return apps
        } else {
            return apps.filter { app in
                app.preferredDisplayName.localizedCaseInsensitiveContains(searchContext.debouncedQuery) ||
                app.appInfo.displayName().localizedCaseInsensitiveContains(searchContext.debouncedQuery) ||
                (app.appInfo.bundleIdentifier() ?? "").localizedCaseInsensitiveContains(searchContext.debouncedQuery)
            }
        }
    }
    
    init() {
        _installOptions = State(initialValue: [])
    }
    
    var body: some View {
        Group {
            if springBoardMode {
                springBoardBody
            } else {
                classicNavigationBody
                    .searchable(text: $searchContext.query)
            }
        }
        .alert("lc.common.error".loc, isPresented: $errorShow){
            Button("lc.common.ok".loc, action: {
            })
            Button("lc.common.copy".loc, action: {
                copyError()
            })
        } message: {
            Text(errorInfo)
        }
        .betterFileImporter(isPresented: $choosingIPA, types: [.ipa, .tipa], multiple: false, callback: { fileUrls in
            Task { await startInstallApp(fileUrls[0]) }
        }, onDismiss: {
            choosingIPA = false
        })
        .betterFileImporter(isPresented: $choosingPlugin, types: UTType.lcPluginFileTypes, multiple: true, callback: { urls in
            receivePlugins(urls)
        }, onDismiss: { choosingPlugin = false })
        .sheet(item: $pluginImport, onDismiss: { receivedPluginURL = nil }) { request in
            LCPluginImportView(request: request)
                .environmentObject(sharedModel)
        }
        .alert("lc.appList.installation".loc, isPresented: $installReplaceAlert.show) {
            ForEach(installOptions, id: \.self) { installOption in
                Button(role: installOption.isReplace ? .destructive : nil, action: {
                    installReplaceAlert.close(result: installOption)
                }, label: {
                    Text(installOption.isReplace ? installOption.nameOfFolderToInstall : "lc.appList.installAsNew".loc)
                })
            
            }
            Button(role: .cancel, action: {
                installReplaceAlert.close(result: nil)
            }, label: {
                Text("lc.appList.abortInstallation".loc)
            })
        } message: {
            Text("lc.appList.installReplaceTip".loc)
        }
        .alert("lc.webView.runApp".loc, isPresented: $runWhenMultitaskAlert.show) {
            Button(role: .destructive) {
                runWhenMultitaskAlert.close(result: true)
            } label: {
                Text("lc.common.continue".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                runWhenMultitaskAlert.close(result: false)
            }
        } message: {
            Text("lc.appBanner.confirmRunWhenMultitasking".loc)
        }
        .alert("lc.appList.generatedIconStyleSelector.title".loc, isPresented:$generatedIconStyleSelector.show) {
            Button {
                generatedIconStyleSelector.close(result: .Light)
            } label: {
                Text("lc.appList.generatedIconStyleSelector.light".loc)
            }
            Button {
                generatedIconStyleSelector.close(result: .Dark)
            } label: {
                Text("lc.appList.generatedIconStyleSelector.dark".loc)
            }
            Button {
                generatedIconStyleSelector.close(result: .Original)
            } label: {
                Text("lc.appList.generatedIconStyleSelector.original".loc)
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                generatedIconStyleSelector.close(result: nil)
            }
        }
        .textFieldAlert(
            isPresented: $webViewUrlInput.show,
            title:  "lc.appList.enterUrlTip".loc,
            text: $webViewUrlInput.initVal,
            placeholder: "scheme://",
            action: { newText in
                webViewUrlInput.close(result: newText)
            },
            actionCancel: {_ in
                webViewUrlInput.close(result: nil)
            }
        )
        .textFieldAlert(
            isPresented: $installUrlInput.show,
            title:  "lc.appList.installUrlInputTip".loc,
            text: $installUrlInput.initVal,
            placeholder: "https://",
            action: { newText in
                installUrlInput.close(result: newText)
            },
            actionCancel: {_ in
                installUrlInput.close(result: nil)
            }
        )
        .sheet(isPresented: $jitAlert.show, onDismiss: {
            jitAlert.close(result: false)
        }) {
            JITEnablingModal
        }
        .onChange(of: jitAlert.show) { newValue in
            sharedModel.isJITModalOpen = newValue
        }
        .fullScreenCover(isPresented: $webViewOpened) {
            LCWebView(url: $webViewURL, isPresent: $webViewOpened, itmsServicesHandler: { urlStr in
                await installFromPlist(urlStr: urlStr)
            })
        }
        .fullScreenCover(isPresented: $safariViewOpened) {
            SafariView(url: $safariViewURL)
        }
        .sheet(isPresented: $helpPresent) {
            LCHelpView(isPresent: $helpPresent)
        }
        .sheet(isPresented: $customSortViewPresent) {
            LCCustomSortView()
        }
        .onAppear() {
            if !isViewAppeared {
                if let webpageUrlStr = UserDefaults.standard.string(forKey: "webPageToOpen") {
                    Task { await openWebView(urlString: webpageUrlStr) }
                    UserDefaults.standard.set(nil, forKey: "webPageToOpen")
                }
                
                if sharedModel.selectedTab == "apps", let link = sharedModel.deepLink {
                    sharedModel.deepLink = nil
                    handleURL(url: link)
                    isViewAppeared = true
                }
                receivePendingShare()
                handleAppRequest()
            }
        }
        .onChange(of: sharedModel.deepLink) { link in
            guard sharedModel.selectedTab == "apps" else { return }
            guard let link else { return }
            sharedModel.deepLink = nil
            handleURL(url: link)
        }
        .onChange(of: sharedModel.appRequest) { _ in
            handleAppRequest()
        }
        .onForeground {
            receivePendingPlugin()
            receivePendingShare()
        }
        .sheet(isPresented: $springBoardWallpaperSheet) {
            NavigationView {
                LCWallpaperSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("lc.common.done".loc) {
                                springBoardWallpaperSheet = false
                            }
                        }
                    }
            }
            .navigationViewStyle(StackNavigationViewStyle())
        }
        .sheet(item: $springBoardNavItem) { item in
            NavigationView {
                item.view
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("lc.common.done".loc) {
                                springBoardNavItem = nil
                            }
                        }
                    }
            }
            .navigationViewStyle(StackNavigationViewStyle())
        }
        .alert("lc.appBanner.editRemark".loc, isPresented: Binding(
            get: { springBoardRemarkApp != nil },
            set: { if !$0 { springBoardRemarkApp = nil } }
        )) {
            TextField(springBoardRemarkApp?.displayName ?? "", text: $springBoardRemarkText)
            Button("lc.common.cancel".loc, role: .cancel) {
                springBoardRemarkApp = nil
            }
            Button("lc.common.save".loc) {
                if let app = springBoardRemarkApp {
                    app.uiRemark = springBoardRemarkText.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                springBoardRemarkApp = nil
            }
        } message: {
            Text("lc.appBanner.editRemarkDesc".loc)
        }
        .alert("lc.appBanner.confirmUninstallTitle".loc, isPresented: Binding(
            get: { springBoardUninstallApp != nil },
            set: { if !$0 { springBoardUninstallApp = nil } }
        )) {
            Button("lc.appBanner.uninstall".loc, role: .destructive) {
                if let app = springBoardUninstallApp {
                    if LCAppDataRemoval.privateFolders(of: app).isEmpty {
                        uninstallSpringBoardApp(app, deleteData: false)
                    } else {
                        springBoardDeleteDataApp = app
                    }
                }
                springBoardUninstallApp = nil
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                springBoardUninstallApp = nil
            }
        } message: {
            Text("lc.appBanner.confirmUninstallMsg %@".localizeWithFormat(springBoardUninstallApp?.preferredDisplayName ?? ""))
        }
        .alert("lc.appBanner.deleteDataTitle".loc, isPresented: Binding(
            get: { springBoardDeleteDataApp != nil },
            set: { if !$0 { springBoardDeleteDataApp = nil } }
        )) {
            Button("lc.common.delete".loc, role: .destructive) {
                if let app = springBoardDeleteDataApp {
                    uninstallSpringBoardApp(app, deleteData: true)
                }
                springBoardDeleteDataApp = nil
            }
            Button("lc.common.no".loc, role: .cancel) {
                if let app = springBoardDeleteDataApp {
                    uninstallSpringBoardApp(app, deleteData: false)
                }
                springBoardDeleteDataApp = nil
            }
        } message: {
            Text("lc.appBanner.deleteDataMsg %@".localizeWithFormat(springBoardDeleteDataApp?.preferredDisplayName ?? ""))
        }

    }
    
    private var springBoardAllApps: [LCAppModel] {
        sharedModel.isHiddenAppUnlocked ? (sharedModel.apps + sharedModel.hiddenApps) : sharedModel.apps
    }
    
    private var springBoardBody: some View {
        GeometryReader { geo in
            let isRegular = horizontalSizeClass == .regular
            let hPadding: CGFloat = isRegular ? 32 : 18
            let colSpacing: CGFloat = isRegular ? 24 : 12
            let rowSpacing: CGFloat = isRegular ? 22 : 12
            let iconSize: CGFloat = isRegular ? 74 : 60
            let labelFontSize: CGFloat = isRegular ? 14 : 12.5
            let cellHeight: CGFloat = iconSize + (isRegular ? 32 : 28)
            let minColWidth: CGFloat = isRegular ? 104 : 76
            let availableWidth = max(200, geo.size.width - hPadding * 2)
            let dockCapacity = LCAppSortManager.dockCapacity(availableWidth: availableWidth, iconSize: iconSize, regular: isRegular)
            let _ = sharedAppSortManager.updateDockCapacity(dockCapacity)
            let cols = max(4, Int((availableWidth + colSpacing) / (minColWidth + colSpacing)))
            let topInset: CGFloat = isRegular ? 18 : 12
            let dockReserved: CGFloat = iconSize + 24
            let dotsReserved: CGFloat = 24
            let availableGridHeight = max(120, geo.size.height - topInset - dockReserved - dotsReserved - 16)
            let rowStep: CGFloat = cellHeight + rowSpacing
            let rows = max(2, Int(availableGridHeight / rowStep))
            let pageCapacity = max(1, cols * rows)
            let allApps = springBoardAllApps
            let layout = sharedAppSortManager.reconciledSpringBoardLayout(for: allApps, pageCapacity: pageCapacity, dockCapacity: dockCapacity)
            let isDragging = draggingAppId != nil
            let totalPages = isDragging && !allApps.isEmpty ? max(1, layout.pages.count) + 1 : max(1, layout.pages.count)
            let columns = Array(repeating: GridItem(.flexible(), spacing: colSpacing, alignment: .top), count: cols)
            let containerGlobalFrame = geo.frame(in: .global)
            // Place anchor near the top edge of where a ~320pt menu should sit so UIKit expands it centered on screen
            let centeredMenuTopY = max(containerGlobalFrame.minY + 80, containerGlobalFrame.midY - 160)
            let centerMenuGlobalAnchor = CGRect(x: containerGlobalFrame.midX - 2, y: centeredMenuTopY, width: 4, height: 4)
            
            ZStack(alignment: .top) {
                LCWallpaperBackgroundView()
                
                // Blank-area triple tap toggles hidden apps (long press is handled by host bridge)
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 3) {
                        if sharedModel.isHiddenAppUnlocked {
                            sharedModel.isHiddenAppUnlocked = false
                        } else {
                            Task { await authenticateUser() }
                        }
                    }
                
                VStack(spacing: 0) {
                    Spacer().frame(height: topInset)
                    
                    TabView(selection: $springBoardPage) {
                        ForEach(0..<totalPages, id: \.self) { pageIndex in
                            let pageApps = pageIndex < layout.pages.count ? layout.pages[pageIndex] : []
                            ZStack(alignment: .top) {
                                Color.clear
                                    .contentShape(Rectangle())
                                    .onTapGesture(count: 3) {
                                        if sharedModel.isHiddenAppUnlocked {
                                            sharedModel.isHiddenAppUnlocked = false
                                        } else {
                                            Task { await authenticateUser() }
                                        }
                                    }
                                
                                LazyVGrid(columns: columns, spacing: rowSpacing) {
                                    ForEach(pageApps, id: \.self) { app in
                                        let uid = sharedAppSortManager.getUniqueIdentifier(for: app) ?? ""
                                        springBoardAppCell(
                                            app: app,
                                            uid: uid,
                                            iconSize: iconSize,
                                            labelFontSize: labelFontSize,
                                            cellHeight: cellHeight,
                                            showLabel: true
                                        )
                                    }
                                }
                                .padding(.horizontal, hPadding)
                                .padding(.top, 8)
                                .offset(y: springBoardPullOffset)
                                .animation(.spring(response: 0.26, dampingFraction: 0.84), value: sharedAppSortManager.springBoardPages)
                            }
                            .tag(pageIndex)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    
                    // Page dots
                    if totalPages > 1 {
                        HStack(spacing: 7) {
                            ForEach(0..<totalPages, id: \.self) { idx in
                                Circle()
                                    .fill((usesLightText ? Color.white : Color.primary).opacity(springBoardPage == idx ? 0.95 : 0.32))
                                    .frame(width: 6.5, height: 6.5)
                                    .onTapGesture {
                                        withAnimation(.easeInOut(duration: 0.22)) {
                                            springBoardPage = idx
                                        }
                                    }
                            }
                        }
                        .padding(.vertical, 6)
                    } else {
                        Spacer().frame(height: 10)
                    }
                    
                    // Transparent borderless Dock (up to 4 pinned apps, NO frosted box at rest)
                    if !layout.dock.isEmpty || isDragging {
                        springBoardDock(
                            dockApps: layout.dock,
                            iconSize: iconSize,
                            labelFontSize: labelFontSize,
                            cellHeight: cellHeight,
                            isRegular: isRegular,
                            isDragging: isDragging,
                            dockCapacity: dockCapacity
                        )
                    } else {
                        Spacer().frame(height: 16)
                    }
                }
                
                // Pull-to-refresh indicator
                if springBoardPullOffset > 1 || isSpringBoardRefreshing {
                    let effectiveOffset = isSpringBoardRefreshing ? Self.springBoardRefreshingOffset : springBoardPullOffset
                    let progress = min(1, max(0, springBoardPullOffset / Self.springBoardRefreshTriggerOffset))
                    let ready = springBoardPullOffset >= Self.springBoardRefreshTriggerOffset
                    ZStack {
                        if isSpringBoardRefreshing {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .scaleEffect(0.88)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary.opacity(ready ? 1.0 : 0.72))
                                .rotationEffect(.degrees(Double(progress) * 270))
                                .scaleEffect(ready ? 1.08 : (0.78 + 0.22 * progress))
                                .animation(.easeOut(duration: 0.14), value: ready)
                        }
                    }
                    .frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: Circle())
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                    .opacity(isSpringBoardRefreshing ? 1.0 : Double(min(1, progress * 1.45)))
                    .offset(y: topInset + (effectiveOffset - 38) / 2)
                    .allowsHitTesting(false)
                    .zIndex(45)
                }
                
                // Sleek frosted glass install banner (replaces bare white progress line)
                if installprogressVisible {
                    HStack(spacing: 10) {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .scaleEffect(0.85)
                        Text("lc.appList.installation".loc)
                            .font(.subheadline.weight(.medium))
                        ProgressView(value: Double(min(1, max(0, installProgressPercentage))))
                            .frame(width: 90)
                        Text("\(Int(min(100, max(0, installProgressPercentage * 100))))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                    .padding(.top, 10)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
                    .zIndex(50)
                }
                
                // Host-level UIDropInteraction (for native UIDragInteraction handoff from app icons)
                // + blank-area long-press bridge (opens centered native UIMenu)
                LCSpringBoardHostGestureBridge(
                    menuRequest: $nativeMenuRequest,
                    isPointOnApp: { globalPt in
                        let visiblePageApps = springBoardPage < layout.pages.count ? layout.pages[springBoardPage] : []
                        let visibleIds = Set((visiblePageApps + layout.dock).compactMap { sharedAppSortManager.getUniqueIdentifier(for: $0) })
                        for (uid, rect) in springBoardCellFrames where visibleIds.contains(uid) {
                            if rect.width > 0, rect.height > 0,
                               rect.maxX > containerGlobalFrame.minX, rect.minX < containerGlobalFrame.maxX {
                                let expanded = CGRect(
                                    x: rect.minX - 14,
                                    y: rect.minY - 12,
                                    width: rect.width + 28,
                                    height: rect.height + 36
                                )
                                if expanded.contains(globalPt) {
                                    return true
                                }
                            }
                        }
                        return false
                    },
                    iconGlobalFrame: { uid in
                        springBoardCellFrames[uid]
                    },
                    onBlankLongPress: { _ in
                        nativeMenuRequest = LCSpringBoardMenuRequest(
                            globalAnchorRect: centerMenuGlobalAnchor,
                            menu: makeNativeCenterMenu()
                        )
                    },
                    onDragChanged: { uid, globalPt in
                        if let app = allApps.first(where: { sharedAppSortManager.getUniqueIdentifier(for: $0) == uid }) {
                            let localPt = CGPoint(
                                x: globalPt.x - containerGlobalFrame.minX,
                                y: globalPt.y - containerGlobalFrame.minY
                            )
                            handleSpringBoardDragChanged(
                                app: app,
                                uid: uid,
                                localPt: localPt,
                                containerSize: geo.size,
                                topInset: topInset,
                                hPadding: hPadding,
                                colSpacing: colSpacing,
                                cols: cols,
                                rowStep: rowStep,
                                iconSize: iconSize,
                                isRegular: isRegular,
                                dockReserved: dockReserved,
                                dockCapacity: dockCapacity,
                                allApps: allApps,
                                pageCapacity: pageCapacity,
                                totalPages: max(1, layout.pages.count) + 1,
                                isFinalDrop: false
                            )
                        }
                    },
                    onDropPerformed: { uid, globalPt in
                        if let app = allApps.first(where: { sharedAppSortManager.getUniqueIdentifier(for: $0) == uid }) {
                            let localPt = CGPoint(
                                x: globalPt.x - containerGlobalFrame.minX,
                                y: globalPt.y - containerGlobalFrame.minY
                            )
                            handleSpringBoardDragChanged(
                                app: app,
                                uid: uid,
                                localPt: localPt,
                                containerSize: geo.size,
                                topInset: topInset,
                                hPadding: hPadding,
                                colSpacing: colSpacing,
                                cols: cols,
                                rowStep: rowStep,
                                iconSize: iconSize,
                                isRegular: isRegular,
                                dockReserved: dockReserved,
                                dockCapacity: dockCapacity,
                                allApps: allApps,
                                pageCapacity: pageCapacity,
                                totalPages: max(1, layout.pages.count) + 1,
                                isFinalDrop: true
                            )
                        }
                        handleSpringBoardDragEnded()
                    },
                    onDragEnded: {
                        handleSpringBoardDragEnded()
                    },
                    onExternalURLDrop: { url in
                        Task {
                            guard let urlToOpen = await webViewUrlInput.open(initVal: url.absoluteString), urlToOpen != "" else {
                                return
                            }
                            await openWebView(urlString: urlToOpen)
                        }
                    },
                    pullRefreshTriggerOffset: Self.springBoardRefreshTriggerOffset,
                    canPullToRefresh: {
                        !installprogressVisible &&
                        draggingAppId == nil &&
                        launchingAppId == nil &&
                        !isSpringBoardContextMenuActive &&
                        !isSpringBoardRefreshing
                    },
                    onPullRefreshChanged: { offset in
                        springBoardPullOffset = offset
                    },
                    onPullRefreshEnded: { shouldTrigger in
                        handleSpringBoardPullRefreshEnded(shouldTrigger: shouldTrigger)
                    }
                )
                .allowsHitTesting(false)
            }
            .animation(.easeInOut(duration: 0.2), value: installprogressVisible)
            .onPreferenceChange(LCSpringBoardFrameKey.self) { frames in
                springBoardCellFrames = frames
            }
            .onChange(of: totalPages) { newTotal in
                if springBoardPage >= newTotal {
                    springBoardPage = max(0, newTotal - 1)
                }
            }
        }
        .onAppear {
            if !didAppear {
                onAppear()
            }
        }
        .onDisappear {
            springBoardPullOffset = 0
            isSpringBoardContextMenuActive = false
        }
    }
    
    private func handleSpringBoardDragChanged(
        app: LCAppModel,
        uid: String,
        localPt: CGPoint,
        containerSize: CGSize,
        topInset: CGFloat,
        hPadding: CGFloat,
        colSpacing: CGFloat,
        cols: Int,
        rowStep: CGFloat,
        iconSize: CGFloat,
        isRegular: Bool,
        dockReserved: CGFloat,
        dockCapacity: Int,
        allApps: [LCAppModel],
        pageCapacity: Int,
        totalPages: Int,
        isFinalDrop: Bool
    ) {
        if draggingAppId != uid {
            draggingAppId = uid
        }
        
        let now = Date()
        let dockEnterY = containerSize.height - dockReserved - 36
        let dockExitY = dockEnterY - 36
        let currentlyInDock = sharedAppSortManager.dockAppIds.contains(uid)
        
        if localPt.y >= dockEnterY {
            if !isHoveringDock {
                withAnimation(.easeOut(duration: 0.16)) {
                    isHoveringDock = true
                }
            }
            sharedAppSortManager.syncSpringBoardPagesIfNeeded(for: allApps, pageCapacity: pageCapacity)
            let dockCount = sharedAppSortManager.dockAppIds.count
            if !sharedAppSortManager.dockAppIds.contains(uid) {
                if dockCount < dockCapacity {
                    lastSwapTime = now
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                        sharedAppSortManager.pinToDock(uniqueId: uid, maxCount: dockCapacity)
                    }
                }
            } else if dockCount > 1 && (isFinalDrop || now.timeIntervalSince(lastSwapTime) > 0.12) {
                let itemWidth = iconSize + (isRegular ? 18 : 12)
                let spacing: CGFloat = isRegular ? 28 : 16
                let totalWidth = CGFloat(dockCount) * itemWidth + CGFloat(max(0, dockCount - 1)) * spacing
                let startX = (containerSize.width - totalWidth) / 2
                let step = itemWidth + spacing
                let targetIdx = min(max(0, Int((localPt.x - startX + spacing * 0.5) / step)), dockCount - 1)
                let targetId = sharedAppSortManager.dockAppIds[targetIdx]
                if targetId != uid {
                    lastSwapTime = now
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                        sharedAppSortManager.moveDockApp(sourceId: uid, beforeTargetId: targetId)
                    }
                }
            }
            return
        }
        
        if isHoveringDock {
            withAnimation(.easeOut(duration: 0.16)) {
                isHoveringDock = false
            }
        }
        
        // Hysteresis: if already pinned to Dock, don't yank back to desktop unless dragged clearly above Dock zone
        if currentlyInDock && localPt.y >= dockExitY {
            return
        }
        
        // Edge auto-flip when dragging near left/right edge
        if !isFinalDrop && localPt.x < 34, springBoardPage > 0, now.timeIntervalSince(lastEdgeFlipTime) > 0.55 {
            lastEdgeFlipTime = now
            withAnimation(.easeInOut(duration: 0.25)) {
                springBoardPage -= 1
            }
            return
        }
        if !isFinalDrop && localPt.x > containerSize.width - 34, springBoardPage < totalPages - 1, now.timeIntervalSince(lastEdgeFlipTime) > 0.55 {
            lastEdgeFlipTime = now
            withAnimation(.easeInOut(duration: 0.25)) {
                springBoardPage += 1
            }
            return
        }
        
        guard isFinalDrop || now.timeIntervalSince(lastSwapTime) > 0.12 else { return }
        
        let layout = sharedAppSortManager.reconciledSpringBoardLayout(for: allApps, pageCapacity: pageCapacity)
        let currentPageApps = springBoardPage < layout.pages.count ? layout.pages[springBoardPage] : []
        let availableWidth = max(200, containerSize.width - hPadding * 2)
        let colStep = (availableWidth + colSpacing) / CGFloat(cols)
        let col = min(max(0, Int((localPt.x - hPadding + colSpacing * 0.5) / colStep)), cols - 1)
        let gridTop = topInset + 8
        let row = max(0, Int((localPt.y - gridTop) / rowStep))
        let targetIdx = row * cols + col
        
        if targetIdx < currentPageApps.count {
            if let targetUid = sharedAppSortManager.getUniqueIdentifier(for: currentPageApps[targetIdx]), targetUid != uid {
                lastSwapTime = now
                withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                    sharedAppSortManager.moveSpringBoardApp(
                        sourceId: uid,
                        beforeTargetId: targetUid,
                        onPage: springBoardPage,
                        allApps: allApps,
                        pageCapacity: pageCapacity
                    )
                }
            }
        } else {
            let alreadyOnThisPage = currentPageApps.contains { sharedAppSortManager.getUniqueIdentifier(for: $0) == uid }
            if !alreadyOnThisPage {
                lastSwapTime = now
                withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                    sharedAppSortManager.moveSpringBoardAppToPage(
                        sourceId: uid,
                        pageIndex: springBoardPage,
                        allApps: allApps,
                        pageCapacity: pageCapacity
                    )
                }
            }
        }
    }
    
    private func handleSpringBoardDragEnded() {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.85)) {
            draggingAppId = nil
            isHoveringDock = false
        }
    }
    
    private func handleSpringBoardPullRefreshEnded(shouldTrigger: Bool) {
        guard shouldTrigger, !isSpringBoardRefreshing, !installprogressVisible else {
            withAnimation(.spring(response: 0.30, dampingFraction: 0.86)) {
                springBoardPullOffset = 0
            }
            return
        }
        isSpringBoardRefreshing = true
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            springBoardPullOffset = Self.springBoardRefreshingOffset
        }
        Task { @MainActor in
            let start = Date()
            await Task.yield()
            refreshApps()
            let elapsed = Date().timeIntervalSince(start)
            let minimumDisplayDuration: TimeInterval = 0.35
            if elapsed < minimumDisplayDuration {
                try? await Task.sleep(nanoseconds: UInt64((minimumDisplayDuration - elapsed) * 1_000_000_000))
            }
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                isSpringBoardRefreshing = false
                springBoardPullOffset = 0
            }
        }
    }
    
    @ViewBuilder
    private func springBoardAppCell(
        app: LCAppModel,
        uid: String,
        iconSize: CGFloat,
        labelFontSize: CGFloat,
        cellHeight: CGFloat,
        showLabel: Bool
    ) -> some View {
        let isDraggingThis = draggingAppId == uid
        LCSpringBoardIconContent(
            app: app,
            uid: uid,
            iconSize: iconSize,
            labelFontSize: labelFontSize,
            iconStyle: iconStyle,
            colorScheme: colorScheme,
            showLabel: showLabel,
            useLightText: usesLightText,
            isLaunching: launchingAppId == uid,
            makeMenu: { makeNativeAppMenu(for: app) },
            onTap: {
                guard launchingAppId != uid, draggingAppId == nil else { return }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                Task { await launchSpringBoardApp(app, uid: uid) }
            },
            onDragBegan: { draggedUid in
                draggingAppId = draggedUid
            },
            onDragEnded: {
                handleSpringBoardDragEnded()
            },
            onContextMenuChanged: { active in
                isSpringBoardContextMenuActive = active
            }
        )
        .opacity(isDraggingThis ? 0.0 : 1.0)
        .frame(height: showLabel ? cellHeight : (iconSize + 12))
    }
    
    private func makeNativeAppMenu(for app: LCAppModel) -> UIMenu {
        var groups: [UIMenuElement] = []
        
        if app.uiContainers.count > 1 {
            let containerActions = app.uiContainers.map { container in
                UIAction(
                    title: container.name,
                    state: container == app.uiSelectedContainer ? .on : .off
                ) { _ in
                    app.uiSelectedContainer = container
                }
            }
            groups.append(UIMenu(title: "Containers", options: .displayInline, children: containerActions))
        }
        
        var mainActions: [UIMenuElement] = []
        
        mainActions.append(UIAction(
            title: "lc.appBanner.editRemark".loc,
            image: UIImage(systemName: "pencil")
        ) { _ in
            springBoardRemarkText = app.uiRemark
            springBoardRemarkApp = app
        })
        
        if !app.uiIsShared, let folderName = app.uiSelectedContainer?.folderName {
            mainActions.append(UIAction(
                title: "lc.appBanner.openDataFolder".loc,
                image: UIImage(systemName: "folder")
            ) { _ in
                if let url = URL(string: "shareddocuments://\(LCPath.dataPath.path)/\(folderName)") {
                    UIApplication.shared.open(url)
                }
            })
        }
        
        if #available(iOS 16.0, *) {
            let isMT = app.shouldLaunchInMultitaskMode
            mainActions.append(UIAction(
                title: isMT ? "lc.appBanner.run".loc : "lc.appBanner.multitask".loc,
                image: UIImage(systemName: isMT ? "play.fill" : "macwindow.badge.plus")
            ) { _ in
                Task { await launchSpringBoardApp(app, multitask: !isMT) }
            })
        }
        
        let inDock = sharedAppSortManager.isInDock(app)
        let canPin = inDock || sharedAppSortManager.dockAppIds.count < sharedAppSortManager.currentDockCapacity
        mainActions.append(UIAction(
            title: inDock ? "lc.springboard.unpinDock".loc : "lc.springboard.pinDock".loc,
            image: UIImage(systemName: inDock ? "pin.slash" : "pin"),
            attributes: canPin ? [] : .disabled
        ) { _ in
            withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) {
                if inDock {
                    sharedAppSortManager.unpinFromDock(app, toPage: springBoardPage)
                } else {
                    sharedAppSortManager.pinToDock(app)
                }
            }
        })
        
        mainActions.append(UIAction(
            title: "lc.tabView.settings".loc,
            image: UIImage(systemName: "gearshape")
        ) { _ in
            openNavigationView(view: AnyView(LCAppSettingsView(model: app)))
        })
        
        groups.append(UIMenu(title: "", options: .displayInline, children: mainActions))
        
        if !app.uiIsShared {
            let uninstallAction = UIAction(
                title: "lc.appBanner.uninstall".loc,
                image: UIImage(systemName: "trash"),
                attributes: .destructive
            ) { _ in
                springBoardUninstallApp = app
            }
            groups.append(UIMenu(title: "", options: .displayInline, children: [uninstallAction]))
        }
        
        return UIMenu(title: app.preferredDisplayName, children: groups)
    }
    
    private func makeNativeCenterMenu() -> UIMenu {
        var groups: [UIMenuElement] = []
        
        var featureActions: [UIMenuElement] = []
        if sharedModel.multiLCStatus != 2 {
            let installSubmenu = UIMenu(
                title: "lc.appList.installation".loc,
                image: UIImage(systemName: "plus.app"),
                children: [
                    UIAction(title: "lc.appList.installFromIpa".loc, image: UIImage(systemName: "doc.badge.plus")) { _ in
                        choosingIPA = true
                    },
                    UIAction(title: "lc.appList.installFromUrl".loc, image: UIImage(systemName: "link.badge.plus")) { _ in
                        Task { await startInstallFromUrl() }
                    },
                    UIAction(title: "导入插件", image: UIImage(systemName: "puzzlepiece.extension")) { _ in
                        choosingPlugin = true
                    }
                ]
            )
            featureActions.append(installSubmenu)
        }
        if UserDefaults.sideStoreExist() {
            featureActions.append(UIAction(title: "SideStore", image: UIImage(systemName: "bolt.fill")) { _ in
                LCUtils.openSideStore(delegate: self)
            })
        }
        if sharedModel.multiLCStatus != 2 {
            featureActions.append(UIAction(title: "lc.tabView.sources".loc, image: UIImage(systemName: "books.vertical")) { _ in
                sharedModel.selectedTab = "sources"
            })
            featureActions.append(UIAction(title: "lc.tabView.tweaks".loc, image: UIImage(systemName: "wrench.and.screwdriver")) { _ in
                sharedModel.selectedTab = "tweaks"
            })
        }
        if !featureActions.isEmpty {
            groups.append(UIMenu(title: "", options: .displayInline, children: featureActions))
        }
        
        let systemActions = [
            UIAction(title: "lc.wallpaper.title".loc, image: UIImage(systemName: "photo")) { _ in
                springBoardWallpaperSheet = true
            },
            UIAction(title: "lc.appList.openLink".loc, image: UIImage(systemName: "link")) { _ in
                Task { await onOpenWebViewTapped() }
            },
            UIAction(title: "lc.tabView.settings".loc, image: UIImage(systemName: "gearshape")) { _ in
                sharedModel.selectedTab = "settings"
            },
            UIAction(title: "lc.helpView.title".loc, image: UIImage(systemName: "questionmark.circle")) { _ in
                helpPresent = true
            }
        ]
        groups.append(UIMenu(title: "", options: .displayInline, children: systemActions))
        
        return UIMenu(title: "", children: groups)
    }
    
    private func launchSpringBoardApp(_ app: LCAppModel, uid: String? = nil, multitask: Bool? = nil) async {
        let appUid = uid ?? sharedAppSortManager.getUniqueIdentifier(for: app)
        await MainActor.run {
            launchingAppId = appUid
        }
        defer {
            Task { @MainActor in
                if launchingAppId == appUid {
                    launchingAppId = nil
                }
            }
        }
        
        if #available(iOS 16.0, *),
           multitask == nil,
           let currentDataFolder = app.uiSelectedContainer?.folderName,
           MultitaskManager.isUsing(container: currentDataFolder) {
            var found = false
            if #available(iOS 16.1, *) {
                found = MultitaskWindowManager.openExistingAppWindow(dataUUID: currentDataFolder)
            }
            if !found {
                found = MultitaskDockManager.shared.bringMultitaskViewToFront(uuid: currentDataFolder)
            }
            if found {
                return
            }
        }
        if app.appInfo.isLocked && !sharedModel.isHiddenAppUnlocked {
            do {
                if !(try await LCUtils.authenticateUser()) {
                    return
                }
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
                return
            }
        }
        do {
            try await app.runApp(multitask: multitask)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
    
    private func uninstallSpringBoardApp(_ app: LCAppModel, deleteData: Bool) {
        do {
            try LCAppDataRemoval.uninstall(app, deleteData: deleteData, in: sharedModel)
            sharedAppSortManager.unpinFromDock(app)
            removeApp(app: app)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
    
    @ViewBuilder
    private func springBoardDock(
        dockApps: [LCAppModel],
        iconSize: CGFloat,
        labelFontSize: CGFloat,
        cellHeight: CGFloat,
        isRegular: Bool,
        isDragging: Bool,
        dockCapacity: Int
    ) -> some View {
        let draggingIsInDock = draggingAppId != nil && dockApps.contains { sharedAppSortManager.getUniqueIdentifier(for: $0) == draggingAppId }
        let borderColor = (usesLightText ? Color.white : Color.primary)
        let iconCornerRadius = springBoardIconCornerRadius(for: iconSize)
        HStack(spacing: isRegular ? 28 : 16) {
            ForEach(dockApps, id: \.self) { app in
                let uid = sharedAppSortManager.getUniqueIdentifier(for: app) ?? ""
                ZStack {
                    if draggingAppId == uid {
                        RoundedRectangle(cornerRadius: iconCornerRadius, style: .continuous)
                            .strokeBorder(
                                borderColor.opacity(isHoveringDock ? 0.7 : 0.4),
                                style: StrokeStyle(lineWidth: 2, dash: [5, 4])
                            )
                            .frame(width: iconSize, height: iconSize)
                    }
                    springBoardAppCell(
                        app: app,
                        uid: uid,
                        iconSize: iconSize,
                        labelFontSize: labelFontSize,
                        cellHeight: cellHeight,
                        showLabel: false
                    )
                }
                .frame(width: iconSize + (isRegular ? 18 : 12))
            }
            if isDragging && !draggingIsInDock && dockApps.count < dockCapacity {
                RoundedRectangle(cornerRadius: iconCornerRadius, style: .continuous)
                    .fill(borderColor.opacity(isHoveringDock ? 0.14 : 0.05))
                    .overlay(
                        RoundedRectangle(cornerRadius: iconCornerRadius, style: .continuous)
                            .strokeBorder(
                                borderColor.opacity(isHoveringDock ? 0.75 : 0.38),
                                style: StrokeStyle(lineWidth: isHoveringDock ? 2 : 1.5, dash: [5, 4])
                            )
                    )
                    .frame(width: iconSize, height: iconSize)
                    .scaleEffect(isHoveringDock ? 1.05 : 1.0)
                    .animation(.spring(response: 0.22, dampingFraction: 0.78), value: isHoveringDock)
            }
        }
        .padding(.horizontal, 18)
        .frame(height: iconSize + 14)
        .background(
            Group {
                if isDragging {
                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(borderColor.opacity(isHoveringDock ? 0.14 : 0.06))
                } else {
                    Color.clear
                }
            }
        )
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }
    
    private var classicNavigationBody: some View {
        NavigationView {
            ScrollView {
                NavigationLink(
                    destination: navigateTo,
                    isActive: $isNavigationActive,
                    label: {
                        EmptyView()
                })
                .hidden()
                
                Group {
                    if isGridMode {
                        LazyVGrid(columns: gridColumns, spacing: gridRowSpacing) {
                            ForEach(filteredApps, id: \.self) { app in
                                LCAppBanner(appModel: app, delegate: self, isGridMode: true)
                            }
                            .transition(.scale)
                        }
                    } else {
                        LazyVStack {
                            ForEach(filteredApps, id: \.self) { app in
                                LCAppBanner(appModel: app, delegate: self, isGridMode: false)
                            }
                            .transition(.scale)
                        }
                    }
                }
                .padding()
                .animation(searchContext.isTyping ? nil : .easeInOut, value: filteredApps)

                VStack {
                    if LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
                        if sharedModel.isHiddenAppUnlocked {
                            VStack(spacing: 12) {
                                HStack {
                                    Text("lc.appList.hiddenApps".loc)
                                        .font(.system(.title2).bold())
                                    Spacer()
                                }
                                
                                if isGridMode {
                                    LazyVGrid(columns: gridColumns, spacing: gridRowSpacing) {
                                        ForEach(filteredHiddenApps, id: \.self) { app in
                                            LCAppBanner(appModel: app, delegate: self, isGridMode: true)
                                        }
                                        .transition(.scale)
                                    }
                                } else {
                                    LazyVStack {
                                        ForEach(filteredHiddenApps, id: \.self) { app in
                                            LCAppBanner(appModel: app, delegate: self, isGridMode: false)
                                        }
                                        .transition(.scale)
                                    }
                                }
                            }
                            .padding()
                            .transition(.opacity)
                            .animation(searchContext.isTyping ? nil : .easeInOut, value: filteredHiddenApps)
                            
                            if sharedModel.hiddenApps.count == 0 {
                                Text("lc.appList.hideAppTip".loc)
                                    .foregroundStyle(.gray)
                            }
                        }
                    } else if sharedModel.hiddenApps.count > 0 {
                        VStack(spacing: 12) {
                            HStack {
                                Text("lc.appList.hiddenApps".loc)
                                    .font(.system(.title2).bold())
                                Spacer()
                            }
                            Group {
                                if isGridMode {
                                    LazyVGrid(columns: gridColumns, spacing: gridRowSpacing) {
                                        ForEach(filteredHiddenApps, id: \.self) { app in
                                            if sharedModel.isHiddenAppUnlocked {
                                                LCAppBanner(appModel: app, delegate: self, isGridMode: true)
                                            } else {
                                                LCAppSkeletonGridItem()
                                            }
                                        }
                                    }
                                } else {
                                    LazyVStack {
                                        ForEach(filteredHiddenApps, id: \.self) { app in
                                            if sharedModel.isHiddenAppUnlocked {
                                                LCAppBanner(appModel: app, delegate: self, isGridMode: false)
                                            } else {
                                                LCAppSkeletonBanner()
                                            }
                                        }
                                    }
                                }
                            }
                            .animation(.easeInOut, value: sharedModel.isHiddenAppUnlocked)
                            .onTapGesture {
                                Task { await authenticateUser() }
                            }
                        }
                        .padding()
                        .animation(searchContext.isTyping ? nil : .easeInOut, value: filteredHiddenApps)
                    }

                    let appCount = sharedModel.isHiddenAppUnlocked ? filteredApps.count + filteredHiddenApps.count : filteredApps.count
                    Text(appCount > 0 || searchContext.debouncedQuery != "" ? "lc.appList.appCounter %lld".localizeWithFormat(appCount) : (sharedModel.multiLCStatus == 2 ? "lc.appList.convertToSharedToShowInLC2".loc : "lc.appList.installTip".loc))
                        .padding(.horizontal)
                        .foregroundStyle(.gray)
                        .animation(searchContext.isTyping ? nil : .easeInOut, value: appCount)
                        .onTapGesture(count: 3) {
                            if sharedModel.isHiddenAppUnlocked {
                                sharedModel.isHiddenAppUnlocked = false
                            } else {
                                Task { await authenticateUser() }
                            }
                        }
                }.animation(searchContext.isTyping ? nil : .easeInOut, value: LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding"))

                if sharedModel.multiLCStatus == 2 {
                    Text("lc.appList.manageInPrimaryTip".loc).foregroundStyle(.gray).padding()
                }

            }
            .refreshable {
                await MainActor.run { refreshApps() }
            }
            .navigationBarProgressBar(show:$installprogressVisible, progress: $installProgressPercentage)
            .coordinateSpace(name: "scroll")
            .onAppear {
                if !didAppear {
                    onAppear()
                }
            }
            
            .navigationTitle("lc.appList.myApps".loc)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if sharedModel.multiLCStatus != 2 {
                        if !installprogressVisible {
                            Menu {
                                
                                Button("lc.appList.installFromIpa".loc, systemImage: "doc.badge.plus", action: {
                                    choosingIPA = true
                                })
                                Button("lc.appList.installFromUrl".loc, systemImage: "link.badge.plus", action: {
                                    Task{ await startInstallFromUrl() }
                                })
                                Button("导入插件", systemImage: "puzzlepiece.extension") { choosingPlugin = true }
                            } label: {
                                Label("add", systemImage: "plus")
                            }
                            
                        } else {
                            ProgressView().progressViewStyle(.circular).padding(.horizontal, 8)
                        }
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    if(UserDefaults.sideStoreExist()) {
                        Button {
                            LCUtils.openSideStore(delegate: self)
                        } label: {
                            let isDark = iconStyle == 1 || (iconStyle == 2 && colorScheme == .dark)
                            IconImageView(icon: BuiltInSideStoreAppInfo.shared.iconIsDarkIcon(isDark))
                                .frame(width: UIFont.preferredFont(forTextStyle: .body).lineHeight, height: UIFont.preferredFont(forTextStyle: .body).lineHeight)

                        }
                    }
                    

                }
                
                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.helpView.title", systemImage: "questionmark.circle") {
                        helpPresent = true
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("lc.appList.openLink".loc, systemImage: "link", action: {
                        Task { await onOpenWebViewTapped() }
                    })
                }
                
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                isGridMode.toggle()
                            }
                        } label: {
                            Label(
                                isGridMode ? "lc.appList.layout.list".loc : "lc.appList.layout.grid".loc,
                                systemImage: isGridMode ? "list.bullet" : "square.grid.2x2"
                            )
                        }
                        Divider()
                        Picker("Sort by", selection: $sharedAppSortManager.appSortType) {
                            ForEach(AppSortType.allCases, id: \.self) { sortType in
                                Label(sortType.displayName, systemImage: sortType.systemImage)
                                    .tag(sortType)
                            }
                        }
                        .onChange(of: sharedAppSortManager.appSortType) { newValue in
                            if sharedAppSortManager.appSortType == .custom {
                                customSortViewPresent = true
                            }
                        }
                        if sharedAppSortManager.appSortType == .custom {
                            Divider()
                            
                            Button {
                                customSortViewPresent = true
                            } label: {
                                Label("lc.appList.sort.customManage".loc, systemImage: "slider.horizontal.3")
                            }
                        }
                    } label: {
                        Label("Sort by", systemImage: "line.3.horizontal.decrease.circle")
                    }
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onDrop(of: [.url], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                guard let url else { return }
                Task {
                    guard let urlToOpen = await webViewUrlInput.open(initVal: url.absoluteString), urlToOpen != "" else {
                        return
                    }
                    await openWebView(urlString: urlToOpen)
                }
            }
            return true
        }
    }
    
    var JITEnablingModal : some View {
        NavigationView {
            ScrollViewReader { proxy in
                ScrollView {
                    Text("lc.appBanner.waitForJitMsg".loc)
                        .padding(.vertical)
                        .id(0)
                    
                    HStack {
                        Text(jitLog)
                            .font(.system(size: 12).monospaced())
                            .fixedSize(horizontal: false, vertical: false)
                            .textSelection(.enabled)
                        Spacer()
                    }
                    
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal)
                .onAppear {
                    proxy.scrollTo(0)
                }
            }
            .navigationTitle("lc.appBanner.waitForJitTitle".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("lc.common.cancel".loc, role: .cancel) {
                        jitAlert.close(result: false)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        jitAlert.close(result: true)
                    } label: {
                        Text("lc.appBanner.jitLaunchNow".loc)
                    }
                }
            }
        }
    }
    
    func onOpenWebViewTapped() async {
        guard let urlToOpen = await webViewUrlInput.open(), urlToOpen != "" else {
            return
        }
        await openWebView(urlString: urlToOpen)
        
    }
    func onAppear() {
        for app in sharedModel.apps {
            app.delegate = self
        }
        for app in sharedModel.hiddenApps {
            app.delegate = self
        }
        didAppear = true
        receivePendingPlugin()
    }

    func refreshApps() {
        guard !installprogressVisible else { return }
        do {
            try sharedModel.reloadApps()
            sharedAppSortManager.reloadFromDefaults()
            onAppear()
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
    
    
    func openWebView(urlString: String) async {
        guard var urlToOpen = URLComponents(string: urlString), urlToOpen.url != nil else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }
        if urlToOpen.scheme == nil || urlToOpen.scheme! == "" {
            urlToOpen.scheme = "https"
        }
        
        if urlToOpen.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: urlString)
            return
        }
        
        if urlToOpen.scheme != "https" && urlToOpen.scheme != "http" {
            var appToLaunch : LCAppModel? = nil
            var appListsToConsider = [sharedModel.apps]
            if sharedModel.isHiddenAppUnlocked || !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
                appListsToConsider.append(sharedModel.hiddenApps)
            }
            appLoop:
            for appList in appListsToConsider {
                for app in appList {
                    if let schemes = app.appInfo.urlSchemes() {
                        for scheme in schemes {
                            if let scheme = scheme as? String, scheme == urlToOpen.scheme {
                                appToLaunch = app
                                break appLoop
                            }
                        }
                    }
                }
            }


            guard let appToLaunch = appToLaunch else {
                errorInfo = "lc.appList.schemeCannotOpenError %@".localizeWithFormat(urlToOpen.scheme!)
                errorShow = true
                return
            }
            
            if appToLaunch.appInfo.isLocked && !sharedModel.isHiddenAppUnlocked {
                do {
                    if !(try await LCUtils.authenticateUser()) {
                        return
                    }
                } catch {
                    errorInfo = error.localizedDescription
                    errorShow = true
                    return
                }
            }
            
            do {
                try await appToLaunch.runApp(urlStr: urlToOpen.url!.absoluteString)
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
            
            return
        }
        webViewURL = urlToOpen.url!
        if webViewOpened {
            webViewOpened = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: {
                webViewOpened = true
            })
        } else {
            webViewOpened = true
        }
    }


    
    func startInstallApp(_ fileUrl:URL) async {
        defer {
            try? FileManager.default.removeItem(at: fileUrl)
        }
        do {
            self.installprogressVisible = true
            try await installIpaFile(fileUrl)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            self.installprogressVisible = false
        }
    }
    
    nonisolated func decompress(_ path: String, _ destination: String ,_ progress: Progress) async -> Int32 {
        extract(path, destination, progress)
    }
    
    func installIpaFile(_ url:URL) async throws {
        let fm = FileManager()
        
        let installProgress = Progress.discreteProgress(totalUnitCount: 100)
        self.installProgressPercentage = 0.0
        self.installObserver = installProgress.observe(\.fractionCompleted) { p, v in
            DispatchQueue.main.async {
                self.installProgressPercentage = Float(p.fractionCompleted)
            }
        }
        let decompressProgress = Progress.discreteProgress(totalUnitCount: 100)
        installProgress.addChild(decompressProgress, withPendingUnitCount: 80)
        let payloadPath = fm.temporaryDirectory.appendingPathComponent("Payload")
        if fm.fileExists(atPath: payloadPath.path) {
            try fm.removeItem(at: payloadPath)
        }
        
        // decompress
        guard await decompress(url.path, fm.temporaryDirectory.path, decompressProgress) == 0 else {
            throw "lc.appList.urlFileIsNotIpaError".loc
        }
        defer { try? fm.removeItem(at: payloadPath) }
        let backupManifest = LCUtils.readGuestBackupManifest(in: payloadPath)

        let payloadContents = try fm.contentsOfDirectory(atPath: payloadPath.path)
        var appBundleName : String? = nil
        for fileName in payloadContents {
            if fileName.hasSuffix(".app") {
                appBundleName = fileName
                break
            }
        }
        guard let appBundleName = appBundleName else {
            throw "lc.appList.bundleNotFondError".loc
        }

        let appFolderPath = payloadPath.appendingPathComponent(appBundleName)
        
        guard let newAppInfo = LCAppInfo(bundlePath: appFolderPath.path) else {
            throw "lc.appList.infoPlistCannotReadError".loc
        }

        let hasDistinctSharedStorage = LCPath.lcGroupDocPath.standardizedFileURL != LCPath.docPath.standardizedFileURL
        let defaultIsSharedInstall = (backupManifest?.isShared == true) && hasDistinctSharedStorage
        let defaultBundleRoot = defaultIsSharedInstall ? LCPath.lcGroupBundlePath : LCPath.bundlePath
        var appRelativePath = "\(newAppInfo.bundleIdentifier()!.sanitizeNonACSII()).app"
        var outputFolder = defaultBundleRoot.appendingPathComponent(appRelativePath)
        var appToReplace : LCAppModel? = nil
        // Folder exist! show alert for user to choose which bundle to replace
        var sameBundleIdApp = sharedModel.apps.filter { app in
            return app.appInfo.bundleIdentifier()! == newAppInfo.bundleIdentifier()
        }
        if sameBundleIdApp.count == 0 {
            sameBundleIdApp = sharedModel.hiddenApps.filter { app in
                return app.appInfo.bundleIdentifier()! == newAppInfo.bundleIdentifier()
            }
            
            // we found a hidden app, we need to authenticate before proceeding
            let authenticationEnabled = LCUtils.appGroupUserDefault.object(forKey: "LCRequireAuthenticationToShowHiddenApps") as? Bool ?? true
            if authenticationEnabled && sameBundleIdApp.count > 0 && !sharedModel.isHiddenAppUnlocked {
                do {
                    if !(try await LCUtils.authenticateUser()) {
                        self.installprogressVisible = false
                        return
                    }
                } catch {
                    errorInfo = error.localizedDescription
                    errorShow = true
                    self.installprogressVisible = false
                    return
                }
            }
            
        }
        
        if fm.fileExists(atPath: outputFolder.path) || sameBundleIdApp.count > 0 {
            appRelativePath = "\(newAppInfo.bundleIdentifier()!)_\(Int(CFAbsoluteTimeGetCurrent())).app"
            
            self.installOptions = [AppReplaceOption(isReplace: false, nameOfFolderToInstall: appRelativePath)]
            
            for app in sameBundleIdApp {
                self.installOptions.append(AppReplaceOption(isReplace: true, nameOfFolderToInstall: app.appInfo.relativeBundlePath, appToReplace: app))
            }

            guard let installOptionChosen = await installReplaceAlert.open() else {
                // user cancelled
                self.installprogressVisible = false
                try fm.removeItem(at: payloadPath)
                return
            }
            
            if let appToReplace = installOptionChosen.appToReplace {
                let targetRoot = appToReplace.uiIsShared ? LCPath.lcGroupBundlePath : LCPath.bundlePath
                outputFolder = targetRoot.appendingPathComponent(installOptionChosen.nameOfFolderToInstall)
            } else {
                outputFolder = defaultBundleRoot.appendingPathComponent(installOptionChosen.nameOfFolderToInstall)
            }
            appRelativePath = installOptionChosen.nameOfFolderToInstall
            appToReplace = installOptionChosen.appToReplace
        }
        try fm.createDirectory(at: outputFolder.deletingLastPathComponent(), withIntermediateDirectories: true)
        let installation = outputFolder.deletingLastPathComponent().appendingPathComponent(".LCInstall-\(UUID().uuidString)")
        try fm.createDirectory(at: installation, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: installation) }
        let stagedApp = installation.appendingPathComponent("Guest.app")
        try fm.moveItem(at: appFolderPath, to: stagedApp)
        guard var finalNewApp = LCAppInfo(bundlePath: stagedApp.path) else {
            throw "lc.appList.appInfoInitError".loc
        }

        if let backupManifest {
            if let appToReplace {
                finalNewApp.isShared = appToReplace.uiIsShared
                finalNewApp.isHidden = appToReplace.uiIsHidden
                finalNewApp.isLocked = appToReplace.uiIsLocked
            } else {
                finalNewApp.isShared = defaultIsSharedInstall
            }
            LCUtils.applyGuestBackupAppSettings(from: backupManifest, to: finalNewApp)
        } else {
            // Apply the preference before signing, but keep restoration records specific to the new binary.
            if let appToReplace {
                finalNewApp.fixCommonSectionAlignment = appToReplace.appInfo.fixCommonSectionAlignment
            }
            
            if let appToReplace {
                LCAppModel.copy(fromApp: appToReplace, toAppInfo: finalNewApp)
            } else {
                // enable SDK version spoof by defalut
                finalNewApp.spoofSDKVersion = true
                finalNewApp.useLCKeychain = true
            }
        }
        finalNewApp.installationDate = Date.now
        finalNewApp.relativeBundlePath = appRelativePath
        if appToReplace?.uiDontSign ?? false || LCUtils.appGroupUserDefault.bool(forKey: "LCDontSignApp") {
            finalNewApp.dontSign = true
        }
        if backupManifest == nil,
           let appToReplace, !(appToReplace.appInfo is BuiltInSideStoreAppInfo),
           let plugins = try LCPluginPreparation.manifest(in: URL(fileURLWithPath: appToReplace.appInfo.bundlePath())),
           !plugins.injectedFiles.isEmpty {
            let prepared = try LCPluginPreparation.stage(app: finalNewApp, inheriting: appToReplace.appInfo)
            defer { try? fm.removeItem(at: prepared) }
            try LCPluginPreparation.commit(staged: prepared, to: stagedApp)
            guard let preparedInfo = LCAppInfo(bundlePath: stagedApp.path) else {
                throw LCPluginError("无法读取恢复插件后的应用，已停止覆盖安装。")
            }
            preparedInfo.relativeBundlePath = appRelativePath
            preparedInfo.isShared = finalNewApp.isShared
            preparedInfo.info()["LCPatchRevision"] = -1
            preparedInfo.save()
            finalNewApp = preparedInfo
        }
        let installingModel = LCAppModel(appInfo: finalNewApp)
        let progressSubscription = installingModel.$signProgress.sink { value in
            DispatchQueue.main.async { self.installProgressPercentage = 0.8 + Float(value) * 0.2 }
        }
        defer { progressSubscription.cancel() }
        try await installingModel.signApp()
        finalNewApp = installingModel.appInfo
        if let appToReplace {
            guard !appToReplace.isAppRunning && !appToReplace.isSigningInProgress else {
                throw LCPluginError("应用正在处理中，未覆盖安装。")
            }
            appToReplace.isAppRunning = true
            defer { appToReplace.isAppRunning = false }
            try await appToReplace.stopGuestsForInstallation()
            try LCPluginPreparation.commit(staged: stagedApp, to: outputFolder)
        } else {
            try fm.moveItem(at: stagedApp, to: outputFolder)
        }
        finalNewApp.setBundlePath(outputFolder.path)
        var restoreResult: LCGuestBackupRestoreResult? = nil
        if let backupManifest {
            let hasOtherSameBundleId = sameBundleIdApp.contains { $0 != appToReplace }
            let result = try LCUtils.restoreGuestBackup(
                from: payloadPath,
                manifest: backupManifest,
                to: finalNewApp,
                replacing: appToReplace,
                hasOtherSameBundleIdApp: hasOtherSameBundleId
            )
            if let tweakURL = result.restoredTweakFolderURL {
                try? await LCUtils.signTweaks(tweakFolderUrl: tweakURL, force: true)
            }
            restoreResult = result
        }

        
        DispatchQueue.main.async {
            if let restoreResult, !finalNewApp.isShared {
                for folder in restoreResult.restoredContainerFolders where !sharedModel.appDataFolderNames.contains(folder) {
                    sharedModel.appDataFolderNames.append(folder)
                }
                if let tweakName = restoreResult.restoredTweakFolderName, !sharedModel.tweakFolderNames.contains(tweakName) {
                    sharedModel.tweakFolderNames.append(tweakName)
                }
            }
            if let appToReplace {
                let newAppModel = LCAppModel(appInfo: finalNewApp, delegate: self)
                
                if appToReplace.uiIsHidden {
                    sharedModel.hiddenApps.removeAll { $0 == appToReplace }
                    sharedModel.hiddenApps.append(newAppModel)
                } else {
                    sharedModel.apps.removeAll { $0 == appToReplace }
                    sharedModel.apps.append(newAppModel)
                }

            } else {
                let newAppModel = LCAppModel(appInfo: finalNewApp, delegate: self)
                sharedModel.apps.append(newAppModel)
                
                // add url schemes
                if let urlSchemes = finalNewApp.urlSchemes(), urlSchemes.count > 0 {
                    UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                        .addObjects(from: urlSchemes as! [Any])
                }
            }

            self.installprogressVisible = false
        }
    }
    
    func startInstallFromUrl() async {
        guard let installUrlStr = await installUrlInput.open(), installUrlStr.count > 0 else {
            return
        }
        if let url = URL(string:installUrlStr), url.scheme?.lowercased() == "itms-services" {
            await installFromPlist(urlStr: installUrlStr)
            return
        }
        await installFromUrl(urlStr: installUrlStr)
    }
    
    func installFromPlist(urlStr: String) async {
        if self.installprogressVisible {
            return
        }
        
        if sharedModel.multiLCStatus == 2 {
            errorInfo = "lc.appList.manageInPrimaryTip".loc
            errorShow = true
            return
        }
        
        var plistUrlStr = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        
        if plistUrlStr.lowercased().hasPrefix("itms-services://") {
            if let urlComponents = URLComponents(string: plistUrlStr),
               let queryItems = urlComponents.queryItems,
               let urlParam = queryItems.first(where: { $0.name == "url" })?.value {
                plistUrlStr = urlParam
            } else {
                errorInfo = "lc.appList.plistInvalidError".loc
                errorShow = true
                return
            }
        }
        
        guard let plistUrl = URL(string: plistUrlStr) else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }
        
        do {
            let (data, _) = try await URLSession.shared.data(from: plistUrl)
            
            guard let plist = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let items = plist["items"] as? [[String: Any]],
                  let firstItem = items.first,
                  let assets = firstItem["assets"] as? [[String: Any]] else {
                errorInfo = "lc.appList.plistParseError".loc
                errorShow = true
                return
            }
            
            var ipaUrlStr: String?
            for asset in assets {
                if let kind = asset["kind"] as? String, kind == "software-package",
                   let url = asset["url"] as? String {
                    ipaUrlStr = url
                    break
                }
            }
            
            guard let ipaUrlStr else {
                errorInfo = "lc.appList.plistNoIpaError".loc
                errorShow = true
                return
            }
            
            await installFromUrl(urlStr: ipaUrlStr)
            
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
    
    func installFromUrl(urlStr: String) async {
        // ignore any install request if we are installing another app
        if self.installprogressVisible {
            return
        }
        
        if sharedModel.multiLCStatus == 2 {
            errorInfo = "lc.appList.manageInPrimaryTip".loc
            errorShow = true
            return
        }
        
        guard var installUrl = URL(string: urlStr) else {
            errorInfo = "lc.appList.urlInvalidError".loc
            errorShow = true
            return
        }
        
        self.installprogressVisible = true
        defer {
            self.installprogressVisible = false
        }
        
        if installUrl.isFileURL {
            // install from local, we directly call local install method
            let fileExtension = installUrl.pathExtension.lowercased()
            if fileExtension != "ipa" && fileExtension != "tipa" {
                errorInfo = "lc.appList.urlFileIsNotIpaError".loc
                errorShow = true
                return
            }
            
            let fm = FileManager.default
            var didStartAccessing = false
            if !fm.isReadableFile(atPath: installUrl.path),
               let bookmarkData = LCUtils.appGroupUserDefault.data(forKey: "LCLaunchExtensionFileBookmark") {
                do {
                    var isStale = false
                    let resolvedURL = try URL(
                        resolvingBookmarkData: bookmarkData,
                        options: URL.BookmarkResolutionOptions(rawValue: 1 << 10),
                        relativeTo: nil,
                        bookmarkDataIsStale: &isStale
                    )
                    installUrl = resolvedURL
                    didStartAccessing = resolvedURL.startAccessingSecurityScopedResource()
                } catch {
                    errorInfo =  "Failed to resolve shared IPA bookmark: \(error.localizedDescription)"
                    errorShow = true
                    return
                }
            }

            if !fm.isReadableFile(atPath: installUrl.path) && !didStartAccessing {
                didStartAccessing = installUrl.startAccessingSecurityScopedResource()
            }

            if !fm.isReadableFile(atPath: installUrl.path) && !didStartAccessing {
                errorInfo = "lc.appList.ipaAccessError".loc
                errorShow = true
                return
            }
            
            defer {
                if didStartAccessing {
                    installUrl.stopAccessingSecurityScopedResource()
                }
            }
            
            do {
                try await installIpaFile(installUrl)
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
            
            do {
                // delete ipa if it's in inbox
                var shouldDelete = false
                if let documentsDirectory = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
                    let inboxURL = documentsDirectory.appendingPathComponent("Inbox")
                    shouldDelete = installUrl.deletingLastPathComponent().standardizedFileURL == inboxURL.standardizedFileURL
                }
                if shouldDelete {
                    try fm.removeItem(at: installUrl)
                }
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
            }
            return
        }
        
        do {
            let fileManager = FileManager.default
            let destinationURL = fileManager.temporaryDirectory.appendingPathComponent(installUrl.lastPathComponent)
            if fileManager.fileExists(atPath: destinationURL.path) {
                try fileManager.removeItem(at: destinationURL)
            }
            
            try await downloadHelper.download(url: installUrl, to: destinationURL)
            if downloadHelper.cancelled {
                return
            }
            try await installIpaFile(destinationURL)
            try fileManager.removeItem(at: destinationURL)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
        
    }
    
    func removeApp(app: LCAppModel) {
        DispatchQueue.main.async {
            sharedModel.apps.removeAll { now in
                return app == now
            }
            sharedModel.hiddenApps.removeAll { now in
                return app == now
            }
            
        }
    }
    
    func changeAppVisibility(app: LCAppModel) {
        DispatchQueue.main.async {
            if app.appInfo.isHidden {
                sharedModel.apps.removeAll { now in
                    return app == now
                }
                if !sharedModel.hiddenApps.contains(app) {
                    sharedModel.hiddenApps.append(app)
                }
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                    .removeObjects(in: app.appInfo.urlSchemes() as! [Any])
            } else {
                sharedModel.hiddenApps.removeAll { now in
                    return app == now
                }
                if !sharedModel.apps.contains(app) {
                    sharedModel.apps.append(app)
                }
                UserDefaults.lcShared().mutableArrayValue(forKey: "LCGuestURLSchemes")
                    .addObjects(from: app.appInfo.urlSchemes() as! [Any])
            }
            
        }
    }
    
    func launchAppWithBundleId(bundleId : String, container : String?, urlStr: String? = nil, forceJIT: Bool? = nil,
                               fromShare: Bool = false, shareStorage: String? = nil) async {
        if bundleId == "" {
            return
        }
        var appFound : LCAppModel? = nil
        var isFoundAppLocked = false
        let matchesShareStorage: (LCAppModel) -> Bool = { app in
            shareStorage == nil || shareStorage == (app.uiIsShared ? "shared" : "private")
        }
        for app in sharedModel.apps where matchesShareStorage(app) {
            if app.appInfo.relativeBundlePath == bundleId {
                appFound = app
                if app.appInfo.isLocked {
                    isFoundAppLocked = true
                }
                break
            }
        }
        if appFound == nil && (fromShare || !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding")) {
            for app in sharedModel.hiddenApps where matchesShareStorage(app) {
                if app.appInfo.relativeBundlePath == bundleId {
                    appFound = app
                    isFoundAppLocked = true
                    break
                }
            }
        }
        
        if appFound == nil && bundleId == "builtinSideStore" {
            appFound = LCAppModel(appInfo: BuiltInSideStoreAppInfo.shared)
        }
        
        if isFoundAppLocked && !fromShare && !sharedModel.isHiddenAppUnlocked {
            do {
                let result = try await LCUtils.authenticateUser()
                if !result {
                    return
                }
            } catch {
                errorInfo = error.localizedDescription
                errorShow = true
                return
            }
        }
        
        guard let appFound else {
            errorInfo = "lc.appList.appNotFoundError".loc
            errorShow = true
            return
        }

        do {
            if fromShare { appFound.delegate = self }
            let useExistingMultitaskHost = fromShare && MultitaskManager.isMultitasking()
            try await appFound.runApp(multitask: useExistingMultitaskHost ? true : nil,
                                      containerFolderName: container, bundleIdOverride: fromShare && bundleId == "builtinSideStore" ? bundleId : nil,
                                      urlStr: urlStr, forceJIT: forceJIT, stopMultitaskGuests: fromShare)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
        
    }
    
    func authenticateUser() async {
        if LCUtils.appGroupUserDefault.object(forKey: "LCRequireAuthenticationToShowHiddenApps") as? Bool == false {
            sharedModel.isHiddenAppUnlocked = true
            return
        }
        do {
            if !(try await LCUtils.authenticateUser()) {
                return
            }
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
            return
        }
    }
    
    func jitLaunch(appName: String, classicMode: UInt) async {
        await jitLaunch(withScript: "", appName: appName, classicMode: classicMode)
    }

    func jitLaunch(withScript script: String, appName: String, classicMode: UInt) async {
        await MainActor.run {
            jitLog = ""
        }
        let enableJITTask = Task {
            
            let _ = await LCUtils.askForJIT(withScript: script, appName: appName, classicMode: classicMode) { newMsg in
                Task { await MainActor.run {
                    self.jitLog += "\(newMsg)\n"
                }}
            }
            guard let _ = JITEnablerType(rawValue: LCUtils.appGroupUserDefault.integer(forKey: "LCJITEnablerType")) else {
                return
            }
        }
        guard let result = await jitAlert.open(), result else {
            UserDefaults.standard.removeObject(forKey: "selected")
            enableJITTask.cancel()
            return
        }
        LCSharedUtils.launchToGuestApp(withClassicMode: classicMode)

    }
    
    func jitLaunch(withPID pid: Int, withScript script: String? = nil, appName: String) async {
        await MainActor.run {
            let encodedData = script?.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)
                
            
            if let jitEnabler = JITEnablerType(rawValue: LCUtils.appGroupUserDefault.integer(forKey: "LCJITEnablerType")) {
                if jitEnabler == .StosDebug || jitEnabler == .StosDebugLC {
                    let encoded = encodedData.map { "&script=\($0)" } ?? ""
                    if jitEnabler == .StosDebugLC {
                        if let app = sharedModel.apps.first(where: { app in
                            return app.appInfo.urlSchemes().contains("stosdebug") &&
                            (sharedModel.multiLCStatus != 2 || app.appInfo.isShared)
                        }) {
                            if var url = URL(string: "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(appName)&pid=\(pid)&relaunchApp=false& forcePID=true\(encoded)") {
                                Task { await openWebView(urlString: url.absoluteString) }
                            }
                        } else {
                            errorInfo = "StosDebug is not found. Please install it first and switch it to shared app."
                            errorShow = true
                            return
                        }
                    } else {
                        if var url = URL(string: "stosdebug://enableJIT?bundleId=\(Bundle.main.bundleIdentifier!)&appName=\(appName)&pid=\(pid)&forcePID=true\(encoded)") {
                            UIApplication.shared.open(url)
                        }
                    }
                    return
                }
                
                let encoded = encodedData.map { "&script-data=\($0)" } ?? ""
                if let url = URL(string: "stikjit://enable-jit?bundle-id=\(Bundle.main.bundleIdentifier!)&pid=\(pid)\(encoded)") {
                    if jitEnabler == .StikJITLC {
                        if let app = sharedModel.apps.first(where: { app in
                            return app.appInfo.urlSchemes().contains("stikjit") &&
                            (sharedModel.multiLCStatus != 2 || app.appInfo.isShared)
                        }) {
                            Task { await openWebView(urlString: url.absoluteString) }
                        } else {
                            errorInfo = "StikDebug is not found. Please install it first and switch it to shared app."
                            errorShow = true
                            return
                        }
                    } else {
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
    }

    func showRunWhenMultitaskAlert() async -> Bool {
        return await runWhenMultitaskAlert.open() ?? false
    }
    
    func installMdm(data: Data) {
        safariViewURL = URL(string:"data:application/x-apple-aspen-config;base64,\(data.base64EncodedString())")!
        safariViewOpened = true
    }
    
    func openNavigationView(view: AnyView) {
        if springBoardMode {
            springBoardNavItem = LCSpringBoardNavItem(view: view)
        } else {
            navigateTo = view
            isNavigationActive = true
        }
    }
    
    func promptForGeneratedIconStyle() async -> GeneratedIconStyle? {
        if #available(iOS 18.0, *) {
            return await generatedIconStyleSelector.open()
        } else {
            return .Light
        }
        
    }
    
    func closeNavigationView() {
        isNavigationActive = false
        springBoardNavItem = nil
        navigateTo = nil
    }
    
    func copyError() {
        UIPasteboard.general.string = errorInfo
    }

    private func handleAppRequest() {
        guard let request = sharedModel.appRequest else { return }
        sharedModel.appRequest = nil
        switch request {
        case .open(let url):
            handleURL(url: url)
        case .install(let url):
            Task { await installFromUrl(urlStr: url.absoluteString) }
        }
    }
    
    func handleURL(url : URL, fromShare: Bool = false) {
        if LCSharedUtils.isReturnToLibraryURL(url) {
            receivePendingShare()
            return
        }
        if url.host == "guest-route" {
            Task { @MainActor in
                do { try await LCGuestURLRouting.open(url, delegate: self) }
                catch { errorInfo = error.localizedDescription; errorShow = true }
            }
            return
        }
        if url.isFileURL {
            if LCAppPlugins.extensions.contains(url.pathExtension.lowercased()) {
                receivePlugins([url])
                return
            }
            Task { await installFromUrl(urlStr: url.absoluteString) }
            return
        }
        
        if url.scheme == "sidestore" && UserDefaults.sideStoreExist() {
            UserDefaults.standard.setValue(url.absoluteString, forKey: "launchAppUrlScheme")
            LCUtils.openSideStore(delegate: self)
            return
        }
        
        if url.host == "open-web-page" || url.host == "open-url" {
            if let urlComponent = URLComponents(url: url, resolvingAgainstBaseURL: false), let queryItem = urlComponent.queryItems?.first {
                if queryItem.value?.isEmpty ?? true {
                    return
                }
                
                if let decodedData = Data(base64Encoded: queryItem.value ?? ""),
                   let decodedUrl = String(data: decodedData, encoding: .utf8) {
                    Task { await openWebView(urlString: decodedUrl) }
                }
            }
        } else if url.host == "livecontainer-launch" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var bundleId : String? = nil
                var containerName : String? = nil
                var forceJIT: Bool? = nil
                var urlStr: String? = nil
                var shareStorage: String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "bundle-name", let bundleId1 = queryItem.value {
                        bundleId = bundleId1
                    } else if queryItem.name == "container-folder-name", let containerName1 = queryItem.value {
                        containerName = containerName1
                    } else if fromShare && queryItem.name == "storage" {
                        shareStorage = queryItem.value
                    } else if queryItem.name == "jit", let forceJIT1 = queryItem.value {
                        if forceJIT1 == "true" {
                            forceJIT = true
                        } else if forceJIT1 == "false" {
                            forceJIT = false
                        }
                    } else if queryItem.name == "open-url" {
                        if let decodedData = Data(base64Encoded: queryItem.value ?? ""),
                           let decodedUrl = String(data: decodedData, encoding: .utf8) {
                            urlStr = decodedUrl
                        }
                    }
                }
                if let bundleId, bundleId != "ui"{
                    Task {
                        await launchAppWithBundleId(bundleId: bundleId, container: containerName, urlStr: urlStr,
                                                    forceJIT: forceJIT, fromShare: fromShare, shareStorage: shareStorage)
                    }
                }
            }
        } else if url.host == "import-plugin" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let value = components.queryItems?.first(where: { $0.name == "url" })?.value,
               let file = URL(string: value), file.isFileURL {
                receivePlugins([file], resolveShareBookmark: true)
            }
        } else if url.host == "install" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                var installUrl : String? = nil
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "url", let installUrl1 = queryItem.value {
                        installUrl = installUrl1
                    }
                }
                if let installUrl {
                    if fromShare, let file = URL(string: installUrl), file.isFileURL {
                        let folder = file.deletingLastPathComponent()
                        guard let root = LCSharedUtils.appGroupPath(),
                              folder.deletingLastPathComponent().resolvingSymlinksInPath() ==
                                  root.appendingPathComponent("Library/Caches/LCSharedIPAInbox").resolvingSymlinksInPath(),
                              UUID(uuidString: folder.lastPathComponent) != nil else { return }
                        Task {
                            defer { try? FileManager.default.removeItem(at: folder) }
                            await startInstallApp(file)
                        }
                    } else {
                        Task { await installFromUrl(urlStr: installUrl) }
                    }
                }
            }
        }
    }

    private func receivePlugins(_ urls: [URL], resolveShareBookmark: Bool = false) {
        guard sharedModel.multiLCStatus != 2 else {
            errorInfo = "lc.appList.manageInPrimaryTip".loc
            errorShow = true
            return
        }
        if urls.count == 1 && receivedPluginURL == urls.first { return }
        do {
            pluginImport = try LCPluginImportRequest(files: urls, resolveShareBookmark: resolveShareBookmark)
            receivedPluginURL = urls.count == 1 ? urls.first : nil
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }

    private func receivePendingPlugin() {
        guard sharedModel.multiLCStatus != 2 else { return }
        guard let value = LCUtils.appGroupUserDefault.string(forKey: "LCPluginPendingImportURL"),
              let url = URL(string: value) else { return }
        LCUtils.appGroupUserDefault.removeObject(forKey: "LCPluginPendingImportURL")
        receivePlugins([url], resolveShareBookmark: true)
    }

    private func receivePendingShare() {
        guard let url = LCSharedUtils.takePendingShareURL() else { return }
        sharedModel.selectedTab = "apps"
        handleURL(url: url, fromShare: true)
    }
    
}

extension View {
    func apply<V: View>(@ViewBuilder _ block: (Self) -> V) -> V { block(self) }
}

private func springBoardIconCornerRadius(for iconSize: CGFloat) -> CGFloat {
    if #available(iOS 26.0, *) {
        return iconSize * 0.2667
    } else {
        return iconSize * 0.225
    }
}

private struct LCSpringBoardNavItem: Identifiable {
    let id = UUID()
    let view: AnyView
}

private struct LCSpringBoardMenuRequest: Identifiable {
    let id = UUID()
    let globalAnchorRect: CGRect
    let menu: UIMenu
}

private struct LCSpringBoardIconContent: View {
    @ObservedObject var app: LCAppModel
    let uid: String
    let iconSize: CGFloat
    let labelFontSize: CGFloat
    let iconStyle: Int
    let colorScheme: ColorScheme
    let showLabel: Bool
    let useLightText: Bool
    let isLaunching: Bool
    let makeMenu: () -> UIMenu
    let onTap: () -> Void
    let onDragBegan: (String) -> Void
    let onDragEnded: () -> Void
    let onContextMenuChanged: (Bool) -> Void
    
    var body: some View {
        let isDark = iconStyle == 1 || (iconStyle == 2 && colorScheme == .dark)
        let uiImage = app.appInfo.springBoardIconIsDarkIcon(isDark) ?? app.appInfo.iconIsDarkIcon(isDark) ?? UIImage()
        let cornerRadius = springBoardIconCornerRadius(for: iconSize)
        let isSigning = app.isSigningInProgress
        let showLoading = isSigning || isLaunching || app.isAppRunning
        
        VStack(spacing: 6) {
            ZStack {
                LCSpringBoardIconInteractiveView(
                    image: uiImage,
                    iconSize: iconSize,
                    uid: uid,
                    makeMenu: makeMenu,
                    onTap: onTap,
                    onDragBegan: onDragBegan,
                    onDragEnded: onDragEnded,
                    onContextMenuChanged: onContextMenuChanged
                )
                .frame(width: iconSize, height: iconSize)
                
                if showLoading {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.black.opacity(0.48))
                        .frame(width: iconSize, height: iconSize)
                        .allowsHitTesting(false)
                    
                    if isSigning {
                        ZStack {
                            Circle()
                                .stroke(Color.white.opacity(0.28), lineWidth: 3)
                                .frame(width: iconSize * 0.48, height: iconSize * 0.48)
                            Circle()
                                .trim(from: 0, to: CGFloat(max(0.06, min(1.0, app.signProgress))))
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                .frame(width: iconSize * 0.48, height: iconSize * 0.48)
                                .rotationEffect(.degrees(-90))
                                .animation(.linear(duration: 0.15), value: app.signProgress)
                        }
                        .allowsHitTesting(false)
                    } else {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                            .allowsHitTesting(false)
                    }
                }
            }
            .background(
                GeometryReader { iconGeo in
                    Color.clear.preference(
                        key: LCSpringBoardFrameKey.self,
                        value: uid.isEmpty ? [:] : [uid: iconGeo.frame(in: .global)]
                    )
                }
            )
            
            if showLabel {
                Text(app.preferredDisplayName)
                    .font(.system(size: labelFontSize, weight: .medium))
                    .foregroundColor(useLightText ? .white : .primary)
                    .shadow(color: useLightText ? .black.opacity(0.55) : .clear, radius: 2, y: 1)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        onTap()
                    }
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct LCSpringBoardIconInteractiveView: UIViewRepresentable {
    let image: UIImage
    let iconSize: CGFloat
    let uid: String
    let makeMenu: () -> UIMenu
    let onTap: () -> Void
    let onDragBegan: (String) -> Void
    let onDragEnded: () -> Void
    let onContextMenuChanged: (Bool) -> Void
    
    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }
    
    func makeUIView(context: Context) -> IconHostView {
        let view = IconHostView(iconSize: iconSize)
        view.iconImageView.image = image
        view.onTap = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onTap()
        }
        
        let contextMenu = UIContextMenuInteraction(delegate: context.coordinator)
        view.addInteraction(contextMenu)
        
        let drag = UIDragInteraction(delegate: context.coordinator)
        drag.isEnabled = true
        view.addInteraction(drag)
        
        context.coordinator.hostView = view
        return view
    }
    
    func updateUIView(_ uiView: IconHostView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.hostView = uiView
        if uiView.iconImageView.image !== image {
            uiView.iconImageView.image = image
        }
        uiView.updateIconSize(iconSize)
    }
    
    final class IconHostView: UIView {
        let shadowContainerView = UIView()
        let iconClipView = UIView()
        let iconImageView = UIImageView()
        let pressDimView = UIView()
        var iconSize: CGFloat
        var onTap: (() -> Void)?
        var isInteractionActive = false
        private var isPressTracking = false
        private var pressStartPoint: CGPoint = .zero
        
        init(iconSize: CGFloat) {
            self.iconSize = iconSize
            super.init(frame: CGRect(origin: .zero, size: CGSize(width: iconSize, height: iconSize)))
            backgroundColor = .clear
            isMultipleTouchEnabled = false
            
            shadowContainerView.backgroundColor = .clear
            shadowContainerView.layer.shadowColor = UIColor.black.cgColor
            shadowContainerView.layer.shadowOpacity = 0.22
            shadowContainerView.layer.shadowRadius = 5
            shadowContainerView.layer.shadowOffset = CGSize(width: 0, height: 2)
            shadowContainerView.isUserInteractionEnabled = false
            addSubview(shadowContainerView)
            
            iconClipView.backgroundColor = .clear
            iconClipView.layer.cornerCurve = .continuous
            iconClipView.clipsToBounds = true
            shadowContainerView.addSubview(iconClipView)
            
            iconImageView.contentMode = .scaleAspectFill
            iconImageView.backgroundColor = .clear
            iconClipView.addSubview(iconImageView)
            
            pressDimView.backgroundColor = .black
            pressDimView.alpha = 0
            iconClipView.addSubview(pressDimView)
            
            updateIconSize(iconSize)
        }
        
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }
        
        private var lastLaidOutBounds: CGRect = .zero
        
        func updateIconSize(_ newSize: CGFloat) {
            guard abs(iconSize - newSize) > 0.01 else { return }
            iconSize = newSize
            let cornerRadius = springBoardIconCornerRadius(for: newSize)
            iconClipView.layer.cornerRadius = cornerRadius
            setNeedsLayout()
        }
        
        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds != lastLaidOutBounds else { return }
            lastLaidOutBounds = bounds
            shadowContainerView.frame = bounds
            iconClipView.frame = shadowContainerView.bounds
            iconImageView.frame = iconClipView.bounds
            pressDimView.frame = iconClipView.bounds
            let cornerRadius = springBoardIconCornerRadius(for: min(bounds.width, bounds.height))
            iconClipView.layer.cornerRadius = cornerRadius
            shadowContainerView.layer.shadowPath = UIBezierPath(roundedRect: bounds, cornerRadius: cornerRadius).cgPath
        }
        
        func setPressed(_ pressed: Bool, animated: Bool = true) {
            let targetAlpha: CGFloat = pressed ? 0.24 : 0.0
            let apply = {
                self.pressDimView.alpha = targetAlpha
            }
            if animated {
                UIView.animate(withDuration: pressed ? 0.06 : 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut], animations: apply)
            } else {
                UIView.performWithoutAnimation(apply)
            }
        }
        
        func setRestingShadowVisible(_ visible: Bool) {
            shadowContainerView.layer.shadowOpacity = visible ? 0.22 : 0.0
        }
        
        func cancelPress(animated: Bool = true) {
            isPressTracking = false
            setPressed(false, animated: animated)
        }
        
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesBegan(touches, with: event)
            guard let touch = touches.first else { return }
            isInteractionActive = false
            isPressTracking = true
            pressStartPoint = touch.location(in: self)
            setPressed(true, animated: true)
        }
        
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesMoved(touches, with: event)
            guard isPressTracking, let touch = touches.first else { return }
            let pt = touch.location(in: self)
            if hypot(pt.x - pressStartPoint.x, pt.y - pressStartPoint.y) > 12 {
                isPressTracking = false
                setPressed(false, animated: true)
            }
        }
        
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesEnded(touches, with: event)
            let shouldFireTap: Bool
            if isPressTracking && !isInteractionActive, let touch = touches.first {
                shouldFireTap = bounds.insetBy(dx: -12, dy: -12).contains(touch.location(in: self))
            } else {
                shouldFireTap = false
            }
            isPressTracking = false
            setPressed(false, animated: true)
            if shouldFireTap {
                onTap?()
            }
        }
        
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            super.touchesCancelled(touches, with: event)
            isPressTracking = false
            setPressed(false, animated: true)
        }
    }
    
    final class Coordinator: NSObject, UIContextMenuInteractionDelegate, UIDragInteractionDelegate {
        var parent: LCSpringBoardIconInteractiveView
        weak var hostView: IconHostView?
        
        init(parent: LCSpringBoardIconInteractiveView) {
            self.parent = parent
        }
        
        private func makeTargetedPreview() -> UITargetedPreview? {
            guard let view = hostView, view.iconClipView.window != nil else { return nil }
            let params = UIPreviewParameters()
            params.backgroundColor = .clear
            let cornerRadius = springBoardIconCornerRadius(for: min(view.iconClipView.bounds.width, view.iconClipView.bounds.height))
            params.visiblePath = UIBezierPath(roundedRect: view.iconClipView.bounds, cornerRadius: cornerRadius)
            return UITargetedPreview(view: view.iconClipView, parameters: params)
        }
        
        // MARK: - UIContextMenuInteractionDelegate (100% native iOS/iPadOS SpringBoard menu position & lift preview)
        
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
            hostView?.isInteractionActive = true
            hostView?.cancelPress(animated: true)
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                self?.parent.makeMenu()
            }
        }
        
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForHighlightingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
            return makeTargetedPreview()
        }
        
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willDisplayMenuFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
            parent.onContextMenuChanged(true)
            if let animator {
                animator.addAnimations { [weak self] in
                    self?.hostView?.pressDimView.alpha = 0
                    self?.hostView?.setRestingShadowVisible(false)
                }
            } else {
                hostView?.pressDimView.alpha = 0
                hostView?.setRestingShadowVisible(false)
            }
        }
        
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, previewForDismissingMenuWithConfiguration configuration: UIContextMenuConfiguration) -> UITargetedPreview? {
            return makeTargetedPreview()
        }
        
        func contextMenuInteraction(_ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?) {
            if let animator {
                animator.addAnimations { [weak self] in
                    self?.hostView?.setRestingShadowVisible(true)
                }
                animator.addCompletion { [weak self] in
                    self?.hostView?.isInteractionActive = false
                    self?.hostView?.setRestingShadowVisible(true)
                    self?.parent.onContextMenuChanged(false)
                }
            } else {
                hostView?.isInteractionActive = false
                hostView?.setRestingShadowVisible(true)
                parent.onContextMenuChanged(false)
            }
        }
        
        // MARK: - UIDragInteractionDelegate (native drag handoff directly from long-press or open context menu)
        
        func dragInteraction(_ interaction: UIDragInteraction, itemsForBeginning session: any UIDragSession) -> [UIDragItem] {
            guard !parent.uid.isEmpty else { return [] }
            hostView?.isInteractionActive = true
            hostView?.cancelPress(animated: true)
            let item = UIDragItem(itemProvider: NSItemProvider())
            item.localObject = parent.uid
            return [item]
        }
        
        func dragInteraction(_ interaction: UIDragInteraction, previewForLifting item: UIDragItem, session: any UIDragSession) -> UITargetedDragPreview? {
            guard let view = hostView, view.iconClipView.window != nil else { return nil }
            let params = UIDragPreviewParameters()
            params.backgroundColor = .clear
            let cornerRadius = springBoardIconCornerRadius(for: min(view.iconClipView.bounds.width, view.iconClipView.bounds.height))
            params.visiblePath = UIBezierPath(roundedRect: view.iconClipView.bounds, cornerRadius: cornerRadius)
            return UITargetedDragPreview(view: view.iconClipView, parameters: params)
        }
        
        func dragInteraction(_ interaction: UIDragInteraction, sessionWillBegin session: any UIDragSession) {
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            hostView?.setRestingShadowVisible(false)
            parent.onDragBegan(parent.uid)
        }
        
        func dragInteraction(_ interaction: UIDragInteraction, session: any UIDragSession, didEndWith operation: UIDropOperation) {
            hostView?.isInteractionActive = false
            hostView?.setRestingShadowVisible(true)
            parent.onDragEnded()
        }
        
        func dragInteraction(_ interaction: UIDragInteraction, prefersFullSizePreviewsFor session: any UIDragSession) -> Bool {
            true
        }
        
        func dragInteraction(_ interaction: UIDragInteraction, sessionAllowsMoveOperation session: any UIDragSession) -> Bool {
            true
        }
        
        func dragInteraction(_ interaction: UIDragInteraction, sessionIsRestrictedToDraggingApplication session: any UIDragSession) -> Bool {
            true
        }
    }
}

private struct LCSpringBoardFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private struct LCSpringBoardHostGestureBridge: UIViewRepresentable {
    @Binding var menuRequest: LCSpringBoardMenuRequest?
    var isPointOnApp: (CGPoint) -> Bool
    var iconGlobalFrame: (String) -> CGRect?
    var onBlankLongPress: (CGPoint) -> Void
    var onDragChanged: (String, CGPoint) -> Void
    var onDropPerformed: (String, CGPoint) -> Void
    var onDragEnded: () -> Void
    var onExternalURLDrop: (URL) -> Void
    var pullRefreshTriggerOffset: CGFloat
    var canPullToRefresh: () -> Bool
    var onPullRefreshChanged: (CGFloat) -> Void
    var onPullRefreshEnded: (Bool) -> Void
    
    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }
    
    func makeUIView(context: Context) -> BridgeView {
        let view = BridgeView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        context.coordinator.bridgeView = view
        view.onAttach = { [weak coordinator = context.coordinator] hostVC in
            coordinator?.attach(to: hostVC)
        }
        return view
    }
    
    func updateUIView(_ uiView: BridgeView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.bridgeView = uiView
        if let vc = uiView.owningViewController() {
            context.coordinator.attach(to: vc)
        }
        if let request = menuRequest {
            context.coordinator.presentNativeMenu(request)
        }
    }
    
    static func dismantleUIView(_ uiView: BridgeView, coordinator: Coordinator) {
        coordinator.detach()
    }
    
    final class BridgeView: UIView {
        var onAttach: ((UIViewController) -> Void)?
        
        func owningViewController() -> UIViewController? {
            var responder: UIResponder? = self
            while let next = responder?.next {
                if let vc = next as? UIViewController {
                    return vc
                }
                responder = next
            }
            return nil
        }
        
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, let vc = owningViewController() {
                onAttach?(vc)
            }
        }
    }
    
    final class Coordinator: NSObject, UIGestureRecognizerDelegate, UIDropInteractionDelegate {
        var parent: LCSpringBoardHostGestureBridge
        weak var bridgeView: UIView?
        private weak var attachedVC: UIViewController?
        private weak var attachedHost: UIView?
        private var blankLongPress: UILongPressGestureRecognizer?
        private var pullRefreshPan: UIPanGestureRecognizer?
        private var dropInteraction: UIDropInteraction?
        private var menuTriggerButton: UIButton?
        private var lastPresentedMenuId: UUID?
        private var panTouchStartTime: TimeInterval = 0
        private var panTouchStartGlobalPoint: CGPoint = .zero
        private var pullThresholdReached = false
        private var currentPullOffset: CGFloat = 0
        private let pullFeedback = UIImpactFeedbackGenerator(style: .medium)
        
        init(parent: LCSpringBoardHostGestureBridge) {
            self.parent = parent
        }
        
        func attach(to vc: UIViewController) {
            let host = vc.view!
            guard attachedHost !== host else { return }
            detach()
            
            let lp = UILongPressGestureRecognizer(target: self, action: #selector(handleBlankLongPress(_:)))
            lp.minimumPressDuration = 0.30
            lp.allowableMovement = 12
            lp.cancelsTouchesInView = true
            lp.delegate = self
            host.addGestureRecognizer(lp)
            
            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePullRefreshPan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.cancelsTouchesInView = true
            pan.delegate = self
            host.addGestureRecognizer(pan)
            
            let drop = UIDropInteraction(delegate: self)
            host.addInteraction(drop)
            
            attachedVC = vc
            attachedHost = host
            blankLongPress = lp
            pullRefreshPan = pan
            dropInteraction = drop
        }
        
        func detach() {
            if let lp = blankLongPress, let host = attachedHost {
                host.removeGestureRecognizer(lp)
            }
            if let pan = pullRefreshPan, let host = attachedHost {
                host.removeGestureRecognizer(pan)
            }
            if let drop = dropInteraction, let host = attachedHost {
                host.removeInteraction(drop)
            }
            menuTriggerButton?.removeFromSuperview()
            menuTriggerButton = nil
            blankLongPress = nil
            pullRefreshPan = nil
            dropInteraction = nil
            attachedHost = nil
            attachedVC = nil
        }
        
        func presentNativeMenu(_ request: LCSpringBoardMenuRequest) {
            guard lastPresentedMenuId != request.id,
                  let host = attachedHost,
                  let window = host.window else {
                return
            }
            lastPresentedMenuId = request.id
            
            menuTriggerButton?.removeFromSuperview()
            let converted = window.convert(request.globalAnchorRect, to: host)
            let button = UIButton(type: .system)
            button.backgroundColor = .clear
            button.alpha = 0.02
            button.showsMenuAsPrimaryAction = true
            button.frame = converted
            button.menu = request.menu
            host.addSubview(button)
            host.bringSubviewToFront(button)
            host.layoutIfNeeded()
            menuTriggerButton = button
            
            DispatchQueue.main.async {
                self.parent.menuRequest = nil
                if #available(iOS 17.4, *) {
                    button.performPrimaryAction()
                } else if let interaction = button.contextMenuInteraction {
                    let selector = NSSelectorFromString("_presentMenuAtLocation:")
                    if interaction.responds(to: selector) {
                        interaction.perform(selector, with: NSValue(cgPoint: CGPoint(x: converted.width / 2, y: converted.height / 2)))
                    }
                }
                DispatchQueue.main.async {
                    button.isUserInteractionEnabled = false
                }
            }
        }
        
        // MARK: - Blank-area long press & pull-to-refresh
        
        private func isInsideVirtualWindowsHost(_ view: UIView?) -> Bool {
            guard #available(iOS 16.0, *) else {
                return false
            }
            var candidate = view
            while let current = candidate {
                if current is VirtualWindowsHostView {
                    return true
                }
                candidate = current.superview
            }
            return false
        }
        
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard gestureRecognizer === pullRefreshPan else {
                return true
            }
            guard parent.canPullToRefresh(), !isInsideVirtualWindowsHost(touch.view) else {
                return false
            }
            panTouchStartTime = ProcessInfo.processInfo.systemUptime
            panTouchStartGlobalPoint = touch.window.map { touch.location(in: $0) } ?? .zero
            return true
        }
        
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let refView = bridgeView,
                  let window = refView.window,
                  attachedVC?.presentedViewController == nil else {
                return false
            }
            let globalPt = gestureRecognizer.location(in: window)
            let refGlobal = refView.convert(refView.bounds, to: window)
            guard refGlobal.contains(globalPt) else { return false }
            if gestureRecognizer === pullRefreshPan, let pan = gestureRecognizer as? UIPanGestureRecognizer {
                guard parent.canPullToRefresh(), let host = attachedHost else {
                    return false
                }
                if ProcessInfo.processInfo.systemUptime - panTouchStartTime > 0.25 && parent.isPointOnApp(panTouchStartGlobalPoint) {
                    return false
                }
                let translation = pan.translation(in: host)
                let velocity = pan.velocity(in: host)
                guard translation.y > 0 && translation.y > abs(translation.x) * 1.25 else {
                    return false
                }
                if abs(velocity.x) > 1 || abs(velocity.y) > 1 {
                    return velocity.y > 0 && velocity.y > abs(velocity.x) * 1.15
                }
                return true
            }
            // Stay completely out of the way when touching an app icon so native UIContextMenuInteraction + UIDragInteraction run unobstructed
            return !parent.isPointOnApp(globalPt)
        }
        
        @objc private func handlePullRefreshPan(_ pan: UIPanGestureRecognizer) {
            guard let host = attachedHost else { return }
            switch pan.state {
            case .began:
                pan.setTranslation(.zero, in: host)
                pullThresholdReached = false
                currentPullOffset = 0
                pullFeedback.prepare()
            case .changed:
                let rawY = max(0, pan.translation(in: host).y)
                let damped = rawY > 0 ? 110 * (1 - exp(-rawY / 135)) : 0
                currentPullOffset = damped
                let reached = damped >= parent.pullRefreshTriggerOffset
                if reached && !pullThresholdReached {
                    pullThresholdReached = true
                    pullFeedback.impactOccurred()
                } else if !reached && pullThresholdReached {
                    pullThresholdReached = false
                }
                parent.onPullRefreshChanged(damped)
            case .ended:
                let shouldTrigger = currentPullOffset >= parent.pullRefreshTriggerOffset
                pullThresholdReached = false
                currentPullOffset = 0
                parent.onPullRefreshEnded(shouldTrigger)
            case .cancelled, .failed:
                pullThresholdReached = false
                currentPullOffset = 0
                parent.onPullRefreshEnded(false)
            default:
                break
            }
        }
        
        @objc private func handleBlankLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let host = attachedHost, let window = host.window else { return }
            let globalPt = gesture.location(in: window)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            gesture.isEnabled = false
            gesture.isEnabled = true
            parent.onBlankLongPress(globalPt)
        }
        
        // MARK: - UIDropInteractionDelegate (120fps live reorder, edge page flip, Dock pin/unpin & external URL drop)
        
        func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
            if session.localDragSession != nil, (session.items.first?.localObject as? String) != nil {
                return true
            }
            return session.canLoadObjects(ofClass: URL.self)
        }
        
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
            if let host = attachedHost,
               let window = host.window,
               session.localDragSession != nil,
               let uid = session.items.first?.localObject as? String {
                let hostPt = session.location(in: host)
                let globalPt = host.convert(hostPt, to: window)
                parent.onDragChanged(uid, globalPt)
                let proposal = UIDropProposal(operation: .move)
                proposal.isPrecise = true
                return proposal
            }
            if session.canLoadObjects(ofClass: URL.self) {
                return UIDropProposal(operation: .copy)
            }
            return UIDropProposal(operation: .cancel)
        }
        
        func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
            if let host = attachedHost,
               let window = host.window,
               session.localDragSession != nil,
               let uid = session.items.first?.localObject as? String {
                let hostPt = session.location(in: host)
                let globalPt = host.convert(hostPt, to: window)
                parent.onDropPerformed(uid, globalPt)
                return
            }
            if session.canLoadObjects(ofClass: URL.self) {
                session.loadObjects(ofClass: URL.self) { [weak self] items in
                    if let url = items.first as? URL {
                        DispatchQueue.main.async {
                            self?.parent.onExternalURLDrop(url)
                        }
                    }
                }
            }
            parent.onDragEnded()
        }
        
        func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: any UIDropSession) {
            parent.onDragEnded()
        }
        
        func dropInteraction(_ interaction: UIDropInteraction, previewForDropping item: UIDragItem, withDefault defaultPreview: UITargetedDragPreview) -> UITargetedDragPreview? {
            guard let host = attachedHost,
                  let window = host.window,
                  let uid = item.localObject as? String,
                  let globalRect = parent.iconGlobalFrame(uid),
                  globalRect.width > 0, globalRect.height > 0 else {
                return nil
            }
            let targetRect = window.convert(globalRect, to: host)
            let target = UIDragPreviewTarget(container: host, center: CGPoint(x: targetRect.midX, y: targetRect.midY))
            return defaultPreview.retargetedPreview(with: target)
        }
    }
}
