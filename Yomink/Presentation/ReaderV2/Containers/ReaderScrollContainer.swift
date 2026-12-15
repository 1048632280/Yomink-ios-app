import UIKit

struct ReaderScrollSection {
    var chapterIndex: Int
    var title: String
    var timestamp: Date
    var items: [NSAttributedString]
    var heights: [CGFloat]
    var pageModels: [ReaderPageModel]
    var fullProgresses: [Double]
    var sourceRanges: [NSRange] = []
    var sourceLengths: [Int] = []
    var bookTitle: String = ""
    var positionMap: FilteredReaderText? = nil
    var chapterByteLength: Int = 0
}

@MainActor
final class ReaderScrollContainer: UIViewController, ReaderContainerProtocol {
    private let backgroundPageView = ReaderPageBackgroundView(frame: .zero)
    let tableView = UITableView(frame: .zero, style: .plain)
    let headerOverlayView = ReaderPageBackgroundView(frame: .zero)
    let bottomOverlayView = ReaderPageBackgroundView(frame: .zero)
    let chapterTitleLabel = UILabel()
    let bottomWidgetView = ReaderBottomWidgetView()

    private(set) var sections: [ReaderScrollSection] = []
    private(set) var currentPageModel: ReaderPageModel?
    private var layout = ReaderLayout.notchedPhone
    private var theme = ReaderTheme.standard
    private var widgetVisibility = ReaderSettings.WidgetVisibility.default
    private var suppressScrollCallbackDepth = 0
    private var isAnimatingProgrammaticScroll = false
    private var programmaticScrollTarget: CGPoint?
    private var deferredTableUpdates: [() -> Void] = []
    private var pendingPageStep: (delta: Int, animated: Bool)?
    private var lastManualOffsetY: CGFloat = 0
    private var pageStepGeneration = 0
    private var lastTableInsets = UIEdgeInsets.zero
    private weak var prioritizedReturnGesture: UIGestureRecognizer?

    var makePageController: (@MainActor (ReaderPageModel) -> ReaderPageViewController?)?
    var adjacentPageModel: (@MainActor (ReaderPageModel, Int) -> ReaderPageModel?)?
    var onPageTurnCompleted: (@MainActor (ReaderPageModel) -> Void)?
    var onLoadPreviousChapter: (() -> Void)?
    var onLoadNextChapter: (() -> Void)?
    var onScrollBegan: (() -> Void)?
    var onManualScrollFinished: (() -> Void)?

    var turnPageType: ReaderTurnPageType {
        .verticalContinuous
    }

    var viewController: UIViewController {
        self
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureTableView()
        configureWidgets()
        updateWidgetAppearance()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateWidgetFrames()
        updateTableInsets()
    }

    func reload(
        sections: [ReaderScrollSection],
        layout: ReaderLayout,
        theme: ReaderTheme,
        widgetVisibility: ReaderSettings.WidgetVisibility = .default,
        preservesVisualPosition: Bool = false
    ) {
        cancelPendingPageStep()
        stopProgrammaticScroll()
        deferredTableUpdates.removeAll()
        let anchor = preservesVisualPosition ? visualAnchor() : nil
        suppressScrollCallbackDepth += 1
        defer { suppressScrollCallbackDepth -= 1 }

        self.sections = sections
        self.layout = layout
        self.theme = theme
        self.widgetVisibility = widgetVisibility
        view.backgroundColor = theme.backgroundColor
        backgroundPageView.apply(theme: theme)
        headerOverlayView.apply(theme: theme)
        bottomOverlayView.apply(theme: theme)
        tableView.backgroundColor = .clear
        tableView.layer.mask = nil
        updateWidgetAppearance()
        updateTableInsets()
        tableView.reloadData()
        tableView.layoutIfNeeded()

        restoreVisualAnchor(anchor)
        updateCurrentWidgetContent()
    }

