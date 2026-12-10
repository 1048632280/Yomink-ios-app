import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 页面共用原生导航栏；抽屉只改变书架与导航栏的位置，不切换系统栏显隐。
struct LibraryNavigationContainer<Content: View, Destinations: View>: View {
    private let content: Content
    private let destinations: Destinations
    private let drawerOffset: CGFloat
    private let opensFromLeft: Bool
    private let onRootCovered: () -> Void
    private let onNavigationBarHeightChange: (CGFloat) -> Void

    init(
        drawerOffset: CGFloat,
        opensFromLeft: Bool,
        onRootCovered: @escaping () -> Void,
        onNavigationBarHeightChange: @escaping (CGFloat) -> Void,
        @ViewBuilder content: () -> Content,
        @ViewBuilder destinations: () -> Destinations
    ) {
        self.drawerOffset = drawerOffset
        self.opensFromLeft = opensFromLeft
        self.onRootCovered = onRootCovered
        self.onNavigationBarHeightChange = onNavigationBarHeightChange
        self.content = content()
        self.destinations = destinations()
    }

    var body: some View {
        NavigationView {
            content
                .background {
                    destinations
                    LibraryNavigationObserver(drawerOffset: drawerOffset, opensFromLeft: opensFromLeft,
                                              onCovered: onRootCovered, onBarHeightChange: onNavigationBarHeightChange)
                        .frame(width: 0, height: 0)
                }
                .navigationBarHidden(false)
                .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
    }
}

private struct LibraryNavigationObserver: UIViewControllerRepresentable {
    let drawerOffset: CGFloat
    let opensFromLeft: Bool
    let onCovered: () -> Void
    let onBarHeightChange: (CGFloat) -> Void

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onCovered = onCovered
        controller.onBarHeightChange = onBarHeightChange
        controller.transitions.opensFromLeft = opensFromLeft
        controller.drawerOffset = drawerOffset
        controller.updateNavigation(animated: context.transaction.animation != nil && !context.transaction.disablesAnimations)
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
            updateNavigation(animated: false)
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            updateNavigation(animated: false)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            updateNavigation(animated: false)
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            onCovered?()
        }

        func updateNavigation(animated: Bool) {
            guard let navigation = navigationController else { return }
            var ancestor = parent
            while let current = ancestor, !navigation.viewControllers.contains(where: { $0 === current }) {
                ancestor = current.parent
            }
            guard let root = ancestor else { return }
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
            let changes = { navigation.navigationBar.transform = CGAffineTransform(translationX: self.drawerOffset, y: 0) }
            if animated, !UIAccessibility.isReduceMotionEnabled {
                UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.9, initialSpringVelocity: 0,
                               options: [.beginFromCurrentState, .allowUserInteraction], animations: changes)
            } else {
                UIView.performWithoutAnimation(changes)
            }
        }
    }
}

/// 只接管右侧菜单的首层转场，其余导航事件继续交还 SwiftUI 原有代理。
@MainActor
final class LibraryNavigationTransitions: NSObject, UINavigationControllerDelegate, UIGestureRecognizerDelegate {
    weak var navigation: UINavigationController?
    private weak var root: UIViewController?
    private weak var previousDelegate: UINavigationControllerDelegate?
    private weak var leftOpeningPage: UIViewController?
    private var returnInteraction: UIPercentDrivenInteractiveTransition?
    private var rightEdgeGesture: UIScreenEdgePanGestureRecognizer?
    var opensFromLeft = false
    var rootDrawerOffset: CGFloat = 0

    var usesRightEdgeReturn: Bool { navigation?.topViewController === leftOpeningPage && leftOpeningPage != nil }

