import OSLog
import UIKit

extension ReaderV2ViewController {

    func startInitialLoad() {
        menuView.setPreferencesReady(false)
        bookmarkStore.load()
        loadGeneration += 1
        let generation = loadGeneration
        let repository = repository
        let bookID = book.id
        showLoading(true)

        loadTask?.cancel()
        loadTask = Task { [weak self] in
            do {
                await ReaderProgressWriter.waitForPendingSave(repository: repository, bookID: bookID)
                await GlobalReaderSettingsModel.waitForPendingSaves(repository: repository)
                await repository.readerWrites.waitForFilterChange(bookID: bookID)
                try Task.checkCancellation()
                async let chapters = repository.fetchChapters(bookID: bookID)
                async let progress = repository.fetchReadingProgress(bookID: bookID)
                async let settings = repository.fetchReaderSettings()
                async let filterRules = repository.fetchFilterRules(bookID: bookID)
                let loadedChapters = try await chapters
                let storedProgress = try await progress
                let loadedProgress = repository.readerWrites.failedProgress[bookID]?.progress ?? storedProgress
                let loadedSettings = try await settings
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
        filterRules: [TextFilterRule]
    ) {
        guard chapters.isEmpty == false else {
            showLoading(false)
            showError(ReaderV2Error.emptyBook)
            return
        }

        self.chapters = chapters
        self.filterRules = filterRules
        currentBookmark = nil
        readerSettings = settings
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
        menuView.setPreferencesReady(true)
        refreshSettingsProjection()
        configureContainer(for: readerSettings.pageMode)
        updateSystemAppearance()
        updateMenuState()

        chapterProvider = ReaderChapterProvider(book: book, chapters: chapters, fileStore: fileStore)
        let bridge = ReaderProgressBridge(book: book, chapters: chapters)
        progressBridge = bridge
        lastPaginationSize = currentPaginationSize() ?? .zero
        pendingInitialRecord = bridge.record(from: progress)
        openPendingInitialRecordIfPossible()
    }

    func currentPaginationSize() -> CGSize? {
        // 转场时视图可能已有尺寸，但扣除边距后正文区域仍不可用。
        let size = layout.contentRect(in: view.bounds).size
        guard size.width > 2, size.height > 2 else { return nil }
        return size
    }

    func prepareReflow(previousLayout: ReaderLayout) {
        pagination.prepareReflow(layout: previousLayout, size: lastPaginationSize)
        // 如果用户正在拖动滑杆，立即撤下旧版式页码，重排提交后由 updateProgress 恢复。
        menuView.updateSliderPreview()
    }

    func reopenIfPaginationSizeChanged(previousLayout: ReaderLayout) {
        guard let size = currentPaginationSize() else {
            return
        }
        let changed = abs(size.width - lastPaginationSize.width) >= 1
            || abs(size.height - lastPaginationSize.height) >= 1
        guard changed else {
            return
        }
        let record = pagination.openingRecord ?? (pendingInitialRecord == nil ? recordForCurrentPage() : nil)
        if autoReadController.isReading {
            saveProgressImmediately()
            autoReadController.pauseForPagination()
            autoReadTransition = .reflowing
        }
        clearTextSelection()
        prepareReflow(previousLayout: previousLayout)
        lastPaginationSize = size
        if let record {
            open(record: record, onSuccess: pagination.opening?.onSuccess)
        } else if autoReadController.isReading {
            stopAutoReading(animated: false)
        }
    }

    func openPendingInitialRecordIfPossible() {
        guard let record = pendingInitialRecord, pagination.openingRecord == nil,
              currentPageModel == nil || (isApplicationActive && isViewVisible),
              currentPaginationSize() != nil else {
            return
        }
        pendingInitialRecord = nil
        open(record: record)
    }

    func open(
        record: ReaderRecord,
        showsLoading: Bool = true,
        onSuccess: (() -> Void)? = nil
    ) {
        guard !sessionEnded else { return }
        cancelPendingAutoRead()
        failedOpeningRecord = nil
        if isRestoringAutoReadMode {
            restoreEntryPageMode(record: record, onSuccess: onSuccess)
            return
        }
        if autoReadController.isReading {
            if !isReflowingAutoRead { saveProgressImmediately() }
            autoReadController.pauseForPagination()
            autoReadTransition = .reflowing
        }
        // 首屏或重排中途改变尺寸时，保留未提交的原文锚点。
        let generation = beginOpenOperation(record: record, showsLoading: showsLoading, onSuccess: onSuccess)
        (activeContainer as? ReaderScrollContainer)?.cancelRestoration()
        (activeContainer as? ReaderScrollContainer)?.cancelBoundaryRequest()
        pagination.openTask = Task { [weak self] in
            defer {
                // 旧任务取消后不能清掉新一轮开书的锚点。
                if let self, self.pagination.generation == generation {
                    self.pagination.opening = nil
                    self.showLoading(false)
                    self.presentSettingsSaveErrorIfNeeded()
                }
            }
            do {
                guard let self else {
                    return
                }
                let (model, replacement) = try await self.preparePage(from: record)
                try Task.checkCancellation()
                if let paged = self.activeContainer as? ReaderPageContainer, paged.isTransitioning {
                    try await paged.waitForDisplaySlot()
                    guard self.activeContainer?.viewController === paged else { return }
                }
                guard !self.sessionEnded, self.pagination.generation == generation else { return }
                try self.display(pageModel: model, direction: .forward, savesProgressImmediately: true,
                                 replacingLayout: replacement)
                self.autoReadTransition = .idle
                self.primeNextScrollChapterForAutoRead()
                self.resumeAutoReadAfterPaginationIfPossible()
                onSuccess?()
            } catch is CancellationError {
                if let self, self.pagination.generation == generation, self.isReflowingAutoRead {
                    self.autoReadTransition = .idle
                    self.stopAutoReading(animated: false)
                }
            } catch {
                guard let self,
                      self.pagination.generation == generation else {
                    return
                }
                if self.currentPageModel == nil { self.failedOpeningRecord = record }
                self.autoReadTransition = .idle
                self.stopAutoReading(animated: false)
                guard self.pagination.generation == generation else { return }
                if self.pagination.retainedLayout != nil {
                    self.showError(error) { [weak self] in
                        guard let self, let current = self.recordForCurrentPage() else { return }
                        self.open(record: current)
                    }
                } else {
                    self.showError(error)
                }
            }
        }
    }

    private func preparePage(from record: ReaderRecord) async throws -> (ReaderPageModel, ReaderDivisionResult?) {
        guard let chapterProvider,
              chapterProvider.chapterCount > 0 else {
            throw ReaderV2Error.emptyBook
        }
        let chapterIndex = min(max(record.chapterIndex, 0), chapterProvider.chapterCount - 1)
        let reflow = pagination.retainedLayout != nil
        let result: ReaderDivisionResult
        if reflow {
            guard let size = currentPaginationSize() else { throw ReaderV2Error.layoutUnavailable }
            result = try await makeDivisionResult(forChapterAt: chapterIndex, pageSize: size,
                returnsHeights: activePageMode == .scroll)
        } else {
            result = try await divisionResult(forChapterAt: chapterIndex)
        }
        guard !result.pages.isEmpty else { throw ReaderV2Error.pageUnavailable }
        return (pageModel(from: record, chapterIndex: chapterIndex, result: result), reflow ? result : nil)
    }

    func pageModel(
        from record: ReaderRecord,
        chapterIndex: Int,
        result: ReaderDivisionResult
    ) -> ReaderPageModel {
        // 页数相同也不能证明排版相同，恢复位置统一依赖原文锚点。
        let pageIndex = result.pageIndex(for: record)
        let map = result.positionMap
        let pageStart = result.pages[pageIndex].displayRange.location
        let requested = record.originalByteOffset ?? map.originalByteOffset(atDisplayUTF16Index: pageStart)
        let displayIndex = record.originalByteOffset == nil ? pageStart
            : map.visibleIndex(forOriginalByteOffset: requested, replacementOffset: record.replacementOffset)
        // 章末边界不能直接持久化，保存末字素的原文起点及替换段内偏移。
        let source = map.originalByteOffset(atDisplayUTF16Index: displayIndex)
        let offset = requested == chapters[chapterIndex].byteLength ? source : requested
        return ReaderPageModel(
            chapterCount: chapterProvider?.chapterCount ?? chapters.count,
            chapterIndex: chapterIndex,
            pageCount: result.pageCount,
            pageIndex: pageIndex,
            chapterProgress: Double(offset) / Double(max(chapters[chapterIndex].byteLength, 1)),
            originalByteOffset: offset,
            replacementOffset: source == offset ? map.replacementOffset(atDisplayUTF16Index: displayIndex) : 0
        )
    }

    private func divisionResult(forChapterAt index: Int) async throws -> ReaderDivisionResult {
        let generation = pagination.generation
        let returnsHeights = activePageMode == .scroll
        let result = try await pagination.result(for: index) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.makeCachedDivisionResult(forChapterAt: index, returnsHeights: returnsHeights)
        }
        guard generation == pagination.generation else {
            throw CancellationError()
        }
        return result
    }

    private func makeCachedDivisionResult(
        forChapterAt index: Int, returnsHeights: Bool, priority: TaskPriority = .userInitiated
    ) async throws -> ReaderDivisionResult {
        guard let size = pagination.retainedLayout?.size ?? currentPaginationSize() else {
            throw ReaderV2Error.layoutUnavailable
        }
        return try await makeDivisionResult(forChapterAt: index, pageSize: size, returnsHeights: returnsHeights,
            pageLayout: pagination.retainedLayout?.layout, priority: priority)
    }

    func makeDivisionResult(
        forChapterAt index: Int,
        pageSize: CGSize,
        returnsHeights: Bool,
        pageLayout: ReaderLayout? = nil,
        priority: TaskPriority = .userInitiated
    ) async throws -> ReaderDivisionResult {
        guard let chapterProvider else { throw ReaderChapterProviderError.missingChapter }
        let manager = PaibanManager(layout: pageLayout ?? layout, theme: theme)
        // 正文和过滤规则随会话一起失效，尺寸、字体和滚动测高只影响分页。
        let text = pagination.cache[index]?.positionMap
        return try await manager.divideChapter(at: index, provider: chapterProvider, filter: textFilter,
            pageSize: pageSize, returnsHeights: returnsHeights, cachedText: text, priority: priority)
    }

    func display(
        pageModel: ReaderPageModel,
        direction: ReaderPageTurnDirection,
        savesProgressImmediately: Bool,
        replacingLayout replacement: ReaderDivisionResult? = nil
    ) throws {
        clearTextSelection()
        if let scroll = activeContainer as? ReaderScrollContainer {
            guard let section = scrollSection(forChapterAt: pageModel.chapterIndex, result: replacement) else {
                throw ReaderV2Error.pageUnavailable
            }
            let pageLayout = replacement == nil ? (pagination.retainedLayout?.layout ?? layout) : layout
            scroll.reload(sections: [section], layout: pageLayout, theme: theme,
                          widgetVisibility: readerSettings.widgetVisibility)
            scroll.display(pageModel: pageModel)
        } else if let paged = activeContainer as? ReaderPageContainer,
                  let controller = makePageViewController(for: pageModel, replacement: replacement) {
            guard paged.display(pageModel: pageModel, pageController: controller, direction: direction)
            else { throw ReaderV2Error.pageUnavailable }
        } else {
            throw ReaderV2Error.pageUnavailable
        }
        // 非动画安装同步完成后，才一起提交新版式、当前位置和写入。
        if let replacement { pagination.installLayout([pageModel.chapterIndex: replacement]) }
        pagination.opening = nil
        // 目录跳转也可以在阅读页不可见时提交，返回后不得再恢复被打断的旧位置。
        pendingInitialRecord = nil
        currentPageModel = pageModel
        syncReadingTime()
        updatePageStatus(pageModel, installed: true)
        prunePaginationCache()
        updateMenuState()
        if activePageMode != .scroll {
            preloadAround(chapterIndex: pageModel.chapterIndex)
        }
        saveProgress(for: pageModel, immediately: savesProgressImmediately)
    }

    func makePageViewController(for pageModel: ReaderPageModel, replacement: ReaderDivisionResult? = nil) -> ReaderPageViewController? {
        guard let result = replacement ?? pagination.cache[pageModel.chapterIndex],
              result.pages.indices.contains(pageModel.pageIndex) else {
            return nil
        }
        let controller = ReaderPageViewController()
        let fullProgress = progressBridge?.readingProgress(from: pageModel)?.globalProgress ?? 0
        controller.configure(
            page: result.pages[pageModel.pageIndex],
            pageModel: pageModel,
            layout: replacement == nil ? (pagination.retainedLayout?.layout ?? layout) : layout,
            theme: theme,
            chapterTitle: chapterTitle(at: pageModel.chapterIndex),
            bookTitle: book.title,
            fullProgress: fullProgress,
            widgetVisibility: readerSettings.widgetVisibility
        )
        controller.bottomWidgetView.applyStatus(time: pageStatus.time, battery: pageStatus.battery)
        return controller
    }

    func updatePageStatus(_ page: ReaderPageModel, installed: Bool = false) {
        guard pageStatus.update(page: page, visibility: readerSettings.widgetVisibility) || installed else { return }
        let widget = (activeContainer as? ReaderScrollContainer)?.bottomWidgetView
            ?? (activeContainer as? ReaderPageContainer)?.currentPageController()?.bottomWidgetView
        widget?.applyStatus(time: pageStatus.time, battery: pageStatus.battery)
    }

    func adjacentPageModel(
        from pageModel: ReaderPageModel,
        delta: Int
    ) -> ReaderPageModel? {
        guard pagination.openingRecord == nil, let chapter = pagination.cache[pageModel.chapterIndex],
              chapter.pageCount == pageModel.pageCount else { return nil }
        let targetPageIndex = pageModel.pageIndex + delta
        if targetPageIndex >= 0,
           targetPageIndex < pageModel.pageCount {
            return makePageModel(
                chapterIndex: pageModel.chapterIndex,
                pageIndex: targetPageIndex,
                result: chapter
            )
        }

        let targetChapterIndex = pageModel.chapterIndex + delta
        guard chapters.indices.contains(targetChapterIndex),
              let result = pagination.cache[targetChapterIndex],
              result.pageCount > 0 else {
            return nil
        }
        return makePageModel(
            chapterIndex: targetChapterIndex,
            pageIndex: delta > 0 ? 0 : result.pageCount - 1,
            result: result
        )
    }

    func loadAdjacentPageModel(delta: Int) async throws -> ReaderPageModel? {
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
            result: result
        )
    }

