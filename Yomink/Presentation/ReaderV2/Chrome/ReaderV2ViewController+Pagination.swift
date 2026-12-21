import OSLog
import UIKit

extension ReaderV2ViewController {

    func startInitialLoad() {
        menuView.setPreferencesReady(false)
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
                await repository.readerWrites.wait(for: .bookmark, bookID: bookID)
                await repository.readerWrites.waitForFilterChange(bookID: bookID)
                try Task.checkCancellation()
                async let chapters = repository.fetchChapters(bookID: bookID)
                async let progress = repository.fetchReadingProgress(bookID: bookID)
                async let settings = repository.fetchReaderSettings()
                async let bookmarks = repository.fetchBookmarks(bookID: bookID)
                async let filterRules = repository.fetchFilterRules(bookID: bookID)
                let loadedChapters = try await chapters
                let storedProgress = try await progress
                let loadedProgress = repository.readerWrites.failedProgress[bookID]?.progress ?? storedProgress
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
        lastPaginationSize = currentPaginationSize() ?? .zero
        pendingInitialRecord = adapter.progressBridge.record(from: progress)
        openPendingInitialRecordIfPossible()
    }

    func currentPaginationSize(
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

    func reopenIfPaginationSizeChanged(previousLayout: ReaderLayout) {
        guard let size = currentPaginationSize() else {
            return
        }
        let changed = abs(size.width - lastPaginationSize.width) >= 1
            || abs(size.height - lastPaginationSize.height) >= 1
        guard changed else {
            return
        }
        let record = pendingInitialRecord == nil ? (pagination.openingRecord ?? recordForCurrentPage()) : nil
        if autoReadController.isReading {
            saveProgressImmediately()
            autoReadController.pauseForPagination()
            isReflowingAutoRead = true
        }
        clearTextSelection()
        pagination.prepareReflow(layout: previousLayout, size: lastPaginationSize)
        lastPaginationSize = size
        if let record {
            if isRestoringAutoReadMode { restoreEntryPageMode(record: record) }
            else { open(record: record) }
        } else if autoReadController.isReading {
            stopAutoReading(animated: false)
        }
    }

    func openPendingInitialRecordIfPossible() {
        guard let record = pendingInitialRecord,
              currentPaginationSize() != nil else {
            return
        }
        pendingInitialRecord = nil
        open(record: record)
    }

    func open(
        record: ReaderRecord,
        showsLoading: Bool = true,
        closesMenuOnSuccess: Bool = false,
        onSuccess: (() -> Void)? = nil
    ) {
        guard !sessionEnded else { return }
        cancelPendingAutoRead()
        failedOpeningRecord = nil
        if isRestoringAutoReadMode || pendingModeRestoreRecord != nil {
            restoreEntryPageMode(record: record) { [weak self] in
                if closesMenuOnSuccess { self?.closeReaderMenuOverlays(animated: false) }
                onSuccess?()
            }
            return
        }
        if autoReadController.isReading {
            if !isReflowingAutoRead { saveProgressImmediately() }
            autoReadController.pauseForPagination()
            isReflowingAutoRead = true
        }
        // 首屏或重排中途改变尺寸时，保留未提交的原文锚点。
        let generation = beginOpenOperation(record: record, showsLoading: showsLoading)
        (activeContainer as? ReaderScrollContainer)?.cancelRestoration()
        (activeContainer as? ReaderScrollContainer)?.cancelBoundaryRequest()
        pagination.openTask = Task { [weak self] in
            defer {
                // 旧任务取消后不能清掉新一轮开书的锚点。
                if let self, self.pagination.generation == generation {
                    self.pagination.openingRecord = nil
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
                guard self.pagination.generation == generation else {
                    return
                }
                // 新排版与显示在同一次主线程操作中提交，过期任务不能替换在用缓存。
                if let replacement {
                    guard self.activeContainer is ReaderScrollContainer || self.activeContainer is ReaderPageContainer else {
                        throw ReaderV2Error.pageUnavailable
                    }
                    self.pagination.installLayout([model.chapterIndex: replacement])
                }
                self.pagination.openingRecord = nil
                try self.display(
                    pageModel: model,
                    direction: .forward,
                    savesProgressImmediately: true
                )
                if closesMenuOnSuccess {
                    self.closeReaderMenuOverlays(animated: false)
                }
                self.isReflowingAutoRead = false
                self.primeNextScrollChapterForAutoRead()
                self.resumeAutoReadAfterPaginationIfPossible()
                onSuccess?()
            } catch is CancellationError {
                if let self, self.pagination.generation == generation, self.isReflowingAutoRead {
                    self.isReflowingAutoRead = false
                    self.stopAutoReading(animated: false)
                }
            } catch {
                guard let self,
                      self.pagination.generation == generation else {
                    return
                }
                if self.currentPageModel == nil { self.failedOpeningRecord = record }
                self.isReflowingAutoRead = false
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
                returnsHeights: activeTurnPageType == .verticalContinuous)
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
        let offset = record.originalByteOffset ?? map.originalByteOffset(atDisplayUTF16Index: pageStart)
        // 替换规则缩短或删除后，只能保存本次实际到达的位置。
        let displayIndex = record.originalByteOffset == nil ? pageStart
            : map.visibleIndex(forOriginalByteOffset: offset, replacementOffset: record.replacementOffset)
        return ReaderPageModel(
            chapterCount: chapterProvider?.chapterCount ?? chapters.count,
            chapterIndex: chapterIndex,
            pageCount: result.pageCount,
            pageIndex: pageIndex,
            chapterProgress: Double(offset) / Double(max(chapters[chapterIndex].byteLength, 1)),
            originalByteOffset: offset,
            replacementOffset: map.originalByteOffset(atDisplayUTF16Index: displayIndex) == offset
                ? map.replacementOffset(atDisplayUTF16Index: displayIndex) : 0
        )
    }

    private func divisionResult(forChapterAt index: Int) async throws -> ReaderDivisionResult {
        let generation = pagination.generation
        let returnsHeights = activeTurnPageType == .verticalContinuous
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
        rules: [TextFilterRule]? = nil,
        pageLayout: ReaderLayout? = nil,
        priority: TaskPriority = .userInitiated
    ) async throws -> ReaderDivisionResult {
        guard let chapterProvider,
              let chapter = chapterProvider.chapter(at: index) else {
            throw ReaderChapterProviderError.missingChapter
        }
        let currentFilterRules = rules ?? filterRules
        let currentLayout = pageLayout ?? layout
        let currentTheme = theme
        let chapterTitle = chapter.title
        let task = Task.detached(priority: priority) {
            try Task.checkCancellation()
            let rawText = try chapterProvider.text(forChapterAt: index)
            try Task.checkCancellation()
            let text = try ReaderTextFilter.readingFilteredText(
                rules: currentFilterRules,
                to: rawText, chapterTitle: chapterTitle
            )
            let manager = PaibanManager(layout: currentLayout, theme: currentTheme)
            let result = try manager.divideText(
                text,
                chapterTitle: chapterTitle,
                pageSize: pageSize,
                returnsHeights: returnsHeights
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

    func display(
        pageModel: ReaderPageModel,
        direction: ReaderPageTurnDirection,
        savesProgressImmediately: Bool
    ) throws {
        clearTextSelection()
        if let scroll = activeContainer as? ReaderScrollContainer {
            guard let section = scrollSection(forChapterAt: pageModel.chapterIndex) else {
                throw ReaderV2Error.pageUnavailable
            }
            scroll.reload(sections: [section], layout: pagination.retainedLayout?.layout ?? layout, theme: theme,
                          widgetVisibility: readerSettings.widgetVisibility)
            scroll.display(pageModel: pageModel)
        } else if let paged = activeContainer as? ReaderPageContainer,
                  let controller = makePageViewController(for: pageModel) {
            paged.display(pageModel: pageModel, pageController: controller, direction: direction)
        } else {
            throw ReaderV2Error.pageUnavailable
        }
        currentPageModel = pageModel
        updatePageStatus(pageModel, installed: true)
        prunePaginationCache()
        updateMenuState()
        if activeTurnPageType != .verticalContinuous {
            preloadAround(chapterIndex: pageModel.chapterIndex)
        }
        saveProgress(for: pageModel, immediately: savesProgressImmediately)
    }

    func makePageViewController(for pageModel: ReaderPageModel) -> ReaderPageViewController? {
        guard let result = pagination.cache[pageModel.chapterIndex],
              result.pages.indices.contains(pageModel.pageIndex) else {
            return nil
        }
        let controller = ReaderPageViewController()
        let fullProgress = progressBridge?.readingProgress(from: pageModel)?.globalProgress ?? 0
        controller.configure(
            page: result.pages[pageModel.pageIndex],
            pageModel: pageModel,
            layout: pagination.retainedLayout?.layout ?? layout,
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
        let offset = result.positionMap.originalByteOffset(
            atDisplayUTF16Index: result.pages[pageIndex].displayRange.location
        )
        return ReaderPageModel(
            chapterCount: chapters.count, chapterIndex: chapterIndex,
            pageCount: result.pageCount, pageIndex: pageIndex,
            chapterProgress: Double(offset) / Double(max(chapters[chapterIndex].byteLength, 1)),
            originalByteOffset: offset,
            replacementOffset: result.positionMap.replacementOffset(atDisplayUTF16Index: result.pages[pageIndex].displayRange.location)
        )
    }

    func scrollSection(forChapterAt chapterIndex: Int) -> ReaderScrollSection? {
        guard let result = pagination.cache[chapterIndex], !result.pages.isEmpty else { return nil }
        let rows = result.pages.indices.map { index in
            let model = makePageModel(chapterIndex: chapterIndex, pageIndex: index, result: result)
            return ReaderScrollSection.Row(
                page: result.pages[index], model: model,
                fullProgress: progressBridge?.readingProgress(from: model)?.globalProgress ?? 0
            )
        }
        return ReaderScrollSection(
            chapterIndex: chapterIndex, title: chapterTitle(at: chapterIndex),
            rows: rows, positionMap: result.positionMap, chapterByteLength: chapters[chapterIndex].byteLength
        )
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
              currentPaginationSize(for: .verticalContinuous) != nil else { return false }
        let index = edge + delta
        guard chapters.indices.contains(index) else { return false }
        let requested = scroll.pendingBoundary?.chapterIndex == index
        if requested { pagination.failures[index] = nil }
        guard pagination.failures[index] == nil else { return false }
        if pagination.isLoading(index) { return true }
        let visible = scroll.visibleChapterIndexes
        let limit = (delta < 0 ? visible.min() : visible.max()) ?? currentPageModel?.chapterIndex ?? edge
        let radius = pagination.exceedsCacheBudget ? 1 : 2
        guard requested || abs(index - limit) <= radius else { return false }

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

        pagination.load(index) { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.makeCachedDivisionResult(forChapterAt: index,
                returnsHeights: true, priority: requested ? .userInitiated : .utility)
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