    func appendSections(
        _ newSections: [ReaderScrollSection],
        completion: (() -> Void)? = nil
    ) {
        if isAnimatingProgrammaticScroll {
            deferredTableUpdates.append { [weak self] in self?.appendSections(newSections, completion: completion) }
            return
        }
        guard newSections.isEmpty == false else {
            completion?()
            return
        }
        suppressScrollCallbackDepth += 1
        defer { suppressScrollCallbackDepth -= 1 }
        let start = sections.count
        UIView.performWithoutAnimation {
            tableView.beginUpdates()
            sections.append(contentsOf: newSections)
            tableView.insertSections(
                IndexSet(integersIn: start..<(start + newSections.count)), with: .none
            )
            tableView.endUpdates()
            updateTableInsets()
            tableView.layoutIfNeeded()
        }
        updateCurrentWidgetContent()
        completion?()
        resumePendingPageStep()
    }

    func prependSections(
        _ newSections: [ReaderScrollSection],
        completion: (() -> Void)? = nil
    ) {
        if isAnimatingProgrammaticScroll {
            deferredTableUpdates.append { [weak self] in self?.prependSections(newSections, completion: completion) }
            return
        }
        guard newSections.isEmpty == false else {
            completion?()
            return
        }
        let anchor = visualAnchor()
        suppressScrollCallbackDepth += 1
        defer { suppressScrollCallbackDepth -= 1 }
        UIView.performWithoutAnimation {
            tableView.beginUpdates()
            sections.insert(contentsOf: newSections, at: 0)
            tableView.insertSections(IndexSet(integersIn: 0..<newSections.count), with: .none)
            tableView.endUpdates()
            updateTableInsets()
            restoreVisualAnchor(anchor)
            tableView.layoutIfNeeded()
        }
        updateCurrentWidgetContent()
        completion?()
        resumePendingPageStep()
    }

    var visibleChapterIndexes: Set<Int> {
        Set((tableView.indexPathsForVisibleRows ?? []).compactMap { indexPath in
            sections.indices.contains(indexPath.section) ? sections[indexPath.section].chapterIndex : nil
        })
    }

    func retainChapters(_ chapterIndexes: Set<Int>) {
        if isAnimatingProgrammaticScroll {
            deferredTableUpdates.append { [weak self] in self?.retainChapters(chapterIndexes) }
            return
        }
        let chapterIndexes = chapterIndexes.union(visibleChapterIndexes)
        let removedIndexes = IndexSet(sections.indices.filter {
            !chapterIndexes.contains(sections[$0].chapterIndex)
        })
        guard !removedIndexes.isEmpty else {
            return
        }
        let anchor = visualAnchor()
        suppressScrollCallbackDepth += 1
        defer { suppressScrollCallbackDepth -= 1 }
        // 只删除离屏章节，保留可见单元格及其 CoreText 排版，避免整表重建造成卡顿。
        UIView.performWithoutAnimation {
            tableView.beginUpdates()
            sections.removeAll { !chapterIndexes.contains($0.chapterIndex) }
            tableView.deleteSections(removedIndexes, with: .none)
            tableView.endUpdates()
            restoreVisualAnchor(anchor)
            tableView.layoutIfNeeded()
        }
        updateCurrentWidgetContent()
    }

    private struct VisualAnchor {
        let chapterIndex: Int
        let pageIndex: Int
        let offset: CGPoint
    }

    private func visualAnchor() -> VisualAnchor? {
        guard let indexPath = (tableView.indexPathsForVisibleRows ?? []).min(by: {
            $0.section == $1.section ? $0.row < $1.row : $0.section < $1.section
        }), sections.indices.contains(indexPath.section),
           sections[indexPath.section].pageModels.indices.contains(indexPath.row) else {
            return nil
        }
        let model = sections[indexPath.section].pageModels[indexPath.row]
        return VisualAnchor(
            chapterIndex: model.chapterIndex,
            pageIndex: model.pageIndex,
            offset: CGPoint(
                x: tableView.contentOffset.x,
                y: tableView.contentOffset.y - tableView.rectForRow(at: indexPath).minY
            )
        )
    }

    private func restoreVisualAnchor(_ anchor: VisualAnchor?) {
        guard let anchor,
              let section = sections.firstIndex(where: { $0.chapterIndex == anchor.chapterIndex }),
              let row = sections[section].pageModels.firstIndex(where: { $0.pageIndex == anchor.pageIndex }) else {
            return
        }
        // 使用同一行的局部偏移，顶部插入、底部追加和淘汰章节都不会改变阅读位置。
        let rowRect = tableView.rectForRow(at: IndexPath(row: row, section: section))
        setScrollOffset(
            clampedContentOffset(CGPoint(x: anchor.offset.x, y: rowRect.minY + anchor.offset.y)),
            animated: false
        )
    }

