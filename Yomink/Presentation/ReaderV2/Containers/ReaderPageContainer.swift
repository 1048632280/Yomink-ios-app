import UIKit

@MainActor
class ReaderPageContainer: UIViewController, ReaderContainerProtocol {
    let pageViewController: UIPageViewController
    private(set) var currentPageModel: ReaderPageModel?
    private weak var prioritizedReturnGesture: UIGestureRecognizer?
    // UIKit 可持有未加入 children 的邻页；弱引用跟踪这些页面，不延长其缓存生命周期。
    private let preparedPages = NSHashTable<ReaderPageViewController>.weakObjects()
    private(set) var isTransitioning = false
    private var needsAdjacentPageInvalidation = false
    private var pageTransitionGeneration = 0
    private var waitingDisplay: (id: UUID, continuation: CheckedContinuation<Bool, Never>)?
    var hasPendingDisplay: Bool { waitingDisplay != nil }
    private var pageTheme: ReaderTheme?
    private var widgetVisibility: ReaderSettings.WidgetVisibility?
    var makePageController: (@MainActor (ReaderPageModel) -> ReaderPageViewController?)?
    var adjacentPageModel: (@MainActor (ReaderPageModel, Int) -> ReaderPageModel?)?
    var onMissingChapterSwipe: (@MainActor (Int) -> Void)?
    private lazy var boundaryPan = UIPanGestureRecognizer(target: self, action: #selector(handleBoundaryPan(_:)))
    private var boundaryStart: (page: ReaderPageModel, delta: Int)?
    var onPageTurnCompleted: (@MainActor (ReaderPageModel) -> Void)?

    var turnPageType: ReaderSettings.PageMode {
        .paged
    }

    var viewController: UIViewController {
        self
    }

    init(transitionStyle: UIPageViewController.TransitionStyle = .scroll) {
        pageViewController = UIPageViewController(
            transitionStyle: transitionStyle,
            navigationOrientation: .horizontal
        )
        super.init(nibName: nil, bundle: nil)
        pageViewController.dataSource = self
        pageViewController.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(pageViewController)
        pageViewController.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pageViewController.view)
        NSLayoutConstraint.activate([
            pageViewController.view.topAnchor.constraint(equalTo: view.topAnchor),
            pageViewController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pageViewController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pageViewController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        pageViewController.didMove(toParent: self)
        boundaryPan.delegate = self
        boundaryPan.cancelsTouchesInView = false
        boundaryPan.maximumNumberOfTouches = 1
        view.addGestureRecognizer(boundaryPan)
        disableSystemTapGestures()
    }

    // 翻页过程中等待 UIKit 确认转场结束，等待期间旧版式和已显示位置仍然有效。
    func waitForDisplaySlot() async throws {
        while turnPageType == .curl, isTransitioning {
            try Task.checkCancellation()
            let id = UUID()
            let finished: Bool = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    waitingDisplay = (id, continuation)
                }
            } onCancel: { [weak self] in
                Task { @MainActor in
                    if self?.waitingDisplay?.id == id { self?.releaseDisplaySlot() }
                }
            }
            guard finished else { throw CancellationError() }
        }
        try Task.checkCancellation()
    }

    func releaseDisplaySlot(finished: Bool = false) {
        let pending = waitingDisplay
        waitingDisplay = nil
        pending?.continuation.resume(returning: finished)
    }

    @discardableResult
    func display(
        pageModel: ReaderPageModel,
        pageController: ReaderPageViewController,
        direction: ReaderPageTurnDirection
    ) -> Bool {
        guard turnPageType != .curl || !isTransitioning else { return false }
        synchronizeAppearance(of: pageController)
        let transition = beginPageTransition()
        pageViewController.setViewControllers(
            [pageController],
            direction: direction.pageViewControllerDirection,
            animated: false
        ) { [weak self] _ in
            self?.finishPageTransition(generation: transition)
            self?.refreshPrioritizedReturnGesture()
        }
        refreshPrioritizedReturnGesture()
        guard currentPageController() === pageController else { return false }
        currentPageModel = pageModel
        return true
    }

    @discardableResult
    func beginPageTransition() -> Int {
        pageTransitionGeneration += 1
        isTransitioning = true
        return pageTransitionGeneration
    }

