import Combine
import OSLog
import UIKit

let readerV2Logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yomink",
    category: "ReaderV2"
)

@MainActor
final class ReaderV2ViewController: UIViewController, UIGestureRecognizerDelegate {
    let fileStore: AppFileStore
    let repository: any ReaderRepository
    let onClose: () -> Void
    weak var lastReaderNavigation: UINavigationController?
    weak var lastReaderStackController: UIViewController?
    private(set) var sessionEnded = false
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
    var activeContainer: ReaderContainerProtocol?
    var activePageMode: ReaderSettings.PageMode = .paged
    var book: Book
    var coverMode: BookCoverMode = .classic
    private(set) var readingTime: ReadingTimeTracker?
    private var hasAppeared = false
    var chapters: [Chapter] = [] {
        didSet { invalidateDisplayedChapters() }
    }
    var chapterProvider: ReaderChapterProvider?
    var progressBridge: ReaderProgressBridge?
    let bookmarkStore: ReaderBookmarkStore
    private var bookmarkSubscription: AnyCancellable?
    var currentBookmark: Bookmark?
    var filterRules: [TextFilterRule] = [] {
        didSet {
            textFilter = ReaderTextFilter(filterRules)
            invalidateDisplayedChapters()
            pagination.invalidateLayout()
        }
    }
    private(set) var textFilter = ReaderTextFilter()
    private var chapterListTask: Task<[Chapter], Error>?
    private var chapterListGeneration = 0
    var chapterPageTask: Task<Void, Never>?
    var readerSettings = ReaderSettings.default
    var layout = ReaderLayout.notchedPhone
    var theme = ReaderTheme.standard
    var lastLightTheme = ReaderSettings.Theme.white
    var completedAutoReadPage: ReaderPageModel?
    var currentPageModel: ReaderPageModel?
    var pageStatus = ReaderPageStatus()
    var pendingInitialRecord: ReaderRecord?
    var failedOpeningRecord: ReaderRecord?
    var lastPaginationSize = CGSize.zero
    var isViewVisible = false
    var closesMenuAfterAuxiliaryReturn = false
    var isApplicationActive = UIApplication.shared.applicationState == .active
    // 容器准备、重排和恢复互斥。前后台暂停与等待邻章独立于这些阶段。
    enum AutoReadTransition: Equatable {
        case idle, preparing, reflowing, restoring(ReaderRecord)
    }

    var autoReadTransition: AutoReadTransition = .idle
    var isPreparingAutoRead: Bool { autoReadTransition == .preparing }
    var isReflowingAutoRead: Bool { autoReadTransition == .reflowing }
    var pendingModeRestoreRecord: ReaderRecord? {
        guard case .restoring(let record) = autoReadTransition else { return nil }
        return record
    }
    var isRestoringAutoReadMode: Bool { pendingModeRestoreRecord != nil }
    var isAutoReading: Bool { autoReadController.isReading }
    var autoReadEntryPageMode: ReaderSettings.PageMode?
    let progressWriter: ReaderProgressWriter
    weak var configuredInteractivePopGesture: UIGestureRecognizer?
    weak var systemInteractivePopDelegate: UIGestureRecognizerDelegate?

    var loadGeneration = 0
    var loadTask: Task<Void, Never>?
    var saveTask: Task<Void, Never>?
    var settingsModel: GlobalReaderSettingsModel?
    var pendingSettingsSaveError: String?
    var pendingSettingsRollback: ReaderSettings?
    var favoriteTask: Task<Void, Never>?
    var bookmarkTask: Task<Void, Never>?
    let pagination = ReaderPaginationSession()

    init(
        book: Book,
        fileStore: AppFileStore,
        repository: any ReaderRepository,
        onClose: @escaping () -> Void,
        onStatusBarHiddenChange: @escaping (Bool) -> Void
    ) {
        self.book = book
        self.fileStore = fileStore
        self.repository = repository
        self.bookmarkStore = ReaderBookmarkStore(bookID: book.id, repository: repository)
        self.progressWriter = ReaderProgressWriter(repository: repository, openedAt: Date())
        self.onClose = onClose
        self.onStatusBarHiddenChange = onStatusBarHiddenChange
        super.init(nibName: nil, bundle: nil)
        bookmarkSubscription = bookmarkStore.changes.sink { [weak self] in
            guard let self, !self.sessionEnded else { return }
            self.updateBookmarkState()
            self.presentWriteFailureIfNeeded()
        }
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
        saveTask?.cancel()
        chapterListTask?.cancel()
        chapterPageTask?.cancel()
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
        configureContainer(for: activePageMode)
        configureMenu()
        refreshFavorite()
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
        rememberReaderNavigation()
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
        hasAppeared = true
        presentWriteFailureIfNeeded()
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
        refreshHomeIndicatorDeferralPreferencesOnNextRunLoop()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        reconcileNavigationRemoval()
    }

