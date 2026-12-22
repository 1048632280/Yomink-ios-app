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
        menuView.pageIndexForProgress = { [weak self] progress in
            guard let self, let record = self.sliderRecord(for: progress) else { return nil }
            return self.pagination.cache[record.chapterIndex]?.pageIndex(for: record)
        }
        menuView.onProgressSliderFinished = { [weak self] progress in
            guard let self, let record = self.sliderRecord(for: progress) else { return }
            self.open(record: record)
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
        settingsPanelView.onClose = { [weak self] in self?.closeReaderMenuOverlays(animated: true) }
        settingsPanelView.onChange = { [weak self] settings in
            self?.applyReaderSettings(settings)
        }
        view.addSubview(settingsPanelView)
        NSLayoutConstraint.activate([
            settingsPanelView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            settingsPanelView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            settingsPanelView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            // 横屏与大字号下也保留点按收起区域。
            settingsPanelView.topAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.topAnchor, constant: 44)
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
        autoReadPanelView.setSpeed(readerSettings.autoReadSpeed)
        autoReadPanelView.applyMenuStyle()
    }

    func resolvedReaderLayout() -> ReaderLayout {
        // 全屏宿主忽略安全区时，仍需避开窗口的缺口和底部指示条。
        var insets = view.safeAreaInsets
        if let window = view.window {
            insets.top = max(insets.top, window.safeAreaInsets.top)
            insets.bottom = max(insets.bottom, window.safeAreaInsets.bottom)
            insets.left = max(insets.left, window.safeAreaInsets.left)
            insets.right = max(insets.right, window.safeAreaInsets.right)
        }
        return ReaderPageWidgetLayout.resolved(layout: ReaderThemeManager.layout(from: readerSettings),
            size: view.bounds.size, safeArea: insets, visibility: readerSettings.widgetVisibility)
    }

    func refreshSettingsProjection(previous: ReaderSettings? = nil) {
        layout = resolvedReaderLayout()
        if previous?.theme != readerSettings.theme {
            theme = ReaderThemeManager.theme(from: readerSettings)
            if readerSettings.theme != .dark { lastLightTheme = readerSettings.theme }
            view.backgroundColor = theme.backgroundColor
            overrideUserInterfaceStyle = theme.isDark ? .dark : .light
            activeContainer?.apply(theme: theme)
            menuView.applyMenuStyle()
            settingsPanelView.applyMenuStyle()
            autoReadPanelView.applyMenuStyle()
        }
        settingsPanelView.setSettings(readerSettings)
        autoReadPanelView.setSpeed(readerSettings.autoReadSpeed)
        autoReadController.updateSpeed(readerSettings.autoReadSpeed)
        updateSystemAppearance()
    }

    // 编辑器在提交时归一化，主题切换和失败回滚沿用已校验的快照。
    func applyReaderSettings(_ normalizedSettings: ReaderSettings, persists: Bool = true) {
        guard !sessionEnded else { return }
        let previousLayout = layout
        let previousSettings = readerSettings
        guard normalizedSettings != previousSettings else {
            if !autoReadController.isReading, !isPreparingAutoRead, !isRestoringAutoReadMode,
               activePageMode != normalizedSettings.pageMode,
               let record = recordForPageMode(normalizedSettings.pageMode) {
                restoreEntryPageMode(record: record)
            }
            return
        }

        let currentRecord = pendingModeRestoreRecord ?? recordForPageMode(normalizedSettings.pageMode)
        if isRestoringAutoReadMode {
            beginOpenOperation()
            autoReadTransition = .idle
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
        refreshSettingsProjection(previous: previousSettings)
        let changesPageBounds = previousLayout.contentRect(in: view.bounds) != layout.contentRect(in: view.bounds)
        let targetTurnPageType = autoReadController.isReading
            ? ReaderSettings.PageMode.scroll
            : normalizedSettings.pageMode
        if !autoReadController.isReading, activePageMode != targetTurnPageType, let currentRecord {
            if persists { settingsModel?.changeNormalized(normalizedSettings) }
            // 平移和卷页使用相同的分页结果，只更换展示容器。
            if !needsRepagination, !changesPageBounds, pagination.retainedLayout == nil,
               pagination.openingRecord == nil, activeContainer is ReaderPageContainer,
               targetTurnPageType != .scroll, let page = currentPageModel,
               pagination.cache[page.chapterIndex]?.pages.indices.contains(page.pageIndex) == true {
                beginOpenOperation()
                configureContainer(for: targetTurnPageType)
                do {
                    try display(pageModel: page, direction: .forward, savesProgressImmediately: true)
                } catch {
                    showError(error)
                }
                return
            }
            pagination.prepareReflow(layout: previousLayout, size: lastPaginationSize)
            restoreEntryPageMode(record: currentRecord)
            return
        }
        configureContainer(for: targetTurnPageType)
        updateSystemAppearance()
        updateMenuState()
        if persists { settingsModel?.changeNormalized(normalizedSettings) }

        if previousSettings.widgetVisibility != normalizedSettings.widgetVisibility {
            activeContainer?.updateWidgetVisibility(normalizedSettings.widgetVisibility)
            if let currentPageModel { updatePageStatus(currentPageModel) }
        }
        if needsRepagination || changesPageBounds {
            pagination.prepareReflow(layout: previousLayout, size: lastPaginationSize)
            lastPaginationSize = currentPaginationSize() ?? .zero
            reopenCurrentPageAfterSettingsChange(record: currentRecord)
        } else if layout != previousLayout, pagination.retainedLayout == nil {
            activeContainer?.updateWidgetLayout(layout)
        }
    }

    func presentSettingsSaveErrorIfNeeded() {
        guard pendingSettingsSaveError != nil, isViewVisible, isApplicationActive,
              viewIfLoaded?.window != nil, presentedViewController == nil,
              autoReadTransition == .idle,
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
        guard let record else { return }
        if currentPaginationSize() == nil {
            pendingInitialRecord = record
            return
        }
        open(record: record)
    }

    private var readingAnchor: ReaderPageModel? {
        let scroll = activeContainer as? ReaderScrollContainer
        return completedAutoReadPage ?? scroll?.pendingRestoration ?? scroll?.topVisiblePageModel() ?? currentPageModel
    }

    func recordForPageMode(_ mode: ReaderSettings.PageMode) -> ReaderRecord? {
        // 书签或搜索可能指向页中。转入滚动时从屏幕上实际显示的页首开始，保留替换文本内的偏移。
        guard mode == .scroll, activeContainer is ReaderPageContainer,
              let page = currentPageModel, let result = pagination.cache[page.chapterIndex],
              result.pages.indices.contains(page.pageIndex) else { return recordForCurrentPage() }
        return record(for: makePageModel(chapterIndex: page.chapterIndex, pageIndex: page.pageIndex, result: result))
    }

    func recordForCurrentPage() -> ReaderRecord? {
        guard let model = readingAnchor else {
            return pagination.openingRecord ?? pendingInitialRecord
        }
        return record(for: model)
    }

    private func record(for model: ReaderPageModel) -> ReaderRecord {
        ReaderRecord(
            chapterIndex: model.chapterIndex,
            originalByteOffset: model.originalByteOffset, replacementOffset: model.replacementOffset
        )
    }

    func updateCurrentPageModelFromTopVisibleScrollAnchor() {
        currentPageModel = readingAnchor
    }

    func updateMenuState(refreshBookmarks: Bool = false) {
        let pageModel = currentPageModel
        menuView.configure(bookTitle: book.title)
        if let pageModel {
            let chapterProgress = progressBridge?.chapterProgress(from: pageModel) ?? pageModel.chapterProgress
            menuView.updateProgress(chapterProgress: chapterProgress, pageIndex: pageModel.pageIndex)
            menuView.updateChapterNavigation(
                canGoPrevious: chapters.indices.contains(pageModel.chapterIndex - 1),
                canGoNext: chapters.indices.contains(pageModel.chapterIndex + 1)
            )
        } else {
            menuView.updateProgress(chapterProgress: 0, pageIndex: 0)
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

    // 预览和跳转都按原文字节定位，过滤替换后各页占用的原文长度可能差异很大。
    private func sliderRecord(for progress: Double) -> ReaderRecord? {
        guard let index = currentPageModel?.chapterIndex, chapters.indices.contains(index) else { return nil }
        let length = chapters[index].byteLength
        let fraction = ReaderPageModel.clampedProgress(progress)
        let offset = min(Int(Double(length) * fraction), max(length - 1, 0))
        return ReaderRecord(chapterIndex: index, originalByteOffset: offset)
    }

    func updateFavoriteState() {
        menuView.updateFavorite(isFavorite: book.isFavorite)
    }

    func updateBookmarkState() {
        menuView.setBookmarkButtonEnabled(bookmarkStore.canToggle && bookmarkTask == nil)
        guard !bookmarkStore.items.isEmpty,
              let model = (activeContainer as? ReaderScrollContainer)?.topVisiblePageModel() ?? currentPageModel,
              let progress = progressBridge?.readingProgress(from: model) else {
            currentBookmark = nil
            menuView.updateBookmark(isBookmarked: false)
            return
        }
        updateBookmarkState(model: model, progress: progress)
    }

    func updateBookmarkState(model: ReaderPageModel, progress: ReadingProgress) {
        let lineRange = (activeContainer as? ReaderScrollContainer)?.topVisibleDisplayRange(for: model)
        let candidates = bookmarkStore.byChapter[progress.chapterID] ?? []
        currentBookmark = candidates.lazy.filter { [self] bookmark in
            if activePageMode == .scroll {
                if bookmark.offset == Int(progress.chapterOffset), bookmark.replacementOffset == progress.replacementOffset {
                    return true
                }
                guard let lineRange, let map = pagination.cache[model.chapterIndex]?.positionMap else { return false }
                return lineRange.contains(map.visibleIndex(forOriginalByteOffset: bookmark.offset,
                                                            replacementOffset: bookmark.replacementOffset))
            }
            guard let result = pagination.cache[model.chapterIndex] else { return false }
            return result.containsBookmark(offset: bookmark.offset, replacementOffset: bookmark.replacementOffset, onPage: model.pageIndex)
        }.min { abs($0.offset - Int(progress.chapterOffset)) < abs($1.offset - Int(progress.chapterOffset)) }
        menuView.updateBookmark(isBookmarked: currentBookmark != nil)
    }

    func bookmarkPreview(for model: ReaderPageModel) -> String {
        guard let result = pagination.cache[model.chapterIndex],
              result.pages.indices.contains(model.pageIndex) else {
            return NSLocalizedString("reader.bookmark.preview.empty", comment: "")
        }
        let preview = result.bookmarkPreview(pageIndex: model.pageIndex, originalByteOffset: model.originalByteOffset,
                                             replacementOffset: model.replacementOffset)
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
        } else {
            chapterPageTask?.cancel()
        }
        menuView.setMenuVisible(visible, animated: animated)
        if !visible { settingsPanelView.setPanelVisible(false, animated: animated) }
        updateSystemAppearance()
    }

    private func showSettingsPanelFromReaderMenu() {
        chapterPageTask?.cancel()
        clearTextSelection()
        menuView.setBarsVisible(
            top: false,
            bottom: false,
            floatingActions: false,
            animated: true
        )
        autoReadPanelView.setPanelVisible(false, animated: true)
        settingsPanelView.showActivePageMode(activePageMode)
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
