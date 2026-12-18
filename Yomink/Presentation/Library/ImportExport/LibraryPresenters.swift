import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 页面共用原生导航栏；抽屉只改变书架与导航栏的位置，不切换系统栏显隐。
struct LibraryNavigationContainer<Content: View, Destinations: View>: View {
    private let content: (CGFloat) -> Content
    private let destinations: Destinations
    private let drawerOffset: CGFloat
    private let opensFromLeft: Bool
    private let onRootReady: (UINavigationController) -> Void
    private let onRootCovered: () -> Void
    private let onNavigationBarHeightChange: (CGFloat) -> Void

    init(
        drawerOffset: CGFloat,
        opensFromLeft: Bool,
        onRootReady: @escaping (UINavigationController) -> Void = { _ in },
        onRootCovered: @escaping () -> Void,
        onNavigationBarHeightChange: @escaping (CGFloat) -> Void,
        @ViewBuilder content: @escaping (CGFloat) -> Content,
        @ViewBuilder destinations: () -> Destinations
    ) {
        self.drawerOffset = drawerOffset
        self.opensFromLeft = opensFromLeft
        self.onRootReady = onRootReady
        self.onRootCovered = onRootCovered
        self.onNavigationBarHeightChange = onNavigationBarHeightChange
        self.content = content
        self.destinations = destinations()
    }

    var body: some View {
        NavigationView {
            LibraryDrawerFrame(offset: drawerOffset, opensFromLeft: opensFromLeft,
                               onRootReady: onRootReady, onCovered: onRootCovered, onBarHeightChange: onNavigationBarHeightChange,
                               content: content, destinations: destinations)
                .navigationBarHidden(false)
                .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
    }
}

/// SwiftUI 只插值一次，正文和原生导航栏都读取当前帧的同一个位移。
private struct LibraryDrawerFrame<Content: View, Destinations: View>: View, Animatable {
    var offset: CGFloat
    let opensFromLeft: Bool
    let onRootReady: (UINavigationController) -> Void
    let onCovered: () -> Void
    let onBarHeightChange: (CGFloat) -> Void
    let content: (CGFloat) -> Content
    let destinations: Destinations

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    var body: some View {
        content(offset)
            .background {
                destinations
                LibraryNavigationObserver(drawerOffset: offset, opensFromLeft: opensFromLeft,
                                          onRootReady: onRootReady, onCovered: onCovered, onBarHeightChange: onBarHeightChange)
                    .frame(width: 0, height: 0)
            }
    }
}

private struct LibraryNavigationObserver: UIViewControllerRepresentable {
    let drawerOffset: CGFloat
    let opensFromLeft: Bool
    let onRootReady: (UINavigationController) -> Void
    let onCovered: () -> Void
    let onBarHeightChange: (CGFloat) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.transitions.onRootReady = onRootReady
        controller.onCovered = onCovered
        controller.onBarHeightChange = onBarHeightChange
        controller.transitions.opensFromLeft = opensFromLeft
        controller.drawerOffset = drawerOffset
        controller.updateNavigation()
    }

    final class Controller: UIViewController {
        let transitions = LibraryNavigationTransitions()
        var onCovered: (() -> Void)?
        var onBarHeightChange: ((CGFloat) -> Void)?
        var drawerOffset: CGFloat = 0
        private var lastReportedHeight: CGFloat = 0
        private var lastOffset: CGFloat?

        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            updateNavigation()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            updateNavigation()
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            updateNavigation()
            transitions.reportRootIfVisible()
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            onCovered?()
        }

