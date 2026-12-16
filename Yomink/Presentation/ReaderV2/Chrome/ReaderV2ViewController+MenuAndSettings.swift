import OSLog
import UIKit

extension ReaderV2ViewController {

    func configureMenu() {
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

    func configureSettingsPanel() {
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

    func configureAutoReadPanel() {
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

    func refreshSettingsProjection() {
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

    func applyReaderSettings(_ nextSettings: ReaderSettings, persists: Bool = true) {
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

    func presentSettingsSaveErrorIfNeeded() {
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

    func recordForCurrentPage() -> ReaderRecord? {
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

    func updateCurrentPageModelFromTopVisibleScrollAnchor() {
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

    func updateMenuState(refreshBookmarks: Bool = false) {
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

    func selectedChapterIndex() -> Int {
        guard let currentPageModel,
              chapters.indices.contains(currentPageModel.chapterIndex) else {
            return 0
        }
        return currentPageModel.chapterIndex
    }

    func currentReadingProgress() -> ReadingProgress? {
        guard let model = (activeContainer as? ReaderScrollContainer)?.topVisiblePageModel() ?? currentPageModel else {
            return nil
        }
        return progressBridge?.readingProgress(from: model)
    }

    func globalProgress(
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

    func chapterOffset(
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

    func updateFavoriteState() {
        menuView.updateFavorite(isFavorite: book.isFavorite)
    }

    func updateBookmarkState() {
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

    func bookmarkPreview() -> String {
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

    func setMenuVisible(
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

    func setAutoReadPanelVisible(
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

    func closeReaderMenuOverlays(animated: Bool) {
        guard menuView.isMenuVisible || settingsPanelView.isPanelVisible else {
            return
        }
        setMenuVisible(false, animated: animated)
    }
}
