import UIKit

extension ReaderV2ViewController {

    private func showChapterPage(
        usesDisplayedTitles: Bool = true,
        _ show: @escaping (ReaderV2ViewController, [Chapter]) -> Void
    ) {
        guard !sessionEnded, !chapters.isEmpty else { return }
        chapterPageTask?.cancel()
        let writes = repository.readerWrites
        let bookID = book.id
        guard writes.isSavingFilters(bookID: bookID) || (usesDisplayedTitles && !filterRules.isEmpty) else {
            return show(self, chapters)
        }
        // 规则提交会替换过滤器和标题。等提交结束后再取快照，选词搜索无需打开菜单。
        let fromMenu = menuView.isMenuVisible
        chapterPageTask = Task { [weak self] in
            await writes.waitForFilterChange(bookID: bookID)
            guard let self, !Task.isCancelled else { return }
            let chapters = usesDisplayedTitles ? (try? await self.displayedChapters()) : self.chapters
            guard let chapters, !Task.isCancelled, !self.sessionEnded, self.isViewVisible,
                  self.menuView.isMenuVisible == fromMenu, self.presentedViewController == nil else { return }
            show(self, chapters)
        }
    }

    func showContents() {
        showChapterPage { $0.pushContents(chapters: $1) }
    }

    private func pushContents(chapters: [Chapter]) {
        let listViewController = ReaderContentsViewController(
            bookmarkStore: bookmarkStore,
            chapters: chapters,
            selectedChapterIndex: selectedChapterIndex()
        ) { [weak self] target in
            guard let self else {
                return
            }
            self.jumpToAndReturnToReader(target)
        }
        pushReaderPage(listViewController)
    }

    func showContentSearch(initialKeyword: String?) {
        showChapterPage(usesDisplayedTitles: false) { reader, chapters in
            reader.pushContentSearch(chapters: chapters, initialKeyword: initialKeyword)
        }
    }

    private func pushContentSearch(chapters: [Chapter], initialKeyword: String?) {
        let searchViewController = ReaderContentSearchViewController(
            book: book,
            fileStore: fileStore,
            chapters: chapters,
            filter: textFilter,
            initialKeyword: initialKeyword
        ) { [weak self] target in
            guard let self else {
                return
            }
            self.jumpToAndReturnToReader(target)
        }
        pushReaderPage(searchViewController)
    }

    func showBookDetail() {
        showChapterPage { $0.pushBookDetail(chapters: $1) }
    }

