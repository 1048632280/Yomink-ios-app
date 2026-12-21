import UIKit

/// 由应用根容器承接阅读页的状态栏颜色，避免 SwiftUI 中间容器忽略子控制器偏好。
@MainActor
protocol ReaderStatusBarStyleHosting: AnyObject {
    func setReaderStatusBarStyle(_ style: UIStatusBarStyle?)
}

struct ReaderSystemAppearanceState {
    var settings: ReaderSettings
    var theme: ReaderTheme
    var isViewVisible: Bool
    var isTopBarVisible: Bool
    var isSettingsPanelVisible: Bool
    var isAutoReadPanelVisible: Bool
    var isAutoReading: Bool

    static let initial = ReaderSystemAppearanceState(
        settings: .default,
        theme: .standard,
        isViewVisible: false,
        isTopBarVisible: false,
        isSettingsPanelVisible: false,
        isAutoReadPanelVisible: false,
        isAutoReading: false
    )
}

@MainActor
final class ReaderSystemAppearanceController {
    private static weak var idleTimerOwner: ReaderSystemAppearanceController?
    weak var hostViewController: UIViewController?
    var onStatusBarHiddenChange: (Bool) -> Void
    private(set) var state = ReaderSystemAppearanceState.initial
    private(set) var lastStatusBarHidden = false
    private weak var lastStatusBarHost: (any ReaderStatusBarStyleHosting)?
    private var deferredStatusBarState: ReaderSystemAppearanceState?

    init(
        hostViewController: UIViewController? = nil,
        onStatusBarHiddenChange: @escaping (Bool) -> Void = { _ in }
    ) {
        self.hostViewController = hostViewController
        self.onStatusBarHiddenChange = onStatusBarHiddenChange
    }

    var prefersStatusBarHidden: Bool {
        Self.shouldHideStatusBar(for: deferredStatusBarState ?? state)
    }

    var preferredStatusBarStyle: UIStatusBarStyle {
        let appearance = deferredStatusBarState ?? state
        return appearance.isTopBarVisible || appearance.theme.isDark ? .lightContent : .darkContent
    }

    func update(
        settings: ReaderSettings,
        theme: ReaderTheme,
        isViewVisible: Bool,
        isTopBarVisible: Bool,
        isSettingsPanelVisible: Bool,
        isAutoReadPanelVisible: Bool,
        isAutoReading: Bool
    ) {
        if isViewVisible && (!state.isViewVisible || Self.idleTimerOwner == nil) {
            Self.idleTimerOwner = self
        }
        state = ReaderSystemAppearanceState(
            settings: settings,
            theme: theme,
            isViewVisible: isViewVisible,
            isTopBarVisible: isTopBarVisible,
            isSettingsPanelVisible: isSettingsPanelVisible,
            isAutoReadPanelVisible: isAutoReadPanelVisible,
            isAutoReading: isAutoReading
        )
        refresh()
    }

    // 侧滑返回期间冻结状态栏偏好和根容器通知，阅读可见性与防休眠逻辑仍实时更新。
    func deferStatusBarUpdates() {
        guard deferredStatusBarState == nil else { return }
        deferredStatusBarState = state
    }

    func resumeStatusBarUpdates() {
        guard deferredStatusBarState != nil else { return }
        deferredStatusBarState = nil
        refresh()
    }

    func reset() {
        lastStatusBarHost?.setReaderStatusBarStyle(nil)
        lastStatusBarHost = nil
        deferredStatusBarState = nil
        state = .initial
        updateIdleTimer()
        notifyStatusBarHiddenIfNeeded(forceValue: false)
        refreshStatusBarPreferences()
    }

    func refresh() {
        if !state.isViewVisible {
            lastStatusBarHost?.setReaderStatusBarStyle(nil)
            lastStatusBarHost = nil
        }
        updateIdleTimer()
        guard deferredStatusBarState == nil else { return }
        notifyStatusBarHiddenIfNeeded(forceValue: nil)
        refreshStatusBarPreferences()
    }

    private func updateIdleTimer() {
        // 旧阅读页可能在下一本书打开后才释放，只有当前页面可以撤销常亮。
        guard Self.idleTimerOwner === self else { return }
        UIApplication.shared.isIdleTimerDisabled = state.isViewVisible
            && (state.settings.keepScreenAwake || state.isAutoReading)
        if !state.isViewVisible { Self.idleTimerOwner = nil }
    }

    static func shouldHideStatusBar(for state: ReaderSystemAppearanceState) -> Bool {
        guard state.isViewVisible else {
            return false
        }
        guard state.settings.autoHideStatusBar else {
            return false
        }
        if state.isAutoReading || state.isAutoReadPanelVisible {
            return true
        }
        if state.isSettingsPanelVisible {
            return true
        }
        return !state.isTopBarVisible
    }

    private func notifyStatusBarHiddenIfNeeded(forceValue: Bool?) {
        let isHidden = forceValue ?? prefersStatusBarHidden
        guard isHidden != lastStatusBarHidden else {
            return
        }
        lastStatusBarHidden = isHidden
        onStatusBarHiddenChange(isHidden)
    }

    private func refreshStatusBarPreferences() {
        var controllers: [UIViewController] = []
        if let hostViewController {
            controllers.append(hostViewController)
            if let navigationController = hostViewController.navigationController {
                controllers.append(navigationController)
            }

            var ancestor = hostViewController.parent
            while let current = ancestor {
                controllers.append(current)
                ancestor = current.parent
            }

            if let rootViewController = hostViewController.viewIfLoaded?.window?.rootViewController {
                let host = rootViewController as? any ReaderStatusBarStyleHosting
                if lastStatusBarHost !== host {
                    lastStatusBarHost?.setReaderStatusBarStyle(nil)
                }
                lastStatusBarHost = state.isViewVisible ? host : nil
                host?.setReaderStatusBarStyle(state.isViewVisible ? preferredStatusBarStyle : nil)
                controllers.append(rootViewController)
            }
        }

        var visited = Set<ObjectIdentifier>()
        for controller in controllers {
            guard visited.insert(ObjectIdentifier(controller)).inserted else {
                continue
            }
            controller.setNeedsStatusBarAppearanceUpdate()
        }
    }
}
