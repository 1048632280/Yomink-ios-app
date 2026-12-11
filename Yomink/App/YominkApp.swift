import Combine
import SwiftUI
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    let environment: AppEnvironment
    private var appearanceSubscription: AnyCancellable?
    private var importBootstrapSubscription: AnyCancellable?
    private var importPreparationTask: Task<Void, Never>?
    private var pendingDocuments: [URL] = []
    private var activeDocument: URL?
    private var isAwaitingConfirmation = false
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

    deinit {
        importPreparationTask?.cancel()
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
        whenPresentationIsReady { [weak self] _ in
            self?.prepareLocalTextImport(url)
        }
    }

    func cancelLocalTextImport() {
        guard isAwaitingConfirmation else { return }
        finishDocument()
    }

    private func finishDocument() {
        importBootstrapSubscription?.cancel()
        importBootstrapSubscription = nil
        importPreparationTask?.cancel()
        importPreparationTask = nil
        if let url = activeDocument { LocalTextDocument.removeInboxCopy(url) }
        closeImportPage = nil
        activeDocument = nil
        isAwaitingConfirmation = false
        presentNextDocument()
    }

    private func prepareLocalTextImport(_ url: URL) {
        // 文件就绪后才交付导航，不能先推入加载页再替换成表单。
        importBootstrapSubscription = environment.$bootstrapState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, self.activeDocument == url else { return }
                switch state {
                case .bootstrapping:
                    break
                case .ready:
                    self.importBootstrapSubscription?.cancel()
                    self.importBootstrapSubscription = nil
                    self.importPreparationTask = Task { @MainActor [weak self] in
                        do {
                            let reading = Task.detached(priority: .userInitiated) {
                                try LocalTextDocument.read(from: url)
                            }
                            let document = try await withTaskCancellationHandler(operation: {
                                try await reading.value
                            }, onCancel: { reading.cancel() })
                            try Task.checkCancellation()
                            guard let self, self.activeDocument == url else { return }
                            self.whenPresentationIsReady { [weak self] _ in
                                guard let self, self.activeDocument == url else { return }
                                self.openLocalTextImport(document, sourceURL: url)
                            }
                        } catch is CancellationError {
                        } catch {
                            guard !Task.isCancelled, let self, self.activeDocument == url else { return }
                            self.showLocalTextImportError(
                                String(format: NSLocalizedString("import.local.readError", comment: ""), error.localizedDescription),
                                sourceURL: url
                            )
                        }
                    }
                case let .failed(message):
                    self.importBootstrapSubscription?.cancel()
                    self.importBootstrapSubscription = nil
                    self.showLocalTextImportError(message, sourceURL: url)
                }
            }
    }

    private func showLocalTextImportError(_ message: String, sourceURL: URL) {
        whenPresentationIsReady { [weak self] presenter in
            guard let self, self.activeDocument == sourceURL else { return }
            let alert = UIAlertController(title: NSLocalizedString("import.error.title", comment: ""),
                                          message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default) { [weak self] _ in
                self?.finishDocument()
            })
            presenter.present(alert, animated: true)
        }
    }

    private func openLocalTextImport(_ document: LocalTextDocument, sourceURL url: URL) {
        closeImportPage = { [weak self] completion in
            guard let self else { return }
            self.environment.localTextImport = nil
            self.whenPresentationIsReady { _ in completion() }
        }
        environment.localTextImport = LocalTextImportRoute(
            document: document,
            onImported: { [weak self] in
                NotificationCenter.default.post(name: .localTextBookImported, object: nil)
                self?.closeLocalTextImport()
            },
            onOpenExistingBook: { [weak self] book in self?.closeLocalTextImport(opening: book) },
            onRemoved: { [weak self] in
                guard let self, self.activeDocument == url, self.closeImportPage != nil else { return }
                self.environment.localTextImport = nil
                self.finishDocument()
            }
        )
        // 已读取的正文随路由交付，只有此时才清理系统投递副本。
        LocalTextDocument.removeInboxCopy(url)
    }

    func closeLocalTextImport(opening book: Book? = nil) {
        guard let close = closeImportPage else { return }
        closeImportPage = nil
        // 重复书提示由系统先关闭，随后只关闭本次导入页面。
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
