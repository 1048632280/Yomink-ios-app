import Combine
import SwiftUI
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    let environment: AppEnvironment
    private var appearanceSubscription: AnyCancellable?
    private var pendingDocuments: [URL] = []
    private var delivery: DocumentDelivery?
    private let readiness = LibraryPresentationReadiness()

    // 一次交付从确认到导入页离栈共用身份，迟到的回调不能结束下一次交付。
    private final class DocumentDelivery {
        enum Phase {
            case waiting, confirming, preparing
            case editing(page: UUID, opening: Book?)
            case opening
        }

        let id = UUID()
        let url: URL
        var phase = Phase.waiting
        var bootstrap: AnyCancellable?
        var preparation: Task<Void, Never>?
        var presentation: ((UIViewController) -> Void)?

        init(url: URL) { self.url = url }
        deinit { preparation?.cancel() }
    }

    override init() {
        environment = AppEnvironment.live()
        super.init()
    }

    init(environment: AppEnvironment) {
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
        if let url = launchOptions?[.url] as? URL, url.isFileURL { environment.cancelStartupReading() }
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
        guard url.isFileURL else { return false }
        environment.cancelStartupReading()
        // 同一交付副本仍在使用时不重复排入，避免清理时删除新请求的来源。
        if delivery?.url != url, !pendingDocuments.contains(url) {
            pendingDocuments.append(url)
            presentNextDocument()
        }
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        presentWhenReady()
    }

    private func presentNextDocument() {
        guard delivery == nil, !pendingDocuments.isEmpty else { return }
        let url = pendingDocuments.removeFirst()
        let document = DocumentDelivery(url: url)
        let id = document.id
        delivery = document
        whenPresentationIsReady { [weak self] presenter in
            guard let self, self.delivery?.id == id else { return }
            guard url.pathExtension.lowercased() == "txt" else {
                LocalTextImportFiles.removeInboxCopy(url)
                let alert = UIAlertController(title: NSLocalizedString("import.error.title", comment: ""),
                                              message: NSLocalizedString("import.error.unsupportedFileType", comment: ""), preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default) { [weak self] _ in
                    self?.finishDocument(id: id)
                })
                presenter.present(alert, animated: true)
                return
            }
            self.delivery?.phase = .confirming
            let message = String(format: NSLocalizedString("import.local.confirm.message", comment: ""), url.lastPathComponent)
            let alert = UIAlertController(title: NSLocalizedString("import.local.confirm.title", comment: ""), message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.cancel", comment: ""), style: .cancel) { [weak self] _ in
                guard self?.delivery?.id == id else { return }
                self?.cancelLocalTextImport()
            })
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.confirm", comment: ""), style: .default) { [weak self] _ in
                guard self?.delivery?.id == id else { return }
                self?.confirmLocalTextImport()
            })
            presenter.present(alert, animated: true)
        }
    }

    func confirmLocalTextImport() {
        guard let delivery, case .confirming = delivery.phase else { return }
        let id = delivery.id
        let url = delivery.url
        delivery.phase = .preparing
        environment.preparingLocalTextImport = id
        // UIAlertAction 由系统收回确认窗；等它离场后重新取得当前宿主，不能 dismiss 底层页面。
        whenPresentationIsReady { [weak self] _ in
            guard self?.delivery?.id == id else { return }
            self?.prepareLocalTextImport(url, id: id)
        }
    }

    func cancelLocalTextImport() {
        guard let delivery, case .confirming = delivery.phase else { return }
        finishDocument(id: delivery.id)
    }

    private func finishDocument(id: UUID) {
        guard let document = delivery, document.id == id else { return }
        if environment.preparingLocalTextImport == id { environment.preparingLocalTextImport = nil }
        readiness.cancel()
        delivery = nil
        if document.url.pathExtension.lowercased() == "txt" { LocalTextImportFiles.removeInboxCopy(document.url) }
        presentNextDocument()
    }

    private func prepareLocalTextImport(_ url: URL, id: UUID) {
        // 与内部导入共用轻量预览；正文解码和分章只在用户点击导入后执行。
        delivery?.bootstrap = environment.$bootstrapState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, self.delivery?.id == id else { return }
                switch state {
                case .bootstrapping:
                    break
                case let .ready(services):
                    self.delivery?.bootstrap?.cancel()
                    self.delivery?.bootstrap = nil
                    self.delivery?.preparation = Task { @MainActor [weak self] in
                        do {
                            let preview = try await services.importService.previewImport(from: url)
                            try Task.checkCancellation()
                            guard let self, self.delivery?.id == id else { return }
                            self.whenPresentationIsReady { [weak self] _ in
                                guard let self, self.delivery?.id == id else { return }
                                self.openLocalTextImport(preview)
                            }
                        } catch is CancellationError {
                            self?.finishDocument(id: id)
                        } catch {
                            guard !Task.isCancelled, let self, self.delivery?.id == id else { return }
                            self.showLocalTextImportError(
                                String(format: NSLocalizedString("import.local.readError", comment: ""), error.localizedDescription),
                                sourceURL: url
                            )
                        }
                    }
                case let .failed(message):
                    self.delivery?.bootstrap?.cancel()
                    self.delivery?.bootstrap = nil
                    self.showLocalTextImportError(message, sourceURL: url)
                }
            }
    }

    private func showLocalTextImportError(_ message: String, sourceURL: URL) {
        whenPresentationIsReady { [weak self] presenter in
            guard let self, self.delivery?.url == sourceURL, let id = self.delivery?.id else { return }
            let alert = UIAlertController(title: NSLocalizedString("import.error.title", comment: ""),
                                          message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default) { [weak self] _ in
                self?.finishDocument(id: id)
            })
            presenter.present(alert, animated: true)
        }
    }

    private func openLocalTextImport(_ preview: ImportBookPreview) {
        guard let id = delivery?.id else { return }
        let route = LocalTextImportRoute(
            preview: preview,
            onImported: { [weak self] in
                guard self?.delivery?.id == id else { return }
                self?.closeLocalTextImport()
            },
            onOpenExistingBook: { [weak self] book in
                guard self?.delivery?.id == id else { return }
                self?.closeLocalTextImport(opening: book)
            },
            onRemoved: { [weak self] in self?.importPageRemoved(id: id) }
        )
        delivery?.phase = .editing(page: route.id, opening: nil)
        environment.localTextImport = route
        environment.preparingLocalTextImport = nil
    }

    func closeLocalTextImport(opening book: Book? = nil) {
        guard let delivery, case let .editing(pageID, _) = delivery.phase,
              environment.localTextImport?.id == pageID else { return }
        delivery.phase = .editing(page: pageID, opening: book)
        // 重复书提示由系统先关闭，下一步由导入页真实离栈事件触发。
        whenPresentationIsReady { [weak self] _ in
            guard self?.environment.localTextImport?.id == pageID else { return }
            self?.environment.localTextImport = nil
        }
    }

    private func importPageRemoved(id: UUID) {
        guard let delivery, delivery.id == id, case let .editing(pageID, book) = delivery.phase else { return }
        delivery.phase = .opening
        if environment.localTextImport?.id == pageID { environment.localTextImport = nil }
        guard let book else { finishDocument(id: id); return }
        environment.localTextBookSelections.send(LocalTextBookSelection(book: book) { [weak self] in
            self?.finishDocument(id: id)
        })
    }

    private func whenPresentationIsReady(_ action: @escaping (UIViewController) -> Void) {
        delivery?.presentation = action
        DispatchQueue.main.async { [weak self] in self?.presentWhenReady() }
    }

    private func presentWhenReady() {
        guard let action = delivery?.presentation, let root = window?.rootViewController,
              UIApplication.shared.applicationState == .active else { return }
        let retry: () -> Void = { [weak self] in self?.presentWhenReady() }
        let presenter = topController(root)
        if presenter is UIAlertController {
            readiness.afterDismissal(of: presenter, perform: retry)
            return
        }
        if let transitioning = transitioningController(in: root),
           readiness.afterTransition(of: transitioning, perform: retry) { return }
        guard readiness.canPresent(from: presenter, retry: retry) else { return }
        delivery?.presentation = nil
        action(presenter)
    }

    private func transitioningController(in controller: UIViewController) -> UIViewController? {
        if controller.transitionCoordinator != nil { return controller }
        for child in controller.children {
            if let transitioning = transitioningController(in: child) { return transitioning }
        }
        return nil
    }

    private func topController(_ controller: UIViewController) -> UIViewController {
        if let presented = controller.presentedViewController { return topController(presented) }
        if let navigation = controller as? UINavigationController, let visible = navigation.visibleViewController { return topController(visible) }
        if let tabs = controller as? UITabBarController, let selected = tabs.selectedViewController { return topController(selected) }
        return controller
    }
}

/// 书架接纳或取消本次阅读跳转后再处理下一份分享。
struct LocalTextBookSelection {
    let book: Book
    let onOpened: () -> Void
}

/// 根宿主读取当前阅读页的系统偏好，离场后恢复 SwiftUI 默认策略。
final class YominkHostingController<Content: View>: UIHostingController<Content>, ReaderStatusBarStyleHosting, ReaderSystemGestureHosting {
    let readerGestureBridge = HostingControllerHomeIndicatorBridge()

    private var activeReader: UIViewController? { readerGestureBridge.activeReader(in: self) }

    override var childForHomeIndicatorAutoHidden: UIViewController? {
        activeReader == nil ? super.childForHomeIndicatorAutoHidden : nil
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        activeReader?.prefersHomeIndicatorAutoHidden ?? super.prefersHomeIndicatorAutoHidden
    }

    override var childForScreenEdgesDeferringSystemGestures: UIViewController? {
        activeReader == nil ? super.childForScreenEdgesDeferringSystemGestures : nil
    }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        activeReader?.preferredScreenEdgesDeferringSystemGestures ?? super.preferredScreenEdgesDeferringSystemGestures
    }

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