        func updateNavigation() {
            guard let navigation = navigationController else { return }
            var ancestor = parent
            while let current = ancestor, !navigation.viewControllers.contains(where: { $0 === current }) {
                ancestor = current.parent
            }
            guard let root = ancestor else { return }
            // 书架的 UIKit 根视图同样覆盖底部安全区，避免桥接视图外露系统白底。
            root.viewIfLoaded?.backgroundColor = .systemGray6
            navigation.view.backgroundColor = .systemGray6
            transitions.install(on: navigation, root: root)
            transitions.rootDrawerOffset = drawerOffset
            let height = navigation.navigationBar.bounds.height
            if height > 0, abs(height - lastReportedHeight) > 0.5 {
                lastReportedHeight = height
                DispatchQueue.main.async { [weak self] in self?.onBarHeightChange?(height) }
            }
            guard navigation.topViewController === root, navigation.transitionCoordinator == nil,
                  lastOffset != drawerOffset else { return }
            lastOffset = drawerOffset
            // 使用当前帧的位移，不再启动另一套 UIKit 动画。
            UIView.performWithoutAnimation {
                navigation.navigationBar.transform = CGAffineTransform(translationX: drawerOffset, y: 0)
            }
        }
    }
}

/// 只接管抽屉进入首层页面的动画，返回与二级页面继续交给系统。
@MainActor
final class LibraryNavigationTransitions: NSObject, UINavigationControllerDelegate, UIGestureRecognizerDelegate {
    private weak var root: UIViewController?
    private weak var navigation: UINavigationController?
    private weak var previousDelegate: UINavigationControllerDelegate?
    private weak var popGesture: UIGestureRecognizer?
    private weak var previousPopDelegate: UIGestureRecognizerDelegate?
    var onRootReady: ((UINavigationController) -> Void)?