    @discardableResult
    func finishPageTransition(generation: Int? = nil) -> Bool {
        guard generation == nil || generation == pageTransitionGeneration else { return false }
        isTransitioning = false
        if hasPendingDisplay {
            releaseDisplaySlot(finished: true)
            return false
        }
        if needsAdjacentPageInvalidation { invalidateAdjacentPages() }
        return true
    }

    // 预载完成后允许 UIKit 重查曾返回 nil 的邻页；转场中延后，避免打断手势。
    func invalidateAdjacentPages() {
        // 仿真翻页在手势开始时查询邻页，重装数据源会打断 UIKit 的卷边收尾。
        guard turnPageType == .paged else { return }
        needsAdjacentPageInvalidation = true
        guard !isTransitioning else { return }
        needsAdjacentPageInvalidation = false
        pageViewController.dataSource = nil
        pageViewController.dataSource = self
        refreshPrioritizedReturnGesture()
    }

    func apply(theme: ReaderTheme) {
        pageTheme = theme
        view.backgroundColor = theme.backgroundColor
        view.isOpaque = true
        pageViewController.view.backgroundColor = theme.backgroundColor
        pageViewController.view.isOpaque = true
        pageViewController.children.compactMap { $0 as? ReaderPageViewController }.forEach { preparedPages.add($0) }
        preparedPages.allObjects.forEach { $0.apply(theme: theme) }
    }

    func updateBookTitle(_ title: String) {
        preparedPages.allObjects.forEach { $0.updateBookTitle(title) }
    }

    func updateWidgetLayout(_ layout: ReaderLayout) {
        preparedPages.allObjects.forEach { $0.updateWidgetLayout(layout) }
    }

    func updateWidgetVisibility(_ visibility: ReaderSettings.WidgetVisibility) {
        guard widgetVisibility != visibility else { return }
        widgetVisibility = visibility
        pageViewController.children.compactMap { $0 as? ReaderPageViewController }.forEach { preparedPages.add($0) }
        preparedPages.allObjects.forEach { $0.updateWidgetVisibility(visibility) }
    }

    func synchronizeAppearance(of page: ReaderPageViewController) {
        preparedPages.add(page)
        if let pageTheme { page.apply(theme: pageTheme) }
        if let widgetVisibility { page.updateWidgetVisibility(widgetVisibility) }
    }

    func selectableTextView(
        at location: CGPoint,
        from coordinateView: UIView
    ) -> TextReadView? {
        guard let pageController = currentPageController() else {
            return nil
        }
        let textLocation = pageController.textView.convert(location, from: coordinateView)
        guard pageController.textView.bounds.contains(textLocation) else {
            return nil
        }
        return pageController.textView
    }

    func pageController(adjacentTo pageController: ReaderPageViewController, delta: Int) -> ReaderPageViewController? {
        guard let pageModel = pageController.pageModel,
              let model = adjacentPageModel?(pageModel, delta) else {
            return nil
        }
        guard let page = makePageController?(model) else { return nil }
        synchronizeAppearance(of: page)
        return page
    }

    func currentPageController() -> ReaderPageViewController? {
        pageViewController.viewControllers?.first as? ReaderPageViewController
    }

    func commitPageTurn(to model: ReaderPageModel) {
        currentPageModel = model
        onPageTurnCompleted?(model)
    }

    func readerSpineLocation(for _: UIInterfaceOrientation) -> UIPageViewController.SpineLocation {
        .min
    }

    func readerViewControllerBefore(_ viewController: UIViewController) -> UIViewController? {
        guard let pageController = viewController as? ReaderPageViewController else {
            return nil
        }
        return self.pageController(adjacentTo: pageController, delta: -1)
    }

    func readerViewControllerAfter(_ viewController: UIViewController) -> UIViewController? {
        guard let pageController = viewController as? ReaderPageViewController else {
            return nil
        }
        return self.pageController(adjacentTo: pageController, delta: 1)
    }

    func readerDidFinishPageTurn(
        in pageViewController: UIPageViewController,
        transitionCompleted completed: Bool
    ) {
        defer { finishPageTransition() }
        pageViewController.viewControllers?.compactMap { $0 as? ReaderPageViewController }
            .forEach { synchronizeAppearance(of: $0) }
        guard completed, !hasPendingDisplay,
              let pageController = pageViewController.viewControllers?.first as? ReaderPageViewController,
              let pageModel = pageController.pageModel else {
            return
        }
        commitPageTurn(to: pageModel)
    }

