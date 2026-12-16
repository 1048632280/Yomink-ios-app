import OSLog
import UIKit

extension ReaderV2ViewController {

    func autoReadButtonTapped() {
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

    func cancelPendingAutoRead() {
        guard isPreparingAutoRead else { return }
        isPreparingAutoRead = false
        beginOpenOperation()
        openTask?.cancel()
        // 准备阶段只在所有可失败操作结束后才换容器，取消时仍显示原来的翻页模式。
        autoReadEntryPageMode = nil
    }

    func primeNextScrollChapterForAutoRead() {
        guard activeTurnPageType == .verticalContinuous else {
            return
        }
        _ = loadNextScrollChapterIfNeeded()
    }

    func stopAutoReading(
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

    func restoreEntryPageMode(record: ReaderRecord, onSuccess: (() -> Void)? = nil) {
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

    func resumeAutoReadAfterPaginationIfPossible() {
        guard !isReflowingAutoRead, waitingAutoReadChapterIndex == nil, isViewVisible, isApplicationActive,
              let scroll = activeContainer as? ReaderScrollContainer else { return }
        autoReadController.resumeAfterPaginationIfNeeded(scrollView: scroll.tableView)
    }

    func pauseAutoReadingForBackground() {
        guard autoReadController.isReading else {
            return
        }
        // 失去活动状态只暂停正文，保留面板，系统后台缩放和快照仍显示当前界面。
        autoReadController.pauseForBackground()
        updateMenuState()
        updateSystemAppearance()
    }

    func resumeAutoReadingAfterPauseIfNeeded() {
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

    func autoReadSpeedChanged(_ speed: Double) {
        var settings = readerSettings
        settings.autoReadSpeed = speed
        readerSettings = settings.normalized
        autoReadController.updateSpeed(readerSettings.autoReadSpeed)
    }

    func autoReadSpeedChangeFinished(_ speed: Double) {
        autoReadSpeedChanged(speed)
        settingsPanelView.setSettings(readerSettings)
        settingsModel?.change(readerSettings)
    }

    func autoReadDidScroll() {
        guard !isReflowingAutoRead, let scrollContainer = activeContainer as? ReaderScrollContainer else {
            return
        }
        scrollContainer.maybeLoadMoreForAutoRead()
        scrollContainer.notifyVisiblePageFromAutoRead()
    }

    func autoReadReachedLoadedContentEnd() {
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

    @objc func applicationWillResignActive() {
        isApplicationActive = false
        cancelPendingAutoRead()
        pauseAutoReadingForBackground()
    }

    @objc func applicationDidEnterBackground() {
        isApplicationActive = false
        cancelPendingAutoRead()
        pauseAutoReadingForBackground()
        saveProgressImmediately(protectingBackgroundSave: true)
        updateSystemAppearance()
    }

    @objc func applicationDidBecomeActive() {
        isApplicationActive = true
        guard isViewVisible else {
            return
        }
        resumeAutoReadingAfterPauseIfNeeded()
        presentSettingsSaveErrorIfNeeded()
        updateSystemAppearance()
        refreshHomeIndicatorDeferralPreferencesOnNextRunLoop()
    }
}