    func install(on navigation: UINavigationController, root: UIViewController) {
        self.navigation = navigation
        self.root = root
        if navigation.delegate !== self {
            previousDelegate = navigation.delegate
            navigation.delegate = self
        }
        if rightEdgeGesture == nil {
            let gesture = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(rightEdgeChanged(_:)))
            gesture.edges = .right
            gesture.delegate = self
            navigation.view.addGestureRecognizer(gesture)
            rightEdgeGesture = gesture
        }
    }

    func navigationControllerSupportedInterfaceOrientations(_ navigationController: UINavigationController) -> UIInterfaceOrientationMask {
        previousDelegate?.navigationControllerSupportedInterfaceOrientations?(navigationController)
            ?? navigationController.topViewController?.supportedInterfaceOrientations ?? .all
    }

    func navigationControllerPreferredInterfaceOrientationForPresentation(_ navigationController: UINavigationController) -> UIInterfaceOrientation {
        previousDelegate?.navigationControllerPreferredInterfaceOrientationForPresentation?(navigationController)
            ?? navigationController.topViewController?.preferredInterfaceOrientationForPresentation ?? .portrait
    }

    func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        previousDelegate?.navigationController?(navigationController, willShow: viewController, animated: animated)
        let offset = viewController === root ? rootDrawerOffset : 0
        let changes = { navigationController.navigationBar.transform = CGAffineTransform(translationX: offset, y: 0) }
        if let coordinator = navigationController.transitionCoordinator, animated {
            coordinator.animate(alongsideTransition: { _ in changes() }, completion: { context in
                if context.isCancelled {
                    let restoredOffset = navigationController.topViewController === self.root ? self.rootDrawerOffset : 0
                    navigationController.navigationBar.transform = CGAffineTransform(translationX: restoredOffset, y: 0)
                }
            })
        } else { changes() }
    }

    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        previousDelegate?.navigationController?(navigationController, didShow: viewController, animated: animated)
        if let page = leftOpeningPage, !navigationController.viewControllers.contains(where: { $0 === page }) {
            leftOpeningPage = nil
        }
        navigationController.interactivePopGestureRecognizer?.isEnabled = !usesRightEdgeReturn && navigationController.viewControllers.count > 1
        navigationController.navigationBar.transform = CGAffineTransform(translationX: viewController === root ? rootDrawerOffset : 0, y: 0)
    }

    func navigationController(_ navigationController: UINavigationController, animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController, to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        if operation == .push, fromVC === root, opensFromLeft {
            leftOpeningPage = toVC
            return LibraryLeftPageAnimator(operation: operation)
        }
        if operation == .pop, fromVC === leftOpeningPage, toVC === root {
            return LibraryLeftPageAnimator(operation: operation)
        }
        return previousDelegate?.navigationController?(navigationController, animationControllerFor: operation, from: fromVC, to: toVC)
    }

    func navigationController(_ navigationController: UINavigationController,
                              interactionControllerFor animationController: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        if animationController is LibraryLeftPageAnimator { return returnInteraction }
        return previousDelegate?.navigationController?(navigationController, interactionControllerFor: animationController)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        usesRightEdgeReturn && navigation?.transitionCoordinator == nil
    }

    func beginRightEdgeReturn() {
        guard usesRightEdgeReturn, navigation?.transitionCoordinator == nil else { return }
        returnInteraction = UIPercentDrivenInteractiveTransition()
        navigation?.popViewController(animated: true)
    }

    func updateRightEdgeReturn(progress: CGFloat) { returnInteraction?.update(min(max(progress, 0), 1)) }

    func endRightEdgeReturn(completes: Bool) {
        if completes { returnInteraction?.finish() } else { returnInteraction?.cancel() }
        returnInteraction = nil
    }

    @objc private func rightEdgeChanged(_ gesture: UIScreenEdgePanGestureRecognizer) {
        guard let view = navigation?.view else { return }
        let progress = -gesture.translation(in: view).x / max(view.bounds.width, 1)
        switch gesture.state {
        case .began: beginRightEdgeReturn()
        case .changed: updateRightEdgeReturn(progress: progress)
        case .ended: endRightEdgeReturn(completes: progress > 0.45 || gesture.velocity(in: view).x < -600)
        case .cancelled, .failed: endRightEdgeReturn(completes: false)
        default: break
        }
    }
}

