//
//  SwiftUIView.swift
//
//  Created by s s on 2024/8/23.
//

import SwiftUI
@preconcurrency import WebKit

struct LCWebView: View {
    @StateObject private var webView = LCWebViewSession()
    @State private var didAppear = false
    
    @Binding var url : URL
    @Binding var isPresent: Bool
    @State private var loadStatus = 0.0
    @State private var uiLoadStatus = 0.0
    @State private var pageTitle = ""
    @State private var pageURL: URL?
    @State private var canGoBack = false
    @State private var canGoForward = false
    @State private var isLoading = false
    @State private var showShareSheet = false
    
    @StateObject private var runAppAlert = YesNoHelper()
    @State private var runAppAlertMsg = ""
    
    @StateObject private var installAppAlert = YesNoHelper()
    @State private var installAppAlertMsg = ""
    
    @State private var errorShow = false
    @State private var errorInfo = ""
    
    @EnvironmentObject private var sharedModel : SharedModel

    private let navigationBarHeight: CGFloat = 60
    private let bottomBarHeight: CGFloat = 64
    
    var itmsServicesHandler: ((String) async -> Void)?
    
    init(url: Binding<URL>, isPresent: Binding<Bool>, itmsServicesHandler: ((String) async -> Void)? = nil) {
        self._url = url
        self._isPresent = isPresent
        self.itmsServicesHandler = itmsServicesHandler
    }
    