    func reportRootIfVisible() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let navigation = self.navigation, navigation.topViewController === self.root else { return }
            self.onRootReady?(navigation)
        }
    }

    var opensFromLeft = false
    var rootDrawerOffset: CGFloat = 0
    private var drawerPushAnimator: LibraryDrawerPagePushAnimator?

    func install(on navigation: UINavigationController, root: UIViewController) {
        let isNewNavigation = self.navigation !== navigation
        self.root = root
        self.navigation = navigation
        // 返回文字属于上一页的导航项，仅覆盖书架，不修改二级页面的默认标题。
        root.navigationItem.backButtonTitle = NSLocalizedString("common.back", comment: "")
        if popGesture !== navigation.interactivePopGestureRecognizer {
            popGesture = navigation.interactivePopGestureRecognizer
            previousPopDelegate = popGesture?.delegate
        }
        // 子页面可临时接管代理并转发给本对象，重复安装不能反过来保存子页面形成闭环。
        if navigation.delegate !== self,
           isNewNavigation || navigation.delegate == nil || navigation.delegate === previousDelegate {
            previousDelegate = navigation.delegate
            navigation.delegate = self
        }
        if navigation.transitionCoordinator == nil {
            updatePopGesture(in: navigation)
        }
    }

    private func updatePopGesture(in navigation: UINavigationController) {
        guard let gesture = popGesture else { return }
        if navigation.topViewController === root || navigation.isNavigationBarHidden {
            if gesture.delegate === self { gesture.delegate = previousPopDelegate }
            return
        }
        // 保留系统手势的识别器和返回动画，只接管普通页面的启动条件。
        // 阅读页和全屏九宫格有自己的代理，不能被书架的更新覆盖。
        guard gesture.delegate == nil || gesture.delegate === previousPopDelegate || gesture.delegate === self else { return }
        gesture.delegate = self
        gesture.isEnabled = true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === popGesture, let navigation else { return false }
        return navigation.viewControllers.count > 1
            && !navigation.isNavigationBarHidden
            && navigation.transitionCoordinator == nil
            && !navigation.isBeingDismissed
    }

    func navigationControllerSupportedInterfaceOrientations(_ navigationController: UINavigationController) -> UIInterfaceOrientationMask {
        previousDelegate?.navigationControllerSupportedInterfaceOrientations?(navigationController)
            ?? navigationController.topViewController?.supportedInterfaceOrientations ?? .all
    }

    func navigationControllerPreferredInterfaceOrientationForPresentation(_ navigationController: UINavigationController) -> UIInterfaceOrientation {
        previousDelegate?.navigationControllerPreferredInterfaceOrientationForPresentation?(navigationController)
            ?? navigationController.topViewController?.preferredInterfaceOrientationForPresentation ?? .portrait
    }

    private func prepareDrawerPush(in navigation: UINavigationController) -> LibraryDrawerPagePushAnimator {
        if let drawerPushAnimator { return drawerPushAnimator }
        let animator = LibraryDrawerPagePushAnimator(opensFromLeft: opensFromLeft, navigation: navigation)
        drawerPushAnimator = animator
        return animator
    }

    func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        // 在 SwiftUI 更新导航项目之前保存离场栏，避免把目标标题误当成书架标题。
        if animated, viewController !== root, abs(rootDrawerOffset) > 0.5 {
            _ = prepareDrawerPush(in: navigationController)
        }
        previousDelegate?.navigationController?(navigationController, willShow: viewController, animated: animated)
        root?.navigationItem.backButtonTitle = NSLocalizedString("common.back", comment: "")
        if let drawerPushAnimator {
            drawerPushAnimator.showSourceBar()
            return
        }
        let offset = viewController === root ? rootDrawerOffset : 0
        navigationController.navigationBar.transform = CGAffineTransform(translationX: offset, y: 0)
    }

    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        previousDelegate?.navigationController?(navigationController, didShow: viewController, animated: animated)
        drawerPushAnimator?.finish(cancelled: viewController === root)
        drawerPushAnimator = nil
        navigationController.navigationBar.transform = CGAffineTransform(translationX: viewController === root ? rootDrawerOffset : 0, y: 0)
        updatePopGesture(in: navigationController)
        if viewController === root { reportRootIfVisible() }
    }

    func navigationController(_ navigationController: UINavigationController, animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController, to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        if operation == .push, fromVC === root, abs(rootDrawerOffset) > 0.5 {
            return prepareDrawerPush(in: navigationController)
        }
        return previousDelegate?.navigationController?(navigationController, animationControllerFor: operation, from: fromVC, to: toVC)
    }

    func navigationController(_ navigationController: UINavigationController,
                              interactionControllerFor animationController: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        if animationController is LibraryDrawerPagePushAnimator { return nil }
        return previousDelegate?.navigationController?(navigationController, interactionControllerFor: animationController)
    }
}

