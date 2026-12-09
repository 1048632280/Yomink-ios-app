import SwiftUI
import UIKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    let environment: AppEnvironment

    override init() {
        _ = HostingControllerHomeIndicatorBridge.install
        environment = AppEnvironment.live()
        super.init()
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        return true
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

/// 窗口与分享上下文归同一 Scene 所有，分别接收冷启动和已运行时的系统交付。
@MainActor
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    let externalOpenURLRelay = ExternalOpenURLRelay()

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene,
              let appDelegate = UIApplication.shared.delegate as? AppDelegate else { return }

        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = YominkHostingController(rootView:
            LibraryView(externalOpenURLRelay: externalOpenURLRelay).environmentObject(appDelegate.environment)
        )
        self.window = window
        window.makeKeyAndVisible()
        externalOpenURLRelay.setSceneActive(windowScene.activationState == .foregroundActive)
        // 冷启动的 URL 只在连接上下文中交付，不能等待后续 openURLContexts 回调。
        receive(connectionOptions.urlContexts)
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        receive(URLContexts)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        externalOpenURLRelay.setSceneActive(true)
        externalOpenURLRelay.receivePendingInboxFileIfIdle()
    }

    func sceneWillResignActive(_ scene: UIScene) {
        externalOpenURLRelay.setSceneActive(false)
    }

    private func receive(_ contexts: Set<UIOpenURLContext>) {
        let items = contexts.map { (url: $0.url, openInPlace: $0.options.openInPlace) }
        guard let selected = Self.selectIncomingURL(from: items) else { return }
        externalOpenURLRelay.receive(selected.url, openInPlace: selected.openInPlace)
    }

    /// 一次收到多个外部文件时优先选择支持的文本文件，避免循环并发相互取消。
    static func selectIncomingURL(
        from items: [(url: URL, openInPlace: Bool)]
    ) -> (url: URL, openInPlace: Bool)? {
        let ordered = items.sorted { $0.url.absoluteString < $1.url.absoluteString }
        return ordered.first { $0.url.isFileURL && ImportService.isSupportedTextFile($0.url) } ?? ordered.first
    }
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

@MainActor
final class ExternalOpenURLRelay: ObservableObject {
    @Published private(set) var event: ExternalOpenURLEvent?
    @Published private(set) var isReceiving = false
    @Published private(set) var isSceneActive = false
    private var incomingID = UUID()

    func setSceneActive(_ active: Bool) {
        isSceneActive = active
    }

    func receivePendingInboxFileIfIdle(in inboxDirectory: URL? = nil) {
        guard !isReceiving, event == nil,
              let inboxURL = SharedImportFile.pendingInboxFileURL(in: inboxDirectory)
        else { return }
        receive(inboxURL, openInPlace: false, inboxDirectory: inboxDirectory)
    }

    func receive(_ url: URL, openInPlace: Bool? = nil, inboxDirectory: URL? = nil) {
        // 每次系统交付都独立处理，同一路径的新 URL 可能携带新的访问授权。
        let requestID = UUID()
        incomingID = requestID
        if let event, case let .success(previousURL) = event.result {
            SharedImportFile.discard(previousURL)
        }
        event = nil

        guard url.isFileURL, ImportService.isSupportedTextFile(url) else {
            isReceiving = false
            event = ExternalOpenURLEvent(result: .success(url))
            return
        }

        // 在系统交付 URL 时立即取得权限；复制结束前一直持有，不能等用户确认后才访问。
        let accessGranted = url.startAccessingSecurityScopedResource()
        isReceiving = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                defer {
                    if accessGranted { url.stopAccessingSecurityScopedResource() }
                }
                return Result {
                    try SharedImportFile.stage(
                        from: url,
                        securityScopeGranted: accessGranted,
                        openInPlace: openInPlace,
                        inboxDirectory: inboxDirectory
                    )
                }
            }.value
            guard incomingID == requestID else {
                if case let .success(stagedURL) = result { SharedImportFile.discard(stagedURL) }
                return
            }
            isReceiving = false
            event = ExternalOpenURLEvent(result: result, inboxSourceURL: url, inboxDirectory: inboxDirectory)
        }
    }

    func clear(_ event: ExternalOpenURLEvent) {
        guard self.event?.id == event.id else { return }
        if case .success = event.result, let sourceURL = event.inboxSourceURL {
            SharedImportFile.cleanupInboxFileIfNeeded(sourceURL, inboxDirectory: event.inboxDirectory)
        }
        // 消费后副本归导入页面所有，不能在这里删除。
        self.event = nil
    }
}

struct ExternalOpenURLEvent: Identifiable {
    let id = UUID()
    let result: Result<URL, Error>
    var inboxSourceURL: URL? = nil
    var inboxDirectory: URL? = nil
}
