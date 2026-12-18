import UIKit

/// 阅读器只向所属窗口的根宿主登记，不影响其他 SwiftUI 或 UIKit 容器。
@MainActor
protocol ReaderSystemGestureHosting: AnyObject {
    var readerGestureBridge: HostingControllerHomeIndicatorBridge { get }
}

@MainActor
final class HostingControllerHomeIndicatorBridge {
    private weak var owner: UIViewController?

    func update(_ reader: UIViewController, visible: Bool) {
        if visible { owner = reader }
        else if owner === reader { owner = nil }
    }

    func activeReader(in host: UIViewController) -> UIViewController? {
        guard let owner, owner.viewIfLoaded?.window?.rootViewController === host else { return nil }
        // 原生导航只在当前页面是阅读器所在页时转发。弹窗和辅助页保留自己的系统策略。
        var current: UIViewController? = owner
        while let controller = current {
            if let presented = controller.presentedViewController, !presented.isBeingDismissed { return nil }
            if controller === host { return owner }
            if let navigation = controller.parent as? UINavigationController,
               navigation.visibleViewController !== controller { return nil }
            current = controller.parent
        }
        return nil
    }
}