/// 离场导航栏的快照与书架共用同一动画块、曲线和位移，目标原生栏保持原位淡入。
@MainActor
final class LibraryDrawerPagePushAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let opensFromLeft: Bool
    private weak var navigation: UINavigationController?
    private let sourceBar: UIView?
    private let sourceBarFrame: CGRect
    private let originalBarTransform: CGAffineTransform
    private let originalBarAlpha: CGFloat

    init(opensFromLeft: Bool, navigation: UINavigationController) {
        self.opensFromLeft = opensFromLeft
        self.navigation = navigation
        let bar = navigation.navigationBar
        sourceBar = bar.snapshotView(afterScreenUpdates: false)
        sourceBarFrame = bar.convert(bar.bounds, to: navigation.view)
        originalBarTransform = bar.transform
        originalBarAlpha = bar.alpha
        super.init()
        sourceBar?.accessibilityIdentifier = "drawer-push-source-bar"
        sourceBar?.isUserInteractionEnabled = false
    }

    func showSourceBar() {
        guard let navigation else { return }
        if let sourceBar, sourceBar.superview == nil {
            sourceBar.frame = sourceBarFrame
            navigation.view.addSubview(sourceBar)
        }
        // 原生栏先在快照后面准备目标项目，不显示独立的横向回中过程。
        UIView.performWithoutAnimation {
            navigation.navigationBar.alpha = 0
            navigation.navigationBar.transform = .identity
        }
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        UIAccessibility.isReduceMotionEnabled ? 0.15 : 0.35
    }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        guard let from = context.view(forKey: .from), let to = context.view(forKey: .to),
              let destination = context.viewController(forKey: .to) else {
            finish(cancelled: true)
            context.completeTransition(false)
            return
        }
        showSourceBar()
        let container = context.containerView
        let fromTransform = from.transform
        let toTransform = to.transform
        let fromAlpha = from.alpha
        let toAlpha = to.alpha
        let direction: CGFloat = opensFromLeft ? -1 : 1
        let reduced = UIAccessibility.isReduceMotionEnabled
        let departure = -direction * container.bounds.width * 0.3
        to.frame = context.finalFrame(for: destination)
        container.addSubview(to)
        // 离场栏快照遮盖期间完成目标页与导航项目布局，再一同淡入，避免按钮晚一帧跳出。
        to.layoutIfNeeded()
        navigation?.navigationBar.layoutIfNeeded()
        to.transform = reduced ? toTransform : toTransform.translatedBy(x: direction * container.bounds.width, y: 0)
        if reduced { to.alpha = 0 }
        UIView.animate(withDuration: transitionDuration(using: context), delay: 0,
                       options: [.curveEaseInOut, .allowUserInteraction], animations: {
            to.transform = toTransform
            self.navigation?.navigationBar.alpha = self.originalBarAlpha
            if reduced {
                from.alpha = 0
                to.alpha = toAlpha
                self.sourceBar?.alpha = 0
            } else {
                from.transform = fromTransform.translatedBy(x: departure, y: 0)
                self.sourceBar?.transform = CGAffineTransform(translationX: departure, y: 0)
                self.sourceBar?.alpha = 0
            }
        }, completion: { _ in
            from.transform = fromTransform
            to.transform = toTransform
            from.alpha = fromAlpha
            to.alpha = toAlpha
            self.finish(cancelled: context.transitionWasCancelled)
            context.completeTransition(!context.transitionWasCancelled)
        })
    }

    func finish(cancelled: Bool) {
        sourceBar?.removeFromSuperview()
        navigation?.navigationBar.transform = cancelled ? originalBarTransform : .identity
        navigation?.navigationBar.alpha = originalBarAlpha
    }
}

/// 同一展示者只保留一个等待事件。观察公开的转场容器，不改动系统弹窗的代理或内部视图。
@MainActor
final class LibraryPresentationReadiness {
    private var generation = 0
    private weak var observer: WindowObserver?

    func cancel() {
        generation += 1
        observer?.onChange = nil
        observer?.removeFromSuperview()
    }

    func canPresent(from controller: UIViewController, retry: @escaping () -> Void) -> Bool {
        cancel()
        var ancestor: UIViewController? = controller
        while let current = ancestor {
            if let blocker = current.presentedViewController {
                afterDismissal(of: blocker, perform: retry)
                return false
            }
            if afterTransition(of: current, perform: retry) { return false }
            ancestor = current.parent
        }
        if controller.viewIfLoaded?.window == nil {
            observe(controller.view, attached: true, perform: retry)
            return false
        }
        return true
    }

