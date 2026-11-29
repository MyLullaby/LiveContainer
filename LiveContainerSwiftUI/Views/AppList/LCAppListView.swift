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
    
    @ObservedObject private var wallpaperStore = LCWallpaperStore.shared
    @State private var springBoardPage = 0
    @State private var draggingApp: LCAppModel? = nil
    @State private var draggingAppId: String? = nil
    @State private var dragLocalPoint: CGPoint = .zero
    @State private var springBoardCellFrames: [String: CGRect] = [:]
    @State private var lastEdgeFlipTime: Date = .distantPast
    @State private var lastSwapTime: Date = .distantPast
    @State private var launchingAppId: String? = nil
    @State private var pressedAppId: String? = nil
    @State private var longPressEngagedAppId: String? = nil
    @StateObject private var springBoardGestureGate = LCSpringBoardGestureGate()
    @State private var nativeMenuRequest: LCSpringBoardMenuRequest? = nil
    @State private var springBoardRemarkApp: LCAppModel? = nil
    @State private var springBoardRemarkText: String = ""
    @State private var springBoardUninstallApp: LCAppModel? = nil
    @State private var springBoardSettingsSheet = false
    @State private var springBoardSourcesSheet = false
    @State private var springBoardTweaksSheet = false
    @State private var springBoardWallpaperSheet = false
    @State private var springBoardNavSheet = false
    
    @State private var isViewAppeared = false
    
    @ObservedObject var searchContext: SearchContext = SearchContext()
    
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
                app.appInfo.bundleIdentifier()!.localizedCaseInsensitiveContains(searchContext.debouncedQuery)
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
                app.appInfo.bundleIdentifier()!.localizedCaseInsensitiveContains(searchContext.debouncedQuery)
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
                
                guard sharedModel.selectedTab == .apps, let link = sharedModel.deepLink else { return }
                sharedModel.deepLink = nil
                handleURL(url: link)
                isViewAppeared = true
            }
        }
        .onChange(of: sharedModel.deepLink) { link in
            guard sharedModel.selectedTab == .apps, let link else { return }
            sharedModel.deepLink = nil
            handleURL(url: link)
        }
        .onForeground { receivePendingPlugin() }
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
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.InstallAppNotification)) { obj in
            if let obj2 = obj.object as? [String: Any], let installUrl = obj2["url"] as? URL {
                Task { await installFromUrl(urlStr: installUrl.absoluteString) }
            }
        }
        .sheet(isPresented: $springBoardSettingsSheet) {
            LCSettingsView()
                .environmentObject(sharedModel)
                .environmentObject(downloadHelper)
        }
        .sheet(isPresented: $springBoardSourcesSheet, onDismiss: {
            if sharedModel.selectedTab == .sources {
                sharedModel.selectedTab = .apps
            }
        }) {
            LCSourcesView()
                .environmentObject(sharedModel)
                .environmentObject(downloadHelper)
                .onAppear {
                    sharedModel.selectedTab = .sources
                }
                .onChange(of: sharedModel.selectedTab) { tab in
                    if tab == .apps {
                        springBoardSourcesSheet = false
                    }
                }
        }
        .sheet(isPresented: $springBoardTweaksSheet) {
            LCTweaksView()
                .environmentObject(sharedModel)
                .environmentObject(downloadHelper)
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
        .sheet(isPresented: $springBoardNavSheet, onDismiss: {
            navigateTo = nil
        }) {
            NavigationView {
                Group {
                    if let navigateTo {
                        navigateTo
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("lc.common.done".loc) {
                            springBoardNavSheet = false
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
                    uninstallSpringBoardApp(app)
                }
                springBoardUninstallApp = nil
            }
            Button("lc.common.cancel".loc, role: .cancel) {
                springBoardUninstallApp = nil
            }
        } message: {
            Text("lc.appBanner.confirmUninstallMsg %@".localizeWithFormat(springBoardUninstallApp?.preferredDisplayName ?? ""))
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
            let cols = max(4, Int((availableWidth + colSpacing) / (minColWidth + colSpacing)))
            let topInset: CGFloat = isRegular ? 18 : 12
            let dockReserved: CGFloat = iconSize + 24
            let dotsReserved: CGFloat = 24
            let availableGridHeight = max(120, geo.size.height - topInset - dockReserved - dotsReserved - 16)
            let rowStep: CGFloat = cellHeight + rowSpacing
            let rows = max(2, Int(availableGridHeight / rowStep))
            let pageCapacity = max(1, cols * rows)
            let allApps = springBoardAllApps
            let layout = sharedAppSortManager.reconciledSpringBoardLayout(for: allApps, pageCapacity: pageCapacity)
            let isDragging = draggingAppId != nil
            let totalPages = isDragging && !allApps.isEmpty ? max(1, layout.pages.count) + 1 : max(1, layout.pages.count)
            let columns = Array(repeating: GridItem(.flexible(), spacing: colSpacing, alignment: .top), count: cols)
            let containerGlobalFrame = geo.frame(in: .global)
            // Place anchor near the top edge of where a ~320pt menu should sit so UIKit expands it centered on screen
            let centeredMenuTopY = max(containerGlobalFrame.minY + 80, containerGlobalFrame.midY - 160)
            let centerMenuGlobalAnchor = CGRect(x: containerGlobalFrame.midX - 2, y: centeredMenuTopY, width: 4, height: 4)
            
            ZStack {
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
                    if installprogressVisible {
                        HStack(spacing: 8) {
                            ProgressView(value: Double(installProgressPercentage))
                                .tint(wallpaperStore.useLightText ? .white : .accentColor)
                        }
                        .padding(.horizontal, 20)
                        .padding(.top, 8)
                    } else {
                        Spacer().frame(height: topInset)
                    }
                    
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
                                    .fill((wallpaperStore.useLightText ? Color.white : Color.primary).opacity(springBoardPage == idx ? 0.95 : 0.32))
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
                    
                    // Transparent borderless Dock (up to 4 pinned apps, NO frosted box)
                    if !layout.dock.isEmpty || isDragging {
                        springBoardDock(
                            dockApps: layout.dock,
                            iconSize: iconSize,
                            labelFontSize: labelFontSize,
                            cellHeight: cellHeight,
                            isRegular: isRegular,
                            isDragging: isDragging
                        )
                    } else {
                        Spacer().frame(height: 16)
                    }
                }
                
                // Floating dragged icon following finger at 120fps
                if let draggingApp {
                    LCSpringBoardIconContent(
                        app: draggingApp,
                        iconSize: iconSize,
                        labelFontSize: labelFontSize,
                        iconStyle: iconStyle,
                        colorScheme: colorScheme,
                        showLabel: false,
                        useLightText: wallpaperStore.useLightText,
                        isPressed: false,
                        isLongPressing: false,
                        isLaunching: false
                    )
                    .scaleEffect(1.14)
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
                    .position(dragLocalPoint)
                    .allowsHitTesting(false)
                    .zIndex(999)
                }
                
                // Host-level touch-down & long-press bridge (unified window/global coordinates):
                // - Touch-down on app -> instant press-down animation on that exact icon
                // - Long-press app (0.26s) -> icon lifts; drag (>8pt) to reorder/page/dock, or keep holding (0.46s) / release to pop native UIMenu
                // - Long-press blank area (0.26s) -> native UIMenu centered on screen
                LCSpringBoardHostGestureBridge(
                    menuRequest: $nativeMenuRequest,
                    gestureGate: springBoardGestureGate,
                    hitTestAppId: { globalPt in
                        let visiblePageApps = springBoardPage < layout.pages.count ? layout.pages[springBoardPage] : []
                        let visibleIds = Set((visiblePageApps + layout.dock).compactMap { sharedAppSortManager.getUniqueIdentifier(for: $0) })
                        for (uid, rect) in springBoardCellFrames where visibleIds.contains(uid) {
                            if rect.width > 0, rect.height > 0,
                               rect.maxX > containerGlobalFrame.minX, rect.minX < containerGlobalFrame.maxX,
                               rect.insetBy(dx: -8, dy: -8).contains(globalPt) {
                                return uid
                            }
                        }
                        return nil
                    },
                    onPressedChanged: { uid in
                        if pressedAppId != uid {
                            pressedAppId = uid
                        }
                    },
                    onLongPressEngagedChanged: { uid in
                        if longPressEngagedAppId != uid {
                            longPressEngagedAppId = uid
                        }
                    },
                    onBlankLongPress: { _ in
                        nativeMenuRequest = LCSpringBoardMenuRequest(
                            globalAnchorRect: centerMenuGlobalAnchor,
                            menu: makeNativeCenterMenu()
                        )
                    },
                    onAppLongPressMenu: { uid in
                        guard let app = allApps.first(where: { sharedAppSortManager.getUniqueIdentifier(for: $0) == uid }) else { return }
                        let rect = springBoardCellFrames[uid] ?? centerMenuGlobalAnchor
                        nativeMenuRequest = LCSpringBoardMenuRequest(
                            globalAnchorRect: rect,
                            menu: makeNativeAppMenu(for: app)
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
                                dockReserved: dockReserved,
                                allApps: allApps,
                                pageCapacity: pageCapacity,
                                totalPages: max(1, layout.pages.count) + 1
                            )
                        }
                    },
                    onDragEnded: {
                        handleSpringBoardDragEnded()
                    }
                )
                .allowsHitTesting(false)
            }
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
        dockReserved: CGFloat,
        allApps: [LCAppModel],
        pageCapacity: Int,
        totalPages: Int
    ) {
        if draggingAppId != uid {
            draggingApp = app
            draggingAppId = uid
        }
        dragLocalPoint = localPt
        
        let now = Date()
        let dockHitTop = containerSize.height - dockReserved
        if localPt.y >= dockHitTop {
            guard now.timeIntervalSince(lastSwapTime) > 0.12 else { return }
            let dockCount = sharedAppSortManager.dockAppIds.count
            if !sharedAppSortManager.dockAppIds.contains(uid) {
                if dockCount < 4 {
                    lastSwapTime = now
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                        sharedAppSortManager.pinToDock(uniqueId: uid)
                    }
                }
            } else if dockCount > 1 {
                let slotWidth = containerSize.width / CGFloat(max(1, dockCount))
                let targetIdx = min(max(0, Int(localPt.x / slotWidth)), dockCount - 1)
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
        
        // Edge auto-flip when dragging near left/right edge
        if localPt.x < 34, springBoardPage > 0, now.timeIntervalSince(lastEdgeFlipTime) > 0.55 {
            lastEdgeFlipTime = now
            withAnimation(.easeInOut(duration: 0.25)) {
                springBoardPage -= 1
            }
            return
        }
        if localPt.x > containerSize.width - 34, springBoardPage < totalPages - 1, now.timeIntervalSince(lastEdgeFlipTime) > 0.55 {
            lastEdgeFlipTime = now
            withAnimation(.easeInOut(duration: 0.25)) {
                springBoardPage += 1
            }
            return
        }
        
        guard now.timeIntervalSince(lastSwapTime) > 0.12 else { return }
        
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
            draggingApp = nil
            draggingAppId = nil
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
            iconSize: iconSize,
            labelFontSize: labelFontSize,
            iconStyle: iconStyle,
            colorScheme: colorScheme,
            showLabel: showLabel,
            useLightText: wallpaperStore.useLightText,
            isPressed: pressedAppId == uid,
            isLongPressing: longPressEngagedAppId == uid,
            isLaunching: launchingAppId == uid
        )
        .opacity(isDraggingThis ? 0.0 : 1.0)
        .frame(height: showLabel ? cellHeight : (iconSize + 12))
        .contentShape(Rectangle())
        .onTapGesture {
            guard !springBoardGestureGate.suppressLaunchForCurrentTouch,
                  CACurrentMediaTime() - springBoardGestureGate.lastLongPressEndedAt > 0.25,
                  launchingAppId != uid,
                  draggingAppId == nil,
                  longPressEngagedAppId == nil else { return }
            pressedAppId = nil
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            Task { await launchSpringBoardApp(app, uid: uid) }
        }
        .background(
            GeometryReader { cellGeo in
                Color.clear.preference(
                    key: LCSpringBoardFrameKey.self,
                    value: uid.isEmpty ? [:] : [uid: cellGeo.frame(in: .global)]
                )
            }
        )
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
        let canPin = inDock || sharedAppSortManager.dockAppIds.count < 4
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
                springBoardSourcesSheet = true
            })
            featureActions.append(UIAction(title: "lc.tabView.tweaks".loc, image: UIImage(systemName: "wrench.and.screwdriver")) { _ in
                springBoardTweaksSheet = true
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
                springBoardSettingsSheet = true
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
    
    private func uninstallSpringBoardApp(_ app: LCAppModel) {
        do {
            guard let bundlePath = app.appInfo.bundlePath() else {
                throw CocoaError(.fileNoSuchFile)
            }
            try FileManager.default.removeItem(atPath: bundlePath)
            sharedAppSortManager.unpinFromDock(app)
            removeApp(app: app)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
    
    private func springBoardDock(
        dockApps: [LCAppModel],
        iconSize: CGFloat,
        labelFontSize: CGFloat,
        cellHeight: CGFloat,
        isRegular: Bool,
        isDragging: Bool
    ) -> some View {
        HStack(spacing: isRegular ? 28 : 16) {
            ForEach(dockApps, id: \.self) { app in
                let uid = sharedAppSortManager.getUniqueIdentifier(for: app) ?? ""
                springBoardAppCell(
                    app: app,
                    uid: uid,
                    iconSize: iconSize,
                    labelFontSize: labelFontSize,
                    cellHeight: cellHeight,
                    showLabel: false
                )
                .frame(width: iconSize + (isRegular ? 18 : 12))
            }
            if isDragging && dockApps.count < 4 {
                RoundedRectangle(cornerRadius: iconSize * 0.225, style: .continuous)
                    .strokeBorder(
                        (wallpaperStore.useLightText ? Color.white : Color.primary).opacity(0.35),
                        style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                    )
                    .frame(width: iconSize, height: iconSize)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: iconSize + 14)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .background(Color.clear)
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
        do {
            self.installprogressVisible = true
            try await installIpaFile(fileUrl)
            try FileManager.default.removeItem(at: fileUrl)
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

        var appRelativePath = "\(newAppInfo.bundleIdentifier()!.sanitizeNonACSII()).app"
        var outputFolder = LCPath.bundlePath.appendingPathComponent(appRelativePath)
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
            if sameBundleIdApp.count > 0 && !sharedModel.isHiddenAppUnlocked {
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
            
            if let appToReplace = installOptionChosen.appToReplace, appToReplace.uiIsShared {
                outputFolder = LCPath.lcGroupBundlePath.appendingPathComponent(installOptionChosen.nameOfFolderToInstall)
            } else {
                outputFolder = LCPath.bundlePath.appendingPathComponent(installOptionChosen.nameOfFolderToInstall)
            }
            appRelativePath = installOptionChosen.nameOfFolderToInstall
            appToReplace = installOptionChosen.appToReplace
        }
        if let appToReplace {
            for container in appToReplace.appInfo.containers {
                if LCSharedUtils.getContainerUsingLCScheme(withFolderName: container.folderName) != nil {
                    throw LCPluginError("应用仍在运行，请退出后再覆盖安装。")
                }
            }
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
        finalNewApp.installationDate = Date.now
        finalNewApp.relativeBundlePath = appRelativePath
        if appToReplace?.uiDontSign ?? false || LCUtils.appGroupUserDefault.bool(forKey: "LCDontSignApp") {
            finalNewApp.dontSign = true
        }
        if let appToReplace, !(appToReplace.appInfo is BuiltInSideStoreAppInfo),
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
        if appToReplace != nil {
            try LCPluginPreparation.commit(staged: stagedApp, to: outputFolder)
        } else {
            try fm.moveItem(at: stagedApp, to: outputFolder)
        }
        finalNewApp.setBundlePath(outputFolder.path)

        
        DispatchQueue.main.async {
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
    
    func launchAppWithBundleId(bundleId : String, container : String?, urlStr: String? = nil, forceJIT: Bool? = nil) async {
        if bundleId == "" {
            return
        }
        var appFound : LCAppModel? = nil
        var isFoundAppLocked = false
        for app in sharedModel.apps {
            if app.appInfo.relativeBundlePath == bundleId {
                appFound = app
                if app.appInfo.isLocked {
                    isFoundAppLocked = true
                }
                break
            }
        }
        if appFound == nil && !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
            for app in sharedModel.hiddenApps {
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
        
        if isFoundAppLocked && !sharedModel.isHiddenAppUnlocked {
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
            try await appFound.runApp(multitask: nil, containerFolderName: container, urlStr: urlStr, forceJIT: forceJIT)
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

    func showRunWhenMultitaskAlert() async -> Bool? {
        return await runWhenMultitaskAlert.open()
    }
    
    func installMdm(data: Data) {
        safariViewURL = URL(string:"data:application/x-apple-aspen-config;base64,\(data.base64EncodedString())")!
        safariViewOpened = true
    }
    
    func openNavigationView(view: AnyView) {
        navigateTo = view
        if springBoardMode {
            springBoardNavSheet = true
        } else {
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
        springBoardNavSheet = false
        navigateTo = nil
    }
    
    func copyError() {
        UIPasteboard.general.string = errorInfo
    }
    
    func handleURL(url : URL) {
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
                for queryItem in components.queryItems ?? [] {
                    if queryItem.name == "bundle-name", let bundleId1 = queryItem.value {
                        bundleId = bundleId1
                    } else if queryItem.name == "container-folder-name", let containerName1 = queryItem.value {
                        containerName = containerName1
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
                    Task { await launchAppWithBundleId(bundleId: bundleId, container: containerName, urlStr: urlStr, forceJIT: forceJIT) }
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
                    Task { await installFromUrl(urlStr: installUrl) }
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
    
}

extension View {
    func apply<V: View>(@ViewBuilder _ block: (Self) -> V) -> V { block(self) }
}

private final class LCSpringBoardGestureGate: ObservableObject {
    var suppressLaunchForCurrentTouch: Bool = false
    var lastLongPressEndedAt: CFTimeInterval = 0
}

private struct LCSpringBoardMenuRequest: Identifiable {
    let id = UUID()
    let globalAnchorRect: CGRect
    let menu: UIMenu
}

private struct LCSpringBoardIconContent: View {
    @ObservedObject var app: LCAppModel
    let iconSize: CGFloat
    let labelFontSize: CGFloat
    let iconStyle: Int
    let colorScheme: ColorScheme
    let showLabel: Bool
    let useLightText: Bool
    let isPressed: Bool
    let isLongPressing: Bool
    let isLaunching: Bool
    
    var body: some View {
        let isDark = iconStyle == 1 || (iconStyle == 2 && colorScheme == .dark)
        let uiImage = app.appInfo.iconIsDarkIcon(isDark) ?? UIImage()
        let cornerRadius = iconSize * 0.225
        let isSigning = app.isSigningInProgress
        let showLoading = isSigning || isLaunching || app.isAppRunning
        let currentScale: CGFloat = isLongPressing ? 1.08 : (isPressed ? 0.90 : 1.0)
        
        VStack(spacing: 6) {
            ZStack {
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFit()
                    .frame(width: iconSize, height: iconSize)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .shadow(
                        color: .black.opacity(isLongPressing ? 0.34 : 0.22),
                        radius: isLongPressing ? 10 : 5,
                        y: isLongPressing ? 5 : 2
                    )
                
                if isPressed && !isLongPressing && !showLoading {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.black.opacity(0.28))
                        .frame(width: iconSize, height: iconSize)
                }
                
                if showLoading {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(Color.black.opacity(0.48))
                        .frame(width: iconSize, height: iconSize)
                    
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
                    } else {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .tint(.white)
                    }
                }
            }
            .scaleEffect(currentScale)
            .animation(.easeOut(duration: isPressed ? 0.07 : 0.16), value: isPressed)
            .animation(.spring(response: 0.22, dampingFraction: 0.72), value: isLongPressing)
            
            if showLabel {
                Text(app.preferredDisplayName)
                    .font(.system(size: labelFontSize, weight: .medium))
                    .foregroundColor(useLightText ? .white : .primary)
                    .shadow(color: useLightText ? .black.opacity(0.55) : .clear, radius: 2, y: 1)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

private struct LCSpringBoardFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

private final class LCTouchDownGestureRecognizer: UIGestureRecognizer {
    var onTouchBegan: ((CGPoint) -> Void)?
    var onTouchMoved: ((CGPoint) -> Void)?
    var onTouchFinished: (() -> Void)?
    
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard touches.count == 1, let touch = touches.first, let window = view?.window else { return }
        onTouchBegan?(touch.location(in: window))
    }
    
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        guard let touch = touches.first, let window = view?.window else { return }
        onTouchMoved?(touch.location(in: window))
    }
    
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        onTouchFinished?()
        state = .failed
    }
    
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        onTouchFinished?()
        state = .failed
    }
}

private struct LCSpringBoardHostGestureBridge: UIViewRepresentable {
    @Binding var menuRequest: LCSpringBoardMenuRequest?
    var gestureGate: LCSpringBoardGestureGate
    var hitTestAppId: (CGPoint) -> String?
    var onPressedChanged: (String?) -> Void
    var onLongPressEngagedChanged: (String?) -> Void
    var onBlankLongPress: (CGPoint) -> Void
    var onAppLongPressMenu: (String) -> Void
    var onDragChanged: (String, CGPoint) -> Void
    var onDragEnded: () -> Void
    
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
    
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: LCSpringBoardHostGestureBridge
        weak var bridgeView: UIView?
        private weak var attachedVC: UIViewController?
        private weak var attachedHost: UIView?
        private var longPress: UILongPressGestureRecognizer?
        private var touchDown: LCTouchDownGestureRecognizer?
        private var menuTriggerButton: UIButton?
        private var lastPresentedMenuId: UUID?
        private var pressedStartGlobalPoint: CGPoint = .zero
        private var startGlobalPoint: CGPoint = .zero
        private var pendingAppId: String? = nil
        private var activeDragId: String? = nil
        private var pendingMenuWorkItem: DispatchWorkItem?
        private var disabledScrollViews: [UIScrollView] = []
        
        init(parent: LCSpringBoardHostGestureBridge) {
            self.parent = parent
        }
        
        func attach(to vc: UIViewController) {
            let host = vc.view!
            guard attachedHost !== host else { return }
            detach()
            let lp = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
            lp.minimumPressDuration = 0.26
            lp.allowableMovement = 12
            lp.cancelsTouchesInView = true
            lp.delegate = self
            host.addGestureRecognizer(lp)
            
            let td = LCTouchDownGestureRecognizer()
            td.cancelsTouchesInView = false
            td.delaysTouchesBegan = false
            td.delaysTouchesEnded = false
            td.delegate = self
            td.onTouchBegan = { [weak self] globalPt in
                guard let self else { return }
                self.parent.gestureGate.suppressLaunchForCurrentTouch = false
                guard let refView = self.bridgeView,
                      let window = refView.window,
                      self.attachedVC?.presentedViewController == nil else {
                    return
                }
                let refGlobal = refView.convert(refView.bounds, to: window)
                guard refGlobal.contains(globalPt) else { return }
                if let uid = self.parent.hitTestAppId(globalPt) {
                    self.pressedStartGlobalPoint = globalPt
                    self.parent.onPressedChanged(uid)
                }
            }
            td.onTouchMoved = { [weak self] globalPt in
                guard let self else { return }
                if hypot(globalPt.x - self.pressedStartGlobalPoint.x, globalPt.y - self.pressedStartGlobalPoint.y) > 12 {
                    self.parent.onPressedChanged(nil)
                }
            }
            td.onTouchFinished = { [weak self] in
                self?.parent.onPressedChanged(nil)
            }
            host.addGestureRecognizer(td)
            
            attachedVC = vc
            attachedHost = host
            longPress = lp
            touchDown = td
        }
        
        func detach() {
            cancelPendingMenuTimer()
            restoreScrollViews()
            if let lp = longPress, let host = attachedHost {
                host.removeGestureRecognizer(lp)
            }
            if let td = touchDown, let host = attachedHost {
                host.removeGestureRecognizer(td)
            }
            menuTriggerButton?.removeFromSuperview()
            menuTriggerButton = nil
            longPress = nil
            touchDown = nil
            attachedHost = nil
            attachedVC = nil
        }
        
        private func cancelPendingMenuTimer() {
            pendingMenuWorkItem?.cancel()
            pendingMenuWorkItem = nil
        }
        
        private func resetLongPress() {
            guard let lp = longPress else { return }
            lp.isEnabled = false
            lp.isEnabled = true
        }
        
        func presentNativeMenu(_ request: LCSpringBoardMenuRequest) {
            guard lastPresentedMenuId != request.id,
                  let host = attachedHost,
                  let window = host.window else {
                return
            }
            lastPresentedMenuId = request.id
            parent.onPressedChanged(nil)
            parent.onLongPressEngagedChanged(nil)
            
            // Convert directly from window/global coordinates to host coordinates (0-pixel offset)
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
        
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === touchDown {
                return true
            }
            guard let refView = bridgeView,
                  let window = refView.window,
                  attachedVC?.presentedViewController == nil else {
                return false
            }
            let globalPt = gestureRecognizer.location(in: window)
            let refGlobal = refView.convert(refView.bounds, to: window)
            return refGlobal.contains(globalPt)
        }
        
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === touchDown || otherGestureRecognizer === touchDown {
                return true
            }
            return false
        }
        
        private func disableScrollViews(in root: UIView) {
            guard disabledScrollViews.isEmpty else { return }
            var stack: [UIView] = [root]
            while let current = stack.popLast() {
                if let sv = current as? UIScrollView, sv.isScrollEnabled {
                    sv.isScrollEnabled = false
                    disabledScrollViews.append(sv)
                }
                stack.append(contentsOf: current.subviews)
            }
        }
        
        private func restoreScrollViews() {
            for sv in disabledScrollViews {
                sv.isScrollEnabled = true
            }
            disabledScrollViews.removeAll()
        }
        
        @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard let host = attachedHost, let window = host.window else { return }
            let globalPt = gesture.location(in: window)
            switch gesture.state {
            case .began:
                cancelPendingMenuTimer()
                parent.gestureGate.suppressLaunchForCurrentTouch = true
                parent.gestureGate.lastLongPressEndedAt = CACurrentMediaTime()
                parent.onPressedChanged(nil)
                startGlobalPoint = globalPt
                pendingAppId = nil
                activeDragId = nil
                if let uid = parent.hitTestAppId(globalPt) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    pendingAppId = uid
                    parent.onLongPressEngagedChanged(uid)
                    // Auto-pop native menu while finger is still held still (true iOS/iPadOS SpringBoard behavior)
                    let workItem = DispatchWorkItem { [weak self] in
                        guard let self, self.pendingAppId == uid, self.activeDragId == nil else { return }
                        self.pendingAppId = nil
                        self.pendingMenuWorkItem = nil
                        self.parent.onLongPressEngagedChanged(nil)
                        self.parent.gestureGate.lastLongPressEndedAt = CACurrentMediaTime()
                        self.resetLongPress()
                        self.parent.onAppLongPressMenu(uid)
                    }
                    pendingMenuWorkItem = workItem
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.20, execute: workItem)
                } else {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    resetLongPress()
                    parent.onBlankLongPress(globalPt)
                }
            case .changed:
                if let uid = activeDragId {
                    parent.onDragChanged(uid, globalPt)
                } else if let uid = pendingAppId {
                    if hypot(globalPt.x - startGlobalPoint.x, globalPt.y - startGlobalPoint.y) > 8 {
                        cancelPendingMenuTimer()
                        activeDragId = uid
                        pendingAppId = nil
                        parent.onLongPressEngagedChanged(nil)
                        disableScrollViews(in: host)
                        parent.onDragChanged(uid, globalPt)
                    }
                }
            case .ended:
                cancelPendingMenuTimer()
                restoreScrollViews()
                parent.onLongPressEngagedChanged(nil)
                parent.gestureGate.lastLongPressEndedAt = CACurrentMediaTime()
                if activeDragId != nil {
                    activeDragId = nil
                    parent.onDragEnded()
                } else if let uid = pendingAppId {
                    pendingAppId = nil
                    parent.onAppLongPressMenu(uid)
                }
            case .cancelled, .failed:
                cancelPendingMenuTimer()
                restoreScrollViews()
                pendingAppId = nil
                parent.onLongPressEngagedChanged(nil)
                parent.gestureGate.lastLongPressEndedAt = CACurrentMediaTime()
                if activeDragId != nil {
                    activeDragId = nil
                    parent.onDragEnded()
                }
            default:
                break
            }
        }
    }
}
