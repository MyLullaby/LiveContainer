import UIKit
import SwiftUI
import Intents

@objc class AppDelegate: UIResponder, UIApplicationDelegate {
        
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? ) -> Bool {
        application.shortcutItems = nil
        UserDefaults.standard.removeObject(forKey: "LCNeedToAcquireJIT")
        
        NotificationCenter.default.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            // Fix launching app if user opens JIT waiting dialog and kills the app. Won't trigger normally.
            if DataManager.shared.model.isJITModalOpen && !UserDefaults.standard.bool(forKey: "LCKeepSelectedWhenQuit"){
                UserDefaults.standard.removeObject(forKey: "selected")
                UserDefaults.standard.removeObject(forKey: "selectedContainer")
            }
        }
        
        // allow new scene pop up as a new fullscreen window
        method_exchangeImplementations(
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.requestSceneSessionActivation(_ :userActivity:options:errorHandler:)))!,
            class_getInstanceMethod(UIApplication.self, #selector(UIApplication.hook_requestSceneSessionActivation(_:userActivity:options:errorHandler:)))!)

        // remove symbol caches if user upgraded iOS
        if let lastIOSBuildVersion = LCUtils.appGroupUserDefault.string(forKey: "LCLastIOSBuildVersion"),
           let currentVersion = UIDevice.current.buildVersion,
           lastIOSBuildVersion == currentVersion {
            
        } else {
            LCUtils.appGroupUserDefault.removeObject(forKey: "symbolOffsetCache")
            LCUtils.appGroupUserDefault.setValue(UIDevice.current.buildVersion, forKey: "LCLastIOSBuildVersion")
        }
        
        return true
    }
    
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
    
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        switch intent {
        case is ViewAppIntent: return ViewAppIntentHandler()
        default:
            return nil
        }
    }
}

class SceneDelegate: NSObject, UIWindowSceneDelegate, ObservableObject { // Make SceneDelegate conform ObservableObject
    static let guestWindowControlsKey = "LCGuestWindowPreferMinimalControls"
    @objc private(set) static weak var mainWindowScene: UIWindowScene?
    private(set) weak var windowScene: UIWindowScene?
    var window: UIWindow?
    @AppStorage("LCSpringBoardMode", store: LCUtils.appGroupUserDefault) private var springBoardMode = true

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        windowScene = scene as? UIWindowScene
        window = windowScene?.keyWindow
        if let preference = connectionOptions.userActivities.compactMap({ $0.userInfo?[Self.guestWindowControlsKey] as? Bool }).first {
            var info = session.userInfo ?? [:]
            info[Self.guestWindowControlsKey] = preference
            session.userInfo = info
        }
    }

    func registerMainWindow() -> Bool {
        guard let windowScene else { return false }
        if let main = Self.mainWindowScene, main !== windowScene {
            UIApplication.shared.requestSceneSessionDestruction(windowScene.session, options: nil) { error in
                NSLog("[LC] %@", error.localizedDescription)
            }
            return false
        }
        Self.mainWindowScene = windowScene
        return true
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        if Self.mainWindowScene === scene { Self.mainWindowScene = nil }
    }

    @available(iOS 26.0, *)
    func preferredWindowingControlStyle(for windowScene: UIWindowScene) -> UIWindowScene.WindowingControlStyle {
        guard windowScene.session.role == .windowApplication,
              windowScene.traitCollection.userInterfaceIdiom == .pad,
              !ProcessInfo.processInfo.isiOSAppOnMac else { return .automatic }
        if let guestPreference = windowScene.session.userInfo?[Self.guestWindowControlsKey] as? Bool {
            return guestPreference ? .minimal : .automatic
        }
        return springBoardMode ? .minimal : .automatic
    }
    
}


@objc extension UIApplication {
    
    func hook_requestSceneSessionActivation(
        _ sceneSession: UISceneSession?,
        userActivity: NSUserActivity?,
        options: UIScene.ActivationRequestOptions?,
        errorHandler: ((any Error) -> Void)? = nil
    ) {
        var newOptions = options
        if newOptions == nil {
            newOptions = UIScene.ActivationRequestOptions()
        }
        let isFullscreen: Bool
        if let keyWindow = self.keyWindow {
            isFullscreen = (UIScreen.main.bounds == keyWindow.bounds)
        } else {
            isFullscreen = true
        }
        newOptions?._setRequestFullscreen(isFullscreen)
        self.hook_requestSceneSessionActivation(sceneSession, userActivity: userActivity, options: newOptions, errorHandler: errorHandler)
    }
    
}

public class ViewAppIntentHandler: NSObject, ViewAppIntentHandling
{
    public func provideAppOptionsCollection(for intent: ViewAppIntent, with completion: @escaping (INObjectCollection<App>?, Error?) -> Void)
    {
        completion(INObjectCollection(items:[]), nil)
    }
}