    func readerWillTransition(to pendingViewControllers: [UIViewController]) {
        beginPageTransition()
        pendingViewControllers.compactMap { $0 as? ReaderPageViewController }
            .forEach { synchronizeAppearance(of: $0) }
    }

    func prioritizeReturnGesture(_ returnGesture: UIGestureRecognizer) {
        guard prioritizedReturnGesture !== returnGesture else {
            return
        }

        prioritizedReturnGesture = returnGesture
        boundaryPan.require(toFail: returnGesture)
        requirePageTurnGestures(toFailBefore: returnGesture)
    }

    // UIKit 在预排邻页时也会查询数据源。只有用户确实向缺页一侧拖动才主动翻章。
    func missingChapterDirection(velocity: CGPoint) -> Int? {
        guard !isTransitioning, abs(velocity.x) > abs(velocity.y),
              let page = currentPageModel else { return nil }
        let delta = velocity.x < 0 ? 1 : -1
        guard !(0..<page.pageCount).contains(page.pageIndex + delta),
              (0..<page.chapterCount).contains(page.chapterIndex + delta),
              adjacentPageModel?(page, delta) == nil else { return nil }
        return delta
    }

    @objc private func handleBoundaryPan(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed else { return }
        defer { boundaryStart = nil }
        guard gesture.state == .ended, !isTransitioning, let start = boundaryStart,
              currentPageModel == start.page,
              gesture.translation(in: view).x * CGFloat(-start.delta) >= 32 else { return }
        onMissingChapterSwipe?(start.delta)
    }

    private func disableSystemTapGestures() {
        // 点击统一交给阅读器触区路由，UIKit 仅保留拖动翻页。
        pageViewController.gestureRecognizers.compactMap { $0 as? UITapGestureRecognizer }
            .forEach { $0.isEnabled = false }
    }

    func refreshPrioritizedReturnGesture() {
        disableSystemTapGestures()
        if let prioritizedReturnGesture {
            requirePageTurnGestures(toFailBefore: prioritizedReturnGesture)
        }
    }

    private func requirePageTurnGestures(toFailBefore returnGesture: UIGestureRecognizer) {
        pageViewController.gestureRecognizers
            .filter { $0 !== returnGesture }
            .forEach { $0.require(toFail: returnGesture) }

        scrollViews(in: pageViewController.view).forEach { scrollView in
            scrollView.panGestureRecognizer.require(toFail: returnGesture)
        }
    }

    private func scrollViews(in view: UIView) -> [UIScrollView] {
        var scrollViews = (view as? UIScrollView).map { [$0] } ?? []
        for subview in view.subviews {
            scrollViews.append(contentsOf: self.scrollViews(in: subview))
        }
        return scrollViews
    }
}

extension ReaderPageContainer: UIGestureRecognizerDelegate {
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === boundaryPan,
              let delta = missingChapterDirection(velocity: boundaryPan.velocity(in: view)),
              let page = currentPageModel else { return false }
        boundaryStart = (page, delta)
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        gestureRecognizer === boundaryPan && otherGestureRecognizer !== prioritizedReturnGesture
    }
}

extension ReaderPageContainer: UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerBefore viewController: UIViewController
    ) -> UIViewController? {
        readerViewControllerBefore(viewController)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        viewControllerAfter viewController: UIViewController
    ) -> UIViewController? {
        readerViewControllerAfter(viewController)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        didFinishAnimating finished: Bool,
        previousViewControllers: [UIViewController],
        transitionCompleted completed: Bool
    ) {
        readerDidFinishPageTurn(in: pageViewController, transitionCompleted: completed)
    }

    func pageViewController(
        _ pageViewController: UIPageViewController,
        willTransitionTo pendingViewControllers: [UIViewController]
    ) {
        readerWillTransition(to: pendingViewControllers)
    }

    @objc(pageViewController:spineLocationForInterfaceOrientation:)
    func pageViewController(
        _ pageViewController: UIPageViewController,
        spineLocationFor orientation: UIInterfaceOrientation
    ) -> UIPageViewController.SpineLocation {
        readerSpineLocation(for: orientation)
    }
}