    func display(
        pageModel: ReaderPageModel,
        pageController _: ReaderPageViewController,
        direction _: ReaderPageTurnDirection,
        animated: Bool
    ) {
        cancelPendingPageStep()
        stopProgrammaticScroll()
        flushDeferredTableUpdates()
        loadViewIfNeeded()
        view.layoutIfNeeded()
        currentPageModel = pageModel
        updateCurrentWidgetContent()
        guard !tableView.bounds.isEmpty,
              let indexPath = indexPath(for: pageModel) else {
            return
        }

        suppressScrollCallbackDepth += 1
        defer { suppressScrollCallbackDepth -= 1 }
        tableView.layoutIfNeeded()
        let rowRect = tableView.rectForRow(at: indexPath)
        let targetOffset = clampedContentOffset(
            CGPoint(
                x: tableView.contentOffset.x,
                y: rowRect.minY - tableView.adjustedContentInset.top
            )
        )
        // 先让目标行进入可见区域，再按原文字节锚点恢复到对应文本行。
        setScrollOffset(targetOffset, animated: false)
        tableView.layoutIfNeeded()
        var finalOffset = targetOffset
        if let byteOffset = pageModel.originalByteOffset,
           let map = sections[indexPath.section].positionMap,
           sections[indexPath.section].sourceRanges.indices.contains(indexPath.row),
           let cell = tableView.cellForRow(at: indexPath) as? ReaderScrollPageCell {
            let range = sections[indexPath.section].sourceRanges[indexPath.row]
            let location = map.displayUTF16Index(containingOriginalByteOffset: byteOffset)
            let localIndex = min(max(location - range.location, 0), max(range.length - 1, 0))
            cell.layoutIfNeeded()
            // 切片开头保留行顶定位；选区矩形带高亮扩边，不能拿它把视口推回上一切片。
            if localIndex > 0, let textRect = cell.textView.textRects(for: NSRange(location: localIndex, length: 1)).first {
                let tableRect = cell.textView.convert(textRect, to: tableView)
                let anchoredOffset = CGPoint(
                    x: targetOffset.x,
                    y: max(targetOffset.y, tableRect.minY - tableView.adjustedContentInset.top)
                )
                finalOffset = clampedContentOffset(anchoredOffset)
            }
        }
        let animates = animated && abs(tableView.contentOffset.y - finalOffset.y) > 0.5
        setScrollOffset(finalOffset, animated: animates)
    }

    // 同步位置修正会终止动画；回调抑制独立计数，不能在退出同步更新时恢复旧动画状态。
    private func setScrollOffset(_ offset: CGPoint, animated: Bool) {
        stopProgrammaticScroll()
        if animated {
            isAnimatingProgrammaticScroll = true
            programmaticScrollTarget = offset
        }
        tableView.setContentOffset(offset, animated: animated)
    }

    private func stopProgrammaticScroll() {
        let wasAnimating = isAnimatingProgrammaticScroll
        isAnimatingProgrammaticScroll = false
        programmaticScrollTarget = nil
        if wasAnimating {
            suppressScrollCallbackDepth += 1
            tableView.setContentOffset(tableView.contentOffset, animated: false)
            suppressScrollCallbackDepth -= 1
        }
    }

    private func flushDeferredTableUpdates() {
        let updates = deferredTableUpdates
        deferredTableUpdates.removeAll()
        updates.forEach { $0() }
    }

    private func loadChaptersNearViewport() {
        maybeLoadMoreForAutoRead()
        loadPreviousChapterNearTop()
    }

    func cancelPendingPageStep() {
        pageStepGeneration += 1
        pendingPageStep = nil
    }

