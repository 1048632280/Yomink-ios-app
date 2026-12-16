import OSLog
import UIKit

private let readerV2Logger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yomink",
    category: "ReaderV2"
)

private enum ReaderV2Error: LocalizedError {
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
    private let fileStore: AppFileStore
    private let repository: any LibraryRepository
    private let onClose: () -> Void
    private weak var lastReaderNavigation: UINavigationController?
    private weak var lastReaderStackController: UIViewController?
    private var didNotifyNavigationRemoval = false
    private let onStatusBarHiddenChange: (Bool) -> Void

    private let menuView = ReaderV2MenuView()
    private let settingsPanelView = ReaderV2SettingsPanelView()
    private let autoReadPanelView = ReaderV2AutoReadPanelView()
    private let autoReadController = ReaderAutoReadController()
    private let loadingIndicator = UIActivityIndicatorView(style: .large)
    private let systemAppearanceController = ReaderSystemAppearanceController()
    private var isTouchAreasVisible = false
    private var textSelectionController: ReaderTextSelectionController?

    private var isConfiguringContainer = false
    private var pendingPaginationPruneID: UUID?
    private var activeContainer: ReaderContainerProtocol?
    private var activeTurnPageType: ReaderTurnPageType = .horizontalScroll
    private var book: Book
    private var chapters: [Chapter] = []
    private var chapterProvider: ReaderChapterProvider?
    private var progressBridge: ReaderProgressBridge?
    private var recordBridge: ReaderRecordBridge?
    private var bookmarks: [Bookmark] = []
    private var currentBookmark: Bookmark?
    private var filterRules: [TextFilterRule] = []
    private var readerSettings = ReaderSettings.default
    private var layout = ReaderLayout.notchedPhone
    private var theme = ReaderTheme.standard
    private var lastLightTheme = ReaderSettings.Theme.white
    private var paginationCache: [Int: ReaderDivisionResult] = [:]
    private var loadedScrollChapterIndexes: [Int] = []
    private var completedAutoReadPage: ReaderPageModel?
    private var currentPageModel: ReaderPageModel?
    private var pendingInitialRecord: ReaderRecord?
    private var openingRecord: ReaderRecord?
    private var lastPaginationSize = CGSize.zero
    private var isViewVisible = false
    private var closesMenuAfterAuxiliaryReturn = false
    private var isApplicationActive = UIApplication.shared.applicationState == .active
    private(set) var isPreparingAutoRead = false
    var isAutoReading: Bool { autoReadController.isReading }
    private var waitingAutoReadChapterIndex: Int?
    private var isReflowingAutoRead = false
    private var isRestoringAutoReadMode = false
    private var scrollChapterFailures: [Int: Error] = [:]
    private var autoReadEntryPageMode: ReaderSettings.PageMode?
    private var progressWriter: ReaderProgressWriter?
    private var openedAt = Date()
    private weak var configuredInteractivePopGesture: UIGestureRecognizer?
    private weak var systemInteractivePopDelegate: UIGestureRecognizerDelegate?

    private var loadGeneration = 0
    private var openGeneration = 0
    private var saveGeneration = 0
    private var loadTask: Task<Void, Never>?
    private var openTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var settingsModel: GlobalReaderSettingsModel?
    private var pendingSettingsSaveError: String?
    private var pendingSettingsRollback: ReaderSettings?
    private var pendingModeRestoreRecord: ReaderRecord?
    private var favoriteTask: Task<Void, Never>?
    private var bookmarkTask: Task<Void, Never>?
    private let chapterPreloader = ReaderChapterPreloader()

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

