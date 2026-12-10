import SwiftUI
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    let environment: AppEnvironment

    override init() {
        _ = HostingControllerHomeIndicatorBridge.install
        environment = AppEnvironment.live()
        super.init()
    }

    init(environment: AppEnvironment) {
        _ = HostingControllerHomeIndicatorBridge.install
        self.environment = environment
        super.init()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = YominkHostingController(rootView: LibraryView().environmentObject(environment))
        self.window = window
        window.makeKeyAndVisible()
        return true
    }

    func application(
        _ application: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        // 完全按参考入口处理：每次回调延迟 0.3 秒，不等待服务、不排队、不设置占用标记。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.applicationOpenURL(url)
        }
        return true
    }

    private func applicationOpenURL(_ url: URL) {
        guard url.isFileURL,
              FileManager.default.fileExists(atPath: url.path),
              url.pathExtension.lowercased() == "txt",
              let root = window?.rootViewController else { return }
        let presenter = topController(root)
        let message = String(format: NSLocalizedString("import.local.confirm.message", comment: ""), url.lastPathComponent)
        let alert = UIAlertController(title: NSLocalizedString("import.local.confirm.title", comment: ""), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.cancel", comment: ""), style: .cancel) { _ in
            LocalTextDocument.removeInboxCopy(url)
        })
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.confirm", comment: ""), style: .default) { [weak self, weak presenter] _ in
            guard let self, let presenter else { return }
            presenter.dismiss(animated: true) {
                self.openLocalTextImport(url, from: presenter)
            }
        })
        presenter.present(alert, animated: true)
    }

    private func openLocalTextImport(_ url: URL, from presenter: UIViewController) {
        // 与参考路由一致：已有导航栈就 push，没有则包装导航后 present。
        let navigation = (presenter as? UINavigationController) ?? presenter.navigationController
        let previousControllers = navigation?.viewControllers
        let close: () -> Void = { [weak presenter, weak navigation] in
            if let navigation, let previousControllers {
                navigation.setViewControllers(previousControllers, animated: true)
            } else {
                presenter?.dismiss(animated: true)
            }
        }
        let page = LocalTextImportPage(
            sourceURL: url,
            onImported: {
                NotificationCenter.default.post(name: .localTextBookImported, object: nil)
                close()
            },
            onOpenExistingBook: { book in
                close()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    NotificationCenter.default.post(name: .localTextBookSelected, object: book)
                }
            },
            onCancel: { [weak self] in
                guard let root = self?.window?.rootViewController else { return }
                let alert = UIAlertController(title: NSLocalizedString("import.local.confirm.title", comment: ""),
                                              message: NSLocalizedString("import.local.discard.message", comment: ""), preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: NSLocalizedString("import.local.discard.continue", comment: ""), style: .cancel))
                alert.addAction(UIAlertAction(title: NSLocalizedString("import.local.discard.confirm", comment: ""), style: .destructive) { _ in close() })
                self?.topController(root).present(alert, animated: true)
            }
        ).environmentObject(environment)
        if let navigation {
            let controller = UIHostingController(rootView: page)
            navigation.pushViewController(controller, animated: true)
        } else {
            let controller = UIHostingController(rootView: NavigationView { page }.navigationViewStyle(.stack))
            controller.modalPresentationStyle = .fullScreen
            presenter.present(controller, animated: true)
        }
    }

    private func topController(_ controller: UIViewController) -> UIViewController {
        if let presented = controller.presentedViewController { return topController(presented) }
        if let navigation = controller as? UINavigationController, let visible = navigation.visibleViewController { return topController(visible) }
        if let tabs = controller as? UITabBarController, let selected = tabs.selectedViewController { return topController(selected) }
        return controller
    }
}

extension Notification.Name {
    static let localTextBookImported = Notification.Name("Yomink.localTextBookImported")
    static let localTextBookSelected = Notification.Name("Yomink.localTextBookSelected")
}

/// 阅读期间由根容器直接提供状态栏颜色，离开后恢复 SwiftUI 默认行为。
final class YominkHostingController<Content: View>: UIHostingController<Content>, ReaderStatusBarStyleHosting {
    private var readerStatusBarStyle: UIStatusBarStyle?

    override var preferredStatusBarStyle: UIStatusBarStyle {
        readerStatusBarStyle ?? super.preferredStatusBarStyle
    }

    override var childForStatusBarStyle: UIViewController? {
        if readerStatusBarStyle != nil { return nil }
        return super.childForStatusBarStyle
    }

    func setReaderStatusBarStyle(_ style: UIStatusBarStyle?) {
        guard readerStatusBarStyle != style else { return }
        readerStatusBarStyle = style
        setNeedsStatusBarAppearanceUpdate()
    }
}