    func reconcileNavigationRemoval() {
        guard !didNotifyNavigationRemoval, let navigation = lastReaderNavigation else { return }
        let page = lastReaderStackController
        DispatchQueue.main.async { [self, weak navigation] in
            guard !didNotifyNavigationRemoval, let navigation else { return }
            if let page, navigation.viewControllers.contains(where: { $0 === page }) { return }
            finishNavigationRemoval()
        }
    }

    func finishNavigationRemoval() {
        guard !didNotifyNavigationRemoval else { return }
        didNotifyNavigationRemoval = true
        endSession()
        onClose()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        view.setNeedsLayout()
        settingsPanelView.invalidateIntrinsicContentSize()
        settingsPanelView.setNeedsLayout()
        autoReadPanelView.invalidateIntrinsicContentSize()
        autoReadPanelView.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        guard !isConfiguringContainer, !sessionEnded else { return }
        rememberReaderNavigation()
        let previousLayout = layout
        layout = resolvedReaderLayout()
        reopenIfPaginationSizeChanged(previousLayout: previousLayout)
        if previousLayout != layout, pagination.retainedLayout == nil {
            activeContainer?.updateWidgetLayout(layout)
        }
        openPendingInitialRecordIfPossible()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        chapterPageTask?.cancel()
        hasAppeared = false
        readingTime?.update(.paused)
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
        (activeContainer as? ReaderScrollContainer)?.cancelBoundaryRequest()
        cancelPendingAutoRead()
        pauseAutoReadingForBackground()
        saveProgressImmediately()
        updateSystemAppearance()
        // 取消侧滑会重新触发离场，先记录不可见状态，再解除冻结，不能短暂隐藏辅助页状态栏。
        systemAppearanceController.resumeStatusBarUpdates()
    }

    // 只有真正离栈或显式关闭才失效。辅助页跳转和取消侧滑仍可继续本次阅读。
    func endSession() {
        guard !sessionEnded else { return }
        saveProgressImmediately()
        sessionEnded = true
        bookmarkStore.loadTask?.cancel()
        readingTime?.update(.paused)
        isViewVisible = false
        updateSystemAppearance()
        saveTask?.cancel()
        showLoading(false)
        settingsModel?.onSaveFailure = nil
        loadGeneration += 1
        loadTask?.cancel()
        chapterPageTask?.cancel()
        invalidateDisplayedChapters()
        pagination.invalidateLayout()
        (activeContainer as? ReaderPageContainer)?.releaseDisplaySlot()
        autoReadController.stop()
        NotificationCenter.default.removeObserver(self)
    }