    // 点击翻屏按可读视口移动并保留一行重叠，不能用内部切片高度代替屏幕高度。
    func scrollByPage(delta: Int, animated: Bool) {
        cancelPendingPageStep()
        stopProgrammaticScroll()
        flushDeferredTableUpdates()
        let overlap = max(1, layout.fontSize + max(0, layout.lineSpacing))
        let distance = max(1, readableViewportHeight() - overlap)
        let target = clampedContentOffset(CGPoint(x: tableView.contentOffset.x,
            y: tableView.contentOffset.y + (delta > 0 ? distance : -distance)))
        if abs(target.y - tableView.contentOffset.y) <= 0.5 {
            let canLoad = delta > 0
                ? (sections.last.map { $0.chapterIndex + 1 < ($0.pageModels.last?.chapterCount ?? 0) } ?? false)
                : (sections.first.map { $0.chapterIndex > 0 } ?? false)
            guard canLoad else { return }
            pendingPageStep = (delta, animated)
            if delta > 0 { onLoadNextChapter?() } else { onLoadPreviousChapter?() }
            return
        }
        setScrollOffset(target, animated: animated)
        if !animated {
            notifyVisiblePageFromAutoRead()
            onManualScrollFinished?()
        }
        if !animated { loadChaptersNearViewport() }
    }

