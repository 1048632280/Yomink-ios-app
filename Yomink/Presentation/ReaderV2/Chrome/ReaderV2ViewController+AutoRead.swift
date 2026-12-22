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
        guard isViewVisible, isApplicationActive, !sessionEnded, !isPreparingAutoRead,
              pagination.openingRecord == nil, pendingInitialRecord == nil,
              (activeContainer as? ReaderPageContainer)?.isTransitioning != true,
              !isRestoringAutoReadMode, !autoReadController.isReading else { return }
        if pagination.retainedLayout != nil, let record = recordForCurrentPage() {
            open(record: record) { [weak self] in self?.requestStartAutoReading() }
            return
        }
        clearTextSelection()
        closeReaderMenuOverlays(animated: true)
        guard let page = currentPageModel else {
            showError(ReaderV2Error.pageUnavailable)
            return
        }
        if let scroll = activeContainer as? ReaderScrollContainer, scroll.isAtContentEnd,
           scroll.sections.last?.chapterIndex == chapters.count - 1 { return }
        pagination.failures.removeAll()
        autoReadEntryPageMode = readerSettings.pageMode
        if activePageMode == .scroll {
            // 已处于滚动模式时保留在途的邻章预读，直接启用时钟。
            updateCurrentPageModelFromTopVisibleScrollAnchor()
            startAutoReadingIfPossible()
        } else {
            // 主动从翻页模式启动时以当前排版页首为准，暂停恢复仍沿用精确行。
            prepareVerticalContainerAndStartAutoRead(page: page)
        }
    }

    private func prepareVerticalContainerAndStartAutoRead(page: ReaderPageModel) {
        autoReadTransition = .preparing
        let generation = beginOpenOperation()
        pagination.cancelAll()
        pagination.openTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.pagination.generation == generation, self.isPreparingAutoRead { self.cancelPendingAutoRead() }
                self.presentSettingsSaveErrorIfNeeded()
            }
            do {
                guard let pageSize = self.currentPaginationSize() else { throw ReaderV2Error.layoutUnavailable }
                let chapterIndex = page.chapterIndex
                let result = try await self.makeDivisionResult(forChapterAt: chapterIndex, pageSize: pageSize, returnsHeights: true)
                try Task.checkCancellation()
                guard self.canFinishAutoReadPreparation(generation: generation, from: page), !result.pages.isEmpty else { return }
                guard result.pages.indices.contains(page.pageIndex) else { throw ReaderV2Error.pageUnavailable }
                let model = self.makePageModel(chapterIndex: chapterIndex, pageIndex: page.pageIndex, result: result)
                let insets = ReaderScrollContainer.readingInsets(in: self.view.bounds.size, layout: self.layout,
                    visibility: self.readerSettings.widgetVisibility)
                if chapterIndex == self.chapters.count - 1, model.pageIndex == result.pageCount - 1,
                   result.pages[model.pageIndex].usedHeight <= self.view.bounds.height - insets.top - insets.bottom + 0.5 {
                    return
                }
                var results = [chapterIndex: result]
                let next = chapterIndex + 1
                // 只有当前页后面的内容不足一屏时，邻章才影响初始位置。
                var remaining: CGFloat = 0
                for page in result.pages.dropFirst(model.pageIndex + 1) {
                    remaining += page.usedHeight
                    if remaining >= self.view.bounds.height { break }
                }
                if self.chapters.indices.contains(next), remaining < self.view.bounds.height {
                    do { results[next] = try await self.makeDivisionResult(forChapterAt: next, pageSize: pageSize, returnsHeights: true) }
                    catch is CancellationError { throw CancellationError() }
                    catch {
                        guard self.pagination.generation == generation else { return }
                        self.pagination.failures[next] = error
                    }
                }
                try Task.checkCancellation()
                guard self.canFinishAutoReadPreparation(generation: generation, from: page) else { return }
                try self.installPreparedContainer(model: model, results: results, turnPageType: .scroll)
                self.startAutoReadingIfPossible()
            } catch is CancellationError {
            } catch {
                guard self.pagination.generation == generation else { return }
                self.showError(error)
            }
        }
    }

    private func installPreparedContainer(
        model: ReaderPageModel, results: [Int: ReaderDivisionResult], turnPageType: ReaderSettings.PageMode
    ) throws {
        guard results[model.chapterIndex]?.pages.indices.contains(model.pageIndex) == true else { throw ReaderV2Error.pageUnavailable }
        pagination.installLayout(results)
        currentPageModel = nil
        configureContainer(for: turnPageType)
        lastPaginationSize = currentPaginationSize() ?? .zero
        pagination.opening = nil
        try display(pageModel: model, direction: .forward, savesProgressImmediately: true)
    }

    private func startAutoReadingIfPossible() {
        guard isViewVisible, isApplicationActive, !Task.isCancelled,
              let scroll = activeContainer as? ReaderScrollContainer else { return }
        clearTextSelection()
        closeReaderMenuOverlays(animated: false)
        autoReadTransition = .idle
        autoReadPanelView.setSpeed(readerSettings.autoReadSpeed)
        autoReadController.start(scrollView: scroll.tableView, speed: readerSettings.autoReadSpeed)
        primeNextScrollChapterForAutoRead()
        setAutoReadPanelVisible(false, animated: false)
        updateMenuState()
        updateSystemAppearance()
    }

    private func canFinishAutoReadPreparation(generation: Int, from page: ReaderPageModel) -> Bool {
        currentPageModel == page && (activeContainer as? ReaderPageContainer)?.isTransitioning != true
            && !Task.isCancelled && isPreparingAutoRead && pagination.generation == generation && isViewVisible && isApplicationActive
    }

    func cancelPendingAutoRead() {
        guard isPreparingAutoRead else { return }
        autoReadTransition = .idle
        beginOpenOperation()
        // 准备阶段只在所有可失败操作结束后才换容器，取消时仍显示原来的翻页模式。
        autoReadEntryPageMode = nil
    }

    func primeNextScrollChapterForAutoRead() {
        guard activePageMode == .scroll else {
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
        let interruptedRecord = isReflowingAutoRead ? pagination.openingRecord : nil
        autoReadController.stop()
        pagination.waitingChapter = nil
        if isReflowingAutoRead { autoReadTransition = .idle }
        updateMenuState()
        updateSystemAppearance()
        if let finalPage {
            completedAutoReadPage = finalPage
            currentPageModel = finalPage
        }
        else if interruptedRecord == nil { updateCurrentPageModelFromTopVisibleScrollAnchor() }
        if interruptedRecord == nil { saveProgressImmediately(pageModel: finalPage) }
        let finalRecord = finalPage.map {
            ReaderRecord(chapterIndex: $0.chapterIndex,
                         originalByteOffset: $0.originalByteOffset, replacementOffset: $0.replacementOffset)
        }
        if restoresEntryPageMode, let entry = autoReadEntryPageMode, entry != .scroll,
           let record = finalRecord ?? interruptedRecord ?? recordForCurrentPage() {
            restoreEntryPageMode(record: record)
        } else {
            if isRestoringAutoReadMode {
                beginOpenOperation()
            }
            autoReadEntryPageMode = nil
            autoReadTransition = .idle
        }
    }

    func restoreEntryPageMode(record: ReaderRecord, onSuccess: (() -> Void)? = nil) {
        guard !sessionEnded else { return }
        autoReadTransition = .restoring(record)
        let generation = beginOpenOperation(record: record, onSuccess: onSuccess)
        pagination.cancelAll()
        pagination.openTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.pagination.generation == generation {
                    self.pagination.opening = nil
                    self.showLoading(false)
                    self.presentSettingsSaveErrorIfNeeded()
                }
            }
            do {
                let target = self.readerSettings.pageMode
                guard let size = self.currentPaginationSize() else { throw ReaderV2Error.layoutUnavailable }
                let result = try await self.makeDivisionResult(forChapterAt: record.chapterIndex, pageSize: size, returnsHeights: target == .scroll)
                try Task.checkCancellation()
                guard self.pagination.generation == generation else { return }
                // 后台保留当前快照，返回阅读页时重新完成恢复。
                guard self.isViewVisible, self.isApplicationActive else { return }
                guard !result.pages.isEmpty else { throw ReaderV2Error.pageUnavailable }
                let model = self.pageModel(from: record, chapterIndex: record.chapterIndex, result: result)
                try self.installPreparedContainer(model: model, results: [record.chapterIndex: result], turnPageType: target)
                self.settingsPanelView.setSettings(self.readerSettings)
                self.autoReadTransition = .idle
                self.autoReadEntryPageMode = nil
                self.primeNextScrollChapterForAutoRead()
                onSuccess?()
            } catch is CancellationError {
            } catch {
                guard self.pagination.generation == generation else { return }
                self.autoReadTransition = .idle
                self.autoReadEntryPageMode = nil
                // 保留用户偏好，面板先显示实际容器。重试时重新读取当前位置。
                self.settingsPanelView.showActivePageMode(self.activePageMode)
                if self.pendingSettingsSaveError == nil, self.isViewVisible, self.isApplicationActive {
                    self.showError(error) { [weak self] in
                        guard let self, !self.sessionEnded, let current = self.recordForPageMode(self.readerSettings.pageMode) else { return }
                        self.restoreEntryPageMode(record: current)
                    }
                }
            }
        }
    }

    func resumeAutoReadAfterPaginationIfPossible() {
        guard !isReflowingAutoRead, pagination.waitingChapter == nil, isViewVisible, isApplicationActive,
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
        openPendingInitialRecordIfPossible()
        if let record = pendingModeRestoreRecord {
            restoreEntryPageMode(record: record)
            return
        }
        guard let scrollContainer = activeContainer as? ReaderScrollContainer else {
            return
        }
        if let waiting = pagination.waitingChapter, !pagination.isLoading(waiting) {
            // 任务若已取消或结束却未交付，解除旧等待，再按当前视口重新决定加载或停止。
            pagination.waitingChapter = nil
        }
        if autoReadController.isReading, autoReadController.isPausedForPagination, !isReflowingAutoRead,
           pagination.waitingChapter == nil {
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
        readerSettings.autoReadSpeed = ReaderSettings.normalizedAutoReadSpeed(speed)
        autoReadController.updateSpeed(readerSettings.autoReadSpeed)
    }

    func autoReadSpeedChangeFinished(_ speed: Double) {
        autoReadSpeedChanged(speed)
        settingsPanelView.setSettings(readerSettings)
        settingsModel?.changeNormalized(readerSettings)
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
              let scroll = activeContainer as? ReaderScrollContainer,
              let last = scroll.sections.last else { return }
        let next = last.chapterIndex + 1
        guard chapters.indices.contains(next) else {
            let finalPage = scroll.fullyVisibleLastPageModel()
            finishAutoReading(animated: true, finalPage: finalPage)
            return
        }
        if let error = pagination.failures[next] {
            stopAutoReading(animated: true)
            showError(error)
            return
        }
        _ = loadNextScrollChapterIfNeeded()
        // 已追加的缓存章无需停钟；异步分页等待期间不再每帧撞底或重复保存。
        if pagination.isLoading(next) {
            pagination.waitingChapter = next
            autoReadController.pauseForPagination()
        }
    }

    private func cancelUnfinishedCurlJump() {
        guard activeContainer is ReaderPageCurlContainer, let page = currentPageModel,
              pagination.openingRecord != nil, !isRestoringAutoReadMode else { return }
        // 切后台丢弃尚未安装的跳转，若字号、尺寸或规则已变，回前台时重新排当前可见页。
        if pagination.retainedLayout != nil || pagination.cache[page.chapterIndex] == nil {
            pendingInitialRecord = recordForCurrentPage()
        }
        beginOpenOperation()
    }

    @objc func applicationWillResignActive() {
        isApplicationActive = false
        cancelUnfinishedCurlJump()
        readingTime?.update(.paused)
        cancelPendingAutoRead()
        pauseAutoReadingForBackground()
    }

    @objc func applicationDidEnterBackground() {
        isApplicationActive = false
        cancelUnfinishedCurlJump()
        readingTime?.update(.paused)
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
