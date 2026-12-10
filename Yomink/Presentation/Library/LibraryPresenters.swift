import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 页面共用原生导航栏；抽屉只改变书架与导航栏的位置，不切换系统栏显隐。
struct LibraryNavigationContainer<Content: View, Destinations: View>: View {
    private let content: (CGFloat) -> Content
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
        @ViewBuilder content: @escaping (CGFloat) -> Content,
        @ViewBuilder destinations: () -> Destinations
    ) {
        self.drawerOffset = drawerOffset
        self.opensFromLeft = opensFromLeft
        self.onRootCovered = onRootCovered
        self.onNavigationBarHeightChange = onNavigationBarHeightChange
        self.content = content
        self.destinations = destinations()
    }

    var body: some View {
        NavigationView {
            LibraryDrawerFrame(offset: drawerOffset, opensFromLeft: opensFromLeft,
                               onCovered: onRootCovered, onBarHeightChange: onNavigationBarHeightChange,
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
                                          onCovered: onCovered, onBarHeightChange: onBarHeightChange)
                    .frame(width: 0, height: 0)
            }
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

/// 只接管右侧菜单的首层转场，其余导航事件继续交还 SwiftUI 原有代理。
@MainActor
final class LibraryNavigationTransitions: NSObject, UINavigationControllerDelegate {
    private weak var root: UIViewController?
    private weak var previousDelegate: UINavigationControllerDelegate?
    var opensFromLeft = false
    var rootDrawerOffset: CGFloat = 0

    func install(on navigation: UINavigationController, root: UIViewController) {
        self.root = root
        if navigation.delegate !== self {
            previousDelegate = navigation.delegate
            navigation.delegate = self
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
        navigationController.navigationBar.transform = CGAffineTransform(translationX: viewController === root ? rootDrawerOffset : 0, y: 0)
    }

    func navigationController(_ navigationController: UINavigationController, animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController, to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        if operation == .push, fromVC === root, opensFromLeft {
            return LibraryLeftPagePushAnimator()
        }
        return previousDelegate?.navigationController?(navigationController, animationControllerFor: operation, from: fromVC, to: toVC)
    }

    func navigationController(_ navigationController: UINavigationController,
                              interactionControllerFor animationController: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        previousDelegate?.navigationController?(navigationController, interactionControllerFor: animationController)
    }
}

/// 只改变右侧菜单首层页面的进入方向，所有返回操作继续使用系统转场。
@MainActor
final class LibraryLeftPagePushAnimator: NSObject, UIViewControllerAnimatedTransitioning {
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
        let fromTransform = from.transform
        let toTransform = to.transform
        to.frame = context.finalFrame(for: destination)
        container.addSubview(to)
        let reduced = UIAccessibility.isReduceMotionEnabled
        to.transform = reduced ? toTransform : toTransform.translatedBy(x: -container.bounds.width, y: 0)
        let fromAlpha = from.alpha
        let toAlpha = to.alpha
        if reduced { to.alpha = 0 }
        UIView.animate(withDuration: transitionDuration(using: context), delay: 0,
                       options: [.curveEaseInOut, .allowUserInteraction], animations: {
            to.transform = toTransform
            if reduced { from.alpha = 0; to.alpha = toAlpha }
            else { from.transform = fromTransform.translatedBy(x: container.bounds.width * 0.3, y: 0) }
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