    @discardableResult
    func afterTransition(of controller: UIViewController, perform action: @escaping () -> Void) -> Bool {
        guard let coordinator = controller.transitionCoordinator else { return false }
        cancel()
        let token = generation
        return coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            DispatchQueue.main.async {
                guard self?.generation == token else { return }
                action()
            }
        }
    }

    func afterDismissal(of controller: UIViewController, perform action: @escaping () -> Void) {
        if afterTransition(of: controller, perform: action) { return }
        if let presenter = controller.presentingViewController, afterTransition(of: presenter, perform: action) { return }
        if let container = controller.presentationController?.containerView, container.window != nil {
            observe(container, attached: false, perform: action)
            return
        }
        // 自定义展示可能没有转场容器。系统弹窗只观察外层，不能修改其内部视图。
        let host = controller is UIAlertController ? controller.viewIfLoaded?.superview : controller.viewIfLoaded
        if let host, host.window != nil {
            observe(host, attached: false, perform: action)
            return
        }
        // 视图已离窗时 presentingViewController 可能尚未清空，下一轮重新确认展示树。
        cancel()
        let token = generation
        DispatchQueue.main.async { [weak self] in
            guard self?.generation == token else { return }
            action()
        }
    }

    private func observe(_ view: UIView, attached: Bool, perform action: @escaping () -> Void) {
        cancel()
        let token = generation
        let observer = WindowObserver()
        observer.isUserInteractionEnabled = false
        observer.onChange = { [weak self, weak observer] in
            guard (observer?.window != nil) == attached else { return }
            observer?.onChange = nil
            DispatchQueue.main.async {
                observer?.removeFromSuperview()
                guard self?.generation == token else { return }
                action()
            }
        }
        self.observer = observer
        view.addSubview(observer)
    }

    private final class WindowObserver: UIView {
        var onChange: (() -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onChange?()
        }
    }
}

struct DocumentPickerPresenter: UIViewControllerRepresentable {
    @Binding fileprivate var isPresented: Bool
    fileprivate let allowedContentTypes: [UTType]
    fileprivate var asCopy = true
    fileprivate let onPresented: () -> Void
    fileprivate let onCompletion: (URL) -> Void

    init(
        isPresented: Binding<Bool>,
        allowedContentTypes: [UTType],
        asCopy: Bool = true,
        onPresented: @escaping () -> Void,
        onCompletion: @escaping (URL) -> Void
    ) {
        self._isPresented = isPresented
        self.allowedContentTypes = allowedContentTypes
        self.asCopy = asCopy
        self.onPresented = onPresented
        self.onCompletion = onCompletion
    }

    func makeUIViewController(context: Context) -> UIViewController {
        UIViewController()
    }

    func updateUIViewController(
        _ uiViewController: UIViewController,
        context: Context
    ) {
        context.coordinator.parent = self

        if isPresented {
            context.coordinator.presentPickerIfNeeded(from: uiViewController)
        } else {
            context.coordinator.dismissPickerIfNeeded()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        var parent: DocumentPickerPresenter
        private weak var picker: UIDocumentPickerViewController?
        private let readiness = LibraryPresentationReadiness()

        init(parent: DocumentPickerPresenter) {
            self.parent = parent
        }

        func presentPickerIfNeeded(from viewController: UIViewController) {
            guard picker == nil, parent.isPresented else { return }
            guard readiness.canPresent(from: viewController, retry: { [weak self, weak viewController] in
                if let viewController { self?.presentPickerIfNeeded(from: viewController) }
            }) else { return }

            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: parent.allowedContentTypes,
                asCopy: parent.asCopy
            )
            picker.delegate = self
            picker.presentationController?.delegate = self
            self.picker = picker
            viewController.present(picker, animated: true) { [weak self] in
                self?.parent.onPresented()
            }
        }

        func dismissPickerIfNeeded() {
            readiness.cancel()
            picker?.dismiss(animated: true)
            picker = nil
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard picker === controller, parent.isPresented else { return }
            picker = nil
            parent.isPresented = false
            if let url = urls.first { parent.onCompletion(url) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard picker === controller else { return }
            picker = nil
            parent.isPresented = false
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            guard picker === presentationController.presentedViewController else { return }
            picker = nil
            parent.isPresented = false
        }
    }
}

struct ActivityPresenter: UIViewControllerRepresentable {
    fileprivate let activityItems: [Any]
    fileprivate var onComplete: () -> Void