    func configureContainer(for turnPageType: ReaderSettings.PageMode) {
        guard activeContainer == nil || activePageMode != turnPageType else { return }

        isConfiguringContainer = true
        defer { isConfiguringContainer = false }
        clearTextSelection()
        (activeContainer as? ReaderPageContainer)?.releaseDisplaySlot()
        if let currentContainer = activeContainer?.viewController {
            currentContainer.willMove(toParent: nil)
            currentContainer.view.removeFromSuperview()
            currentContainer.removeFromParent()
        }

        let container: ReaderContainerProtocol
        switch turnPageType {
        case .paged:
            container = ReaderPageContainer()
        case .curl:
            container = ReaderPageCurlContainer()
        case .scroll:
            container = ReaderScrollContainer()
        }

        if let paged = container as? ReaderPageContainer {
            paged.makePageController = { [weak self] model in
                self?.makePageViewController(for: model)
            }
            paged.onMissingChapterSwipe = { [weak self, weak paged] delta in
                guard let self, let paged, self.activeContainer?.viewController === paged,
                      self.textSelectionController?.hasSelection != true else { return }
                self.goToAdjacentPage(delta: delta, fromBoundarySwipe: true)
            }
            paged.adjacentPageModel = { [weak self] pageModel, delta in
                self?.adjacentPageModel(from: pageModel, delta: delta)
            }
        }
        container.onPageTurnCompleted = { [weak self, weak container] pageModel in
            guard let self, let container, self.activeContainer?.viewController === container.viewController else { return }
            self.pageTurnCompleted(to: pageModel)
        }
        if let scrollContainer = container as? ReaderScrollContainer {
            scrollContainer.globalProgress = { [weak self] page in
                self?.progressBridge?.readingProgress(from: page)?.globalProgress ?? 0
            }
            scrollContainer.onLoadChapter = { [weak self] delta in
                self?.loadScrollChapterIfNeeded(delta: delta) ?? false
            }
            scrollContainer.onManualScrollFinished = { [weak self] in
                guard let self else { return }
                self.readingTime?.interact()
                self.saveProgressImmediately()
                // 用户可能已拖离等待中的章尾，不能让过期的等待状态一直阻止续滚。
                if self.autoReadController.isReading, !self.isReflowingAutoRead {
                    self.pagination.waitingChapter = nil
                    self.resumeAutoReadAfterPaginationIfPossible()
                    self.primeNextScrollChapterForAutoRead()
                }
            }
            scrollContainer.onScrollBegan = { [weak self] in
                guard let self else {
                    return
                }
                self.readingTime?.interact()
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
        activePageMode = turnPageType
        container.apply(theme: theme)
        // 定位前先让容器及表格拿到最终尺寸，期间禁止父页布局回调重入分页。
        view.layoutIfNeeded()
        containerViewController.view.layoutIfNeeded()
        bindReaderGesturesToInteractivePopIfNeeded()
        refreshHomeIndicatorDeferralPreferences()
    }

    private func configureAutoReadController() {
        autoReadController.onPaginationPauseChange = { [weak self] in self?.syncReadingTime() }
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
                self?.readingTime?.interact()
                return self?.selectableTextView(at: location)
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

    @discardableResult
    func beginOpenOperation(record: ReaderRecord? = nil, showsLoading: Bool = false, onSuccess: (() -> Void)? = nil) -> Int {
        completedAutoReadPage = nil
        showLoading(showsLoading)
        (activeContainer as? ReaderPageContainer)?.releaseDisplaySlot()
        return pagination.beginOpen(record: record, onSuccess: onSuccess)
    }

    func showLoading(_ visible: Bool) {
        if visible {
            loadingIndicator.startAnimating()
        } else {
            loadingIndicator.stopAnimating()
        }
        syncReadingTime()
    }

    func showError(_ error: Error, titleKey: String = "reader.error.title", retry: (() -> Void)? = nil) {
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
        if let retry {
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.retry", comment: ""), style: .default) { _ in retry() })
        }
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: retry == nil ? .default : .cancel))
        presenter.present(alert, animated: true)
    }

    func setStatisticsStore(_ store: ReadingStatisticsStore?) {
        guard !sessionEnded else { return }
        guard readingTime?.store !== store else { return }
        readingTime?.update(.paused)
        readingTime = store.map { ReadingTimeTracker(bookID: book.id, store: $0) }
        syncReadingTime()
    }

    func syncReadingTime() {
        guard let readingTime else { return }
        guard hasAppeared, isViewVisible, isApplicationActive, !sessionEnded,
              currentPageModel != nil, !loadingIndicator.isAnimating,
              !autoReadController.isPausedForBackground, !autoReadController.isPausedForPagination,
              !menuView.isMenuVisible, !settingsPanelView.isPanelVisible else {
            readingTime.update(.paused)
            return
        }
        readingTime.update(isAutoReading ? .automatic : .manual)
    }

    func updateSystemAppearance() {
        syncReadingTime()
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
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        guard let root = viewIfLoaded?.window?.rootViewController,
              let host = root as? any ReaderSystemGestureHosting else { return }
        host.readerGestureBridge.update(self, visible: isViewVisible)
        root.setNeedsUpdateOfHomeIndicatorAutoHidden()
        root.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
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
        settings.autoHideHomeIndicator ? .bottom : []
    }

    func chapterTitle(at index: Int) -> String {
        guard chapters.indices.contains(index) else {
            return ""
        }
        let title = chapters[index].title
        guard !filterRules.isEmpty else { return title }
        // 规则改变时会清空分页，翻页和滚动可直接复用本次排版的标题。
        if let displayed = pagination.cache[index]?.positionMap.chapterTitle { return displayed }
        return (try? textFilter.filteredTitle(title)) ?? title
    }

    private func invalidateDisplayedChapters() {
        chapterListGeneration += 1
        // 只废弃旧标题，等待本次规则写入的导航请求仍需继续。
        chapterListTask?.cancel()
        chapterListTask = nil
    }

    // 目录和详情共用同一份异步生成的展示副本，正文、搜索和位置映射仍使用原始章节。
    func displayedChapters() async throws -> [Chapter] {
        try Task.checkCancellation()
        guard !filterRules.isEmpty else { return chapters }
        let generation = chapterListGeneration
        let task = chapterListTask ?? Task.detached(priority: .userInitiated) { [chapters, textFilter] in
            try chapters.map { chapter in
                try Task.checkCancellation()
                var displayed = chapter
                displayed.title = (try? textFilter.filteredTitle(chapter.title)) ?? chapter.title
                return displayed
            }
        }
        chapterListTask = task
        let result = try await task.value
        guard chapterListGeneration == generation else { throw CancellationError() }
        return result
    }
}
