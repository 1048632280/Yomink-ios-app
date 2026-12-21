import UIKit

extension ReaderV2ViewController {

    @objc func pageTapGestureRecognized(_ recognizer: UITapGestureRecognizer) {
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
            goToAdjacentPage(delta: -1)
        case .menu:
            setMenuVisible(!menuView.isMenuVisible, animated: true)
        case .nextPage:
            menuView.setMoreMenuVisible(false, animated: true)
            goToAdjacentPage(delta: 1)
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
        return readerSettings.touchAreaMap[index]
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

            return readerSettings.edgeSwipeBackEnabled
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

    func goToChapter(delta: Int) {
        guard let currentPageModel else {
            return
        }
        let targetChapterIndex = currentPageModel.chapterIndex + delta
        guard chapters.indices.contains(targetChapterIndex) else {
            return
        }
        let record = ReaderRecord(chapterIndex: targetChapterIndex)
        menuView.setBarsVisible(
            top: false,
            bottom: true,
            floatingActions: false,
            animated: true
        )
        updateSystemAppearance()
        open(
            record: record,
            showsLoading: false,
            closesMenuOnSuccess: false
        )
    }

    func openProgressInCurrentChapter(_ progress: Double) {
        guard let currentPageModel else {
            return
        }
        stopAutoReading(animated: false)
        let record = ReaderRecord(
            chapterIndex: currentPageModel.chapterIndex,
            progress: ReaderPageModel.clampedProgress(progress),
            originalByteOffset: chapterOffset(
                chapterIndex: currentPageModel.chapterIndex,
                chapterProgress: progress
            )
        )
        open(record: record)
    }

    func toggleDarkMode() {
        var settings = readerSettings
        settings.theme = settings.theme == .dark ? lastLightTheme : .dark
        applyReaderSettings(settings)
    }

    func goToAdjacentPage(delta: Int, fromBoundarySwipe: Bool = false) {
        // 相对翻页必须基于已提交的版式，不能抢占首屏、重排或绝对跳转。
        guard isViewVisible, isApplicationActive, !sessionEnded, !isPreparingAutoRead, !isReflowingAutoRead, !isRestoringAutoReadMode,
              pagination.openingRecord == nil, pendingInitialRecord == nil,
              (activeContainer as? ReaderPageContainer)?.isTransitioning != true,
              let currentPageModel, let result = pagination.cache[currentPageModel.chapterIndex],
              result.pages.indices.contains(currentPageModel.pageIndex) else { return }
        if let scroll = activeContainer as? ReaderScrollContainer {
            scroll.scrollByPage(delta: delta)
            return
        }
        let generation = beginOpenOperation()
        let direction: ReaderPageTurnDirection = delta > 0 ? .forward : .reverse
        pagination.openTask = Task { [weak self] in
            guard let self else { return }
            do {
                let target = try await self.loadAdjacentPageModel(delta: delta)
                try Task.checkCancellation()
                guard self.pagination.generation == generation, self.isViewVisible, self.isApplicationActive,
                      self.currentPageModel == currentPageModel,
                      (self.activeContainer as? ReaderPageContainer)?.isTransitioning != true, let target else { return }
                // 点按与平移模式共用直接切页。只有手动滑到尚未加载的邻章时才补做卷页。
                if fromBoundarySwipe, !UIAccessibility.isReduceMotionEnabled,
                   let curl = self.activeContainer as? ReaderPageCurlContainer {
                    guard let page = self.makePageViewController(for: target) else { throw ReaderV2Error.pageUnavailable }
                    self.clearTextSelection()
                    curl.finishBoundarySwipe(to: page, direction: direction)
                    return
                }
                try self.display(
                    pageModel: target,
                    direction: direction,
                    savesProgressImmediately: false
                )
                self.closeReaderMenuOverlays(animated: true)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, self.pagination.generation == generation, self.isViewVisible,
                      self.isApplicationActive, self.currentPageModel == currentPageModel,
                      (self.activeContainer as? ReaderPageContainer)?.isTransitioning != true else { return }
                self.showError(error)
            }
        }
    }

    func closeReader() {
        clearTextSelection()
        stopAutoReading(animated: false, restoresEntryPageMode: false)
        finishNavigationRemoval()
    }

    func pageTurnCompleted(to pageModel: ReaderPageModel) {
        guard !sessionEnded, pagination.openingRecord == nil, pagination.cache[pageModel.chapterIndex] != nil else { return }
        // 翻页手势提交后，即使再滑回原页也不能执行先前的点按。保留共用的邻章预读。
        if activeTurnPageType != .verticalContinuous {
            if isPreparingAutoRead { cancelPendingAutoRead() }
            else { pagination.openTask?.cancel() }
        }
        clearTextSelection()
        if !autoReadController.isReading {
            closeReaderMenuOverlays(animated: true)
        }
        currentPageModel = pageModel
        updatePageStatus(pageModel)
        if activeTurnPageType == .verticalContinuous { schedulePaginationPrune() }
        else { prunePaginationCache() }
        if menuView.isMenuVisible { updateMenuState() }
        if activeTurnPageType == .verticalContinuous {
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
