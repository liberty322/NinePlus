//
//  NinebotCarPlayHost.swift
//  mini-ninebot
//
//  把 CarWithin 接收端（ReceiverViewController）以 SwiftUI 全屏方式承载。
//  CarWithin 原始工程用 AppDelegate + SceneDelegate 把 ReceiverViewController
//  放进 UINavigationController 作为 window root，这里保持同样的容器结构，
//  只是改由 SwiftUI 呈现，避免和 NinePlus 的 SwiftUI @main 冲突。
//

import SwiftUI
import UIKit

struct NinebotCarPlayHost: UIViewControllerRepresentable {
    /// 用户主动关闭时回调，用于把投屏出口复位
    let onClose: () -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
        let receiver = ReceiverViewController()
        let navigation = UINavigationController(rootViewController: receiver)

        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.tintColor = .systemBlue

        // 提供一个显式关闭出口，否则全屏呈现后无法返回 NinePlus
        receiver.navigationItem.leftBarButtonItem = UIBarButtonItem(
            title: "返回",
            style: .plain,
            target: context.coordinator,
            action: #selector(Coordinator.close)
        )
        return navigation
    }

    func updateUIViewController(_ uiViewController: UINavigationController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onClose: onClose)
    }

    final class Coordinator: NSObject {
        private let onClose: () -> Void

        init(onClose: @escaping () -> Void) {
            self.onClose = onClose
        }

        @objc func close() {
            onClose()
        }
    }
}
