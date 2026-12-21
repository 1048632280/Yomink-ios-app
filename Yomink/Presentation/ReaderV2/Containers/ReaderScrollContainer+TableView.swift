import UIKit

extension ReaderScrollContainer: UITableViewDataSource, UITableViewDelegate {
    func numberOfSections(in tableView: UITableView) -> Int {
        sections.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard sections.indices.contains(section) else { return 0 }
        return sections[section].rows.count
    }

    private func row(at path: IndexPath) -> ReaderScrollSection.Row? {
        guard sections.indices.contains(path.section),
              sections[path.section].rows.indices.contains(path.row) else { return nil }
        return sections[path.section].rows[path.row]
    }

    func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        guard let row = row(at: indexPath) else { return UITableViewCell() }
        let cell = tableView.dequeueReusableCell(
            withIdentifier: ReaderScrollPageCell.reuseIdentifier,
            for: indexPath
        ) as! ReaderScrollPageCell
        cell.configure(attributedText: row.page.attributedText, pageModel: row.model, layout: layout, theme: theme)
        return cell
    }

    func tableView(
        _ tableView: UITableView,
        heightForRowAt indexPath: IndexPath
    ) -> CGFloat {
        guard let row = row(at: indexPath) else { return 0 }
        return max(row.page.usedHeight, 1)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // 自动阅读由节流后的时钟预取，避免 setContentOffset 每帧重复触发加载检查。
        guard suppressScrollCallbackDepth == 0,
              scrollView.isDragging || scrollView.isTracking || scrollView.isDecelerating else {
            return
        }
        let isMovingUp = scrollView.contentOffset.y < lastManualOffsetY
        lastManualOffsetY = scrollView.contentOffset.y
        notifyVisiblePageFromAutoRead()
        let topThreshold = -scrollView.adjustedContentInset.top + readableViewportHeight()
        if isMovingUp, scrollView.contentOffset.y <= topThreshold {
            _ = onLoadChapter?(-1)
        }
        maybeLoadMoreForAutoRead()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        cancelRestoration()
        cancelBoundaryRequest()
        lastManualOffsetY = scrollView.contentOffset.y
        onScrollBegan?()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate: Bool) {
        // 减速结束时手势已复位，先记下短章的拖动方向。
        draggedTowardStart = scrollView.panGestureRecognizer.translation(in: scrollView).y > 0
        if !willDecelerate { finishDragging() }
    }

    func scrollViewDidEndDecelerating(_: UIScrollView) {
        finishDragging()
    }

    private func finishDragging() {
        notifyVisiblePageIfNeeded(preferredPageModel: topVisiblePageModel(), allowsProgressChange: true)
        onManualScrollFinished?()
        loadChaptersNearViewport(towardStart: draggedTowardStart)
    }
}
