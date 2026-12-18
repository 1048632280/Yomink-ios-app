import UIKit

extension ReaderScrollContainer: UITableViewDataSource, UITableViewDelegate {
    func numberOfSections(in tableView: UITableView) -> Int {
        sections.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[section].rows.count
    }

    func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(
            withIdentifier: ReaderScrollPageCell.reuseIdentifier,
            for: indexPath
        ) as! ReaderScrollPageCell
        let row = sections[indexPath.section].rows[indexPath.row]
        cell.configure(attributedText: row.page.attributedText, pageModel: row.model, layout: layout, theme: theme)
        return cell
    }

    func tableView(
        _ tableView: UITableView,
        heightForRowAt indexPath: IndexPath
    ) -> CGFloat {
        max(sections[indexPath.section].rows[indexPath.row].page.usedHeight, 1)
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
            onLoadPreviousChapter?()
        }
        maybeLoadMoreForAutoRead()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        cancelRestoration()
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

    func loadPreviousChapterNearTop() {
        if tableView.contentOffset.y <= -tableView.adjustedContentInset.top + readableViewportHeight() {
            onLoadPreviousChapter?()
        }
    }
}