    private func configureContainer(for turnPageType: ReaderTurnPageType) {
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

    private func configureMenu() {
        menuView.translatesAutoresizingMaskIntoConstraints = false
        menuView.configure(bookTitle: book.title)
        menuView.onClose = { [weak self] in
            self?.closeReader()
        }
        menuView.onCatalog = { [weak self] in
            self?.showContents()
        }
        menuView.onFavorite = { [weak self] in
            self?.toggleFavorite()
        }
        menuView.onBookmark = { [weak self] in
            self?.toggleBookmark()
        }
        menuView.onSettings = { [weak self] in
            self?.showSettingsPanelFromReaderMenu()
        }
        menuView.onPreviousChapter = { [weak self] in
            self?.stopAutoReading(animated: false)
            self?.goToChapter(delta: -1)
        }
        menuView.onAutoRead = { [weak self] in
            self?.autoReadButtonTapped()
        }
        menuView.onNextChapter = { [weak self] in
            self?.stopAutoReading(animated: false)
            self?.goToChapter(delta: 1)
        }
        menuView.onDarkMode = { [weak self] in
            self?.toggleDarkMode()
        }
        menuView.onMoreBookDetail = { [weak self] in
            self?.showBookDetail()
        }
        menuView.onMoreContentSearch = { [weak self] in
            self?.showContentSearch(initialKeyword: nil)
        }
        menuView.onMoreContentFilter = { [weak self] in
            self?.showFilterRules(initialSource: nil)
        }
        menuView.onMorePageTouchAreas = { [weak self] in
            self?.showPageTouchAreas()
        }
        menuView.onProgressSliderBegan = { [weak self] in
            self?.stopAutoReading(animated: false)
        }
        menuView.onProgressSliderChanged = { [weak self] progress in
            self?.updateMenuProgressPreview(chapterProgress: progress)
        }
        menuView.onProgressSliderFinished = { [weak self] progress in
            self?.openProgressInCurrentChapter(progress)
        }
        menuView.onProgressSliderCancelled = { [weak self] in self?.updateMenuState() }
        view.addSubview(menuView)
        NSLayoutConstraint.activate([
            menuView.topAnchor.constraint(equalTo: view.topAnchor),
            menuView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            menuView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            menuView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        menuView.applyMenuStyle()
        updateMenuState()
    }

    private func configureSettingsPanel() {
        settingsPanelView.translatesAutoresizingMaskIntoConstraints = false
        settingsPanelView.onChange = { [weak self] settings in
            self?.applyReaderSettings(settings)
        }
        view.addSubview(settingsPanelView)
        NSLayoutConstraint.activate([
            settingsPanelView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            settingsPanelView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            settingsPanelView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            settingsPanelView.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor)
        ])
        settingsPanelView.setSettings(readerSettings)
        settingsPanelView.applyMenuStyle()
    }

    private func configureAutoReadPanel() {
        autoReadPanelView.translatesAutoresizingMaskIntoConstraints = false
        autoReadPanelView.onSpeedChange = { [weak self] speed in
            self?.autoReadSpeedChanged(speed)
        }
        autoReadPanelView.onSpeedChangeFinished = { [weak self] speed in
            self?.autoReadSpeedChangeFinished(speed)
        }
        autoReadPanelView.onExit = { [weak self] in
            self?.stopAutoReading(animated: true)
        }
        view.addSubview(autoReadPanelView)
        NSLayoutConstraint.activate([
            autoReadPanelView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            autoReadPanelView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            autoReadPanelView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            autoReadPanelView.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor)
        ])
        autoReadPanelView.setSpeed(readerSettings.normalized.autoReadSpeed)
        autoReadPanelView.applyMenuStyle()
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

    private func refreshSettingsProjection() {
        layout = ReaderThemeManager.layout(from: readerSettings)
        theme = ReaderThemeManager.theme(from: readerSettings)
        if readerSettings.theme != .dark { lastLightTheme = readerSettings.theme }
        view.backgroundColor = theme.backgroundColor
        overrideUserInterfaceStyle = theme.isDark ? .dark : .light
        activeContainer?.apply(theme: theme)
        menuView.applyMenuStyle()
        settingsPanelView.setSettings(readerSettings)
        settingsPanelView.applyMenuStyle()
        autoReadPanelView.setSpeed(readerSettings.normalized.autoReadSpeed)
        autoReadPanelView.applyMenuStyle()
        autoReadController.updateSpeed(readerSettings.normalized.autoReadSpeed)
        updateSystemAppearance()
    }

    private func applyReaderSettings(_ nextSettings: ReaderSettings, persists: Bool = true) {
        let previousSettings = readerSettings
        let normalizedSettings = nextSettings.normalized
        guard normalizedSettings != previousSettings else {
            if !autoReadController.isReading, !isPreparingAutoRead, !isRestoringAutoReadMode,
               activeTurnPageType != ReaderThemeManager.turnPageType(from: normalizedSettings),
               let record = pendingModeRestoreRecord ?? recordForCurrentPage() {
                restoreEntryPageMode(record: record)
            }
            return
        }

        let currentRecord = pendingModeRestoreRecord ?? recordForCurrentPage()
        if isRestoringAutoReadMode || pendingModeRestoreRecord != nil {
            beginOpenOperation()
            openTask?.cancel()
            isRestoringAutoReadMode = false
            pendingModeRestoreRecord = nil
            autoReadEntryPageMode = nil
        }
        clearTextSelection()
        readerSettings = normalizedSettings
        refreshHomeIndicatorDeferralPreferences()
        if autoReadController.isReading,
           normalizedSettings.pageMode != previousSettings.pageMode {
            stopAutoReading(animated: false, restoresEntryPageMode: false)
        }
        let needsRepagination = ReaderThemeManager.needsRepagination(
            from: previousSettings,
            to: normalizedSettings
        )
        refreshSettingsProjection()
        let targetTurnPageType = autoReadController.isReading
            ? ReaderTurnPageType.verticalContinuous
            : ReaderThemeManager.turnPageType(from: normalizedSettings)
        if !autoReadController.isReading, activeTurnPageType != targetTurnPageType, let currentRecord {
            if persists { settingsModel?.change(normalizedSettings) }
            restoreEntryPageMode(record: currentRecord)
            return
        }
        configureContainer(for: targetTurnPageType)
        updateSystemAppearance()
        updateMenuState()
        if persists { settingsModel?.change(normalizedSettings) }

        if needsRepagination {
            reopenCurrentPageAfterSettingsChange(record: currentRecord)
        } else if previousSettings.widgetVisibility != normalizedSettings.widgetVisibility {
            activeContainer?.updateWidgetVisibility(normalizedSettings.widgetVisibility)
        }
    }

    private func presentSettingsSaveErrorIfNeeded() {
        guard pendingSettingsSaveError != nil, isViewVisible, isApplicationActive,
              viewIfLoaded?.window != nil, presentedViewController == nil,
              !isPreparingAutoRead, !isRestoringAutoReadMode, !isReflowingAutoRead,
              navigationController?.transitionCoordinator == nil else { return }
        // 回滚与弹窗都在分页交接结束后进行，绝不让正文在错误弹窗背后继续滚动。
        if autoReadController.isReading {
            stopAutoReading(animated: false)
            if isRestoringAutoReadMode { return }
        }
        if let restored = pendingSettingsRollback {
            pendingSettingsRollback = nil
            applyReaderSettings(restored, persists: false)
            if isRestoringAutoReadMode || isReflowingAutoRead { return }
        }
        guard let message = pendingSettingsSaveError else { return }
        pendingSettingsSaveError = nil
        showError(NSError(domain: "ReaderSettings", code: 1, userInfo: [NSLocalizedDescriptionKey: message]),
                  titleKey: "settings.save.error")
    }

    private func reopenCurrentPageAfterSettingsChange(record: ReaderRecord?) {
        guard let record else {
            paginationCache.removeAll()
            loadedScrollChapterIndexes.removeAll()
            return
        }
        openTask?.cancel()
        chapterPreloader.cancelAll()
        paginationCache.removeAll()
        loadedScrollChapterIndexes.removeAll()
        if currentPaginationSize() == nil {
            pendingInitialRecord = record
            return
        }
        open(record: record, animated: false)
    }

    private func recordForCurrentPage() -> ReaderRecord? {
        let model = completedAutoReadPage ?? (activeContainer as? ReaderScrollContainer)?.topVisiblePageModel() ?? currentPageModel
        guard let model else {
            return openingRecord ?? pendingInitialRecord
        }
        guard model.isNormal else {
            return nil
        }
        return ReaderRecord(
            chapterIndex: model.chapterIndex,
            progress: model.chapterProgress,
            chapterTitle: chapterTitle(at: model.chapterIndex),
            originalByteOffset: model.originalByteOffset
        )
    }

    private func updateCurrentPageModelFromTopVisibleScrollAnchor() {
        if let completedAutoReadPage {
            currentPageModel = completedAutoReadPage
            return
        }
        guard let scrollContainer = activeContainer as? ReaderScrollContainer,
              let pageModel = scrollContainer.topVisiblePageModel(),
              pageModel.isNormal else {
            return
        }
        currentPageModel = pageModel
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

    private func clearTextSelection(hidesMenu: Bool = true) {
        textSelectionController?.clearSelection(hidesMenu: hidesMenu)
    }

    @objc private func readerSelectionCopy(_ sender: Any?) {
        let text = textSelectionController?.selectedTextForCopy() ?? ""
        guard text.isEmpty == false else {
            clearTextSelection()
            return
        }
        UIPasteboard.general.string = text
        clearTextSelection()
    }

    @objc private func readerSelectionSearch(_ sender: Any?) {
        let keyword = textSelectionController?.selectedTextForSearch() ?? ""
        guard keyword.isEmpty == false else {
            clearTextSelection()
            return
        }
        clearTextSelection()
        showContentSearch(initialKeyword: keyword)
    }

    @objc private func readerSelectionFilter(_ sender: Any?) {
        let source = textSelectionController?.selectedTextForFilter() ?? ""
        guard source.isEmpty == false else {
            clearTextSelection()
            return
        }
        clearTextSelection()
        showFilterRules(initialSource: source)
    }

    private func startInitialLoad() {
        loadGeneration += 1
        let generation = loadGeneration
        let repository = repository
        let bookID = book.id
        showLoading(true)

        loadTask?.cancel()
        let settingsModel = settingsModel
        loadTask = Task { [weak self] in
            do {
                await settingsModel?.waitForPendingSaves()
                async let chapters = repository.fetchChapters(bookID: bookID)
                async let progress = repository.fetchReadingProgress(bookID: bookID)
                async let settings = repository.fetchReaderSettings()
                async let bookmarks = repository.fetchBookmarks(bookID: bookID)
                async let filterRules = repository.fetchFilterRules(bookID: bookID)
                let loadedChapters = try await chapters
                let loadedProgress = try await progress
                let loadedSettings = try await settings
                let loadedBookmarks = try await bookmarks
                let loadedFilterRules = try await filterRules
                try Task.checkCancellation()

                guard let self,
                      self.loadGeneration == generation else {
                    return
                }
                self.finishInitialLoad(
                    chapters: loadedChapters,
                    progress: loadedProgress,
                    settings: loadedSettings,
                    bookmarks: loadedBookmarks,
                    filterRules: loadedFilterRules
                )
            } catch is CancellationError {
                if let self, self.loadGeneration == generation { self.showLoading(false) }
            } catch {
                guard let self,
                      self.loadGeneration == generation else {
                    return
                }
                self.showLoading(false)
                self.showError(error)
            }
        }
    }

    private func finishInitialLoad(
        chapters: [Chapter],
        progress: ReadingProgress?,
        settings: ReaderSettings,
        bookmarks: [Bookmark],
        filterRules: [TextFilterRule]
    ) {
        guard chapters.isEmpty == false else {
            showLoading(false)
            showError(ReaderV2Error.emptyBook)
            return
        }

        self.chapters = chapters
        self.bookmarks = bookmarks
        self.filterRules = filterRules
        currentBookmark = nil
        readerSettings = settings.normalized
        let model = GlobalReaderSettingsModel(repository: repository, initialSettings: readerSettings)
        model.onSaveFailure = { [weak self] restored, message in
            guard let self else { return }
            self.pendingSettingsRollback = restored
            self.pendingSettingsSaveError = message
            self.cancelPendingAutoRead()
            if self.autoReadController.isReading { self.stopAutoReading(animated: false) }
            self.presentSettingsSaveErrorIfNeeded()
        }
        settingsModel = model
        refreshSettingsProjection()
        paginationCache.removeAll()
        loadedScrollChapterIndexes.removeAll()
        configureContainer(for: ReaderThemeManager.turnPageType(from: readerSettings))
        updateSystemAppearance()
        updateMenuState()

        let adapter = ReaderBookAdapter(
            book: book,
            chapters: chapters,
            fileStore: fileStore
        )
        chapterProvider = adapter.chapterProvider
        progressBridge = adapter.progressBridge
        recordBridge = adapter.recordBridge
        pendingInitialRecord = adapter.progressBridge.record(from: progress)
        openPendingInitialRecordIfPossible()
    }

    private func resetReaderState() {
        clearTextSelection()
        loadTask?.cancel()
        openTask?.cancel()
        saveTask?.cancel()
        favoriteTask?.cancel()
        bookmarkTask?.cancel()
        chapterPreloader.cancelAll()
        stopAutoReading(animated: false, restoresEntryPageMode: false)
        beginOpenOperation()
        waitingAutoReadChapterIndex = nil
        autoReadEntryPageMode = nil
        isReflowingAutoRead = false
        isRestoringAutoReadMode = false
        pendingModeRestoreRecord = nil
        scrollChapterFailures.removeAll()
        chapters = []
        chapterProvider = nil
        progressBridge = nil
        recordBridge = nil
        bookmarks = []
        currentBookmark = nil
        filterRules = []
        favoriteTask = nil
        bookmarkTask = nil
        paginationCache.removeAll()
        loadedScrollChapterIndexes.removeAll()
        currentPageModel = nil
        pendingInitialRecord = nil
        openingRecord = nil
        progressWriter = nil
        openedAt = Date()
        lastPaginationSize = .zero
    }

    private func currentPaginationSize(
        for turnPageType: ReaderTurnPageType? = nil
    ) -> CGSize? {
        Self.paginationSize(
            in: view.bounds,
            layout: layout,
            turnPageType: turnPageType ?? activeTurnPageType,
            usesPagedAutoReadStitching: usesPagedAutoReadStitching
        )
    }

    private var usesPagedAutoReadStitching: Bool {
        guard let autoReadEntryPageMode else {
            return false
        }
        // 从翻页模式进入自动阅读时，纵向容器只拼接原翻页页块，不能用整屏高度重新分页。
        return autoReadEntryPageMode != .scroll
    }

    static func paginationSize(
        in bounds: CGRect,
        layout: ReaderLayout,
        turnPageType: ReaderTurnPageType,
        usesPagedAutoReadStitching: Bool
    ) -> CGSize? {
        guard bounds.width > 2,
              bounds.height > 2 else {
            return nil
        }
        if turnPageType == .verticalContinuous,
           !usesPagedAutoReadStitching {
            return CGSize(
                width: max(1, bounds.width - layout.leftMargin - layout.rightMargin),
                height: max(1, bounds.height)
            )
        }
        return layout.contentRect(in: bounds).size
    }

    private func reopenIfPaginationSizeChanged() {
        guard let size = currentPaginationSize() else {
            return
        }
        let changed = abs(size.width - lastPaginationSize.width) > 1
            || abs(size.height - lastPaginationSize.height) > 1
        guard changed else {
            return
        }
        let record = pendingInitialRecord == nil ? (openingRecord ?? recordForCurrentPage()) : nil
        if autoReadController.isReading {
            saveProgressImmediately()
            autoReadController.pauseForPagination()
            isReflowingAutoRead = true
        }
        clearTextSelection()
        lastPaginationSize = size
        openTask?.cancel()
        chapterPreloader.cancelAll()
        paginationCache.removeAll()
        loadedScrollChapterIndexes.removeAll()
        scrollChapterFailures.removeAll()
        if let record {
            if isRestoringAutoReadMode { restoreEntryPageMode(record: record) }
            else { open(record: record, animated: false) }
        } else if autoReadController.isReading {
            stopAutoReading(animated: false)
        }
    }

    private func openPendingInitialRecordIfPossible() {
        guard let record = pendingInitialRecord,
              currentPaginationSize() != nil else {
            return
        }
        pendingInitialRecord = nil
        open(record: record, animated: false)
    }

    private func open(
        record: ReaderRecord,
        animated: Bool,
        showsLoading: Bool = true,
        closesMenuOnSuccess: Bool = false,
        onSuccess: (() -> Void)? = nil
    ) {
        cancelPendingAutoRead()
        if isRestoringAutoReadMode || pendingModeRestoreRecord != nil {
            restoreEntryPageMode(record: record) { [weak self] in
                if closesMenuOnSuccess { self?.closeReaderMenuOverlays(animated: false) }
                onSuccess?()
            }
            return
        }
        waitingAutoReadChapterIndex = nil
        scrollChapterFailures.removeAll()
        if autoReadController.isReading {
            if !isReflowingAutoRead { saveProgressImmediately() }
            autoReadController.pauseForPagination()
            isReflowingAutoRead = true
        }
        beginOpenOperation(showsLoading: showsLoading)
        let generation = openGeneration
        // 首屏完成前还没有 currentPageModel，尺寸变化时必须沿用正在打开的原文锚点。
        openingRecord = record
        openTask?.cancel()
        chapterPreloader.cancelAll()
        if activeTurnPageType == .verticalContinuous {
            loadedScrollChapterIndexes.removeAll()
        }
        openTask = Task { [weak self] in
            defer {
                // 旧任务取消后不能清掉新一轮开书的锚点。
                if let self, self.openGeneration == generation {
                    self.openingRecord = nil
                    self.showLoading(false)
                    self.presentSettingsSaveErrorIfNeeded()
                }
            }
            do {
                guard let self else {
                    return
                }
                let model = try await self.pageModel(from: record)
                try Task.checkCancellation()
                guard self.openGeneration == generation else {
                    return
                }
                try self.display(
                    pageModel: model,
                    direction: .forward,
                    animated: animated,
                    savesProgress: true,
                    savesProgressImmediately: true
                )
                if closesMenuOnSuccess {
                    self.closeReaderMenuOverlays(animated: false)
                }
                self.isReflowingAutoRead = false
                self.primeNextScrollChapterForAutoRead()
                self.resumeAutoReadAfterPaginationIfPossible()
                onSuccess?()
                if showsLoading {
                    self.showLoading(false)
                }
            } catch is CancellationError {
                if let self, self.openGeneration == generation, self.isReflowingAutoRead {
                    self.isReflowingAutoRead = false
                    self.stopAutoReading(animated: false)
                }
            } catch {
                guard let self,
                      self.openGeneration == generation else {
                    return
                }
                if showsLoading {
                    self.showLoading(false)
                }
                self.isReflowingAutoRead = false
                self.stopAutoReading(animated: false)
                self.showError(error)
            }
        }
    }

    private func pageModel(from record: ReaderRecord) async throws -> ReaderPageModel {
        guard let chapterProvider,
              chapterProvider.chapterCount > 0 else {
            throw ReaderV2Error.emptyBook
        }
        let chapterIndex = min(max(record.chapterIndex, 0), chapterProvider.chapterCount - 1)
        let result = try await divisionResult(forChapterAt: chapterIndex)
        return pageModel(from: record, chapterIndex: chapterIndex, result: result)
    }

    private func pageModel(
        from record: ReaderRecord,
        chapterIndex: Int,
        result: ReaderDivisionResult
    ) -> ReaderPageModel {
        // 页数相同也不能证明排版相同，恢复位置统一依赖原文锚点。
        let pageIndex = result.pageIndex(for: record)
        let offset = record.originalByteOffset ?? result.positionMap.flatMap { map -> Int? in
            guard result.pages.indices.contains(pageIndex) else {
                return nil
            }
            return map.originalByteOffset(atDisplayUTF16Index: result.pages[pageIndex].displayRange.location)
        }
        return ReaderPageModel(
            chapterCount: chapterProvider?.chapterCount ?? chapters.count,
            chapterIndex: chapterIndex,
            pageCount: result.pageCount,
            pageIndex: pageIndex,
            chapterProgress: offset.map { Double($0) / Double(max(chapters[chapterIndex].byteLength, 1)) }
                ?? record.progress,
            usesPageIndex: false,
            pageStatus: .normal,
            originalByteOffset: offset
        )
    }

    private func divisionResult(forChapterAt index: Int) async throws -> ReaderDivisionResult {
        if let cached = paginationCache[index] {
            return cached
        }
        guard let pageSize = currentPaginationSize() else {
            throw ReaderV2Error.layoutUnavailable
        }

        let generation = openGeneration
        let result: ReaderDivisionResult
        if let preloaded = try await chapterPreloader.resultIfLoading(index) {
            result = preloaded
        } else {
            result = try await makeDivisionResult(
                forChapterAt: index,
                pageSize: pageSize,
                returnsHeights: activeTurnPageType == .verticalContinuous
            )
        }
        try Task.checkCancellation()
        guard generation == openGeneration else {
            throw CancellationError()
        }
        paginationCache[index] = result
        return result
    }

    private func makeDivisionResult(
        forChapterAt index: Int,
        pageSize: CGSize,
        returnsHeights: Bool
    ) async throws -> ReaderDivisionResult {
        guard let chapterProvider,
              let chapter = chapterProvider.chapter(at: index) else {
            throw ReaderChapterProviderError.missingChapter
        }
        let currentFilterRules = filterRules
        let currentLayout = layout
        let currentTheme = theme
        let chapterTitle = chapter.title
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let rawText = try chapterProvider.text(forChapterAt: index)
            try Task.checkCancellation()
            let text = ReaderTextFilter.readingFilteredText(
                rules: currentFilterRules,
                to: rawText
            )
            let manager = PaibanManager(layout: currentLayout, theme: currentTheme)
            let result = manager.divideText(
                text.displayText,
                chapterTitle: chapterTitle,
                chapterIndex: index,
                pageSize: pageSize,
                doubleColumn: false,
                returnsHeights: returnsHeights,
                sourceText: text
            )
            try Task.checkCancellation()
            return result
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func display(
        pageModel: ReaderPageModel,
        direction: ReaderPageTurnDirection,
        animated: Bool,
        savesProgress: Bool,
        savesProgressImmediately: Bool
    ) throws {
        clearTextSelection()
        guard activeContainer != nil,
              let pageController = makePageViewController(for: pageModel) else {
            throw ReaderV2Error.pageUnavailable
        }
        displayPreparedPage(pageModel, controller: pageController, direction: direction, animated: animated,
            savesProgress: savesProgress, savesProgressImmediately: savesProgressImmediately)
    }

    private func displayPreparedPage(
        _ pageModel: ReaderPageModel, controller: ReaderPageViewController,
        direction: ReaderPageTurnDirection, animated: Bool,
        savesProgress: Bool, savesProgressImmediately: Bool
    ) {
        guard let activeContainer else { return }
        if let scrollContainer = activeContainer as? ReaderScrollContainer {
            ensureScrollChapterLoaded(pageModel.chapterIndex)
            scrollContainer.reload(
                sections: scrollSections(),
                layout: layout,
                theme: theme,
                widgetVisibility: readerSettings.normalized.widgetVisibility
            )
        }
        activeContainer.display(
            pageModel: pageModel,
            pageController: controller,
            direction: direction,
            animated: animated
        )
        currentPageModel = pageModel
        prunePaginationCache()
        updateMenuState()
        if activeTurnPageType != .verticalContinuous {
            preloadAround(chapterIndex: pageModel.chapterIndex)
        }
        if savesProgress {
            saveProgress(
                for: pageModel,
                immediately: savesProgressImmediately
            )
        }
    }

    private func makePageViewController(for pageModel: ReaderPageModel) -> ReaderPageViewController? {
        guard let result = paginationCache[pageModel.chapterIndex],
              result.pages.indices.contains(pageModel.pageIndex) else {
            return nil
        }
        return makePageViewController(for: pageModel, result: result)
    }

    private func makePageViewController(for pageModel: ReaderPageModel, result: ReaderDivisionResult) -> ReaderPageViewController {
        let controller = ReaderPageViewController()
        let fullProgress = progressBridge?.readingProgress(from: pageModel)?.globalProgress ?? 0
        controller.configure(
            page: result.pages[pageModel.pageIndex],
            pageModel: pageModel,
            layout: layout,
            theme: theme,
            chapterTitle: chapterTitle(at: pageModel.chapterIndex),
            bookTitle: book.title,
            fullProgress: fullProgress,
            widgetVisibility: readerSettings.normalized.widgetVisibility
        )
        return controller
    }

    private func adjacentPageModel(
        from pageModel: ReaderPageModel,
        delta: Int
    ) -> ReaderPageModel? {
        let targetPageIndex = pageModel.pageIndex + delta
        if targetPageIndex >= 0,
           targetPageIndex < pageModel.pageCount {
            return makePageModel(
                chapterIndex: pageModel.chapterIndex,
                pageIndex: targetPageIndex,
                pageCount: pageModel.pageCount
            )
        }

        let targetChapterIndex = pageModel.chapterIndex + delta
        guard chapters.indices.contains(targetChapterIndex),
              let result = paginationCache[targetChapterIndex],
              result.pageCount > 0 else {
            return nil
        }
        return makePageModel(
            chapterIndex: targetChapterIndex,
            pageIndex: delta > 0 ? 0 : result.pageCount - 1,
            pageCount: result.pageCount
        )
    }

    private func loadAdjacentPageModel(delta: Int) async throws -> ReaderPageModel? {
        guard let currentPageModel else {
            return nil
        }
        if let adjacent = adjacentPageModel(from: currentPageModel, delta: delta) {
            return adjacent
        }

        let targetChapterIndex = currentPageModel.chapterIndex + delta
        guard chapters.indices.contains(targetChapterIndex) else {
            return nil
        }
        let result = try await divisionResult(forChapterAt: targetChapterIndex)
        guard result.pageCount > 0 else {
            return nil
        }
        return makePageModel(
            chapterIndex: targetChapterIndex,
            pageIndex: delta > 0 ? 0 : result.pageCount - 1,
            pageCount: result.pageCount
        )
    }

    private func makePageModel(
        chapterIndex: Int,
        pageIndex: Int,
        pageCount: Int
    ) -> ReaderPageModel {
        let result = paginationCache[chapterIndex]
        let offset = result.flatMap { result -> Int? in
            guard result.pages.indices.contains(pageIndex) else {
                return nil
            }
            return result.positionMap?.originalByteOffset(
                atDisplayUTF16Index: result.pages[pageIndex].displayRange.location
            )
        }
        return ReaderPageModel(
            chapterCount: chapters.count,
            chapterIndex: chapterIndex,
            pageCount: pageCount,
            pageIndex: pageIndex,
            chapterProgress: offset.map { Double($0) / Double(max(chapters[chapterIndex].byteLength, 1)) } ?? 0,
            usesPageIndex: true,
            pageStatus: .normal,
            originalByteOffset: offset
        )
    }

    private func makeScrollPageModel(
        chapterIndex: Int,
        pageIndex: Int,
        pageCount: Int,
        page: ReaderDivisionPage,
        sourceLength: Int
    ) -> ReaderPageModel {
        let offset = paginationCache[chapterIndex]?.positionMap?.originalByteOffset(
            atDisplayUTF16Index: page.displayRange.location
        )
        return ReaderPageModel(
            chapterCount: chapters.count,
            chapterIndex: chapterIndex,
            pageCount: pageCount,
            pageIndex: pageIndex,
            chapterProgress: offset.map { Double($0) / Double(max(chapters[chapterIndex].byteLength, 1)) }
                ?? contentProgress(for: page.displayRange.location, sourceLength: sourceLength),
            usesPageIndex: false,
            pageStatus: .normal,
            originalByteOffset: offset
        )
    }

    private func sourceLength(for result: ReaderDivisionResult) -> Int {
        result.pages.reduce(0) { partial, page in
            max(
                partial,
                page.sourceTextLength,
                page.displayRange.location + page.displayRange.length
            )
        }
    }

    private func contentProgress(
        for sourceLocation: Int,
        sourceLength: Int
    ) -> Double {
        guard sourceLength > 0 else {
            return 0
        }
        return ReaderPageModel.clampedProgress(
            Double(max(sourceLocation, 0)) / Double(sourceLength)
        )
    }

    private func scrollSections() -> [ReaderScrollSection] {
        let chapterIndexes = activeTurnPageType == .verticalContinuous
            ? loadedScrollChapterIndexes
            : paginationCache.keys.sorted()
        return chapterIndexes.compactMap(scrollSection)
    }

    private func scrollSection(forChapterAt chapterIndex: Int) -> ReaderScrollSection? {
        guard let result = paginationCache[chapterIndex],
              result.pageCount > 0 else {
            return nil
        }

        let sourceLength = sourceLength(for: result)
        let pageModels = result.pages.indices.map { pageIndex in
            makeScrollPageModel(
                chapterIndex: chapterIndex,
                pageIndex: pageIndex,
                pageCount: result.pageCount,
                page: result.pages[pageIndex],
                sourceLength: sourceLength
            )
        }
        let fallbackHeight = max(lastPaginationSize.height, view.bounds.height, 1)
        let heights = result.pageHeights.count == result.pages.count
            ? result.pageHeights
            : Array(repeating: fallbackHeight, count: result.pages.count)
        return ReaderScrollSection(
            chapterIndex: chapterIndex,
            title: chapterTitle(at: chapterIndex),
            timestamp: Date(timeIntervalSince1970: Double(chapterIndex)),
            items: result.pages.map(\.attributedText),
            heights: heights,
            pageModels: pageModels,
            fullProgresses: pageModels.map { pageModel in
                globalProgress(
                    chapterIndex: pageModel.chapterIndex,
                    chapterProgress: pageModel.chapterProgress
                )
            },
            sourceRanges: result.pages.map(\.displayRange),
            sourceLengths: Array(repeating: sourceLength, count: result.pages.count),
            bookTitle: book.title,
            positionMap: result.positionMap,
            chapterByteLength: chapters[chapterIndex].byteLength
        )
    }

    private func insertLoadedScrollChapter(
        _ chapterIndex: Int,
        atBeginning: Bool
    ) -> Bool {
        guard chapters.indices.contains(chapterIndex),
              !loadedScrollChapterIndexes.contains(chapterIndex) else {
            return false
        }
        if atBeginning {
            loadedScrollChapterIndexes.insert(chapterIndex, at: 0)
        } else {
            loadedScrollChapterIndexes.append(chapterIndex)
        }
        return true
    }

    private func ensureScrollChapterLoaded(_ chapterIndex: Int) {
        let insertsAtBeginning = loadedScrollChapterIndexes.first.map {
            chapterIndex < $0
        } ?? false
        _ = insertLoadedScrollChapter(
            chapterIndex,
            atBeginning: insertsAtBeginning
        )
    }

    private func loadPreviousScrollChapterIfNeeded() {
        guard !isReflowingAutoRead, !isRestoringAutoReadMode else { return }
        guard activeTurnPageType == .verticalContinuous,
              let first = loadedScrollChapterIndexes.first,
              chapters.indices.contains(first - 1),
              !chapterPreloader.isLoading(first - 1) else {
            return
        }
        let previousChapterIndex = first - 1
        let visibleFirst = (activeContainer as? ReaderScrollContainer)?.visibleChapterIndexes.min()
            ?? currentPageModel?.chapterIndex ?? first
        guard previousChapterIndex >= visibleFirst - 2 else { return }
        if paginationCache[previousChapterIndex] != nil {
            if let scroll = activeContainer as? ReaderScrollContainer,
               scroll.tableView.contentOffset.y < -scroll.tableView.adjustedContentInset.top - 0.5 { return }
            let inserted = insertLoadedScrollChapter(
                previousChapterIndex,
                atBeginning: true
            )
            if let scrollContainer = activeContainer as? ReaderScrollContainer {
                if inserted,
                   let section = scrollSection(forChapterAt: previousChapterIndex) {
                    scrollContainer.prependSections([section]) { [weak self] in
                        self?.schedulePaginationPrune()
                    }
                }
            }
            return
        }
        loadScrollChapter(previousChapterIndex, insertsAtBeginning: true)
    }

    @discardableResult
    private func loadNextScrollChapterIfNeeded() -> Bool {
        guard activeTurnPageType == .verticalContinuous, !isReflowingAutoRead, !isRestoringAutoReadMode,
              let last = loadedScrollChapterIndexes.last ?? currentPageModel?.chapterIndex else {
            return false
        }
        let nextChapterIndex = last + 1
        let visibleLast = (activeContainer as? ReaderScrollContainer)?.visibleChapterIndexes.max()
            ?? currentPageModel?.chapterIndex ?? last
        guard nextChapterIndex <= visibleLast + 2,
              chapters.indices.contains(nextChapterIndex) else {
            return false
        }
        guard scrollChapterFailures[nextChapterIndex] == nil else { return false }
        if chapterPreloader.isLoading(nextChapterIndex) {
            return true
        }
        if paginationCache[nextChapterIndex] != nil {
            let inserted = insertLoadedScrollChapter(
                nextChapterIndex,
                atBeginning: false
            )
            if let scrollContainer = activeContainer as? ReaderScrollContainer {
                if inserted,
                   let section = scrollSection(forChapterAt: nextChapterIndex) {
                    scrollContainer.appendSections([section]) { [weak self] in
                        self?.schedulePaginationPrune()
                    }
                }
            }
            return true
        }
        loadScrollChapter(
            nextChapterIndex,
            insertsAtBeginning: false
        )
        return true
    }

    private func loadScrollChapter(
        _ chapterIndex: Int,
        insertsAtBeginning: Bool
    ) {
        let generation = openGeneration
        guard !isReflowingAutoRead, !isRestoringAutoReadMode,
              scrollChapterFailures[chapterIndex] == nil,
              let pageSize = currentPaginationSize(for: .verticalContinuous) else { return }
        chapterPreloader.load(chapterIndex) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.makeDivisionResult(
                forChapterAt: chapterIndex, pageSize: pageSize, returnsHeights: true
            )
        } onLoaded: { [weak self] result in
            guard let self, self.openGeneration == generation else { return }
            self.paginationCache[chapterIndex] = result
            // 顶部回弹时只缓存上一章，待回弹结束再插入，避免改变弹性滚动中的内容长度。
            if insertsAtBeginning, let scroll = self.activeContainer as? ReaderScrollContainer,
               scroll.tableView.contentOffset.y < -scroll.tableView.adjustedContentInset.top - 0.5 { return }
            let inserted = self.insertLoadedScrollChapter(chapterIndex, atBeginning: insertsAtBeginning)
            if let scrollContainer = self.activeContainer as? ReaderScrollContainer,
               inserted, let section = self.scrollSection(forChapterAt: chapterIndex) {
                let completion: () -> Void = { [weak self] in self?.schedulePaginationPrune() }
                if insertsAtBeginning {
                    scrollContainer.prependSections([section], completion: completion)
                } else {
                    scrollContainer.appendSections([section], completion: completion)
                }
            }
            if self.waitingAutoReadChapterIndex == chapterIndex { self.waitingAutoReadChapterIndex = nil }
            self.resumeAutoReadAfterPaginationIfPossible()
        } onError: { [weak self] error in
            guard let self, self.openGeneration == generation else { return }
            self.scrollChapterFailures[chapterIndex] = error
            (self.activeContainer as? ReaderScrollContainer)?.cancelPendingPageStep()
            readerV2Logger.error("ReaderV2 scroll chapter load failed: \(error.localizedDescription, privacy: .public)")
            if self.waitingAutoReadChapterIndex == chapterIndex {
                self.waitingAutoReadChapterIndex = nil
                // 后台只记录失败，保留分页暂停；回到前台检查触底后再停机提示。
                if self.autoReadController.isReading, self.isViewVisible, self.isApplicationActive {
                    self.stopAutoReading(animated: true)
                    self.showError(error)
                }
            }
        }
    }

    private func preloadAround(chapterIndex: Int) {
        guard let pageSize = currentPaginationSize() else { return }
        let returnsHeights = activeTurnPageType == .verticalContinuous
        for index in [chapterIndex - 1, chapterIndex + 1] {
            guard chapters.indices.contains(index), paginationCache[index] == nil else { continue }
            chapterPreloader.load(index) { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.makeDivisionResult(
                    forChapterAt: index, pageSize: pageSize, returnsHeights: returnsHeights
                )
            } onLoaded: { [weak self] result in
                // 排版失效由 cancelAll 和预加载任务身份隔离；同版式的点翻页不应丢弃在途结果。
                guard let self else { return }
                self.paginationCache[index] = result
                if let current = self.currentPageModel, abs(current.chapterIndex - index) == 1 {
                    (self.activeContainer as? ReaderPageContainer)?.invalidateAdjacentPages()
                }
                self.schedulePaginationPrune()
            } onError: { error in
                readerV2Logger.error("ReaderV2 preload failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func schedulePaginationPrune() {
        guard pendingPaginationPruneID == nil else { return }
        let id = UUID()
        let generation = openGeneration
        pendingPaginationPruneID = id
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingPaginationPruneID == id else { return }
            self.pendingPaginationPruneID = nil
            guard self.openGeneration == generation else { return }
            self.prunePaginationCache()
        }
    }

    private func prunePaginationCache() {
        guard let currentPageModel else {
            return
        }
        let scrollContainer = activeContainer as? ReaderScrollContainer
        var retained = ReaderPageCalculator.cachedChapterIndexes(
            around: currentPageModel.chapterIndex,
            chapterCount: chapters.count,
            visibleIndexes: scrollContainer?.visibleChapterIndexes ?? []
        )
        // 等待中的章节拥有独立于可见范围的存活期，不能被排队的淘汰请求取消。
        if let waitingAutoReadChapterIndex { retained.insert(waitingAutoReadChapterIndex) }
        chapterPreloader.retainChapters(retained)
        scrollContainer?.retainChapters(retained)
        loadedScrollChapterIndexes.removeAll { !retained.contains($0) }
        for index in Array(paginationCache.keys) where !retained.contains(index) {
            paginationCache.removeValue(forKey: index)
        }
    }

    private func saveProgress(
        for pageModel: ReaderPageModel,
        immediately: Bool
    ) {
        guard let progress = progressBridge?.readingProgress(from: pageModel) else {
            return
        }
        saveGeneration += 1
        let generation = saveGeneration
        saveTask?.cancel()
        if immediately {
            persistProgress(progress)
            return
        }
        saveTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 700_000_000)
                try Task.checkCancellation()
                guard let self, self.saveGeneration == generation else { return }
                self.persistProgress(progress)
            } catch is CancellationError {
            } catch {
                readerV2Logger.error("ReaderV2 progress debounce failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func persistProgress(_ progress: ReadingProgress, backgroundSave: ReaderBackgroundSaveTask? = nil) {
        if progressWriter == nil {
            progressWriter = ReaderProgressWriter(repository: repository, openedAt: openedAt)
        }
        let writing = progressWriter?.save(progress)
        Task {
            defer { backgroundSave?.end() }
            do {
                try await writing?.value
            } catch {
                readerV2Logger.error("ReaderV2 save progress failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func saveProgressImmediately(pageModel: ReaderPageModel? = nil, protectingBackgroundSave: Bool = false) {
        guard !isReflowingAutoRead, pageModel != nil || pendingModeRestoreRecord == nil else { return }
        if pageModel == nil { updateCurrentPageModelFromTopVisibleScrollAnchor() }
        guard let model = pageModel ?? currentPageModel,
              let progress = progressBridge?.readingProgress(from: model) else {
            return
        }
        saveGeneration += 1
        saveTask?.cancel()
        persistProgress(progress, backgroundSave: protectingBackgroundSave ? ReaderBackgroundSaveTask() : nil)
    }

    private func beginOpenOperation(showsLoading: Bool = false) {
        openGeneration += 1
        completedAutoReadPage = nil
        showLoading(showsLoading)
    }

    private func showLoading(_ visible: Bool) {
        if visible {
            loadingIndicator.startAnimating()
        } else {
            loadingIndicator.stopAnimating()
        }
    }

    private func showError(_ error: Error, titleKey: String = "reader.error.title") {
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

    private func updateSystemAppearance() {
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

    private func refreshHomeIndicatorDeferralPreferences() {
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

    private func refreshHomeIndicatorDeferralPreferencesOnNextRunLoop() {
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

    private func chapterTitle(at index: Int) -> String {
        guard chapters.indices.contains(index) else {
            return ""
        }
        return chapters[index].title
    }

    private func updateMenuState(refreshBookmarks: Bool = false) {
        let pageModel = currentPageModel
        menuView.configure(bookTitle: book.title)
        if let pageModel {
            let chapterProgress = progressBridge?.chapterProgress(from: pageModel) ?? pageModel.chapterProgress
            menuView.updateProgress(
                chapterTitle: chapterTitle(at: pageModel.chapterIndex),
                chapterProgress: chapterProgress,
                globalProgress: globalProgress(
                    chapterIndex: pageModel.chapterIndex,
                    chapterProgress: chapterProgress
                ),
                pageIndex: pageModel.pageIndex,
                pageCount: pageModel.pageCount
            )
            menuView.updateChapterNavigation(
                canGoPrevious: chapters.indices.contains(pageModel.chapterIndex - 1),
                canGoNext: chapters.indices.contains(pageModel.chapterIndex + 1)
            )
        } else {
            menuView.updateProgress(
                chapterTitle: "",
                chapterProgress: 0,
                globalProgress: 0,
                pageIndex: 0,
                pageCount: 1
            )
            menuView.updateChapterNavigation(canGoPrevious: false, canGoNext: false)
        }
        menuView.updateAutoRead(isReading: autoReadController.isReading)
        menuView.updateDarkMode(isDark: readerSettings.theme == .dark)
        updateFavoriteState()
        if refreshBookmarks || menuView.isMenuVisible { updateBookmarkState() }
    }

    private func selectedChapterIndex() -> Int {
        guard let currentPageModel,
              chapters.indices.contains(currentPageModel.chapterIndex) else {
            return 0
        }
        return currentPageModel.chapterIndex
    }

    private func currentReadingProgress() -> ReadingProgress? {
        guard let model = (activeContainer as? ReaderScrollContainer)?.topVisiblePageModel() ?? currentPageModel else {
            return nil
        }
        return progressBridge?.readingProgress(from: model)
    }

    private func globalProgress(
        chapterIndex: Int,
        chapterProgress: Double
    ) -> Double {
        guard chapters.indices.contains(chapterIndex) else {
            return 0
        }
        let chapter = chapters[chapterIndex]
        let chapterOffset = chapterOffset(
            chapterIndex: chapterIndex,
            chapterProgress: chapterProgress
        )
        let total = max(chapters.last?.endOffset ?? chapter.endOffset, 1)
        let absoluteOffset = chapter.startOffset + chapterOffset
        return min(max(Double(absoluteOffset) / Double(total), 0), 1)
    }

    private func chapterOffset(
        chapterIndex: Int,
        chapterProgress: Double
    ) -> Int {
        guard chapters.indices.contains(chapterIndex) else {
            return 0
        }
        let chapter = chapters[chapterIndex]
        guard chapter.byteLength > 0 else {
            return 0
        }
        let clamped = ReaderPageModel.clampedProgress(chapterProgress)
        return min(
            max(Int((Double(chapter.byteLength) * clamped).rounded(.down)), 0),
            max(chapter.byteLength - 1, 0)
        )
    }

    private func updateMenuProgressPreview(chapterProgress: Double) {
        guard let currentPageModel else {
            return
        }
        let clamped = ReaderPageModel.clampedProgress(chapterProgress)
        let lastPageIndex = max(currentPageModel.pageCount - 1, 0)
        let estimatedPageIndex = lastPageIndex > 0
            ? min(max(Int((Double(lastPageIndex) * clamped).rounded()), 0), lastPageIndex)
            : 0
        menuView.updateProgressPreview(
            chapterProgress: clamped,
            globalProgress: globalProgress(
                chapterIndex: currentPageModel.chapterIndex,
                chapterProgress: clamped
            ),
            pageIndex: estimatedPageIndex
        )
    }

    private func updateFavoriteState() {
        menuView.updateFavorite(isFavorite: book.isFavorite)
    }

    private func updateBookmarkState() {
        guard !bookmarks.isEmpty else {
            currentBookmark = nil
            menuView.updateBookmark(isBookmarked: false)
            return
        }
        let scroll = activeContainer as? ReaderScrollContainer
        let model = scroll?.topVisiblePageModel() ?? currentPageModel
        guard let model, let progress = progressBridge?.readingProgress(from: model) else {
            currentBookmark = nil
            menuView.updateBookmark(isBookmarked: false)
            return
        }

        let lineRange = scroll?.topVisibleOriginalByteRange(for: model)
        currentBookmark = bookmarks.filter { bookmark in
            guard bookmark.chapterID == progress.chapterID else { return false }
            if activeTurnPageType == .verticalContinuous {
                return lineRange?.contains(bookmark.offset) ?? (bookmark.offset == Int(progress.chapterOffset))
            }
            guard let result = paginationCache[model.chapterIndex] else { return false }
            return result.containsBookmark(offset: bookmark.offset, onPage: model.pageIndex)
        }.min { abs($0.offset - Int(progress.chapterOffset)) < abs($1.offset - Int(progress.chapterOffset)) }
        menuView.updateBookmark(isBookmarked: currentBookmark != nil)
    }

    private func bookmarkPreview() -> String {
        guard let model = (activeContainer as? ReaderScrollContainer)?.topVisiblePageModel() ?? currentPageModel,
              let result = paginationCache[model.chapterIndex],
              result.pages.indices.contains(model.pageIndex) else {
            return NSLocalizedString("reader.bookmark.preview.empty", comment: "")
        }
        let preview = result.bookmarkPreview(pageIndex: model.pageIndex, originalByteOffset: model.originalByteOffset)
        return preview.isEmpty
            ? NSLocalizedString("reader.bookmark.preview.empty", comment: "")
            : preview
    }

    private func showContents() {
        guard chapters.isEmpty == false else {
            return
        }
        let listViewController = ReaderContentsViewController(
            bookID: book.id,
            repository: repository,
            chapters: chapters,
            selectedChapterIndex: selectedChapterIndex(),
            initialBookmarks: bookmarks,
            onBookmarksChanged: { [weak self] bookmarks in
                self?.bookmarks = bookmarks
                self?.updateBookmarkState()
            }
        ) { [weak self] target in
            guard let self else {
                return
            }
            self.jumpToAndReturnToReader(target)
        }
        pushReaderPage(listViewController)
    }

    private func showContentSearch(initialKeyword: String?) {
        guard chapters.isEmpty == false else {
            return
        }
        let searchViewController = ReaderContentSearchViewController(
            book: book,
            fileStore: fileStore,
            chapters: chapters,
            filterRules: filterRules,
            initialKeyword: initialKeyword
        ) { [weak self] target in
            guard let self else {
                return
            }
            self.jumpToAndReturnToReader(target)
        }
        pushReaderPage(searchViewController)
    }

    private func showBookDetail() {
        guard chapters.isEmpty == false else {
            return
        }
        let detailViewController = ReaderBookDetailViewController(
            book: book,
            repository: repository,
            chapters: chapters,
            selectedChapterIndex: selectedChapterIndex(),
            initialBookmarks: bookmarks,
            onBookUpdated: { [weak self] updatedBook in
                guard let self else {
                    return
                }
                self.book = updatedBook
                self.menuView.configure(bookTitle: updatedBook.title)
            },
            onBookmarksChanged: { [weak self] bookmarks in
                self?.bookmarks = bookmarks
                self?.updateBookmarkState()
            },
            onSelectCatalogTarget: { [weak self] target in
                guard let self else {
                    return
                }
                self.jumpToAndReturnToReader(target)
            }
        )
        pushReaderPage(detailViewController)
    }

    private func showFilterRules(initialSource: String?) {
        let filterViewController = ReaderFilterRulesViewController(
            bookID: book.id,
            repository: repository,
            rules: filterRules,
            initialSource: initialSource
        ) { [weak self] rules in
            guard let self else {
                return
            }
            self.filterRules = rules
            let record = self.recordForCurrentPage()
            self.paginationCache.removeAll()
            self.loadedScrollChapterIndexes.removeAll()
            self.chapterPreloader.cancelAll()
            if let record {
                self.open(record: record, animated: false)
            }
        }
        pushReaderPage(filterViewController)
    }

    private func showPageTouchAreas() {
        let viewController = ReaderPageTouchAreasViewController(settings: readerSettings,
            onStatusBarHiddenChange: { [weak self] hidden in
                guard let self else { return }
                // 阅读页离场的外观更新不能覆盖全屏九宫格的隐藏请求。
                isTouchAreasVisible = hidden
                onStatusBarHiddenChange(hidden || systemAppearanceController.prefersStatusBarHidden)
                setNeedsStatusBarAppearanceUpdate()
                navigationController?.setNeedsStatusBarAppearanceUpdate()
            }, onSave: { [weak self] settings in
                self?.applyReaderSettings(settings)
            })
        pushReaderPage(viewController)
    }

    private func jumpToAndReturnToReader(_ target: ReaderContentTarget) {
        stopAutoReading(animated: false)
        setMenuVisible(false, animated: false)
        guard let record = recordBridge?.record(from: target) else {
            return
        }
        open(
            record: record,
            animated: false,
            showsLoading: false,
            closesMenuOnSuccess: true
        ) { [weak self] in
            self?.closeAuxiliaryReaderPage(animated: true) {}
        }
    }

    private func restoreReaderInteractivePopGesture() {
        guard let navigationController,
              let gesture = navigationController.interactivePopGestureRecognizer
        else {
            return
        }

        configuredInteractivePopGesture = gesture
        if gesture.delegate !== self { systemInteractivePopDelegate = gesture.delegate }
        gesture.delegate = self
        gesture.isEnabled = true
    }

    private func restoreSystemInteractivePopGesture() {
        guard let gesture = configuredInteractivePopGesture, gesture.delegate === self else { return }
        // 阅读页隐藏导航栏时需要自行处理触区冲突；独立页面交还系统原来的手势代理。
        gesture.delegate = systemInteractivePopDelegate
        gesture.isEnabled = true
    }

    private func bindReaderGesturesToInteractivePopIfNeeded() {
        guard let gesture = navigationController?.interactivePopGestureRecognizer else {
            return
        }

        if let pageContainer = activeContainer as? ReaderPageContainer {
            pageContainer.prioritizeReturnGesture(gesture)
        } else if let scrollContainer = activeContainer as? ReaderScrollContainer {
            scrollContainer.prioritizeReturnGesture(gesture)
        }
    }

    private func isReturningFromAuxiliaryPageDuringTransition() -> Bool {
        guard let transitionCoordinator,
              let readerStackController = navigationStackControllerForReader(),
              let source = transitionCoordinator.viewController(forKey: .from),
              let destination = transitionCoordinator.viewController(forKey: .to)
        else {
            return false
        }

        // 交互式返回开始时 topViewController 可能已是目标，必须依据转场双方判断。
        return destination === readerStackController && source !== readerStackController
    }

    private func scheduleNavigationBarHidingAfterAuxiliaryReturn() {
        guard let transitionCoordinator else {
            return
        }

        transitionCoordinator.animate(alongsideTransition: nil) { [weak self] context in
            let shouldHideNavigationBar = !context.isCancelled
                || context.viewController(forKey: .from) is ReaderPageTouchAreasViewController
            Task { @MainActor in
                guard let self else {
                    return
                }

                self.navigationController?.setNavigationBarHidden(
                    shouldHideNavigationBar,
                    animated: false
                )
            }
        }
    }

    private func pushReaderPage(_ viewController: UIViewController) {
        guard navigationController?.transitionCoordinator == nil else { return }
        clearTextSelection()
        closesMenuAfterAuxiliaryReturn = true
        stopAutoReading(animated: false)
        saveProgressImmediately()
        restoreSystemInteractivePopGesture()
        bindReaderGesturesToInteractivePopIfNeeded()

        guard let navigationController else {
            let presentedNavigationController = UINavigationController(rootViewController: viewController)
            presentedNavigationController.setNavigationBarHidden(viewController is ReaderPageTouchAreasViewController, animated: false)
            present(presentedNavigationController, animated: true)
            return
        }

        // 不在 push 之前切换导航栏；由目的页进入生命周期后与页面一同呈现，阅读页继续延伸在栏下。
        if let stackController = navigationStackControllerForReader() {
            stackController.edgesForExtendedLayout = .all
            stackController.extendedLayoutIncludesOpaqueBars = true
        }
        navigationController.pushViewController(viewController, animated: true)
    }

    private func closeAuxiliaryReaderPage(
        animated: Bool,
        completion: @escaping () -> Void
    ) {
        if let presentedViewController {
            presentedViewController.dismiss(animated: animated, completion: completion)
            return
        }

        if let navigationController,
           let readerStackController = navigationStackControllerForReader(),
           navigationController.topViewController !== readerStackController {
            navigationController.popToViewController(readerStackController, animated: animated)
            if animated,
               let coordinator = navigationController.transitionCoordinator {
                coordinator.animate(alongsideTransition: nil) { _ in
                    completion()
                }
            } else {
                completion()
            }
            return
        }

        if let presentedViewController = navigationController?.presentedViewController {
            presentedViewController.dismiss(animated: animated, completion: completion)
        } else {
            completion()
        }
    }

    private func rememberReaderNavigation() {
        guard let navigation = navigationController else { return }
        var ancestor: UIViewController? = self
        while let current = ancestor {
            // 入场尚未写入、出场已经移出导航数组时，父子关系仍可标识真正的栈节点。
            if current.parent === navigation || navigation.viewControllers.contains(where: { $0 === current }) {
                lastReaderNavigation = navigation
                lastReaderStackController = current
                return
            }
            ancestor = current.parent
        }
    }

    private func navigationStackControllerForReader() -> UIViewController? {
        guard let navigationController else {
            return nil
        }

        var controller: UIViewController? = self
        while let current = controller {
            if navigationController.viewControllers.contains(where: { $0 === current }) {
                return current
            }
            controller = current.parent
        }

        return nil
    }

    private func toggleBookmark() {
        updateCurrentPageModelFromTopVisibleScrollAnchor()
        updateBookmarkState()
        guard let progress = currentReadingProgress(),
              let currentPageModel,
              chapters.indices.contains(currentPageModel.chapterIndex) else {
            return
        }

        if let currentBookmark {
            removeBookmark(currentBookmark)
        } else {
            createBookmark(progress: progress, chapter: chapters[currentPageModel.chapterIndex])
        }
    }

    private func toggleFavorite() {
        favoriteTask?.cancel()

        let previousBook = book
        let shouldFavorite = !book.isFavorite
        if shouldFavorite {
            book.favoriteAt = Date()
        } else {
            book.favoriteAt = nil
        }
        menuView.setFavoriteButtonEnabled(false)
        updateFavoriteState()

        let repository = repository
        let bookID = book.id
        favoriteTask = Task { [weak self] in
            do {
                let updatedBook = try await repository.setBookFavorite(
                    id: bookID,
                    isFavorite: shouldFavorite
                )
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.book = updatedBook
                    self.menuView.setFavoriteButtonEnabled(true)
                    self.updateFavoriteState()
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.menuView.setFavoriteButtonEnabled(true)
                    self?.updateFavoriteState()
                }
            } catch {
                readerV2Logger.error("ReaderV2 favorite update failed: \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.book = previousBook
                    self.menuView.setFavoriteButtonEnabled(true)
                    self.updateFavoriteState()
                    self.showError(error)
                }
            }
        }
    }

    private func removeBookmark(_ bookmark: Bookmark) {
        let removedBookmarkIndex = bookmarks.firstIndex { $0.id == bookmark.id } ?? 0
        bookmarkTask?.cancel()
        currentBookmark = nil
        bookmarks.removeAll { $0.id == bookmark.id }
        menuView.setBookmarkButtonEnabled(false)
        updateBookmarkState()

        let repository = repository
        bookmarkTask = Task { [weak self] in
            do {
                try await repository.deleteBookmark(id: bookmark.id)
                await MainActor.run {
                    self?.menuView.setBookmarkButtonEnabled(true)
                    self?.updateBookmarkState()
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.menuView.setBookmarkButtonEnabled(true)
                    self?.updateBookmarkState()
                }
            } catch {
                readerV2Logger.error("ReaderV2 delete bookmark failed: \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.bookmarks.removeAll { $0.id == bookmark.id }
                    self.bookmarks.insert(
                        bookmark,
                        at: min(removedBookmarkIndex, self.bookmarks.count)
                    )
                    self.menuView.setBookmarkButtonEnabled(true)
                    self.updateBookmarkState()
                    self.showError(error)
                }
            }
        }
    }

    private func createBookmark(
        progress: ReadingProgress,
        chapter: Chapter
    ) {
        bookmarkTask?.cancel()
        menuView.setBookmarkButtonEnabled(false)

        let repository = repository
        let bookID = book.id
        let offset = Int(progress.chapterOffset)
        let preview = bookmarkPreview()
        bookmarkTask = Task { [weak self] in
            do {
                let bookmark = try await repository.createBookmark(
                    bookID: bookID,
                    chapterID: chapter.id,
                    offset: offset,
                    preview: preview
                )
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.menuView.setBookmarkButtonEnabled(true)
                    self.bookmarks.removeAll { $0.id == bookmark.id }
                    self.bookmarks.insert(bookmark, at: 0)
                    self.updateBookmarkState()
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.menuView.setBookmarkButtonEnabled(true)
                }
            } catch {
                readerV2Logger.error("ReaderV2 create bookmark failed: \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.menuView.setBookmarkButtonEnabled(true)
                    self.updateBookmarkState()
                    self.showError(error)
                }
            }
        }
    }

    private func setMenuVisible(
        _ visible: Bool,
        animated: Bool
    ) {
        // 辅助页中的刷新或选择章节不能提前收回底层菜单，统一等返回落地后处理。
        guard visible || !closesMenuAfterAuxiliaryReturn else { return }
        if visible {
            clearTextSelection()
            updateCurrentPageModelFromTopVisibleScrollAnchor()
            updateMenuState(refreshBookmarks: true)
        }
        menuView.setMenuVisible(visible, animated: animated)
        if !visible {
            setSettingsPanelVisible(false, animated: animated)
        }
        updateSystemAppearance()
    }

    private func setSettingsPanelVisible(
        _ visible: Bool,
        animated: Bool
    ) {
        if visible {
            clearTextSelection()
            updateCurrentPageModelFromTopVisibleScrollAnchor()
            updateMenuState(refreshBookmarks: true)
            menuView.setMenuVisible(true, animated: animated)
            setAutoReadPanelVisible(false, animated: animated)
        }
        settingsPanelView.setPanelVisible(visible, animated: animated)
        updateSystemAppearance()
    }

    private func showSettingsPanelFromReaderMenu() {
        clearTextSelection()
        menuView.setBarsVisible(
            top: false,
            bottom: false,
            floatingActions: false,
            animated: true
        )
        setAutoReadPanelVisible(false, animated: true)
        settingsPanelView.setPanelVisible(true, animated: true)
        updateSystemAppearance()
    }

    private func setAutoReadPanelVisible(
        _ visible: Bool,
        animated: Bool
    ) {
        if visible {
            clearTextSelection()
            menuView.setMenuVisible(false, animated: animated)
            settingsPanelView.setPanelVisible(false, animated: animated)
        }
        autoReadPanelView.setPanelVisible(visible, animated: animated)
        updateSystemAppearance()
    }

    private func closeReaderMenuOverlays(animated: Bool) {
        guard menuView.isMenuVisible || settingsPanelView.isPanelVisible else {
            return
        }
        setMenuVisible(false, animated: animated)
    }

    private func autoReadButtonTapped() {
        if autoReadController.isReading {
            setAutoReadPanelVisible(!autoReadPanelView.isPanelVisible, animated: true)
            return
        }
        requestStartAutoReading()
    }

    func requestStartAutoReading() {
        guard isViewVisible, isApplicationActive, !isPreparingAutoRead,
              !isRestoringAutoReadMode, !autoReadController.isReading else { return }
        if let pendingModeRestoreRecord {
            restoreEntryPageMode(record: pendingModeRestoreRecord)
            return
        }
        clearTextSelection()
        closeReaderMenuOverlays(animated: true)
        guard currentPageModel?.isNormal == true, let record = recordForCurrentPage() else {
            showError(ReaderV2Error.pageUnavailable)
            return
        }
        if let scroll = activeContainer as? ReaderScrollContainer, scroll.isAtContentEnd,
           scroll.sections.last?.chapterIndex == chapters.count - 1 { return }
        scrollChapterFailures.removeAll()
        autoReadEntryPageMode = readerSettings.normalized.pageMode
        if activeTurnPageType == .verticalContinuous { prepareCurrentVerticalContainerAndStartAutoRead() }
        else { prepareVerticalContainerAndStartAutoRead(record: record) }
    }

    private func prepareVerticalContainerAndStartAutoRead(record: ReaderRecord) {
        isPreparingAutoRead = true
        beginOpenOperation()
        let generation = openGeneration
        openTask?.cancel()
        chapterPreloader.cancelAll()
        openTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.openGeneration == generation, self.isPreparingAutoRead { self.cancelPendingAutoRead() }
                self.presentSettingsSaveErrorIfNeeded()
            }
            do {
                guard let pageSize = self.currentPaginationSize(for: .verticalContinuous) else { throw ReaderV2Error.layoutUnavailable }
                let chapterIndex = record.chapterIndex
                let result = try await self.makeDivisionResult(forChapterAt: chapterIndex, pageSize: pageSize, returnsHeights: true)
                let model = self.pageModel(from: record, chapterIndex: chapterIndex, result: result)
                let insets = ReaderScrollContainer.readingInsets(in: self.view.bounds.size, layout: self.layout,
                    visibility: self.readerSettings.widgetVisibility)
                if chapterIndex == self.chapters.count - 1, model.pageIndex == result.pageCount - 1,
                   result.pageHeights.indices.contains(model.pageIndex),
                   result.pageHeights[model.pageIndex] <= self.view.bounds.height - insets.top - insets.bottom + 0.5 {
                    return
                }
                var results = [chapterIndex: result]
                let next = chapterIndex + 1
                if self.chapters.indices.contains(next) {
                    do { results[next] = try await self.makeDivisionResult(forChapterAt: next, pageSize: pageSize, returnsHeights: true) }
                    catch is CancellationError { throw CancellationError() }
                    catch {
                        guard self.openGeneration == generation else { return }
                        self.scrollChapterFailures[next] = error
                    }
                }
                try Task.checkCancellation()
                guard self.canFinishAutoReadPreparation(generation: generation) else { return }
                try self.installPreparedContainer(record: record, results: results, turnPageType: .verticalContinuous)
                self.startAutoReadingIfPossible()
            } catch is CancellationError {
            } catch {
                guard self.openGeneration == generation else { return }
                self.showError(error)
            }
        }
    }

    private func prepareCurrentVerticalContainerAndStartAutoRead() {
        isPreparingAutoRead = true
        beginOpenOperation()
        let generation = openGeneration
        openTask?.cancel()
        openTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.openGeneration == generation, self.isPreparingAutoRead { self.cancelPendingAutoRead() }
                self.presentSettingsSaveErrorIfNeeded()
            }
            guard let scroll = self.activeContainer as? ReaderScrollContainer,
                  let model = scroll.topVisiblePageModel() ?? self.currentPageModel,
                  let size = self.currentPaginationSize(for: .verticalContinuous) else { return }
            self.ensureScrollChapterLoaded(model.chapterIndex)
            let next = model.chapterIndex + 1
            if self.chapters.indices.contains(next), !self.loadedScrollChapterIndexes.contains(next) {
                self.chapterPreloader.cancel(next)
                do {
                    if self.paginationCache[next] == nil {
                        let result = try await self.makeDivisionResult(forChapterAt: next, pageSize: size, returnsHeights: true)
                        guard self.canFinishAutoReadPreparation(generation: generation) else { return }
                        self.paginationCache[next] = result
                    }
                    if self.insertLoadedScrollChapter(next, atBeginning: false), let section = self.scrollSection(forChapterAt: next) {
                        scroll.appendSections([section])
                    }
                } catch is CancellationError { return }
                catch {
                    guard self.openGeneration == generation else { return }
                    self.scrollChapterFailures[next] = error
                }
            }
            guard self.canFinishAutoReadPreparation(generation: generation) else { return }
            self.updateCurrentPageModelFromTopVisibleScrollAnchor()
            self.startAutoReadingIfPossible()
        }
    }

    /// 先验证并创建目标页，再一次性替换缓存与容器；切换后没有异步空白期或可失败的分页步骤。
    private func installPreparedContainer(
        record: ReaderRecord, results: [Int: ReaderDivisionResult], turnPageType: ReaderTurnPageType
    ) throws {
        guard let result = results[record.chapterIndex], !result.pages.isEmpty else { throw ReaderV2Error.pageUnavailable }
        let model = pageModel(from: record, chapterIndex: record.chapterIndex, result: result)
        guard result.pages.indices.contains(model.pageIndex) else { throw ReaderV2Error.pageUnavailable }
        let controller = makePageViewController(for: model, result: result)
        chapterPreloader.cancelAll()
        paginationCache = results
        loadedScrollChapterIndexes = turnPageType == .verticalContinuous ? results.keys.sorted() : []
        currentPageModel = nil
        configureContainer(for: turnPageType)
        lastPaginationSize = currentPaginationSize() ?? .zero
        displayPreparedPage(model, controller: controller, direction: .forward, animated: false,
            savesProgress: true, savesProgressImmediately: true)
    }

    private func startAutoReadingIfPossible() {
        guard isViewVisible, isApplicationActive, !Task.isCancelled,
              let scroll = activeContainer as? ReaderScrollContainer else { return }
        clearTextSelection()
        closeReaderMenuOverlays(animated: false)
        // 已在滚动阅读时保留 cell 和 CoreText 布局，只给真正空表补齐数据。
        if scroll.tableView.numberOfSections == 0 {
            scroll.reload(sections: scrollSections(), layout: layout, theme: theme, widgetVisibility: readerSettings.widgetVisibility)
        }
        isPreparingAutoRead = false
        autoReadPanelView.setSpeed(readerSettings.normalized.autoReadSpeed)
        autoReadController.start(scrollView: scroll.tableView, speed: readerSettings.normalized.autoReadSpeed)
        primeNextScrollChapterForAutoRead()
        setAutoReadPanelVisible(false, animated: false)
        updateMenuState()
        updateSystemAppearance()
    }

    private func canFinishAutoReadPreparation(generation: Int) -> Bool {
        !Task.isCancelled && isPreparingAutoRead && openGeneration == generation && isViewVisible && isApplicationActive
    }

    private func cancelPendingAutoRead() {
        guard isPreparingAutoRead else { return }
        isPreparingAutoRead = false
        beginOpenOperation()
        openTask?.cancel()
        // 准备阶段只在所有可失败操作结束后才换容器，取消时仍显示原来的翻页模式。
        autoReadEntryPageMode = nil
    }

    private func primeNextScrollChapterForAutoRead() {
        guard activeTurnPageType == .verticalContinuous else {
            return
        }
        _ = loadNextScrollChapterIfNeeded()
    }

    private func stopAutoReading(
        animated: Bool,
        restoresEntryPageMode: Bool = true
    ) {
        if isRestoringAutoReadMode, restoresEntryPageMode { return }
        if isPreparingAutoRead {
            cancelPendingAutoRead()
            return
        }
        guard autoReadController.isReading
            || autoReadController.hasDisplayLink
            || autoReadPanelView.isPanelVisible
            || autoReadEntryPageMode != nil else {
            return
        }
        finishAutoReading(
            animated: animated,
            restoresEntryPageMode: restoresEntryPageMode
        )
    }

    private func finishAutoReading(animated: Bool, restoresEntryPageMode: Bool = true, finalPage: ReaderPageModel? = nil) {
        setAutoReadPanelVisible(false, animated: animated)
        let interruptedRecord = isReflowingAutoRead ? openingRecord : nil
        autoReadController.stop()
        waitingAutoReadChapterIndex = nil
        isReflowingAutoRead = false
        updateMenuState()
        updateSystemAppearance()
        if let finalPage {
            completedAutoReadPage = finalPage
            currentPageModel = finalPage
        }
        else if interruptedRecord == nil { updateCurrentPageModelFromTopVisibleScrollAnchor() }
        if interruptedRecord == nil { saveProgressImmediately(pageModel: finalPage) }
        let finalRecord = finalPage.map {
            ReaderRecord(chapterIndex: $0.chapterIndex, progress: $0.chapterProgress,
                chapterTitle: chapterTitle(at: $0.chapterIndex), originalByteOffset: $0.originalByteOffset)
        }
        if restoresEntryPageMode, let entry = autoReadEntryPageMode, entry != .scroll,
           let record = finalRecord ?? interruptedRecord ?? recordForCurrentPage() {
            restoreEntryPageMode(record: record)
        } else {
            if isRestoringAutoReadMode {
                beginOpenOperation()
                openTask?.cancel()
                openingRecord = nil
            }
            autoReadEntryPageMode = nil
            isRestoringAutoReadMode = false
            pendingModeRestoreRecord = nil
        }
    }

    private func restoreEntryPageMode(record: ReaderRecord, onSuccess: (() -> Void)? = nil) {
        isRestoringAutoReadMode = true
        pendingModeRestoreRecord = record
        beginOpenOperation()
        let generation = openGeneration
        openTask?.cancel()
        chapterPreloader.cancelAll()
        openingRecord = record
        openTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.openGeneration == generation {
                    self.openingRecord = nil
                    self.showLoading(false)
                    self.presentSettingsSaveErrorIfNeeded()
                }
            }
            do {
                let target = ReaderThemeManager.turnPageType(from: self.readerSettings)
                guard let size = self.currentPaginationSize(for: target) else { throw ReaderV2Error.layoutUnavailable }
                let result = try await self.makeDivisionResult(forChapterAt: record.chapterIndex, pageSize: size, returnsHeights: target == .verticalContinuous)
                try Task.checkCancellation()
                guard self.openGeneration == generation else { return }
                // 后台保留当前快照，返回阅读页时重新完成恢复。
                guard self.isViewVisible, self.isApplicationActive else { return }
                try self.installPreparedContainer(record: record, results: [record.chapterIndex: result], turnPageType: target)
                self.isRestoringAutoReadMode = false
                self.pendingModeRestoreRecord = nil
                self.autoReadEntryPageMode = nil
                onSuccess?()
            } catch is CancellationError {
            } catch {
                guard self.openGeneration == generation else { return }
                self.isRestoringAutoReadMode = false
                self.pendingModeRestoreRecord = nil
                self.autoReadEntryPageMode = nil
                if self.pendingSettingsSaveError == nil, self.isViewVisible, self.isApplicationActive {
                    self.showError(error)
                }
            }
        }
    }

    private func resumeAutoReadAfterPaginationIfPossible() {
        guard !isReflowingAutoRead, waitingAutoReadChapterIndex == nil, isViewVisible, isApplicationActive,
              let scroll = activeContainer as? ReaderScrollContainer else { return }
        autoReadController.resumeAfterPaginationIfNeeded(scrollView: scroll.tableView)
    }

    private func pauseAutoReadingForBackground() {
        guard autoReadController.isReading else {
            return
        }
        // 失去活动状态只暂停正文，保留面板，系统后台缩放和快照仍显示当前界面。
        autoReadController.pauseForBackground()
        updateMenuState()
        updateSystemAppearance()
    }

    private func resumeAutoReadingAfterPauseIfNeeded() {
        guard isViewVisible, isApplicationActive else { return }
        if isRestoringAutoReadMode || pendingModeRestoreRecord != nil,
           let record = pendingModeRestoreRecord ?? openingRecord ?? recordForCurrentPage() {
            restoreEntryPageMode(record: record)
            return
        }
        guard let scrollContainer = activeContainer as? ReaderScrollContainer else {
            return
        }
        if let waiting = waitingAutoReadChapterIndex, !chapterPreloader.isLoading(waiting) {
            // 任务若已取消或结束却未交付，解除旧等待，再按当前视口重新决定加载或停止。
            waitingAutoReadChapterIndex = nil
        }
        if autoReadController.isReading, autoReadController.isPausedForPagination, !isReflowingAutoRead,
           waitingAutoReadChapterIndex == nil {
            let table = scrollContainer.tableView
            let bottom = max(-table.adjustedContentInset.top,
                table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height)
            if table.contentOffset.y >= bottom - 0.5 {
                autoReadReachedLoadedContentEnd()
            } else {
                _ = loadNextScrollChapterIfNeeded()
            }
        }
        // 先处理丢失的等待任务与已记录的失败，不能先开钟再等下一帧发现错误。
        autoReadController.resumeAfterBackgroundIfNeeded(scrollView: scrollContainer.tableView)
        resumeAutoReadAfterPaginationIfPossible()
        updateMenuState()
        updateSystemAppearance()
    }

    private func autoReadSpeedChanged(_ speed: Double) {
        var settings = readerSettings
        settings.autoReadSpeed = speed
        readerSettings = settings.normalized
        autoReadController.updateSpeed(readerSettings.autoReadSpeed)
    }

    private func autoReadSpeedChangeFinished(_ speed: Double) {
        autoReadSpeedChanged(speed)
        settingsPanelView.setSettings(readerSettings)
        settingsModel?.change(readerSettings)
    }

    private func autoReadDidScroll() {
        guard !isReflowingAutoRead, let scrollContainer = activeContainer as? ReaderScrollContainer else {
            return
        }
        scrollContainer.maybeLoadMoreForAutoRead()
        scrollContainer.notifyVisiblePageFromAutoRead()
    }

    private func autoReadReachedLoadedContentEnd() {
        guard autoReadController.isReading, !isReflowingAutoRead, isViewVisible, isApplicationActive,
              let currentPageModel else { return }
        let next = (loadedScrollChapterIndexes.last ?? currentPageModel.chapterIndex) + 1
        guard chapters.indices.contains(next) else {
            let finalPage = (activeContainer as? ReaderScrollContainer)?.fullyVisibleLastPageModel()
            finishAutoReading(animated: true, finalPage: finalPage)
            return
        }
        if let error = scrollChapterFailures[next] {
            stopAutoReading(animated: true)
            showError(error)
            return
        }
        _ = loadNextScrollChapterIfNeeded()
        // 已追加的缓存章无需停钟；异步分页等待期间不再每帧撞底或重复保存。
        if chapterPreloader.isLoading(next) {
            waitingAutoReadChapterIndex = next
            autoReadController.pauseForPagination()
        }
    }

    @objc private func applicationWillResignActive() {
        isApplicationActive = false
        cancelPendingAutoRead()
        pauseAutoReadingForBackground()
    }

    @objc private func applicationDidEnterBackground() {
        isApplicationActive = false
        cancelPendingAutoRead()
        pauseAutoReadingForBackground()
        saveProgressImmediately(protectingBackgroundSave: true)
        updateSystemAppearance()
    }

    @objc private func applicationDidBecomeActive() {
        isApplicationActive = true
        guard isViewVisible else {
            return
        }
        resumeAutoReadingAfterPauseIfNeeded()
        presentSettingsSaveErrorIfNeeded()
        updateSystemAppearance()
        refreshHomeIndicatorDeferralPreferencesOnNextRunLoop()
    }

    @objc private func pageTapGestureRecognized(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else {
            return
        }
        guard !isPreparingAutoRead, !isRestoringAutoReadMode else { return }
        let location = recognizer.location(in: view)
        if textSelectionController?.hasSelection == true {
            clearTextSelection()
            return
        }
        if autoReadPanelView.isPanelVisible {
            if !autoReadPanelView.frame.contains(location) {
                setAutoReadPanelVisible(false, animated: true)
            }
            return
        }

        if autoReadController.isReading {
            if tapAction(at: location) == .menu {
                setAutoReadPanelVisible(true, animated: true)
            }
            return
        }

        if handleReaderOverlayTap(at: location) {
            return
        }

        handleReadingAreaTapAction(tapAction(at: location))
    }

    private func handleReaderOverlayTap(at location: CGPoint) -> Bool {
        if settingsPanelView.isPanelVisible {
            if !settingsPanelView.frame.contains(location) {
                closeReaderMenuOverlays(animated: true)
            }
            return true
        }

        guard menuView.isMenuVisible else {
            return false
        }

        let menuLocation = menuView.convert(location, from: view)
        let containsMoreMenuOrButton = menuView.containsMoreMenuOrButton(at: menuLocation)
        if menuView.isMoreMenuVisible {
            if !containsMoreMenuOrButton {
                menuView.setMoreMenuVisible(false, animated: true)
            }
            return true
        }

        if containsMoreMenuOrButton {
            return true
        }

        if menuView.containsInteractiveContent(at: menuLocation) {
            return true
        }

        closeReaderMenuOverlays(animated: true)
        return true
    }

    private func handleReadingAreaTapAction(_ action: ReaderSettings.TouchAreaAction) {
        switch action {
        case .previousPage:
            menuView.setMoreMenuVisible(false, animated: true)
            goToAdjacentPage(delta: -1, animated: false)
        case .menu:
            setMenuVisible(!menuView.isMenuVisible, animated: true)
        case .nextPage:
            menuView.setMoreMenuVisible(false, animated: true)
            goToAdjacentPage(delta: 1, animated: false)
        case .none:
            break
        }
    }

    private func tapAction(at location: CGPoint) -> ReaderSettings.TouchAreaAction {
        let width = max(view.bounds.width, 1)
        let height = max(view.bounds.height, 1)
        let column = min(max(Int(location.x / (width / 3)), 0), 2)
        let row = min(max(Int(location.y / (height / 3)), 0), 2)
        let index = row * 3 + column
        let map = readerSettings.normalized.touchAreaMap
        guard map.indices.contains(index) else {
            return ReaderSettings.default.touchAreaMap[index]
        }
        return map[index]
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if let interactivePopGesture = configuredInteractivePopGesture,
           gestureRecognizer === interactivePopGesture {
            guard let navigationController,
                  navigationController.viewControllers.count > 1,
                  navigationController.transitionCoordinator == nil,
                  textSelectionController?.hasSelection != true else {
                return false
            }

            if let readerStackController = navigationStackControllerForReader(),
               navigationController.topViewController !== readerStackController {
                return true
            }

            return readerSettings.normalized.edgeSwipeBackEnabled
        }

        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldReceive touch: UITouch
    ) -> Bool {
        if let interactivePopGesture = configuredInteractivePopGesture,
           gestureRecognizer === interactivePopGesture {
            return true
        }

        var touchedView = touch.view
        while let currentView = touchedView {
            if currentView is UIControl {
                return false
            }
            if textSelectionController?.hasSelection == true,
               currentView is ReaderTextSelectionOverlayView {
                return false
            }
            touchedView = currentView.superview
        }
        return true
    }

    private func goToChapter(delta: Int) {
        guard let currentPageModel else {
            return
        }
        let targetChapterIndex = currentPageModel.chapterIndex + delta
        guard chapters.indices.contains(targetChapterIndex) else {
            return
        }
        let record = ReaderRecord(
            chapterIndex: targetChapterIndex,
            progress: 0,
            chapterTitle: chapterTitle(at: targetChapterIndex)
        )
        menuView.setBarsVisible(
            top: false,
            bottom: true,
            floatingActions: false,
            animated: true
        )
        updateSystemAppearance()
        open(
            record: record,
            animated: false,
            showsLoading: false,
            closesMenuOnSuccess: false
        )
    }

    private func openProgressInCurrentChapter(_ progress: Double) {
        guard let currentPageModel else {
            return
        }
        stopAutoReading(animated: false)
        let record = ReaderRecord(
            chapterIndex: currentPageModel.chapterIndex,
            progress: ReaderPageModel.clampedProgress(progress),
            chapterTitle: chapterTitle(at: currentPageModel.chapterIndex),
            originalByteOffset: chapterOffset(
                chapterIndex: currentPageModel.chapterIndex,
                chapterProgress: progress
            )
        )
        open(record: record, animated: false)
    }

    private func toggleDarkMode() {
        var settings = readerSettings
        settings.theme = settings.theme == .dark ? lastLightTheme : .dark
        applyReaderSettings(settings)
    }

    private func goToAdjacentPage(
        delta: Int,
        animated: Bool
    ) {
        cancelPendingAutoRead()
        guard isViewVisible, !isReflowingAutoRead, !isRestoringAutoReadMode else { return }
        if let scroll = activeContainer as? ReaderScrollContainer {
            scroll.scrollByPage(delta: delta, animated: animated)
            return
        }
        beginOpenOperation()
        let generation = openGeneration
        let direction: ReaderPageTurnDirection = delta > 0 ? .forward : .reverse
        openTask?.cancel()
        openTask = Task { [weak self] in
            guard let self else { return }
            do {
                let target = try await self.loadAdjacentPageModel(delta: delta)
                try Task.checkCancellation()
                guard self.openGeneration == generation, self.isViewVisible, let target else { return }
                try self.display(
                    pageModel: target,
                    direction: direction,
                    animated: animated,
                    savesProgress: true,
                    savesProgressImmediately: false
                )
                self.closeReaderMenuOverlays(animated: true)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, self.openGeneration == generation, self.isViewVisible else { return }
                self.showError(error)
            }
        }
    }

    private func closeReader() {
        clearTextSelection()
        stopAutoReading(animated: false, restoresEntryPageMode: false)
        saveProgressImmediately()
        onClose()
    }

    private func pageTurnCompleted(to pageModel: ReaderPageModel) {
        clearTextSelection()
        if !autoReadController.isReading {
            closeReaderMenuOverlays(animated: true)
        }
        currentPageModel = pageModel
        if activeTurnPageType == .verticalContinuous { schedulePaginationPrune() }
        else { prunePaginationCache() }
        if menuView.isMenuVisible { updateMenuState() }
        guard pageModel.isNormal else {
            return
        }
        if activeTurnPageType == .verticalContinuous {
            ensureScrollChapterLoaded(pageModel.chapterIndex)
            loadNextScrollChapterIfNeeded()
        } else {
            preloadAround(chapterIndex: pageModel.chapterIndex)
        }
        // 自动阅读由时钟保存精确正文锚点，页码通知不再重复排队写入页首进度。
        if !autoReadController.isReading {
            saveProgress(for: pageModel, immediately: false)
        }
    }
}

@MainActor
private final class ReaderBackgroundSaveTask {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "SaveReadingProgress") { [weak self] in
            Task { @MainActor in
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else {
            return
        }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
