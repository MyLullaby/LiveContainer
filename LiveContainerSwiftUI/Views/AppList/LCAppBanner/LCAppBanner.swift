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
    func enterSpringBoardEditMode()
}

extension LCAppBannerDelegate {
    func enterSpringBoardEditMode() {}
}

struct LCAppBanner: UIViewControllerRepresentable {
    var delegate: LCAppBannerDelegate
    var isGridMode: Bool
    var isEditing: Bool
    var showLabel: Bool
    var useLightText: Bool
    var showDockPinAction: Bool

    @ObservedObject var model: LCAppModel

    @AppStorage("dynamicColors", store: LCUtils.appGroupUserDefault) private var dynamicColors = true
    @AppStorage("LCIconStyle", store: LCUtils.appGroupUserDefault) private var iconStyle = 0
    private let sharedModel = DataManager.shared.model

    init(
        appModel: LCAppModel,
        delegate: LCAppBannerDelegate,
        isGridMode: Bool = false,
        isEditing: Bool = false,
        showLabel: Bool = true,
        useLightText: Bool = false,
        showDockPinAction: Bool = false
    ) {
        _model = ObservedObject(wrappedValue: appModel)
        self.delegate = delegate
        self.isGridMode = isGridMode
        self.isEditing = isEditing
        self.showLabel = showLabel
        self.useLightText = useLightText
        self.showDockPinAction = showDockPinAction
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let viewController = LCAppBannerViewController(
            delegate: delegate,
            config: LCAppBannerConfiguration(
                model: model,
                dynamicColors: dynamicColors,
                iconStyle: iconStyle,
                isGridMode: isGridMode,
                isEditing: isEditing,
                showLabel: showLabel,
                useLightText: useLightText,
                showDockPinAction: showDockPinAction
            )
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
            isGridMode: isGridMode,
            isEditing: isEditing,
            showLabel: showLabel,
            useLightText: useLightText,
            showDockPinAction: showDockPinAction
        )
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: UIViewController, context: Context) -> CGSize? {
        guard let width = proposal.width else {
            return nil
        }
        let height: CGFloat
        if isGridMode {
            height = showLabel ? LCAppGridItemRootView.itemHeight : LCAppGridItemRootView.dockItemHeight
        } else {
            height = LCAppBannerRootView.bannerHeight
        }
        return CGSize(width: width, height: height)
    }
}
