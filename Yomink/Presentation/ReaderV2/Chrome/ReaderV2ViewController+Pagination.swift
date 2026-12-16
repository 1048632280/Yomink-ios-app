import OSLog
import UIKit

extension ReaderV2ViewController {

    func startInitialLoad() {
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

    func resetReaderState() {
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

    func reopenIfPaginationSizeChanged() {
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

    func openPendingInitialRecordIfPossible() {
        guard let record = pendingInitialRecord,
              currentPaginationSize() != nil else {
            return
        }
        pendingInitialRecord = nil
        open(record: record, animated: false)
    }

    func open(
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

    func pageModel(from record: ReaderRecord) async throws -> ReaderPageModel {
        guard let chapterProvider,
              chapterProvider.chapterCount > 0 else {
            throw ReaderV2Error.emptyBook
        }
        let chapterIndex = min(max(record.chapterIndex, 0), chapterProvider.chapterCount - 1)
        let result = try await divisionResult(forChapterAt: chapterIndex)
        return pageModel(from: record, chapterIndex: chapterIndex, result: result)
    }

    func pageModel(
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

    func makeDivisionResult(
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

    func display(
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

    func displayPreparedPage(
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

    func makePageViewController(for pageModel: ReaderPageModel) -> ReaderPageViewController? {
        guard let result = paginationCache[pageModel.chapterIndex],
              result.pages.indices.contains(pageModel.pageIndex) else {
            return nil
        }
        return makePageViewController(for: pageModel, result: result)
    }

    func makePageViewController(for pageModel: ReaderPageModel, result: ReaderDivisionResult) -> ReaderPageViewController {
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

    func adjacentPageModel(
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

    func scrollSections() -> [ReaderScrollSection] {
        let chapterIndexes = activeTurnPageType == .verticalContinuous
            ? loadedScrollChapterIndexes
            : paginationCache.keys.sorted()
        return chapterIndexes.compactMap(scrollSection)
    }

    func scrollSection(forChapterAt chapterIndex: Int) -> ReaderScrollSection? {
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

    func insertLoadedScrollChapter(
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

    func ensureScrollChapterLoaded(_ chapterIndex: Int) {
        let insertsAtBeginning = loadedScrollChapterIndexes.first.map {
            chapterIndex < $0
        } ?? false
        _ = insertLoadedScrollChapter(
            chapterIndex,
            atBeginning: insertsAtBeginning
        )
    }

    func loadPreviousScrollChapterIfNeeded() {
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
    func loadNextScrollChapterIfNeeded() -> Bool {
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

    func preloadAround(chapterIndex: Int) {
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

    func schedulePaginationPrune() {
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

    func prunePaginationCache() {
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
}