    init(activityItems: [Any], onComplete: @escaping () -> Void = {}) {
        self.activityItems = activityItems
        self.onComplete = onComplete
    }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let viewController = UIActivityViewController(
            activityItems: activityItems,
            applicationActivities: nil
        )
        viewController.completionWithItemsHandler = { _, _, _, _ in
            onComplete()
        }
        return viewController
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController,
        context: Context
    ) {
    }
}

/// 只使用系统公开的弹窗与模态呈现，不手工拼接 Alert 的背景或按钮。
struct LibraryImportAlertPresenter: UIViewControllerRepresentable {
    let presentationID: UUID?
    let progress: ImportBatchProgress?
    let countText: String?
    let statusText: String
    let isCancelling: Bool
    var isPaused = false
    let outcome: LibraryBatchImportOutcome?
    let onCancel: () -> Void
    let onMinimize: () -> Void
    let onDone: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.onReady = { [weak coordinator = context.coordinator, weak controller] in
            guard let controller else { return }
            coordinator?.schedule(from: controller)
        }
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        context.coordinator.parent = self
        context.coordinator.schedule(from: controller)
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: Coordinator) {
        controller.onReady = nil
        coordinator.tearDown()
    }

    final class Controller: UIViewController {
        var onReady: (() -> Void)?
        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            onReady?()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIAdaptivePresentationControllerDelegate {
        var parent: LibraryImportAlertPresenter
        private var presented: UIViewController?
        private var kind: Kind?
        private var showsDetails = false
        private var lastFileName: String?
        private var isDismissing = false
        private var awaitsActionDismissal = false
        private var dismissedID: UUID?
        private let readiness = LibraryPresentationReadiness()
        private var isScheduled = false
        private var isTornDown = false
        private enum Kind { case progress, summary, details }

        init(parent: LibraryImportAlertPresenter) { self.parent = parent }

        func schedule(from controller: UIViewController) {
            guard !isScheduled, !isTornDown else { return }
            isScheduled = true
            DispatchQueue.main.async { [weak self, weak controller] in
                guard let self else { return }
                self.isScheduled = false
                if let controller { self.synchronize(from: controller) }
            }
        }

        func synchronize(from controller: UIViewController) {
            guard !isTornDown, !isDismissing else { return }
            if awaitsActionDismissal {
                // UIAlertAction 会自动收起弹窗，必须等系统转场结束再展开详情，不能重复 dismiss。
                if let presented, presented.presentingViewController != nil || presented.isBeingDismissed {
                    readiness.afterDismissal(of: presented) { [weak self, weak controller] in
                        if let controller { self?.schedule(from: controller) }
                    }
                    return
                }
                presented = nil
                kind = nil
                awaitsActionDismissal = false
            }
            let isPresented = parent.presentationID != nil && parent.presentationID != dismissedID
            if parent.outcome != nil || (!isPresented && parent.progress == nil) { lastFileName = nil }
            if !isPresented { showsDetails = false }
            let desired: Kind = parent.outcome == nil ? .progress : (showsDetails ? .details : .summary)
            if let presented {
                if presented.isBeingDismissed {
                    readiness.afterDismissal(of: presented) { [weak self, weak controller] in
                        if let controller { self?.schedule(from: controller) }
                    }
                    return
                }
                if presented.isBeingPresented { return }
                if presented.presentingViewController == nil {
                    // 系统可能先收回弹窗再回调按钮；同一次展示不允许自动重建。
                    if presented is UIAlertController { dismissedID = parent.presentationID }
                    self.presented = nil
                    kind = nil
                    return
                }
                if !isPresented || desired != kind {
                    isDismissing = true
                    presented.dismiss(animated: true) { [weak self, weak controller] in
                        guard let self else { return }
                        self.presented = nil
                        self.kind = nil
                        self.isDismissing = false
                        if let controller { self.synchronize(from: controller) }
                    }
                } else if let alert = presented as? UIAlertController {
                    update(alert)
                }
                return
            }
            guard isPresented else { return }
            guard readiness.canPresent(from: controller, retry: { [weak self, weak controller] in
                if let controller { self?.schedule(from: controller) }
            }) else { return }
            let target: UIViewController
            if desired == .details, let outcome = parent.outcome {
                let details = LibraryImportDetailsController(outcome: outcome)
                details.onDone = { [weak self] in self?.parent.onMinimize() }
                let navigation = UINavigationController(rootViewController: details)
                navigation.modalPresentationStyle = .pageSheet
                navigation.sheetPresentationController?.detents = [.large()]
                target = navigation
            } else {
                let alert = UIAlertController(title: nil, message: nil, preferredStyle: .alert)
                // 避免文件选择器收起时继承底层视图的临时变暗状态。
                alert.view.tintAdjustmentMode = .normal
                alert.view.tintColor = UIColor(named: "AccentColor") ?? .systemBlue
                if desired == .progress {
                    let cancel = UIAlertAction(title: NSLocalizedString("common.cancel", comment: ""), style: .cancel) { [weak self, weak controller] _ in
                        if let self, let controller { self.waitForActionDismissal(from: controller) }
                        self?.parent.onCancel()
                        self?.parent.onMinimize()
                    }
                    let minimize = UIAlertAction(title: NSLocalizedString("import.batch.background", comment: ""), style: .default) { [weak self, weak controller] _ in
                        if let self, let controller { self.waitForActionDismissal(from: controller) }
                        self?.parent.onMinimize()
                    }
                    alert.addAction(cancel)
                    alert.addAction(minimize)
                } else if desired == .summary {
                    alert.addAction(UIAlertAction(title: NSLocalizedString("common.done", comment: ""), style: .cancel) { [weak self, weak controller] _ in
                        if let self, let controller { self.waitForActionDismissal(from: controller) }
                        self?.parent.onDone()
                    })
                    if parent.outcome?.hasDetails == true {
                        let details = UIAlertAction(title: NSLocalizedString("import.batch.viewDetails", comment: ""), style: .default) { [weak self, weak controller] _ in
                            guard let self, let controller else { return }
                            self.waitForActionDismissal(from: controller, opensDetails: true)
                            self.showDetails(from: controller)
                        }
                        alert.addAction(details)
                    }
                }
                update(alert)
                target = alert
            }
            presented = target
            kind = desired
            controller.present(target, animated: true) { [weak self, weak controller] in
                if let controller { self?.schedule(from: controller) }
            }
            // UIAlertController 的呈现代理由 UIKit 独占，修改会直接抛异常；只监听详情 sheet 的下拉关闭。
            if let detailsNavigation = target as? UINavigationController {
                detailsNavigation.presentationController?.delegate = self
            }
        }

        func showDetails(from controller: UIViewController) {
            guard parent.outcome != nil else { return }
            showsDetails = true
            schedule(from: controller)
        }

        func waitForActionDismissal(from controller: UIViewController, opensDetails: Bool = false) {
            readiness.cancel()
            dismissedID = opensDetails ? nil : parent.presentationID
            awaitsActionDismissal = true
            schedule(from: controller)
        }

        private func update(_ alert: UIAlertController) {
            // 扫描、导入共用同一按钮和主题色，不依赖文件选择器转场时的继承 tint。
            alert.view.tintColor = UIColor(named: "AccentColor") ?? .systemBlue
            alert.view.tintAdjustmentMode = .normal
            if let outcome = parent.outcome {
                alert.title = outcome.title
                alert.message = outcome.summaryMessage
            } else {
                alert.title = NSLocalizedString("import.batch.alert.title", comment: "")
                if parent.progress?.phase == .scanning { lastFileName = nil }
                if let name = parent.progress?.currentFileName { lastFileName = name }
                var lines: [String] = []
                if parent.progress?.phase != .scanning, let name = lastFileName {
                    lines.append(Self.shortFileName(name))
                }
                if parent.isCancelling || parent.isPaused || parent.progress?.phase == .scanning {
                    lines.append(parent.statusText)
                } else if let count = parent.countText {
                    lines.append(count)
                } else { lines.append(parent.statusText) }
                alert.message = lines.joined(separator: "\n")
                if let cancel = alert.actions.first, cancel.isEnabled == parent.isCancelling {
                    cancel.isEnabled = !parent.isCancelling
                }
            }
        }

        private static func shortFileName(_ name: String) -> String {
            let text = name.components(separatedBy: .newlines).joined(separator: " ")
            // 系统 Alert 无行数接口，按保守的正文宽度预先省略；保留完整字符，不拆分组合字形。
            let font = UIFont.preferredFont(forTextStyle: .body)
            let width: CGFloat = min(220, max(80, UIScreen.main.bounds.width - 80))
            let attributes: [NSAttributedString.Key: Any] = [.font: font]
            guard (text as NSString).size(withAttributes: attributes).width > width else { return text }
            let characters = Array(text)
            var lower = 0
            var upper = characters.count
            while lower < upper {
                let middle = (lower + upper + 1) / 2
                let candidate = String(characters.prefix(middle)) + "…"
                if (candidate as NSString).size(withAttributes: attributes).width <= width { lower = middle }
                else { upper = middle - 1 }
            }
            return String(characters.prefix(lower)) + "…"
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            presented = nil
            kind = nil
            showsDetails = false
            dismissedID = parent.presentationID
            parent.onMinimize()
        }

        func tearDown() {
            isTornDown = true
            readiness.cancel()
            presented?.dismiss(animated: false)
            presented = nil
        }
    }
}

