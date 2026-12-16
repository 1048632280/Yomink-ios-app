import UIKit

extension ReaderScrollContainer: UITableViewDataSource, UITableViewDelegate {
    func numberOfSections(in tableView: UITableView) -> Int {
        sections.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[section].items.count
    }

    func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(
            withIdentifier: ReaderScrollPageCell.reuseIdentifier,
            for: indexPath
        ) as? ReaderScrollPageCell ?? ReaderScrollPageCell(
            style: .default,
            reuseIdentifier: ReaderScrollPageCell.reuseIdentifier
        )
        let section = sections[indexPath.section]
        cell.configure(
            attributedText: section.items[indexPath.row],
            pageModel: section.pageModels[indexPath.row],
            layout: layout,
            theme: theme,
            chapterTitle: section.title,
            bookTitle: section.bookTitle,
            fullProgress: section.fullProgresses.indices.contains(indexPath.row)
                ? section.fullProgresses[indexPath.row]
                : 0,
            widgetVisibility: widgetVisibility
        )
        return cell
    }

    func tableView(
        _ tableView: UITableView,
        heightForRowAt indexPath: IndexPath
    ) -> CGFloat {
        let section = sections[indexPath.section]
        guard section.heights.indices.contains(indexPath.row) else {
            return max(tableView.bounds.height, 1)
        }
        return max(section.heights[indexPath.row], 1)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // 自动阅读由节流后的时钟预取，避免 setContentOffset 每帧重复触发加载检查。
        guard suppressScrollCallbackDepth == 0, !isAnimatingProgrammaticScroll,
              scrollView.isDragging || scrollView.isTracking || scrollView.isDecelerating else {
            return
        }
        let isMovingUp = scrollView.contentOffset.y < lastManualOffsetY
        lastManualOffsetY = scrollView.contentOffset.y
        notifyVisiblePageFromAutoRead()
        let topThreshold = -scrollView.adjustedContentInset.top + readableViewportHeight()
        if isMovingUp, scrollView.contentOffset.y <= topThreshold {
            onLoadPreviousChapter?()
        }
        maybeLoadMoreForAutoRead()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        stopProgrammaticScroll()
        flushDeferredTableUpdates()
        cancelPendingPageStep()
        lastManualOffsetY = scrollView.contentOffset.y
        onScrollBegan?()
    }

    func scrollViewDidEndDragging(_: UIScrollView, willDecelerate: Bool) {
        guard !willDecelerate else { return }
        notifyVisiblePageIfNeeded(
            preferredPageModel: topVisiblePageModel(),
            allowsProgressChange: true
        )
        onManualScrollFinished?()
        loadPreviousChapterNearTop()
    }

    func scrollViewDidEndDecelerating(_: UIScrollView) {
        notifyVisiblePageIfNeeded(
            preferredPageModel: topVisiblePageModel(),
            allowsProgressChange: true
        )
        onManualScrollFinished?()
        loadPreviousChapterNearTop()
    }

    private func loadPreviousChapterNearTop() {
        if tableView.contentOffset.y <= -tableView.adjustedContentInset.top + readableViewportHeight() {
            onLoadPreviousChapter?()
        }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard suppressScrollCallbackDepth == 0, isAnimatingProgrammaticScroll,
              !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating,
              let target = programmaticScrollTarget,
              abs(tableView.contentOffset.y - target.y) <= 1 / max(view.window?.screen.scale ?? UIScreen.main.scale, 1) else { return }
        isAnimatingProgrammaticScroll = false
        programmaticScrollTarget = nil
        flushDeferredTableUpdates()
        notifyVisiblePageIfNeeded(preferredPageModel: topVisiblePageModel(), allowsProgressChange: true)
        onManualScrollFinished?()
        loadChaptersNearViewport()
    }
}
