import Combine
import SwiftUI
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    let environment: AppEnvironment
    private var bootstrapObservation: AnyCancellable?
    private var pendingDocuments: [URL] = []
    private var isPresentingImport = false
    private var presentationWork: DispatchWorkItem?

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
        bootstrapObservation = environment.$bootstrapState.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.scheduleDocumentPresentation()
        }
        return true
    }

    func application(
        _ application: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        guard url.isFileURL, url.pathExtension.lowercased() == "txt" else { return false }
        pendingDocuments.append(url)
        // 与参考实现一致，系统回调返回后延迟呈现，避免冷启动窗口尚未就绪。
        scheduleDocumentPresentation()
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        scheduleDocumentPresentation()
    }

    private func scheduleDocumentPresentation() {
        guard !pendingDocuments.isEmpty, !isPresentingImport else { return }
        presentationWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.presentNextDocument() }
        presentationWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func presentNextDocument() {
        guard !pendingDocuments.isEmpty, !isPresentingImport,
              UIApplication.shared.applicationState == .active,
              let root = window?.rootViewController, root.viewIfLoaded?.window != nil else { return }
        let services: AppServices
        switch environment.bootstrapState {
        case .bootstrapping: return
        case let .ready(readyServices): services = readyServices
        case let .failed(message):
            pendingDocuments.removeAll()
            let alert = UIAlertController(title: NSLocalizedString("import.error.title", comment: ""), message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .cancel))
            topController(root).present(alert, animated: true)
            return
        }
        let presenter = topController(root)
        guard !(presenter is UIAlertController), !presenter.isBeingDismissed, !presenter.isBeingPresented,
              presenter.transitionCoordinator == nil else {
            scheduleDocumentPresentation()
            return
        }
        let sourceURL = pendingDocuments.removeFirst()
        isPresentingImport = true
        let message = String(format: NSLocalizedString("import.local.confirm.message", comment: ""), sourceURL.lastPathComponent)
        let alert = UIAlertController(title: NSLocalizedString("import.local.confirm.title", comment: ""), message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.cancel", comment: ""), style: .cancel) { [weak self] _ in
            // 取消只清理属于本 App Inbox 的系统副本，不触及分享方的原件。
            LocalTextDocument.removeInboxCopy(sourceURL)
            self?.finishDocument()
        })
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.confirm", comment: ""), style: .default) { [weak self, weak presenter] _ in
            guard let self, let presenter else { return }
            // 使用 UIKit 完成确认窗的关闭，再打开导入页，不经过书架的 SwiftUI 跳转状态。
            presenter.dismiss(animated: true) {
                self.presentImportPage(sourceURL: sourceURL, services: services, presenter: presenter)
            }
        })
        presenter.present(alert, animated: true)
    }

    private func presentImportPage(sourceURL: URL, services: AppServices, presenter: UIViewController) {
        let page = LocalTextImportPage(
            sourceURL: sourceURL, services: services,
            onImported: { [weak self, weak presenter] in
                NotificationCenter.default.post(name: .localTextBookImported, object: nil)
                presenter?.dismiss(animated: true) { self?.finishDocument() }
            },
            onOpenExistingBook: { [weak self, weak presenter] book in
                presenter?.dismiss(animated: true) {
                    NotificationCenter.default.post(name: .localTextBookSelected, object: book)
                    self?.finishDocument()
                }
            },
            onCancel: { [weak self, weak presenter] in
                presenter?.dismiss(animated: true) { self?.finishDocument() }
            }
        )
        let controller = UIHostingController(rootView: NavigationView { page }.navigationViewStyle(.stack))
        controller.modalPresentationStyle = .fullScreen
        presenter.present(controller, animated: true)
    }

    private func finishDocument() {
        isPresentingImport = false
        scheduleDocumentPresentation()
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
