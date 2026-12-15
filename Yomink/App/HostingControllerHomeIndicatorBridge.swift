import UIKit
import ObjectiveC

/// 仅为当前页面的 SwiftUI 祖先注入横条与系统边缘手势转发，普通 UIKit 控制器遵循各自 child 协议。
@MainActor
enum HostingControllerHomeIndicatorBridge {
    private static var patchedClasses: Set<ObjectIdentifier> = []

    static func install(in controller: UIViewController) {
        var controllers = [controller]
        if let root = controller.viewIfLoaded?.window?.rootViewController { controllers.append(root) }
        var ancestor = controller.parent
        while let current = ancestor {
            controllers.append(current)
            ancestor = current.parent
        }
        for current in controllers {
            let cls: AnyClass = type(of: current)
            guard isHostingControllerClass(cls), patchedClasses.insert(ObjectIdentifier(cls)).inserted else { continue }
            inject(into: cls)
        }
    }

    /// 通过类名字符串匹配判断是否是 `UIHostingController` 子类。
    /// 不能使用 `isSubclass(of: UIHostingController<...>.superclass())`——
    /// 那个 superclass 是 `UIViewController` 自身,会误伤所有 UIKit VC。
    fileprivate static func isHostingControllerClass(_ cls: AnyClass) -> Bool {
        var current: AnyClass? = cls
        while let c = current {
            if NSStringFromClass(c).contains("UIHostingController") {
                return true
            }
            current = class_getSuperclass(c)
        }
        return false
    }

    private static func inject(into cls: AnyClass) {
        injectMethod(
            into: cls,
            selector: #selector(getter: UIViewController.childForHomeIndicatorAutoHidden),
            donorSelector: #selector(HostingHomeIndicatorBridgeDonor.bridge_childForHomeIndicatorAutoHidden)
        )
        injectMethod(
            into: cls,
            selector: #selector(getter: UIViewController.childForScreenEdgesDeferringSystemGestures),
            donorSelector: #selector(HostingHomeIndicatorBridgeDonor.bridge_childForScreenEdgesDeferringSystemGestures)
        )
        injectMethod(
            into: cls,
            selector: #selector(getter: UIViewController.preferredScreenEdgesDeferringSystemGestures),
            donorSelector: #selector(HostingHomeIndicatorBridgeDonor.bridge_preferredScreenEdgesDeferringSystemGestures)
        )
    }

    private static func injectMethod(
        into cls: AnyClass,
        selector: Selector,
        donorSelector: Selector
    ) {
        guard let donorMethod = class_getInstanceMethod(
            HostingHomeIndicatorBridgeDonor.self,
            donorSelector
        ) else { return }

        // 用 replace 强制覆盖:SwiftUI 的 UIHostingController 自带这些
        // getter 的默认实现(均返回 nil / []),class_addMethod 会因方法已存在
        // 而静默失败,必须用 replace 才能真正生效。
        class_replaceMethod(
            cls,
            selector,
            method_getImplementation(donorMethod),
            method_getTypeEncoding(donorMethod)
        )
    }
}

/// 仅用于承载注入方法的实现宿主。运行时这些方法体会被复制到每个
/// `UIHostingController` 子类的方法表里;调用时 `self` 指向真实的
/// hosting controller 实例。
@MainActor
private final class HostingHomeIndicatorBridgeDonor: UIViewController {
    @objc func bridge_childForHomeIndicatorAutoHidden() -> UIViewController? {
        Self.nextController(from: self, forHomeIndicator: true)
    }

    @objc func bridge_childForScreenEdgesDeferringSystemGestures() -> UIViewController? {
        Self.nextController(from: self, forHomeIndicator: false)
    }

    @objc func bridge_preferredScreenEdgesDeferringSystemGestures() -> UIRectEdge {
        var current: UIViewController = self
        var visited: Set<ObjectIdentifier> = [ObjectIdentifier(self)]
        while let next = Self.nextController(from: current, forHomeIndicator: false) {
            guard visited.insert(ObjectIdentifier(next)).inserted else { return [] }
            current = next
        }
        guard current !== self else { return [] }
        return current.preferredScreenEdgesDeferringSystemGestures
    }

    private static func nextController(from controller: UIViewController, forHomeIndicator: Bool) -> UIViewController? {
        if let presented = controller.presentedViewController, !presented.isBeingDismissed { return presented }
        if let navigation = controller as? UINavigationController {
            return navigation.visibleViewController ?? navigation.topViewController
        }
        if HostingControllerHomeIndicatorBridge.isHostingControllerClass(type(of: controller)) {
            return controller.children.last
        }
        // 阅读器可以有分页等内部子容器，但最终决策仍属于阅读器自身。
        return forHomeIndicator ? controller.childForHomeIndicatorAutoHidden : controller.childForScreenEdgesDeferringSystemGestures
    }
}
