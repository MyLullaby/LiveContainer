//
//  LCAppBanner.swift
//  LiveContainerSwiftUI
//
//  Created by s s on 2024/8/21.
//

import Foundation
import SwiftUI
import UIKit

protocol LCAppBannerDelegate {
    func removeApp(app: LCAppModel)
    func installMdm(data: Data)
    func openNavigationView(view: AnyView)
    func promptForGeneratedIconStyle() async -> GeneratedIconStyle?
}

struct LCAppBanner: UIViewControllerRepresentable {
    var delegate: LCAppBannerDelegate
    var isGridMode: Bool

    @ObservedObject var model: LCAppModel

    @AppStorage("dynamicColors", store: LCUtils.appGroupUserDefault) private var dynamicColors = true
    @AppStorage("LCIconStyle", store: LCUtils.appGroupUserDefault) private var iconStyle = 0
    private let sharedModel = DataManager.shared.model

    init(appModel: LCAppModel, delegate: LCAppBannerDelegate, isGridMode: Bool = false) {
        _model = ObservedObject(wrappedValue: appModel)
        self.delegate = delegate
        self.isGridMode = isGridMode
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let viewController = LCAppBannerViewController(
            delegate: delegate,
            config: LCAppBannerConfiguration(model: model, dynamicColors: dynamicColors, iconStyle: iconStyle, isGridMode: isGridMode)
        )
        return viewController
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        guard let viewController = uiViewController as? LCAppBannerViewController else {
            return
        }
        viewController.update(
            model: model,
            dynamicColors: dynamicColors,
            iconStyle: iconStyle,
            isGridMode: isGridMode
        )
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: UIViewController, context: Context) -> CGSize? {
        guard let width = proposal.width else {
            return nil
        }
        let height = isGridMode ? LCAppGridItemRootView.itemHeight : LCAppBannerRootView.bannerHeight
        return CGSize(width: width, height: height)
    }
}
