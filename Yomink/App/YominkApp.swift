import Combine
import SwiftUI
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    let environment: AppEnvironment
    private var appearanceSubscription: AnyCancellable?
    private var pendingDocuments: [URL] = []
    private var activeDocument: URL?
    private var isAwaitingConfirmation = false
    private var isAwaitingDiscard = false
    private var closeImportPage: ((@escaping () -> Void) -> Void)?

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
        if launchOptions?[.url] != nil { environment.receivedDocument() }
        // 窗口统一覆盖 UIKit 和 SwiftUI 的界面外观，不更改阅读正文主题。
        appearanceSubscription = environment.$appearance.receive(on: DispatchQueue.main).sink { [weak window] value in
            window?.overrideUserInterfaceStyle = value.interfaceStyle
        }
        window.makeKeyAndVisible()
        return true
    }

    func application(
        _ application: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        environment.receivedDocument()
        // 保留系统交付入口；连续分享逐本确认，不在上一个弹窗或导入页上叠加。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.applicationOpenURL(url)
        }
        return true
    }

    private func applicationOpenURL(_ url: URL) {
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { return }
        // 同一交付副本仍在使用时不重复排入，避免取消旧请求时删除新请求的来源。
        guard activeDocument != url, !pendingDocuments.contains(url) else { return }
        pendingDocuments.append(url)
        presentNextDocument()
    }

    private func presentNextDocument() {
        guard activeDocument == nil, !pendingDocuments.isEmpty else { return }
        let url = pendingDocuments.removeFirst()
        activeDocument = url
        whenPresentationIsReady { [weak self] presenter in
            guard let self else { return }
            guard url.pathExtension.lowercased() == "txt" else {
                LocalTextDocument.removeInboxCopy(url)
                let alert = UIAlertController(title: NSLocalizedString("import.error.title", comment: ""),
                                              message: NSLocalizedString("import.error.unsupportedFileType", comment: ""), preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default) { [weak self] _ in
                    self?.finishDocument()
                })
                presenter.present(alert, animated: true)
                return
            }
            self.isAwaitingConfirmation = true
            let message = String(format: NSLocalizedString("import.local.confirm.message", comment: ""), url.lastPathComponent)
            let alert = UIAlertController(title: NSLocalizedString("import.local.confirm.title", comment: ""), message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.cancel", comment: ""), style: .cancel) { [weak self] _ in
                self?.cancelLocalTextImport()
            })
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.confirm", comment: ""), style: .default) { [weak self] _ in
                self?.confirmLocalTextImport()
            })
            presenter.present(alert, animated: true)
        }
    }

    func confirmLocalTextImport() {
        guard isAwaitingConfirmation, let url = activeDocument else { return }
        isAwaitingConfirmation = false
        // UIAlertAction 由系统收回确认窗；等它离场后重新取得当前宿主，不能 dismiss 底层页面。
        whenPresentationIsReady { [weak self] presenter in
            self?.openLocalTextImport(url, from: presenter)
        }
    }

    func cancelLocalTextImport() {
        guard isAwaitingConfirmation else { return }
        finishDocument()
    }

    private func finishDocument() {
        if let url = activeDocument { LocalTextDocument.removeInboxCopy(url) }
        closeImportPage = nil
        activeDocument = nil
        isAwaitingConfirmation = false
        isAwaitingDiscard = false
        presentNextDocument()
    }

    private func openLocalTextImport(_ url: URL, from presenter: UIViewController) {
        let navigation = (presenter as? UINavigationController) ?? presenter.navigationController
        let page = LocalTextImportPage(
            sourceURL: url,
            onImported: { [weak self] in
                NotificationCenter.default.post(name: .localTextBookImported, object: nil)
                self?.closeLocalTextImport()
            },
            onOpenExistingBook: { [weak self] book in
                // 等导入页离场再打开已有书，下一次分享也等待当前界面转场完成。
                self?.closeLocalTextImport(opening: book)
            },
            onCancel: { [weak self] in self?.requestDiscardLocalTextImport() },
            onClose: { [weak self] in self?.closeLocalTextImport() }
        ).environmentObject(environment)
        let controller: UIViewController
        if navigation != nil {
            let hosting = LocalTextImportHostingController(rootView: page)
            hosting.onRemoval = { [weak self] in
                guard let self, self.activeDocument == url, self.closeImportPage != nil else { return }
                self.finishDocument()
            }
            controller = hosting
        } else {
            controller = UIHostingController(rootView: NavigationView { page }.navigationViewStyle(.stack))
            controller.modalPresentationStyle = .fullScreen
        }
        // 只弱引用本次页面和返回目标；不持有旧栈快照，也不关闭宿主后来呈现的其他页面。
        closeImportPage = { [weak self, weak presenter, weak navigation, weak controller] completion in
            guard let self else { return }
            if let navigation, let presenter, let controller,
               navigation.viewControllers.contains(where: { $0 === controller }),
               navigation.viewControllers.contains(where: { $0 === presenter }) {
                navigation.popToViewController(presenter, animated: true)
            } else if let controller, controller.presentingViewController != nil {
                controller.dismiss(animated: true, completion: completion)
                return
            }
            self.whenPresentationIsReady { _ in completion() }
        }
        if let navigation {
            navigation.pushViewController(controller, animated: true)
        } else {
            presenter.present(controller, animated: true)
        }
    }

    func requestDiscardLocalTextImport() {
        guard closeImportPage != nil, !isAwaitingDiscard else { return }
        isAwaitingDiscard = true
        whenPresentationIsReady { [weak self] presenter in
            guard let self, self.closeImportPage != nil, self.isAwaitingDiscard else { return }
            let alert = UIAlertController(title: NSLocalizedString("import.local.confirm.title", comment: ""),
                                          message: NSLocalizedString("import.local.discard.message", comment: ""), preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: NSLocalizedString("import.local.discard.continue", comment: ""), style: .cancel) { [weak self] _ in
                self?.continueLocalTextImport()
            })
            alert.addAction(UIAlertAction(title: NSLocalizedString("import.local.discard.confirm", comment: ""), style: .destructive) { [weak self] _ in
                self?.closeLocalTextImport()
            })
            presenter.present(alert, animated: true)
        }
    }

    func continueLocalTextImport() {
        isAwaitingDiscard = false
    }

    func closeLocalTextImport(opening book: Book? = nil) {
        guard let close = closeImportPage else { return }
        closeImportPage = nil
        // 放弃确认窗与重复书提示也由系统先关闭，随后只关闭本次导入页面。
        whenPresentationIsReady { [weak self] _ in
            close { [weak self] in
                guard let self else { return }
                if let book {
                    let selection = LocalTextBookSelection(book: book, onOpened: { [weak self] in self?.finishDocument() })
                    NotificationCenter.default.post(name: .localTextBookSelected, object: selection)
                } else {
                    self.finishDocument()
                }
            }
        }
    }

    private func whenPresentationIsReady(_ action: @escaping (UIViewController) -> Void) {
        // 下一轮主队列开始检查，兼容 action handler 在确认窗离场前后执行的情况。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, let root = self.window?.rootViewController else { return }
            let presenter = self.topController(root)
            if presenter is UIAlertController || self.hasPresentationTransition(root) || presenter.viewIfLoaded?.window == nil {
                self.whenPresentationIsReady(action)
                return
            }
            action(presenter)
        }
    }

    private func hasPresentationTransition(_ controller: UIViewController) -> Bool {
        if controller.isBeingPresented || controller.isBeingDismissed || controller.transitionCoordinator != nil { return true }
        if let presented = controller.presentedViewController, hasPresentationTransition(presented) { return true }
        return controller.children.contains(where: hasPresentationTransition)
    }

    private func topController(_ controller: UIViewController) -> UIViewController {
        if let presented = controller.presentedViewController { return topController(presented) }
        if let navigation = controller as? UINavigationController, let visible = navigation.visibleViewController { return topController(visible) }
        if let tabs = controller as? UITabBarController, let selected = tabs.selectedViewController { return topController(selected) }
        return controller
    }
}

/// 导航手势或宿主移除导入页时也释放当前交付，避免后续分享一直等待已不存在的页面。
private final class LocalTextImportHostingController<Content: View>: UIHostingController<Content> {
    var onRemoval: (() -> Void)?

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        if parent == nil { onRemoval?() }
    }
}

/// 书架接纳阅读跳转后再处理下一份分享，避免延迟打开阅读器与下一个确认窗竞争。
struct LocalTextBookSelection {
    let book: Book
    let onOpened: () -> Void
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

extension LibrarySettings.Appearance {
    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .light: return .light
        case .dark: return .dark
        }
    }
}