/// 全部失败文件使用系统表格展示，长名称换行，长列表由系统处理滚动。
final class LibraryImportDetailsController: UITableViewController {
    let outcome: LibraryBatchImportOutcome
    private let failureGroups: [(reason: String, fileNames: [String])]
    var onDone: (() -> Void)?

    init(outcome: LibraryBatchImportOutcome) {
        self.outcome = outcome
        // 按首次出现顺序分组；同一原因只显示一次，组内保留原文件顺序和全部名称。
        var groups: [(reason: String, fileNames: [String])] = []
        var groupIndexes: [String: Int] = [:]
        for failure in outcome.summary.failures {
            let reason = failure.errorDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if let index = groupIndexes[reason] {
                groups[index].fileNames.append(failure.fileName)
            } else {
                groupIndexes[reason] = groups.count
                groups.append((reason, [failure.fileName]))
            }
        }
        if !outcome.summary.scanFailures.isEmpty {
            let title = String(format: NSLocalizedString("import.batch.scanFailures", comment: ""), outcome.summary.scanFailures.count)
            groups.append((title, outcome.summary.scanFailures.map { "\($0.fileName)\n\($0.errorDescription)" }))
        }
        failureGroups = groups
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = NSLocalizedString("import.batch.detailsTitle", comment: "")
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
        tableView.allowsSelection = false
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 60
        tableView.accessibilityIdentifier = "batch-import-failures"
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 1 + max(failureGroups.count, 1) }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 || failureGroups.isEmpty ? 1 : failureGroups[section - 1].fileNames.count
    }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard section > 0 else { return nil }
        guard !failureGroups.isEmpty, !failureGroups[section - 1].reason.isEmpty else {
            return NSLocalizedString("import.batch.result.failures", comment: "")
        }
        return failureGroups[section - 1].reason
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "detail") ?? UITableViewCell(style: .default, reuseIdentifier: "detail")
        var content = cell.defaultContentConfiguration()
        if indexPath.section == 0 { content.text = outcome.summaryMessage }
        else if !failureGroups.isEmpty { content.text = failureGroups[indexPath.section - 1].fileNames[indexPath.row] }
        else { content.text = NSLocalizedString("import.batch.noFailures", comment: "") }
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        return cell
    }
    @objc private func done() { onDone?() }
}
