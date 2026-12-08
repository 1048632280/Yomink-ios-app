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

        if let url = launchOptions?[.url] as? URL {
            DispatchQueue.main.async { [weak self] in
                self?.applicationOpenURL(url)
            }
        }

        return true
    }

    func application(
        _ app: UIApplication,
        open url: URL,
        options: [UIApplication.OpenURLOptionsKey: Any] = [:]
    ) -> Bool {
        DispatchQueue.main.async { [weak self] in
            self?.applicationOpenURL(url)
        }
        return true
    }

    func applicationOpenURL(_ url: URL) {
        ExternalOpenURLRelay.shared.receive(url)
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

final class ExternalOpenURLRelay: ObservableObject {
    static let shared = ExternalOpenURLRelay()

    @Published private(set) var event: ExternalOpenURLEvent?
    private var lastReceivedURL: URL?
    private var lastReceivedAt = Date.distantPast

    func receive(_ url: URL) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.receive(url)
            }
            return
        }

        let now = Date()
        if lastReceivedURL == url,
           now.timeIntervalSince(lastReceivedAt) < 0.5 {
            return
        }

        lastReceivedURL = url
        lastReceivedAt = now
        event = ExternalOpenURLEvent(url: url)
    }

    func clear(_ event: ExternalOpenURLEvent) {
        guard self.event == event else {
            return
        }

        self.event = nil
    }
}

struct ExternalOpenURLEvent: Equatable, Identifiable {
    let id = UUID()
    let url: URL
}