    private func pushBookDetail(chapters: [Chapter]) {
        let detailViewController = ReaderBookDetailViewController(
            book: book,
            repository: repository,
            chapters: chapters,
            selectedChapterIndex: selectedChapterIndex(),
            bookmarkStore: bookmarkStore,
            coverMode: coverMode,
            onBookUpdated: { [weak self] updatedBook in
                guard let self else {
                    return
                }
                self.book = updatedBook
                self.menuView.configure(bookTitle: updatedBook.title)
                (self.activeContainer as? ReaderPageContainer)?.updateBookTitle(updatedBook.title)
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

    func showFilterRules(initialSource: String?) {
        guard settingsModel != nil, !sessionEnded, !repository.readerWrites.isSavingFilters(bookID: book.id) else { return }
        let filterViewController = ReaderFilterRulesViewController(
            bookID: book.id,
            repository: repository,
            rules: filterRules,
            initialSource: initialSource,
            prepareChange: prepareFilterRules
        )
        let writes = repository.readerWrites
        let bookID = book.id
        filterViewController.onErrorAfterReturn = { [weak self] error in
            writes.recordFilterFailure(error, bookID: bookID)
            self?.presentWriteFailureIfNeeded()
        }
        pushReaderPage(filterViewController)
    }

    // 编辑页持有试排所需的只读数据。退出阅读器后仍要完成已确认的校验和写入。
    var prepareFilterRules: ReaderFilterRulesViewController.PrepareChange {
        let record = recordForCurrentPage() ?? failedOpeningRecord
        let size = currentPaginationSize()
        let provider = chapterProvider
        let manager = PaibanManager(layout: layout, theme: theme)
        let returnsHeights = activePageMode == .scroll
        let failedRuleCount = failedOpeningRecord == nil ? 0 : filterRules.count
        return { [weak self] rules in
            guard let record, let size, let provider else { throw ReaderV2Error.layoutUnavailable }
            let index = record.chapterIndex
            var prepared: [Int: ReaderDivisionResult] = [:]
            // 首屏无法排版时允许逐条删除错误规则，恢复后继续正常校验。
            let blockedCount = self.map { $0.failedOpeningRecord == nil ? 0 : $0.filterRules.count } ?? failedRuleCount
            if rules.count >= blockedCount {
                let result = try await manager.divideChapter(at: index, provider: provider, filter: ReaderTextFilter(rules),
                    pageSize: size, returnsHeights: returnsHeights)
                guard !result.pages.isEmpty else { throw ReaderV2Error.pageUnavailable }
                prepared[index] = result
            }
            try Task.checkCancellation()
            return { [weak self, prepared] saved in
                guard let self, !self.sessionEnded else { return }
                let opening = self.pagination.opening
                let target = opening?.record ?? self.pendingModeRestoreRecord ?? self.recordForCurrentPage()
                    ?? self.failedOpeningRecord ?? record
                let reuse = self.layout == manager.layout && self.currentPaginationSize() == size
                    && (self.activePageMode == .scroll) == returnsHeights
                self.filterRules = saved
                if reuse { self.pagination.installLayout(prepared) }
                self.open(record: target, onSuccess: opening?.onSuccess)
            }
        }
    }

    func showPageTouchAreas() {
        guard settingsModel != nil, !sessionEnded else { return }
        let originalMap = readerSettings.touchAreaMap
        let viewController = ReaderPageTouchAreasViewController(settings: readerSettings,
            onStatusBarHiddenChange: { [weak self] hidden in
                guard let self else { return }
                // 阅读页离场的外观更新不能覆盖全屏九宫格的隐藏请求。
                isTouchAreasVisible = hidden
                onStatusBarHiddenChange(hidden || systemAppearanceController.prefersStatusBarHidden)
                setNeedsStatusBarAppearanceUpdate()
                navigationController?.setNeedsStatusBarAppearanceUpdate()
            }, onSave: { [weak self] settings in
                guard let self, settings.touchAreaMap != originalMap else { return }
                var next = self.readerSettings
                next.touchAreaMap = settings.touchAreaMap
                self.applyReaderSettings(next)
            })
        pushReaderPage(viewController)
    }

    private func jumpToAndReturnToReader(_ target: ReaderContentTarget) {
        let navigation = navigationController ?? (presentedViewController as? UINavigationController)
        guard let source = navigation?.topViewController, let record = progressBridge?.record(from: target) else { return }
        stopAutoReading(animated: false)
        setMenuVisible(false, animated: false)
        open(record: record, showsLoading: false) { [weak self, weak source, weak navigation] in
            // 排版期间用户可能已返回并打开别的页面，只收起发起这次跳转的辅助页。
            guard let self, let source, let navigation, navigation.topViewController === source,
                  navigation.transitionCoordinator == nil, navigation.presentedViewController == nil,
                  !navigation.isBeingDismissed else { return }
            self.closeReaderMenuOverlays(animated: false)
            if self.presentedViewController === navigation {
                navigation.dismiss(animated: true)
            } else if self.navigationController === navigation, let reader = self.navigationStackControllerForReader() {
                navigation.popToViewController(reader, animated: true)
            }
        }
    }

    func restoreReaderInteractivePopGesture() {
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

    func restoreSystemInteractivePopGesture() {
        guard let gesture = configuredInteractivePopGesture, gesture.delegate === self else { return }
        // 阅读页隐藏导航栏时需要自行处理触区冲突；独立页面交还系统原来的手势代理。
        gesture.delegate = systemInteractivePopDelegate
        gesture.isEnabled = true
    }

    func bindReaderGesturesToInteractivePopIfNeeded() {
        guard let gesture = navigationController?.interactivePopGestureRecognizer else {
            return
        }

        if let pageContainer = activeContainer as? ReaderPageContainer {
            pageContainer.prioritizeReturnGesture(gesture)
        } else if let scrollContainer = activeContainer as? ReaderScrollContainer {
            scrollContainer.prioritizeReturnGesture(gesture)
        }
    }

    func isReturningFromAuxiliaryPageDuringTransition() -> Bool {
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

    func scheduleNavigationBarHidingAfterAuxiliaryReturn() {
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

    func rememberReaderNavigation() {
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

    func navigationStackControllerForReader() -> UIViewController? {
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
}