    func makePageModel(chapterIndex: Int, pageIndex: Int, result: ReaderDivisionResult) -> ReaderPageModel {
        result.model(at: pageIndex, chapterIndex: chapterIndex, chapterCount: chapters.count,
                     chapterByteLength: chapters[chapterIndex].byteLength)
    }

    func scrollSection(forChapterAt chapterIndex: Int, result: ReaderDivisionResult? = nil) -> ReaderScrollSection? {
        guard let result = result ?? pagination.cache[chapterIndex], !result.pages.isEmpty else { return nil }
        let count = chapters.count
        let length = chapters[chapterIndex].byteLength
        // 只保留分页切片和原文映射，按表格实际访问的行生成位置，不持有控制器。
        return ReaderScrollSection(
            chapterIndex: chapterIndex, title: chapterTitle(at: chapterIndex), pages: result.pages,
            positionMap: result.positionMap, chapterByteLength: length
        ) { index in
            result.model(at: index, chapterIndex: chapterIndex, chapterCount: count, chapterByteLength: length)
        }
    }

    @discardableResult
    func loadNextScrollChapterIfNeeded() -> Bool {
        loadScrollChapterIfNeeded(delta: 1)
    }

    // 同一方向最多保留两章，拖到边界或点击翻屏可重试失败的预读，普通滚动事件不触发重试风暴。
    @discardableResult
    func loadScrollChapterIfNeeded(delta: Int) -> Bool {
        guard !isReflowingAutoRead, !isRestoringAutoReadMode, !sessionEnded, pagination.openingRecord == nil,
              let scroll = activeContainer as? ReaderScrollContainer,
              let edge = (delta < 0 ? scroll.sections.first : scroll.sections.last)?.chapterIndex,
              currentPaginationSize() != nil else { return false }
        let index = edge + delta
        guard chapters.indices.contains(index) else { return false }
        let requested = scroll.pendingBoundary?.chapterIndex == index
        if requested { pagination.failures[index] = nil }
        guard pagination.failures[index] == nil else { return false }
        if pagination.isLoading(index) { return true }
        let visible = scroll.visibleChapterIndexes
        let limit = (delta < 0 ? visible.min() : visible.max()) ?? currentPageModel?.chapterIndex ?? edge
        let radius = pagination.preloadRadius(current: currentPageModel?.chapterIndex ?? edge, visible: visible)
        let needed = requested || pagination.waitingChapter == index || scroll.pendingRestoration != nil
        guard needed || abs(index - limit) <= radius else { return false }

        let generation = pagination.generation
        let install: @MainActor () -> Void = { [weak self, weak scroll] in
            guard let self, let scroll, self.pagination.generation == generation else { return }
            // 顶部回弹先只缓存，待减速结束后再插入，避免打断弹性滚动。
            if delta < 0, scroll.pendingBoundary?.chapterIndex != index,
               scroll.tableView.contentOffset.y < -scroll.tableView.adjustedContentInset.top - 0.5 { return }
            guard (delta < 0 ? scroll.sections.first : scroll.sections.last)?.chapterIndex == edge,
                  let section = self.scrollSection(forChapterAt: index) else { return }
            let completion: () -> Void = { [weak self] in self?.schedulePaginationPrune() }
            if delta < 0 {
                scroll.prependSections([section], completion: completion)
            } else {
                scroll.appendSections([section], completion: completion)
                if scroll.pendingRestoration != nil { self.loadNextScrollChapterIfNeeded() }
            }
            if self.pagination.waitingChapter == index { self.pagination.waitingChapter = nil }
            self.resumeAutoReadAfterPaginationIfPossible()
        }
        if pagination.cache[index] != nil {
            install()
            return true
        }

        // 滚动只允许一个投机预读在途，主动翻章和等待下屏的自动阅读不受此限制。
        guard needed || !pagination.hasPendingLoads || (autoReadController.isReading && scroll.isAtContentEnd) else { return false }
        pagination.load(index) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.makeCachedDivisionResult(forChapterAt: index,
                returnsHeights: true, priority: needed ? .userInitiated : .utility)
        } onLoaded: { _ in
            install()
        } onError: { [weak self, weak scroll] error in
            guard let self, let scroll, self.pagination.generation == generation else { return }
            self.pagination.failures[index] = error
            let manual = scroll.handleChapterLoadFailure(index)
            let waiting = self.pagination.waitingChapter == index
            if waiting { self.pagination.waitingChapter = nil }
            readerV2Logger.error("ReaderV2 scroll chapter load failed: \(error.localizedDescription, privacy: .public)")
            guard self.isViewVisible, self.isApplicationActive else { return }
            if waiting && self.autoReadController.isReading { self.stopAutoReading(animated: true) }
            if waiting || (manual && !self.autoReadController.isReading) { self.showError(error) }
        }
        return true
    }

    func preloadAround(chapterIndex: Int) {
        guard currentPaginationSize() != nil else { return }
        for index in [chapterIndex - 1, chapterIndex + 1] {
            guard chapters.indices.contains(index), pagination.cache[index] == nil else { continue }
            pagination.load(index) { [weak self] in
                guard let self else { throw CancellationError() }
                return try await self.makeCachedDivisionResult(
                    forChapterAt: index, returnsHeights: false, priority: .utility
                )
            } onLoaded: { [weak self] _ in
                // 排版失效由 cancelAll 和预加载任务身份隔离；同版式的点翻页不应丢弃在途结果。
                guard let self else { return }
                if let current = self.currentPageModel, abs(current.chapterIndex - index) == 1 {
                    (self.activeContainer as? ReaderPageContainer)?.invalidateAdjacentPages()
                }
                self.schedulePaginationPrune()
            } onError: { error in
                readerV2Logger.error("ReaderV2 preload failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func schedulePaginationPrune() {
        pagination.schedulePrune { [weak self] in self?.prunePaginationCache() }
    }

    func prunePaginationCache() {
        guard let currentPageModel else { return }
        let scroll = activeContainer as? ReaderScrollContainer
        let retained = pagination.prune(around: currentPageModel.chapterIndex, chapterCount: chapters.count,
            visible: scroll?.visibleChapterIndexes ?? [])
        scroll?.retainChapters(retained)
    }
}

private extension ReaderDivisionResult {
    func model(at index: Int, chapterIndex: Int, chapterCount: Int, chapterByteLength: Int) -> ReaderPageModel {
        let start = pages[index].displayRange.location
        let offset = positionMap.originalByteOffset(atDisplayUTF16Index: start)
        return ReaderPageModel(
            chapterCount: chapterCount, chapterIndex: chapterIndex, pageCount: pageCount, pageIndex: index,
            chapterProgress: Double(offset) / Double(max(chapterByteLength, 1)),
            originalByteOffset: offset, replacementOffset: positionMap.replacementOffset(atDisplayUTF16Index: start)
        )
    }
}

extension PaibanManager {
    func divideChapter(
        at index: Int, provider: ReaderChapterProvider, filter: ReaderTextFilter,
        pageSize: CGSize, returnsHeights: Bool, cachedText: FilteredReaderText? = nil,
        priority: TaskPriority = .userInitiated
    ) async throws -> ReaderDivisionResult {
        guard let chapter = provider.chapter(at: index) else { throw ReaderChapterProviderError.missingChapter }
        let task = Task.detached(priority: priority) {
            if let cachedText {
                return try self.paginateDisplayText(cachedText, pageSize: pageSize, returnsHeights: returnsHeights)
            }
            try Task.checkCancellation()
            let rawText = try provider.text(forChapterAt: index)
            try Task.checkCancellation()
            let text = try filter.readingFilteredText(to: rawText, chapterTitle: chapter.title)
            return try self.divideText(text, chapterTitle: chapter.title, pageSize: pageSize, returnsHeights: returnsHeights)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
