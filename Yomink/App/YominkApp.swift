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

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        let rootView = LibraryView()
            .environmentObject(environment)

        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = YominkHostingController(rootView: rootView)
        self.window = window
        window.makeKeyAndVisible()

        // 冷启动 URL 也由系统随后调用 open 回调交付，不能提前消费启动字典中的路径。
        return true
    }

    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        // Apple 约定未设置 openInPlace 时按副本处理；保留系统交付的 URL 本身及其授权。
        ExternalOpenURLRelay.shared.receive(url, openInPlace: options[.openInPlace] as? Bool ?? false)
        return true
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
    static let shared = ExternalOpenURLRelay()

    @Published private(set) var event: ExternalOpenURLEvent?
    @Published private(set) var isReceiving = false
    private var incomingID = UUID()

    func receive(_ url: URL, openInPlace: Bool? = nil) {
        // 每次系统交付都独立处理，同一路径的新 URL 可能携带新的访问授权。
        let requestID = UUID()
        incomingID = requestID
        if let event, case let .success(previousURL) = event.result {
            SharedImportFile.discard(previousURL)
        }
        event = nil

        guard url.isFileURL, url.pathExtension.lowercased() == "txt" else {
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
                    try SharedImportFile.stage(from: url, securityScopeGranted: accessGranted, openInPlace: openInPlace)
                }
            }.value
            guard incomingID == requestID else {
                if case let .success(stagedURL) = result { SharedImportFile.discard(stagedURL) }
                return
            }
            isReceiving = false
            event = ExternalOpenURLEvent(result: result)
        }
    }

    func clear(_ event: ExternalOpenURLEvent) {
        guard self.event?.id == event.id else { return }
        // 消费后副本归导入页面所有，不能在这里删除。
        self.event = nil
    }
}

struct ExternalOpenURLEvent: Identifiable {
    let id = UUID()
    let result: Result<URL, Error>
}