/// 镜像首层页面的水平位移，不改变文字、按钮布局方向或系统状态栏。
@MainActor
final class LibraryLeftPageAnimator: NSObject, UIViewControllerAnimatedTransitioning {
    let operation: UINavigationController.Operation
    init(operation: UINavigationController.Operation) { self.operation = operation }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval {
        UIAccessibility.isReduceMotionEnabled ? 0.15 : 0.3
    }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        guard let from = context.view(forKey: .from), let to = context.view(forKey: .to),
              let destination = context.viewController(forKey: .to) else {
            context.completeTransition(false)
            return
        }
        let container = context.containerView
        let pushing = operation == .push
        let fromTransform = from.transform
        let toTransform = to.transform
        to.frame = context.finalFrame(for: destination)
        if pushing { container.addSubview(to) } else { container.insertSubview(to, belowSubview: from) }
        let reduced = UIAccessibility.isReduceMotionEnabled
        to.transform = reduced ? toTransform : toTransform.translatedBy(x: pushing ? -container.bounds.width : container.bounds.width * 0.3, y: 0)
        let fromAlpha = from.alpha
        let toAlpha = to.alpha
        if reduced { to.alpha = 0 }
        UIView.animate(withDuration: transitionDuration(using: context), delay: 0,
                       options: [.curveEaseInOut, .allowUserInteraction], animations: {
            to.transform = toTransform
            if reduced { from.alpha = 0; to.alpha = toAlpha }
            else { from.transform = fromTransform.translatedBy(x: pushing ? container.bounds.width * 0.3 : -container.bounds.width, y: 0) }
        }, completion: { _ in
            from.transform = fromTransform
            to.transform = toTransform
            from.alpha = fromAlpha
            to.alpha = toAlpha
            context.completeTransition(!context.transitionWasCancelled)
        })
    }
}

struct DocumentPickerPresenter: UIViewControllerRepresentable {
    @Binding fileprivate var isPresented: Bool
    fileprivate let allowedContentTypes: [UTType]
    fileprivate var asCopy = true
    fileprivate var allowsMultipleSelection = false
    fileprivate let onPresented: () -> Void
    fileprivate let onCompletion: (Result<[URL], Error>) -> Void

    init(
        isPresented: Binding<Bool>,
        allowedContentTypes: [UTType],
        asCopy: Bool = true,
        allowsMultipleSelection: Bool = false,
        onPresented: @escaping () -> Void,
        onCompletion: @escaping (Result<[URL], Error>) -> Void
    ) {
        self._isPresented = isPresented
        self.allowedContentTypes = allowedContentTypes
        self.asCopy = asCopy
        self.allowsMultipleSelection = allowsMultipleSelection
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

    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        var parent: DocumentPickerPresenter
        private weak var picker: UIDocumentPickerViewController?
        private var retryCount = 0

        init(parent: DocumentPickerPresenter) {
            self.parent = parent
        }

        func presentPickerIfNeeded(from viewController: UIViewController) {
            guard picker == nil else {
                return
            }
            guard viewController.presentedViewController == nil,
                  viewController.view.window != nil
            else {
                schedulePresentationRetry(from: viewController)
                return
            }

            retryCount = 0

            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: parent.allowedContentTypes,
                asCopy: parent.asCopy
            )
            picker.delegate = self
            picker.presentationController?.delegate = self
            picker.allowsMultipleSelection = parent.allowsMultipleSelection
            self.picker = picker
            viewController.present(picker, animated: true) { [weak self] in
                self?.parent.onPresented()
            }
        }

        func dismissPickerIfNeeded() {
            retryCount = 0
            picker?.dismiss(animated: true)
            picker = nil
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            picker = nil
            parent.isPresented = false
            parent.onCompletion(.success(urls))
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            picker = nil
            parent.isPresented = false
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            retryCount = 0
            picker = nil
            parent.isPresented = false
        }

        private func schedulePresentationRetry(from viewController: UIViewController) {
            guard retryCount < 10 else {
                retryCount = 0
                parent.isPresented = false
                return
            }

            retryCount += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak viewController] in
                guard let self,
                      self.parent.isPresented,
                      let viewController
                else {
                    return
                }
                self.presentPickerIfNeeded(from: viewController)
            }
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