    private func resumePendingPageStep() {
        guard let step = pendingPageStep else { return }
        let generation = pageStepGeneration
        // append/prepend 的同步保护结束后再发页码与保存通知。
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pageStepGeneration == generation,
                  !self.tableView.isTracking, !self.tableView.isDragging else { return }
            self.scrollByPage(delta: step.delta, animated: step.animated)
        }
    }

    func apply(theme: ReaderTheme) {
        self.theme = theme
        view.backgroundColor = theme.backgroundColor
        backgroundPageView.apply(theme: theme)
        tableView.backgroundColor = .clear
        tableView.visibleCells.forEach { cell in
            cell.backgroundColor = .clear
            (cell as? ReaderScrollPageCell)?.apply(theme: theme)
        }
        headerOverlayView.apply(theme: theme)
        bottomOverlayView.apply(theme: theme)
        updateWidgetAppearance()
    }

    func updateWidgetVisibility(_ visibility: ReaderSettings.WidgetVisibility) {
        if isAnimatingProgrammaticScroll {
            deferredTableUpdates.append { [weak self] in self?.updateWidgetVisibility(visibility) }
            return
        }
        guard visibility != widgetVisibility else { return }
        // 只改变上下覆盖层和阅读 inset，不重载正文，也不跳到分页切片开头。
        let anchor = visualAnchor()
        suppressScrollCallbackDepth += 1
        defer { suppressScrollCallbackDepth -= 1 }
        widgetVisibility = visibility
        updateWidgetAppearance()
        updateTableInsets()
        tableView.layoutIfNeeded()
        restoreVisualAnchor(anchor)
    }

    func indexPath(for pageModel: ReaderPageModel) -> IndexPath? {
        for sectionIndex in sections.indices {
            let section = sections[sectionIndex]
            guard section.chapterIndex == pageModel.chapterIndex else {
                continue
            }
            if let row = section.pageModels.firstIndex(where: {
                $0.chapterIndex == pageModel.chapterIndex && $0.pageIndex == pageModel.pageIndex
            }) {
                return IndexPath(row: row, section: sectionIndex)
            }
        }
        return nil
    }

    func visiblePageModel() -> ReaderPageModel? {
        let anchorPoint = CGPoint(
            x: tableView.bounds.midX,
            y: tableView.contentOffset.y
                + tableView.adjustedContentInset.top
                + readableViewportHeight() * 0.48
        )
        let target = tableView.indexPathForRow(at: anchorPoint)
            ?? (tableView.indexPathsForVisibleRows ?? []).sorted {
                if $0.section == $1.section {
                    return $0.row < $1.row
                }
                return $0.section < $1.section
            }.first

        guard let target,
              sections.indices.contains(target.section),
              sections[target.section].pageModels.indices.contains(target.row) else {
            return currentPageModel
        }
        let pageModel = sections[target.section].pageModels[target.row]
        guard pageModel.isNormal else {
            return currentPageModel?.isNormal == true ? currentPageModel : nil
        }
        return pageModel
    }

    func topVisiblePageModel() -> ReaderPageModel? {
        guard isViewLoaded,
              tableView.bounds.width > 0,
              tableView.bounds.height > 0 else {
            return visiblePageModel()
        }

        guard let target = topVisibleIndexPath() else {
            return visiblePageModel()
        }
        let rect = tableView.rectForRow(at: target)
        let topY = tableView.contentOffset.y + tableView.adjustedContentInset.top + 1
        let localY = min(max(topY - rect.minY, 0), max(rect.height - 1, 0))
        return anchoredPageModel(at: target, localY: localY) ?? visiblePageModel()
    }

    func topVisibleOriginalByteRange(for model: ReaderPageModel? = nil) -> Range<Int>? {
        guard let indexPath = topVisibleIndexPath(),
              sections.indices.contains(indexPath.section),
              let cell = tableView.cellForRow(at: indexPath) as? ReaderScrollPageCell else { return nil }
        let section = sections[indexPath.section]
        guard section.sourceRanges.indices.contains(indexPath.row),
              let map = section.positionMap,
              let model = model ?? topVisiblePageModel(), model.chapterIndex == section.chapterIndex,
              let offset = model.originalByteOffset else { return nil }
        let displayIndex = map.displayUTF16Index(containingOriginalByteOffset: offset)
        cell.layoutIfNeeded()
        guard let range = cell.textView.textLineRange(containingUTF16Index: displayIndex - section.sourceRanges[indexPath.row].location) else { return nil }
        let start = section.sourceRanges[indexPath.row].location + range.location
        let end = start + range.length
        let lower = map.originalByteOffset(atDisplayUTF16Index: start)
        let upper = map.originalByteOffset(atDisplayUTF16Index: end)
        return lower..<max(upper, lower + 1)
    }

    private func topVisibleIndexPath(skipsChapterSpacing: Bool = true) -> IndexPath? {
        let topY = tableView.contentOffset.y + tableView.adjustedContentInset.top + 1
        let target = tableView.indexPathForRow(at: CGPoint(x: tableView.bounds.midX, y: topY))
            ?? (tableView.indexPathsForVisibleRows ?? []).filter {
                tableView.rectForRow(at: $0).maxY >= topY
            }.min {
                $0.section == $1.section ? $0.row < $1.row : $0.section < $1.section
            }
        guard skipsChapterSpacing, let target, sections.indices.contains(target.section),
              target.row == sections[target.section].pageModels.count - 1,
              sections[target.section].positionMap != nil,
              sections.indices.contains(target.section + 1),
              !sections[target.section + 1].pageModels.isEmpty,
              let cell = tableView.cellForRow(at: target) as? ReaderScrollPageCell else { return target }
        let next = IndexPath(row: 0, section: target.section + 1)
        // 仅跨过章末真实文字且下一章已在视口内时跳过留白，不用固定的六行高度猜测。
        guard tableView.rectForRow(at: next).minY < tableView.contentOffset.y + tableView.bounds.height - tableView.adjustedContentInset.bottom else { return target }
        cell.layoutIfNeeded()
        guard let bottom = cell.textView.lastTextLineBottom else { return target }
        let textBottom = cell.textView.convert(CGPoint(x: 0, y: bottom), to: tableView).y
        return topY > textBottom ? next : target
    }

    func notifyVisiblePageFromAutoRead() {
        // 页码通知只查行模型；字节级正文锚点留到保存/退出时计算。
        guard let indexPath = topVisibleIndexPath(skipsChapterSpacing: false),
              sections.indices.contains(indexPath.section),
              sections[indexPath.section].pageModels.indices.contains(indexPath.row) else {
            return
        }
        notifyVisiblePageIfNeeded(
            preferredPageModel: sections[indexPath.section].pageModels[indexPath.row]
        )
    }

    func maybeLoadMoreForAutoRead() {
        guard tableView.contentSize.height > 0 else {
            return
        }
        let maxOffsetY = max(
            -tableView.adjustedContentInset.top,
            tableView.contentSize.height
                + tableView.adjustedContentInset.bottom
                - tableView.bounds.height
        )
        let threshold = maxOffsetY - tableView.bounds.height * 2.5
        if tableView.contentOffset.y >= threshold {
            onLoadNextChapter?()
        }
    }

    func selectableTextView(
        at location: CGPoint,
        from coordinateView: UIView
    ) -> TextReadView? {
        let tableLocation = tableView.convert(location, from: coordinateView)
        guard let indexPath = tableView.indexPathForRow(at: tableLocation),
              let cell = tableView.cellForRow(at: indexPath) as? ReaderScrollPageCell else {
            return nil
        }

        let textLocation = cell.textView.convert(location, from: coordinateView)
        guard cell.textView.bounds.contains(textLocation) else {
            return nil
        }
        return cell.textView
    }

    func prioritizeReturnGesture(_ returnGesture: UIGestureRecognizer) {
        guard prioritizedReturnGesture !== returnGesture else {
            return
        }

        prioritizedReturnGesture = returnGesture
        tableView.panGestureRecognizer.require(toFail: returnGesture)
    }

    private func configureTableView() {
        view.backgroundColor = theme.backgroundColor
        backgroundPageView.translatesAutoresizingMaskIntoConstraints = false
        backgroundPageView.apply(theme: theme)
        tableView.translatesAutoresizingMaskIntoConstraints = false
        tableView.separatorStyle = .none
        tableView.backgroundColor = .clear
        tableView.isOpaque = false
        tableView.showsVerticalScrollIndicator = false
        tableView.scrollsToTop = false
        tableView.contentInsetAdjustmentBehavior = .never
        tableView.estimatedRowHeight = 0
        tableView.estimatedSectionHeaderHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.dataSource = self
        tableView.delegate = self
        tableView.register(
            ReaderScrollPageCell.self,
            forCellReuseIdentifier: ReaderScrollPageCell.reuseIdentifier
        )
        view.addSubview(backgroundPageView)
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            backgroundPageView.topAnchor.constraint(equalTo: view.topAnchor),
            backgroundPageView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backgroundPageView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backgroundPageView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func configureWidgets() {
        headerOverlayView.backgroundColor = .clear
        headerOverlayView.apply(theme: theme)
        headerOverlayView.isUserInteractionEnabled = false
        bottomOverlayView.backgroundColor = .clear
        bottomOverlayView.apply(theme: theme)
        bottomOverlayView.isUserInteractionEnabled = false
        chapterTitleLabel.backgroundColor = .clear
        chapterTitleLabel.textAlignment = .left
        chapterTitleLabel.font = ReaderPageWidgetLayout.font
        chapterTitleLabel.numberOfLines = 1
        chapterTitleLabel.lineBreakMode = .byTruncatingTail
        chapterTitleLabel.isUserInteractionEnabled = false
        bottomWidgetView.isUserInteractionEnabled = false
        view.addSubview(headerOverlayView)
        view.addSubview(bottomOverlayView)
        view.addSubview(chapterTitleLabel)
        view.addSubview(bottomWidgetView)
    }

    private func updateWidgetFrames() {
        let titleFrame = ReaderPageWidgetLayout.titleFrame(
            screenSize: view.bounds.size,
            layout: layout
        )
        let topInset = topReadingInset()
        let bottomInset = bottomReadingInset()
        headerOverlayView.frame = CGRect(
            x: 0,
            y: 0,
            width: view.bounds.width,
            height: topInset
        )
        chapterTitleLabel.frame = titleFrame
        bottomWidgetView.frame = ReaderPageWidgetLayout.bottomFrame(
            screenSize: view.bounds.size,
            layout: layout
        )
        bottomOverlayView.frame = CGRect(
            x: 0,
            y: max(0, view.bounds.height - bottomInset),
            width: view.bounds.width,
            height: bottomInset
        )
        bottomWidgetView.updateWidgetLayout(
            screenSize: bottomWidgetView.bounds.size,
            layoutConfig: layout
        )
    }

    private func updateTableInsets() {
        let topInset = topReadingInset()
        let bottomInset = bottomReadingInset()
        let insets = UIEdgeInsets(top: topInset, left: 0, bottom: bottomInset, right: 0)
        guard insets != lastTableInsets else {
            return
        }
        tableView.contentInset = insets
        tableView.scrollIndicatorInsets = insets
        lastTableInsets = insets
    }

    static func readingInsets(in size: CGSize, layout: ReaderLayout, visibility: ReaderSettings.WidgetVisibility) -> UIEdgeInsets {
        let top = visibility.chapterTitle
            ? max(layout.topMargin, ReaderPageWidgetLayout.titleFrame(screenSize: size, layout: layout).maxY)
            : layout.topMargin
        let hasBottomWidget = visibility.time || visibility.batteryIcon || visibility.batteryPercentage
            || visibility.chapterPageProgress || visibility.globalProgress
        let bottom = hasBottomWidget
            ? max(layout.bottomMargin, size.height - ReaderPageWidgetLayout.bottomFrame(screenSize: size, layout: layout).minY)
            : layout.bottomMargin
        return UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
    }

    private func topReadingInset() -> CGFloat {
        Self.readingInsets(in: view.bounds.size, layout: layout, visibility: widgetVisibility).top
    }

    private func bottomReadingInset() -> CGFloat {
        Self.readingInsets(in: view.bounds.size, layout: layout, visibility: widgetVisibility).bottom
    }

    var isAtContentEnd: Bool {
        let bottom = max(-tableView.adjustedContentInset.top,
            tableView.contentSize.height + tableView.adjustedContentInset.bottom - tableView.bounds.height)
        return tableView.contentSize.height > 0 && tableView.contentOffset.y >= bottom - 0.5
    }

    /// 自然触底时，短末页虽不在屏幕顶部，完整可见就应保留末页而非上一页的锚点。
    func fullyVisibleLastPageModel() -> ReaderPageModel? {
        guard let section = sections.last, let model = section.pageModels.last,
              model.chapterIndex == model.chapterCount - 1, model.pageIndex == model.pageCount - 1 else { return nil }
        let path = IndexPath(row: section.pageModels.count - 1, section: sections.count - 1)
        let rect = tableView.rectForRow(at: path)
        let top = tableView.contentOffset.y + tableView.adjustedContentInset.top
        let bottom = tableView.contentOffset.y + tableView.bounds.height - tableView.adjustedContentInset.bottom
        return rect.minY >= top - 0.5 && rect.maxY <= bottom + 0.5 ? model : nil
    }

    private func readableViewportHeight() -> CGFloat {
        max(
            1,
            tableView.bounds.height
                - tableView.adjustedContentInset.top
                - tableView.adjustedContentInset.bottom
        )
    }

    private func updateWidgetAppearance() {
        chapterTitleLabel.textColor = theme.headerColor
        chapterTitleLabel.font = ReaderPageWidgetLayout.font
        chapterTitleLabel.isHidden = !widgetVisibility.chapterTitle
        bottomWidgetView.updateTheme(headerColor: theme.headerColor)
        bottomWidgetView.updateFont(ReaderPageWidgetLayout.font)
        bottomWidgetView.updateSettings(
            showTime: widgetVisibility.time,
            showBatteryView: widgetVisibility.batteryIcon,
            showBatteryLabel: widgetVisibility.batteryPercentage,
            showChapterTitle: widgetVisibility.chapterTitle,
            showPageProgress: widgetVisibility.chapterPageProgress,
            showFullProgress: widgetVisibility.globalProgress
        )
        updateCurrentWidgetContent()
        updateWidgetFrames()
    }

    private func updateCurrentWidgetContent() {
        guard let pageModel = currentPageModel,
              let section = section(forChapterAt: pageModel.chapterIndex) else {
            chapterTitleLabel.text = nil
            bottomWidgetView.updateContent(
                chapterTitle: "",
                pageIndex: 0,
                pageCount: 1,
                fullProgress: 0
            )
            return
        }

        let fullProgress = section.fullProgresses.indices.contains(pageModel.pageIndex)
            ? section.fullProgresses[pageModel.pageIndex]
            : 0
        chapterTitleLabel.text = ReaderPageWidgetLayout.headerTitle(
            bookTitle: section.bookTitle,
            chapterTitle: section.title,
            pageIndex: pageModel.pageIndex,
            prefersBookTitleOnFirstPage: false
        )
        bottomWidgetView.updateContent(
            chapterTitle: section.title,
            pageIndex: pageModel.pageIndex,
            pageCount: pageModel.pageCount,
            fullProgress: fullProgress
        )
    }

    private func section(forChapterAt chapterIndex: Int) -> ReaderScrollSection? {
        sections.first { $0.chapterIndex == chapterIndex }
    }

    private func anchoredPageModel(
        at indexPath: IndexPath,
        localY: CGFloat
    ) -> ReaderPageModel? {
        guard sections.indices.contains(indexPath.section) else {
            return nil
        }
        let section = sections[indexPath.section]
        guard section.pageModels.indices.contains(indexPath.row) else {
            return nil
        }

        let baseModel = section.pageModels[indexPath.row]
        guard baseModel.isNormal else {
            return currentPageModel?.isNormal == true ? currentPageModel : nil
        }

        let sourceRange = section.sourceRanges.indices.contains(indexPath.row)
            ? section.sourceRanges[indexPath.row]
            : NSRange(location: 0, length: 0)
        let sourceLength = section.sourceLengths.indices.contains(indexPath.row)
            ? section.sourceLengths[indexPath.row]
            : 0
        guard sourceLength > 0,
              sourceRange.length > 0 else {
            return baseModel
        }

        let sourceLocation = sourceLocationFromVisibleCell(
            at: indexPath,
            sourceRange: sourceRange,
            localY: localY
        ) ?? fallbackSourceLocation(
            sourceRange: sourceRange,
            rowHeight: max(tableView.rectForRow(at: indexPath).height, 1),
            localY: localY
        )
        let originalOffset = section.positionMap?.originalByteOffset(atDisplayUTF16Index: sourceLocation)
        let progress = ReaderPageModel.clampedProgress(
            originalOffset.map { Double($0) / Double(max(section.chapterByteLength, 1)) }
                ?? Double(sourceLocation) / Double(sourceLength)
        )
        return ReaderPageModel(
            chapterCount: baseModel.chapterCount,
            chapterIndex: baseModel.chapterIndex,
            pageCount: baseModel.pageCount,
            pageIndex: baseModel.pageIndex,
            chapterProgress: progress,
            usesPageIndex: false,
            pageStatus: baseModel.pageStatus,
            originalByteOffset: originalOffset
        )
    }

    private func sourceLocationFromVisibleCell(
        at indexPath: IndexPath,
        sourceRange: NSRange,
        localY: CGFloat
    ) -> Int? {
        guard let cell = tableView.cellForRow(at: indexPath) as? ReaderScrollPageCell else {
            return nil
        }
        cell.layoutIfNeeded()

        let textView = cell.textView
        let localPointInCell = CGPoint(x: cell.bounds.midX, y: localY)
        let startPoint = textView.convert(localPointInCell, from: cell)
        guard let localIndex = textView.textLineStart(atOrBelow: startPoint.y) else { return nil }
        return sourceRange.location + min(max(localIndex, 0), max(sourceRange.length - 1, 0))
    }

    private func fallbackSourceLocation(
        sourceRange: NSRange,
        rowHeight: CGFloat,
        localY: CGFloat
    ) -> Int {
        let fraction = min(max(localY / max(rowHeight, 1), 0), 1)
        let offset = Int((Double(sourceRange.length) * Double(fraction)).rounded(.down))
        return sourceRange.location + min(max(offset, 0), max(sourceRange.length - 1, 0))
    }

    private func notifyVisiblePageIfNeeded(
        preferredPageModel: ReaderPageModel? = nil,
        allowsProgressChange: Bool = false
    ) {
        guard suppressScrollCallbackDepth == 0, !isAnimatingProgrammaticScroll,
              let pageModel = preferredPageModel ?? visiblePageModel(),
              pageModel.isNormal,
              shouldNotifyVisiblePage(
                  pageModel,
                  currentPageModel,
                  allowsProgressChange: allowsProgressChange
              ) else {
            return
        }
        currentPageModel = pageModel
        updateCurrentWidgetContent()
        onPageTurnCompleted?(pageModel)
    }

    private func shouldNotifyVisiblePage(
        _ pageModel: ReaderPageModel,
        _ currentPageModel: ReaderPageModel?,
        allowsProgressChange: Bool
    ) -> Bool {
        guard let currentPageModel else {
            return true
        }
        if allowsProgressChange {
            return pageModel != currentPageModel
        }
        return !isSameVisiblePage(pageModel, currentPageModel)
    }

    private func isSameVisiblePage(
        _ lhs: ReaderPageModel,
        _ rhs: ReaderPageModel?
    ) -> Bool {
        guard let rhs else {
            return false
        }
        return lhs.chapterIndex == rhs.chapterIndex
            && lhs.pageIndex == rhs.pageIndex
            && lhs.pageStatus == rhs.pageStatus
    }

    private func clampedContentOffset(_ offset: CGPoint) -> CGPoint {
        let minOffsetY = -tableView.adjustedContentInset.top
        let maxOffsetY = max(
            minOffsetY,
            tableView.contentSize.height
                + tableView.adjustedContentInset.bottom
                - tableView.bounds.height
        )
        return CGPoint(
            x: offset.x,
            y: min(max(offset.y, minOffsetY), maxOffsetY)
        )
    }
}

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
