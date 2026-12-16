import OSLog
import UIKit

let readerV2Logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yomink",
    category: "ReaderV2"
)

enum ReaderV2Error: LocalizedError {
    case emptyBook
    case layoutUnavailable
    case pageUnavailable

    var errorDescription: String? {
        switch self {
        case .emptyBook:
            return NSLocalizedString("reader.error.bookNotFound", comment: "")
        case .layoutUnavailable:
            return NSLocalizedString("reader.error.layoutUnavailable", comment: "")
        case .pageUnavailable:
            return NSLocalizedString("reader.error.pageUnavailable", comment: "")
        }
    }
}

@MainActor
final class ReaderV2ViewController: UIViewController, UIGestureRecognizerDelegate {
    let fileStore: AppFileStore
    let repository: any LibraryRepository
    let onClose: () -> Void
    weak var lastReaderNavigation: UINavigationController?
    weak var lastReaderStackController: UIViewController?
    private var didNotifyNavigationRemoval = false
    let onStatusBarHiddenChange: (Bool) -> Void

    let menuView = ReaderV2MenuView()
    let settingsPanelView = ReaderV2SettingsPanelView()
    let autoReadPanelView = ReaderV2AutoReadPanelView()
    let autoReadController = ReaderAutoReadController()
    private let loadingIndicator = UIActivityIndicatorView(style: .large)
    let systemAppearanceController = ReaderSystemAppearanceController()
    var isTouchAreasVisible = false
    var textSelectionController: ReaderTextSelectionController?

    private var isConfiguringContainer = false
    var pendingPaginationPruneID: UUID?
    var activeContainer: ReaderContainerProtocol?
    var activeTurnPageType: ReaderTurnPageType = .horizontalScroll
    var book: Book
    var chapters: [Chapter] = []
    var chapterProvider: ReaderChapterProvider?
    var progressBridge: ReaderProgressBridge?
    var recordBridge: ReaderRecordBridge?
    var bookmarks: [Bookmark] = []
    var currentBookmark: Bookmark?
    var filterRules: [TextFilterRule] = []
    var readerSettings = ReaderSettings.default
    var layout = ReaderLayout.notchedPhone
    var theme = ReaderTheme.standard
    var lastLightTheme = ReaderSettings.Theme.white
    var paginationCache: [Int: ReaderDivisionResult] = [:]
    var loadedScrollChapterIndexes: [Int] = []
    var completedAutoReadPage: ReaderPageModel?
    var currentPageModel: ReaderPageModel?
    var pendingInitialRecord: ReaderRecord?
    var openingRecord: ReaderRecord?
    var lastPaginationSize = CGSize.zero
    var isViewVisible = false
    var closesMenuAfterAuxiliaryReturn = false
    var isApplicationActive = UIApplication.shared.applicationState == .active
    var isPreparingAutoRead = false
    var isAutoReading: Bool { autoReadController.isReading }
    var waitingAutoReadChapterIndex: Int?
    var isReflowingAutoRead = false
    var isRestoringAutoReadMode = false
    var scrollChapterFailures: [Int: Error] = [:]
    var autoReadEntryPageMode: ReaderSettings.PageMode?
    var progressWriter: ReaderProgressWriter?
    var openedAt = Date()
    weak var configuredInteractivePopGesture: UIGestureRecognizer?
    weak var systemInteractivePopDelegate: UIGestureRecognizerDelegate?

    var loadGeneration = 0
    var openGeneration = 0
    var saveGeneration = 0
    var loadTask: Task<Void, Never>?
    var openTask: Task<Void, Never>?
    var saveTask: Task<Void, Never>?
    var settingsModel: GlobalReaderSettingsModel?
    var pendingSettingsSaveError: String?
    var pendingSettingsRollback: ReaderSettings?
    var pendingModeRestoreRecord: ReaderRecord?
    var favoriteTask: Task<Void, Never>?
    var bookmarkTask: Task<Void, Never>?
    let chapterPreloader = ReaderChapterPreloader()