    var body: some View {
        
        GeometryReader { geometry in
            ZStack {
                // Extend the web view itself under the bars and the home indicator.
                // Scroll insets keep the first and last page content reachable.
                WebView(session: webView, contentInsets: UIEdgeInsets(
                    top: geometry.safeAreaInsets.top + navigationBarHeight,
                    left: geometry.safeAreaInsets.leading,
                    bottom: geometry.safeAreaInsets.bottom + bottomBarHeight,
                    right: geometry.safeAreaInsets.trailing
                ))
                .ignoresSafeArea(.container)

                VStack(spacing: 0) {
                    navigationBar
                    Spacer(minLength: 0)
                    bottomBar
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .background(Color(.systemBackground))
        .onAppear {
            if webView.delegate == nil { onViewAppear() }
            if !didAppear {
                didAppear = true
                webView.loadURL(url: url)
            }
        }
        .sheet(isPresented: $showShareSheet) {
            ActivityViewController(activityItems: [currentURL])
        }
        .alert("lc.webView.runApp".loc, isPresented: $runAppAlert.show) {
            Button("lc.appBanner.run".loc, action: {
                runAppAlert.close(result: true)
            })
            Button("lc.common.cancel".loc, role: .cancel, action: {
                runAppAlert.close(result: false)
            })
        } message: {
            Text(runAppAlertMsg)
        }
        .alert("lc.webView.installApp".loc, isPresented: $installAppAlert.show) {
            Button("lc.common.install".loc, action: {
                installAppAlert.close(result: true)
            })
            Button("lc.common.cancel".loc, role: .cancel, action: {
                installAppAlert.close(result: false)
            })
        } message: {
            Text(installAppAlertMsg)
        }
        
        .alert("lc.common.error".loc, isPresented: $errorShow) {
            Button("lc.common.ok".loc, action: {
            })
        } message: {
            Text(errorInfo)
        }
        
    }
    
    private var currentURL: URL {
        pageURL ?? url
    }

    private var navigationBar: some View {
        HStack(spacing: 8) {
            Button {
                isPresent = false
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 44, height: 44)
                    .modifier(LCWebViewGlassBackground(shape: Circle(), isInteractive: true))
            }

            VStack(spacing: 3) {
                Text(pageTitle.isEmpty ? (currentURL.host ?? currentURL.absoluteString) : pageTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 4) {
                    if currentURL.scheme == "https" {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 9))
                    }
                    Text(currentURL.host ?? currentURL.absoluteString)
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .padding(.horizontal, 12)
            .modifier(LCWebViewGlassBackground(shape: Capsule()))
            Button {
                if isLoading {
                    webView.webView.stopLoading()
                } else {
                    webView.reload()
                }
            } label: {
                if isLoading {
                    Image(systemName: "xmark")
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .font(.system(size: 20, weight: .medium))
            .frame(width: 44, height: 44)
            .modifier(LCWebViewGlassBackground(shape: Circle(), isInteractive: true))
            
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            ProgressView(value: uiLoadStatus)
                .progressViewStyle(.linear)
                .opacity(isLoading ? 1 : 0)
                .scaleEffect(y: 0.5, anchor: .bottom)
                .allowsHitTesting(false)
        }
        .onChange(of: loadStatus) { newValue in
            if newValue > uiLoadStatus {
                withAnimation(.easeInOut(duration: 0.2)) {
                    uiLoadStatus = newValue
                }
            } else {
                uiLoadStatus = newValue
            }
        }
    }

    private var bottomBar: some View {
        HStack {
            Button(action: webView.goBack) {
                Image(systemName: "chevron.backward")
                    .frame(width: 44, height: 44)
            }
            .disabled(!canGoBack)

            Spacer(minLength: 0)
            Button(action: webView.goForward) {
                Image(systemName: "chevron.forward")
                    .frame(width: 44, height: 44)
            }
            .disabled(!canGoForward)

            Spacer(minLength: 0)
            Button {
                showShareSheet = true
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .frame(width: 44, height: 44)
            }

            Spacer(minLength: 0)
            Button {
                UIApplication.shared.open(currentURL)
            } label: {
                Image(systemName: "safari")
                    .frame(width: 44, height: 44)
            }
            .disabled(!["http", "https"].contains(currentURL.scheme ?? ""))
        }
        .font(.system(size: 20))
        .frame(maxWidth: 420)
        .padding(.horizontal, 12)
        .padding(.vertical, 2)
        .modifier(LCWebViewGlassBackground(shape: Capsule(), isInteractive: true))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .buttonStyle(.plain)
    }

    func onViewAppear() {
        let observer = WebViewLoadObserver(loadStatus: $loadStatus, pageURL: $pageURL, canGoBack: $canGoBack, canGoForward: $canGoForward, isLoading: $isLoading, webView: webView.webView)
        let webViewDelegate = WebViewDelegate(pageTitle: $pageTitle, urlSchemeHandler: onURLSchemeDetected, universalLinkHandler: onUniversalLinkDetected)
        webView.observer = observer
        webView.delegate = webViewDelegate
        webView.webView.navigationDelegate = webViewDelegate
        webView.dismissAlerts = { [runAppAlert, installAppAlert] in
            runAppAlert.close(result: nil)
            installAppAlert.close(result: nil)
        }
    }

    func launchToApp(app: LCAppModel, url: URL) async {
        guard let bundle = app.appInfo.relativeBundlePath, !bundle.isEmpty else {
            errorInfo = "lc.appList.appNotFoundError".loc
            errorShow = true
            return
        }
        if let folder = app.uiDefaultDataFolder,
           let runningLC = LCSharedUtils.getContainerUsingLCScheme(withFolderName: folder) {
            let hostScheme = (runningLC as NSString).deletingPathExtension
            if LCSharedUtils.canOpenLCScheme(hostScheme) {
                var components = URLComponents()
                components.scheme = hostScheme
                components.host = "livecontainer-launch"
                components.queryItems = [
                    URLQueryItem(name: "bundle-name", value: bundle),
                    URLQueryItem(name: "container-folder-name", value: folder),
                    URLQueryItem(name: "open-url", value: Data(url.absoluteString.utf8).base64EncodedString())
                ]
                guard let link = components.url, await UIApplication.shared.open(link) else {
                    errorInfo = "lc.appList.schemeCannotOpenError %@".localizeWithFormat(hostScheme)
                    errorShow = true
                    return
                }
                isPresent = false
                return
            }
        }
        
        do {
            try await app.runApp(urlStr: url.absoluteString)
        } catch {
            errorInfo = error.localizedDescription
            errorShow = true
        }
    }
    
    public func onURLSchemeDetected(url: URL) async {
        guard let requestedScheme = url.scheme?.lowercased() else { return }
        var appToLaunch : LCAppModel? = nil
        var appListsToConsider = [sharedModel.apps]
        
        if requestedScheme == "itms-services", let handler = itmsServicesHandler {
            installAppAlertMsg = "lc.webView.installAppDesc"
            
            guard await installAppAlert.open() == true, !Task.isCancelled else { return }
            isPresent = false
            Task { await handler(url.absoluteString) }
            return
        }
        
        if sharedModel.isHiddenAppUnlocked || !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") {
            appListsToConsider.append(sharedModel.hiddenApps)
        }
        appLoop:
        for appList in appListsToConsider {
            for app in appList {
                if let schemes = app.appInfo.urlSchemes() {
                    for scheme in schemes {
                        if let scheme = scheme as? String, scheme.lowercased() == requestedScheme {
                            appToLaunch = app
                            break appLoop
                        }
                    }
                }
            }
        }
    
        
        guard let appToLaunch = appToLaunch else {
            errorInfo = "lc.appList.schemeCannotOpenError %@".localizeWithFormat(requestedScheme)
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
        
        runAppAlertMsg = "lc.webView.pageLaunch %@".localizeWithFormat(appToLaunch.appInfo.displayName()!)
        
        guard !Task.isCancelled, await runAppAlert.open() == true, !Task.isCancelled else { return }
        
        await launchToApp(app: appToLaunch, url: url)
        
    }
    
    public func onUniversalLinkDetected(url: URL, bundleIDs: [String]) async {
        let candidates = Set(bundleIDs)
        var bundleIDToAppDict: [String: LCAppModel] = [:]
        for app in sharedModel.apps {
            if let id = app.appInfo.bundleIdentifier(), candidates.contains(id) { bundleIDToAppDict[id] = app }
        }
        if !LCUtils.appGroupUserDefault.bool(forKey: "LCStrictHiding") || sharedModel.isHiddenAppUnlocked {
            for app in sharedModel.hiddenApps {
                if let id = app.appInfo.bundleIdentifier(), candidates.contains(id) { bundleIDToAppDict[id] = app }
            }
        }
        
        var appToLaunch: LCAppModel? = nil
        for bundleID in bundleIDs {
            if let app = bundleIDToAppDict[bundleID] {
                appToLaunch = app
                break
            }
        }
        guard let appToLaunch = appToLaunch else {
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
        
        runAppAlertMsg = "lc.webView.pageCanBeOpenIn %@".localizeWithFormat(appToLaunch.appInfo.displayName()!)
        guard !Task.isCancelled, await runAppAlert.open() == true, !Task.isCancelled else { return }
        await launchToApp(app: appToLaunch, url: url)
    }
}

private struct LCWebViewGlassBackground<S: Shape>: ViewModifier {
    let shape: S
    var isInteractive = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.glassEffect(.regular.interactive(isInteractive), in: shape)
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

class WebViewLoadObserver: NSObject {
    private var observations: [NSKeyValueObservation] = []

    init(loadStatus: Binding<Double>, pageURL: Binding<URL?>, canGoBack: Binding<Bool>, canGoForward: Binding<Bool>, isLoading: Binding<Bool>, webView: WKWebView) {
        super.init()
        observations = [
            webView.observe(\.estimatedProgress, options: [.initial, .new]) { webView, _ in
                loadStatus.wrappedValue = webView.estimatedProgress
            },
            webView.observe(\.url, options: [.initial, .new]) { webView, _ in
                pageURL.wrappedValue = webView.url
            },
            webView.observe(\.canGoBack, options: [.initial, .new]) { webView, _ in
                canGoBack.wrappedValue = webView.canGoBack
            },
            webView.observe(\.canGoForward, options: [.initial, .new]) { webView, _ in
                canGoForward.wrappedValue = webView.canGoForward
            },
            webView.observe(\.isLoading, options: [.initial, .new]) { webView, _ in
                isLoading.wrappedValue = webView.isLoading
            }
        ]
    }
}

@MainActor
final class WebViewDelegate: NSObject, WKNavigationDelegate {
    private var pageTitle: Binding<String>
    private var urlSchemeHandler: (URL) async -> Void
    private var universalLinkHandler: (URL , [String]) async -> Void // url, [String] of all apps that can open this web page
    private let associations = LCWebAssociations()
    private var navigationTask: Task<Void, Never>?
    private var presentingRequest = false
    
    init(pageTitle: Binding<String>, urlSchemeHandler: @escaping (URL) async -> Void, universalLinkHandler: @escaping (URL , [String]) async -> Void) {
        self.pageTitle = pageTitle
        self.urlSchemeHandler = urlSchemeHandler
        self.universalLinkHandler = universalLinkHandler
        super.init()
    }
    
    func webView(_ webView: WKWebView,
                   decidePolicyFor navigationAction: WKNavigationAction,
                   decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler((WKNavigationActionPolicy)(rawValue: WKNavigationActionPolicy.allow.rawValue + 2)!)
        guard let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(),
              !presentingRequest else { return }
        if scheme == "https" || scheme == "http" || scheme == "about" {
            // Subframes must not cancel a lookup for the page displayed in the address bar.
            guard navigationAction.targetFrame?.isMainFrame != false else { return }
            navigationTask?.cancel()
            guard scheme == "https", let host = url.host else { return }
            navigationTask = Task { [weak self, associations] in
                guard let ids = await associations.bundleIDs(for: host), !ids.isEmpty,
                      !Task.isCancelled, let self else { return }
                self.presentingRequest = true
                defer { self.presentingRequest = false }
                await self.universalLinkHandler(url, ids)
            }
        } else if scheme != "itms-apps" {
            navigationTask?.cancel()
            presentingRequest = true
            navigationTask = Task { [weak self] in
                guard let self else { return }
                defer { self.presentingRequest = false }
                if !Task.isCancelled { await self.urlSchemeHandler(url) }
            }
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageTitle.wrappedValue = webView.title ?? ""
    }

    func cancel() {
        navigationTask?.cancel()
        navigationTask = nil
        associations.cancel()
    }
}

// Keep network responses independent of the main-actor cache. A redirect or
// reload on the same host can share the two outstanding association requests.
@MainActor
final class LCWebAssociations {
    private var cache: [String: [String]] = [:]
    private var loading: [String: Task<[String]?, Never>] = [:]

    func bundleIDs(for host: String) async -> [String]? {
        if let ids = cache[host] { return ids }
        if let request = loading[host] { return await request.value }
        let request = Task { await Self.lookup(host: host) }
        loading[host] = request
        let ids = await request.value
        guard !request.isCancelled else { return nil }
        loading[host] = nil
        cache[host] = ids
        return ids
    }

    func cancel() {
        for request in loading.values { request.cancel() }
        loading.removeAll()
    }

    private nonisolated static func lookup(host: String) async -> [String]? {
        async let root = fetch(host: host, path: "/apple-app-site-association")
        async let wellKnown = fetch(host: host, path: "/.well-known/apple-app-site-association")
        let responses = await [root, wellKnown].compactMap { $0 }
        guard !responses.isEmpty, !Task.isCancelled else { return nil }
        var seen = Set<String>()
        return responses.flatMap { $0 }.filter { seen.insert($0).inserted }
    }

    private nonisolated static func fetch(host: String, path: String) async -> [String]? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = path
        guard let url = components.url,
              let (data, response) = try? await URLSession.shared.data(from: url),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let details = try? JSONDecoder().decode(SiteAssociation.self, from: data).applinks?.details else { return nil }
        return details.flatMap { $0.getBundleIds() }
    }
}

@MainActor
final class LCWebViewSession: ObservableObject {
    let webView = WKWebView()
    var observer: WebViewLoadObserver?
    var delegate: WebViewDelegate?
    var dismissAlerts: (() -> Void)?

    func reload() { webView.reload() }
    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func loadURL(url: URL) { webView.load(URLRequest(url: url)) }

    func close() {
        webView.navigationDelegate = nil
        delegate?.cancel()
        delegate = nil
        observer = nil
        webView.stopLoading()
        dismissAlerts?()
        dismissAlerts = nil
    }
}

struct WebView: UIViewRepresentable {
    let session: LCWebViewSession
    let contentInsets: UIEdgeInsets

    func makeCoordinator() -> LCWebViewSession { session }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: LCWebViewSession) {
        coordinator.close()
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = session.webView
        webView.allowsBackForwardNavigationGestures = true
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        webView.scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        webView.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_6_1 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.6 Mobile/15E148 Safari/604.1"
        return webView
    }
    
    func updateUIView(_ uiView: WKWebView, context: Context) {
        let scrollView = uiView.scrollView
        guard scrollView.contentInset != contentInsets else {
            return
        }
        let isAtTop = scrollView.contentOffset.y <= -scrollView.contentInset.top
        scrollView.contentInset = contentInsets
        scrollView.scrollIndicatorInsets = contentInsets
        if isAtTop {
            scrollView.contentOffset.y = -contentInsets.top
        }
    }
}