    init(
        book: Book,
        fileStore: AppFileStore,
        repository: any LibraryRepository,
        onClose: @escaping () -> Void,
        onStatusBarHiddenChange: @escaping (Bool) -> Void
    ) {
        self.book = book
        self.fileStore = fileStore
        self.repository = repository
        self.onClose = onClose
        self.onStatusBarHiddenChange = onStatusBarHiddenChange
        super.init(nibName: nil, bundle: nil)
        systemAppearanceController.hostViewController = self
        systemAppearanceController.onStatusBarHiddenChange = { [weak self] hidden in
            guard let self else { return }
            self.onStatusBarHiddenChange(hidden || self.isTouchAreasVisible)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        loadTask?.cancel()
        openTask?.cancel()
        saveTask?.cancel()
        favoriteTask?.cancel()
        bookmarkTask?.cancel()
        NotificationCenter.default.removeObserver(self)
        let autoReadController = autoReadController
        let appearance = systemAppearanceController
        // UIKit 正常拆卸在主线程同步复位；非主线程销毁则交回主执行器，不能越隔离访问 UIKit。
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                autoReadController.stop()
                appearance.reset()
            }
        } else {
            Task { @MainActor in
                autoReadController.stop()
                appearance.reset()
            }
        }
    }

    override var prefersStatusBarHidden: Bool {
        isTouchAreasVisible || systemAppearanceController.prefersStatusBarHidden
    }

    override var canBecomeFirstResponder: Bool {
        true
    }

    override func canPerformAction(
        _ action: Selector,
        withSender sender: Any?
    ) -> Bool {
        guard textSelectionController?.hasSelection == true else {
            return false
        }
        return action == #selector(readerSelectionCopy(_:))
            || action == #selector(readerSelectionSearch(_:))
            || action == #selector(readerSelectionFilter(_:))
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        systemAppearanceController.preferredStatusBarStyle
    }

    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation {
        .slide
    }

    override var prefersHomeIndicatorAutoHidden: Bool {
        Self.homeIndicatorAutoHidden(for: readerSettings)
    }

    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        isViewVisible ? Self.screenEdgesDeferringSystemGestures(for: readerSettings) : []
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        edgesForExtendedLayout = .all
        extendedLayoutIncludesOpaqueBars = true
        navigationItem.backButtonTitle = NSLocalizedString("common.back", comment: "")
        view.backgroundColor = theme.backgroundColor
        configureContainer(for: activeTurnPageType)
        configureMenu()
        configureSettingsPanel()
        configureAutoReadPanel()
        configureAutoReadController()
        configureLoadingIndicator()
        configureTapGesture()
        configureTextSelection()
        configureLifecycleObservers()
        startInitialLoad()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        let isReturningFromAuxiliaryPage = isReturningFromAuxiliaryPageDuringTransition()
        if isReturningFromAuxiliaryPage {
            systemAppearanceController.deferStatusBarUpdates()
        }
        isViewVisible = true
        didNotifyNavigationRemoval = false
        rememberReaderNavigation()
        HostingControllerHomeIndicatorBridge.install(in: self)
        refreshHomeIndicatorDeferralPreferences()
        if !isReturningFromAuxiliaryPage { restoreReaderInteractivePopGesture() }
        bindReaderGesturesToInteractivePopIfNeeded()
        if isReturningFromAuxiliaryPage {
            scheduleNavigationBarHidingAfterAuxiliaryReturn()
        } else {
            navigationController?.setNavigationBarHidden(true, animated: animated)
        }
        resumeAutoReadingAfterPauseIfNeeded()
        updateSystemAppearance()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        rememberReaderNavigation()
        DispatchQueue.main.async { [weak self] in self?.presentSettingsSaveErrorIfNeeded() }
        // 返回真正完成后再收回底层菜单；取消侧滑不会进入这里，菜单保持原来的展开状态。
        if closesMenuAfterAuxiliaryReturn {
            closesMenuAfterAuxiliaryReturn = false
            setMenuVisible(false, animated: animated)
        }
        // 成功返回且子页面完全离场后才接管状态栏；间接的菜单/自动阅读更新也经过同一冻结入口。
        updateSystemAppearance()
        systemAppearanceController.resumeStatusBarUpdates()
        restoreReaderInteractivePopGesture()
        bindReaderGesturesToInteractivePopIfNeeded()
        if navigationController?.topViewController === navigationStackControllerForReader() {
            navigationController?.setNavigationBarHidden(true, animated: false)
        }
        HostingControllerHomeIndicatorBridge.install(in: self)
        refreshHomeIndicatorDeferralPreferencesOnNextRunLoop()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        reconcileNavigationRemoval()
    }

    func reconcileNavigationRemoval() {
        guard !didNotifyNavigationRemoval, let navigation = lastReaderNavigation else { return }
        let page = lastReaderStackController
        // 外层 HostingController 已释放也表示离栈；SwiftUI 拆卸与消失回调共用一次通知。
        DispatchQueue.main.async { [self, weak navigation] in
            guard !didNotifyNavigationRemoval, let navigation else { return }
            if let page, navigation.viewControllers.contains(where: { $0 === page }) { return }
            didNotifyNavigationRemoval = true
            onClose()
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        settingsPanelView.invalidateIntrinsicContentSize()
        settingsPanelView.setNeedsLayout()
        autoReadPanelView.invalidateIntrinsicContentSize()
        autoReadPanelView.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !isConfiguringContainer else { return }
        rememberReaderNavigation()
        reopenIfPaginationSizeChanged()
        openPendingInitialRecordIfPossible()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        restoreSystemInteractivePopGesture()
        rememberReaderNavigation()
        // 仅阅读页自身返回书架被取消时收起菜单，辅助页的交互式返回保持原处理。
        if let coordinator = transitionCoordinator, coordinator.isInteractive,
           let source = coordinator.viewController(forKey: .from),
           source === self || view.isDescendant(of: source.view) {
            coordinator.animate(alongsideTransition: nil) { [weak self] context in
                guard context.isCancelled, let self else { return }
                self.setMenuVisible(false, animated: true)
            }
        }
        clearTextSelection()
        isViewVisible = false
        (activeContainer as? ReaderScrollContainer)?.cancelPendingPageStep()
        cancelPendingAutoRead()
        pauseAutoReadingForBackground()
        saveProgressImmediately()
        updateSystemAppearance()
        // 取消侧滑会重新触发离场，先记录不可见状态，再解除冻结，不能短暂隐藏辅助页状态栏。
        systemAppearanceController.resumeStatusBarUpdates()
    }

    func update(book: Book) {
        guard book.id != self.book.id else {
            return
        }
        self.book = book
        menuView.configure(bookTitle: book.title)
        resetReaderState()
        startInitialLoad()
    }

    func configureContainer(for turnPageType: ReaderTurnPageType) {
        guard activeContainer == nil || activeTurnPageType != turnPageType else {
            activeContainer?.apply(theme: theme)
            return
        }

        isConfiguringContainer = true
        defer { isConfiguringContainer = false }
        clearTextSelection()
        if let currentContainer = activeContainer?.viewController {
            currentContainer.willMove(toParent: nil)
            currentContainer.view.removeFromSuperview()
            currentContainer.removeFromParent()
        }

        let container: ReaderContainerProtocol
        switch turnPageType {
        case .horizontalScroll:
            container = ReaderPageContainer()
        case .pageCurl:
            container = ReaderPageCurlContainer()
        case .verticalContinuous:
            container = ReaderScrollContainer()
        }

        container.makePageController = { [weak self] pageModel in
            self?.makePageViewController(for: pageModel)
        }
        container.adjacentPageModel = { [weak self] pageModel, delta in
            self?.adjacentPageModel(from: pageModel, delta: delta)
        }
        container.onPageTurnCompleted = { [weak self] pageModel in
            self?.pageTurnCompleted(to: pageModel)
        }
        if let scrollContainer = container as? ReaderScrollContainer {
            scrollContainer.onLoadPreviousChapter = { [weak self] in
                self?.loadPreviousScrollChapterIfNeeded()
            }
            scrollContainer.onLoadNextChapter = { [weak self] in
                self?.loadNextScrollChapterIfNeeded()
            }
            scrollContainer.onManualScrollFinished = { [weak self] in
                guard let self else { return }
                self.saveProgressImmediately()
                // 用户可能已拖离等待中的章尾，不能让过期的等待状态一直阻止续滚。
                if self.autoReadController.isReading, !self.isReflowingAutoRead {
                    self.waitingAutoReadChapterIndex = nil
                    self.resumeAutoReadAfterPaginationIfPossible()
                    self.primeNextScrollChapterForAutoRead()
                }
            }
            scrollContainer.onScrollBegan = { [weak self] in
                guard let self else {
                    return
                }
                self.completedAutoReadPage = nil
                self.clearTextSelection()
                if self.autoReadController.isReading {
                    self.setAutoReadPanelVisible(false, animated: true)
                }
            }
        }

        let containerViewController = container.viewController
        addChild(containerViewController)
        containerViewController.view.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(containerViewController.view, at: 0)
        NSLayoutConstraint.activate([
            containerViewController.view.topAnchor.constraint(equalTo: view.topAnchor),
            containerViewController.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            containerViewController.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            containerViewController.view.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        containerViewController.didMove(toParent: self)

        activeContainer = container
        activeTurnPageType = turnPageType
        container.apply(theme: theme)
        // 定位前先让容器及表格拿到最终尺寸，期间禁止父页布局回调重入分页。
        view.layoutIfNeeded()
        containerViewController.view.layoutIfNeeded()
        bindReaderGesturesToInteractivePopIfNeeded()
        refreshHomeIndicatorDeferralPreferences()

        if let currentPageModel,
           paginationCache[currentPageModel.chapterIndex]?.pages.indices.contains(currentPageModel.pageIndex) == true {
            try? display(
                pageModel: currentPageModel,
                direction: .forward,
                animated: false,
                savesProgress: false,
                savesProgressImmediately: false
            )
        }
    }

    private func configureAutoReadController() {
        autoReadController.onScrollTick = { [weak self] in
            self?.autoReadDidScroll()
        }
        autoReadController.onProgressSaveNeeded = { [weak self] in
            self?.saveProgressImmediately()
        }
        autoReadController.onReachedEnd = { [weak self] in
            self?.autoReadReachedLoadedContentEnd()
        }
    }

    private func configureLifecycleObservers() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
    }

    private func configureLoadingIndicator() {
        loadingIndicator.translatesAutoresizingMaskIntoConstraints = false
        loadingIndicator.hidesWhenStopped = true
        view.addSubview(loadingIndicator)
        NSLayoutConstraint.activate([
            loadingIndicator.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            loadingIndicator.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    private func configureTapGesture() {
        let tapGesture = UITapGestureRecognizer(
            target: self,
            action: #selector(pageTapGestureRecognized(_:))
        )
        tapGesture.cancelsTouchesInView = false
        tapGesture.delegate = self
        view.addGestureRecognizer(tapGesture)
    }

    private func configureTextSelection() {
        textSelectionController = ReaderTextSelectionController(
            hostView: view,
            menuResponder: self,
            targetProvider: { [weak self] location in
                self?.selectableTextView(at: location)
            },
            isSelectionEnabled: { [weak self] in
                self?.canStartTextSelection == true
            },
            menuItems: [
                UIMenuItem(
                    title: NSLocalizedString(
                        "reader.selection.copy",
                        tableName: nil,
                        bundle: .main,
                        value: "复制",
                        comment: ""
                    ),
                    action: #selector(readerSelectionCopy(_:))
                ),
                UIMenuItem(
                    title: NSLocalizedString(
                        "reader.selection.search",
                        tableName: nil,
                        bundle: .main,
                        value: "搜索",
                        comment: ""
                    ),
                    action: #selector(readerSelectionSearch(_:))
                ),
                UIMenuItem(
                    title: NSLocalizedString(
                        "reader.selection.filter",
                        tableName: nil,
                        bundle: .main,
                        value: "过滤",
                        comment: ""
                    ),
                    action: #selector(readerSelectionFilter(_:))
                )
            ]
        )
    }

    private var canStartTextSelection: Bool {
        guard isViewVisible,
              presentedViewController == nil,
              !loadingIndicator.isAnimating,
              !menuView.isMenuVisible,
              !settingsPanelView.isPanelVisible,
              !autoReadPanelView.isPanelVisible,
              !autoReadController.isReading,
              !isPreparingAutoRead, !isRestoringAutoReadMode else {
            return false
        }
        return true
    }

    private func selectableTextView(at location: CGPoint) -> TextReadView? {
        guard !autoReadController.isReading else {
            return nil
        }
        if let pageContainer = activeContainer as? ReaderPageContainer {
            return pageContainer.selectableTextView(at: location, from: view)
        }
        if let scrollContainer = activeContainer as? ReaderScrollContainer {
            return scrollContainer.selectableTextView(at: location, from: view)
        }
        return nil
    }

    func clearTextSelection(hidesMenu: Bool = true) {
        textSelectionController?.clearSelection(hidesMenu: hidesMenu)
    }

    @objc private func readerSelectionCopy(_: Any?) {
        let text = textSelectionController?.selectedTextForCopy() ?? ""
        guard text.isEmpty == false else {
            clearTextSelection()
            return
        }
        UIPasteboard.general.string = text
        clearTextSelection()
    }

    @objc private func readerSelectionSearch(_: Any?) {
        let keyword = textSelectionController?.selectedTextForSearch() ?? ""
        guard keyword.isEmpty == false else {
            clearTextSelection()
            return
        }
        clearTextSelection()
        showContentSearch(initialKeyword: keyword)
    }

    @objc private func readerSelectionFilter(_: Any?) {
        let source = textSelectionController?.selectedTextForFilter() ?? ""
        guard source.isEmpty == false else {
            clearTextSelection()
            return
        }
        clearTextSelection()
        showFilterRules(initialSource: source)
    }

    func beginOpenOperation(showsLoading: Bool = false) {
        openGeneration += 1
        completedAutoReadPage = nil
        showLoading(showsLoading)
    }

    func showLoading(_ visible: Bool) {
        if visible {
            loadingIndicator.startAnimating()
        } else {
            loadingIndicator.stopAnimating()
        }
    }

    func showError(_ error: Error, titleKey: String = "reader.error.title") {
        var presenter = navigationController?.topViewController ?? self
        while let presented = presenter.presentedViewController { presenter = presented }
        guard !(presenter is UIAlertController), presenter.viewIfLoaded?.window != nil else {
            readerV2Logger.error("ReaderV2 error without an available presenter: \(error.localizedDescription, privacy: .public)")
            return
        }
        let alert = UIAlertController(
            title: NSLocalizedString(titleKey, comment: ""),
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default))
        presenter.present(alert, animated: true)
    }

    func updateSystemAppearance() {
        systemAppearanceController.update(
            settings: readerSettings,
            theme: theme,
            isViewVisible: isViewVisible,
            isTopBarVisible: menuView.isTopBarVisible,
            isSettingsPanelVisible: settingsPanelView.isPanelVisible,
            isAutoReadPanelVisible: autoReadPanelView.isPanelVisible,
            isAutoReading: autoReadController.isReading && !autoReadController.isPausedForBackground && isApplicationActive
        )
        refreshHomeIndicatorDeferralPreferences()
    }

    func refreshHomeIndicatorDeferralPreferences() {
        var controllers: [UIViewController] = [self]

        if let navigationController {
            controllers.append(navigationController)
        }

        var ancestor = parent
        while let current = ancestor {
            controllers.append(current)
            ancestor = current.parent
        }

        if let rootViewController = view.window?.rootViewController {
            controllers.append(rootViewController)
        }

        var visited = Set<ObjectIdentifier>()
        for controller in controllers {
            guard visited.insert(ObjectIdentifier(controller)).inserted else {
                continue
            }
            controller.setNeedsUpdateOfHomeIndicatorAutoHidden()
            controller.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        }
    }

    func refreshHomeIndicatorDeferralPreferencesOnNextRunLoop() {
        refreshHomeIndicatorDeferralPreferences()
        DispatchQueue.main.async { [weak self] in
            self?.refreshHomeIndicatorDeferralPreferences()
        }
    }

    static func homeIndicatorAutoHidden(for _: ReaderSettings) -> Bool {
        false
    }

    static func screenEdgesDeferringSystemGestures(for settings: ReaderSettings) -> UIRectEdge {
        settings.normalized.autoHideHomeIndicator ? .bottom : []
    }

    func chapterTitle(at index: Int) -> String {
        guard chapters.indices.contains(index) else {
            return ""
        }
        return chapters[index].title
    }
}
