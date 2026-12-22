import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

extension ReaderScrollSection {
    struct Row {
        let page: ReaderDivisionPage
        let model: ReaderPageModel
    }

    init(chapterIndex: Int, title: String, rows: [Row],
         positionMap: FilteredReaderText? = nil, chapterByteLength: Int = 0) {
        self.init(chapterIndex: chapterIndex, title: title, pages: rows.map(\.page),
                  positionMap: positionMap, chapterByteLength: chapterByteLength, modelAt: { rows[$0].model })
    }
}

final class ReaderContainersTests: ReaderV2TestCase {

    @MainActor
    func testScrollPruneKeepsReducedRadiusUntilViewportMoves() throws {
        let map = try ReaderTextFilter.identityFilteredText(for: "正文")
        let result = ReaderDivisionResult(pages: [], positionMap: map)
        let session = ReaderPaginationSession(cacheBudget: result.estimatedBytes * 2)
        session.installLayout([0: result, 1: result, 2: result])
        let retained = session.prune(around: 0, chapterCount: 5, visible: [0])
        XCTAssertFalse(retained.contains(2))
        XCTAssertNil(session.cache[2])
        XCTAssertEqual(session.preloadRadius(current: 0, visible: [0]), 1)
        XCTAssertEqual(session.preloadRadius(current: 0, visible: [0]), 1)
        XCTAssertEqual(session.preloadRadius(current: 1, visible: [1]), 2)
        session.installLayout([0: result])
        XCTAssertEqual(session.preloadRadius(current: 0, visible: [0]), 2)
    }

    @MainActor
    func testScrollBuildsModelsOnlyForRequestedCellsAndPageChanges() {
        let page = ReaderDivisionPage(attributedText: NSAttributedString(string: "正文"),
            displayRange: NSRange(location: 0, length: 2), usedHeight: 1000)
        var built: [Int] = []
        let section = ReaderScrollSection(chapterIndex: 0, title: "章节", pages: Array(repeating: page, count: 200),
            positionMap: nil, chapterByteLength: 1200) { index in
                built.append(index)
                return self.readerV2PageModel(pageIndex: index, pageCount: 200)
            }
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        container.reload(sections: [section], layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.display(pageModel: readerV2PageModel(pageIndex: 0, pageCount: 200))
        built.removeAll()
        let path = IndexPath(row: 199, section: 0)
        XCTAssertEqual(container.tableView(container.tableView, heightForRowAt: path), 1000)
        XCTAssertEqual(container.indexPath(for: readerV2PageModel(pageIndex: 199, pageCount: 200)), path)
        XCTAssertTrue(built.isEmpty)
        _ = container.tableView(container.tableView, cellForRowAt: path)
        XCTAssertEqual(built, [199])

        let table = container.tableView
        for row in [0, 1] {
            let top = table.rectForRow(at: IndexPath(row: row, section: 0)).minY - table.adjustedContentInset.top
            table.setContentOffset(CGPoint(x: 0, y: top + 20), animated: false)
            table.layoutIfNeeded()
            built.removeAll()
            for _ in 0..<30 { container.notifyVisiblePageFromAutoRead() }
            XCTAssertEqual(container.currentPageModel?.pageIndex, row)
            XCTAssertEqual(built, row == 0 ? [] : [1])
        }
    }

    @MainActor
    func testScrollReloadAppendingChapterPreservesVisiblePosition() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let sections = (0..<3).map { index -> ReaderScrollSection in
            let model = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: index)
            return readerV2ScrollSection(chapterIndex: index, model: model, height: 1200)
        }
        container.reload(sections: Array(sections.prefix(2)), layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.tableView.setContentOffset(CGPoint(x: 0, y: 300), animated: false)
        container.tableView.layoutIfNeeded()
        let visible = container.visibleChapterIndexes
        let oldOffset = container.tableView.contentOffset.y
        container.appendSections([sections[2]])
        XCTAssertEqual(container.visibleChapterIndexes, visible)
        XCTAssertEqual(container.tableView.contentOffset.y, oldOffset, accuracy: 0.5)
    }

    @MainActor
    func testScrollReloadPrependingChapterPreservesLocalRowOffset() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let sections = (0..<3).map { index -> ReaderScrollSection in
            let model = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: index)
            return readerV2ScrollSection(chapterIndex: index, model: model, height: 1200)
        }
        container.reload(sections: Array(sections.suffix(2)), layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        let oldRect = container.tableView.rectForRow(at: IndexPath(row: 0, section: 0))
        container.tableView.setContentOffset(CGPoint(x: 0, y: oldRect.minY + 300), animated: false)
        container.tableView.layoutIfNeeded()
        let visible = container.visibleChapterIndexes
        container.prependSections([sections[0]])
        let newRect = container.tableView.rectForRow(at: IndexPath(row: 0, section: 1))
        XCTAssertEqual(container.visibleChapterIndexes, visible)
        XCTAssertEqual(container.tableView.contentOffset.y - newRect.minY, 300, accuracy: 0.5)
    }

    @MainActor
    func testChangingWidgetMarginKeepsTheSameTextAtReadingEdge() throws {
        let scroll = ReaderScrollContainer()
        scroll.loadViewIfNeeded()
        scroll.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let model = readerV2PageModel(pageIndex: 0, pageCount: 1)
        let section = readerV2ScrollSection(chapterIndex: 0, model: model, height: 1600)
        scroll.reload(sections: [section], layout: .phone, theme: .standard)
        scroll.view.layoutIfNeeded()
        let table = scroll.tableView
        table.setContentOffset(CGPoint(x: 0, y: 200), animated: false)
        let visible = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 0, section: 0)))
        let originalTop = table.contentOffset.y + table.adjustedContentInset.top
        var layout = ReaderLayout.phone
        layout.widgetTitleTop = layout.topMargin + 12
        scroll.updateWidgetLayout(layout)
        XCTAssertGreaterThan(table.adjustedContentInset.top, layout.topMargin)
        XCTAssertEqual(table.contentOffset.y + table.adjustedContentInset.top, originalTop, accuracy: 0.1)
        XCTAssertTrue(table.cellForRow(at: IndexPath(row: 0, section: 0)) === visible)
    }

    @MainActor
    func testScrollChapterEvictionPreservesVisibleRowPosition() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let sections = (0..<8).map { index -> ReaderScrollSection in
            let model = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: index)
            return readerV2ScrollSection(chapterIndex: index, model: model, height: 1200)
        }
        container.reload(sections: sections, layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        let oldRect = container.tableView.rectForRow(at: IndexPath(row: 0, section: 5))
        container.tableView.setContentOffset(CGPoint(x: 0, y: oldRect.minY + 50), animated: false)
        container.tableView.layoutIfNeeded()
        let visible = container.visibleChapterIndexes
        let visibleCell = container.tableView.cellForRow(at: IndexPath(row: 0, section: 5))
        XCTAssertNotNil(visibleCell)
        container.retainChapters(Set(3...7))
        let newRect = container.tableView.rectForRow(at: IndexPath(row: 0, section: 2))
        XCTAssertEqual(container.sections.map(\.chapterIndex), Array(3...7))
        XCTAssertTrue(container.tableView.cellForRow(at: IndexPath(row: 0, section: 2)) === visibleCell)
        XCTAssertEqual(container.visibleChapterIndexes, visible)
        XCTAssertEqual(container.tableView.contentOffset.y - newRect.minY, 50, accuracy: 0.5)
    }

    @MainActor
    func testReaderScrollPageCellRebuildsFrameAfterDeferredLayout() {
        let text = readerV2LongText(repeating: 3)
        let cell = ReaderScrollPageCell(style: .default, reuseIdentifier: nil)

        cell.configure(
            attributedText: NSAttributedString(string: text),
            pageModel: readerV2PageModel(pageIndex: 0, pageCount: 1),
            layout: .phone,
            theme: .standard
        )

        XCTAssertNil(cell.textView.frameRef)

        cell.frame = CGRect(x: 0, y: 0, width: 320, height: 420)
        cell.contentView.frame = cell.bounds
        cell.setNeedsLayout()
        cell.layoutIfNeeded()

        XCTAssertEqual(cell.textView.activeContentRect, cell.textView.bounds)
        XCTAssertNil(cell.textView.frameRef, "复用配置和最终布局不应提前构建排版")
        cell.textView.ensureFrameForCurrentLayout()
        XCTAssertNotNil(cell.textView.frameRef)
    }

    @MainActor
    func testScrollCellUsesOpaqueBackgroundOnlyForSolidThemes() {
        let cell = ReaderScrollPageCell(style: .default, reuseIdentifier: nil)
        cell.configure(attributedText: NSAttributedString(string: "正文"), pageModel: readerV2PageModel(pageIndex: 0, pageCount: 1), layout: .phone, theme: .dark)
        XCTAssertTrue(cell.isOpaque)
        XCTAssertTrue(cell.textView.isOpaque)
        XCTAssertEqual(cell.textView.backgroundColor, ReaderTheme.dark.backgroundColor)
        cell.apply(theme: .standard)
        XCTAssertFalse(cell.isOpaque, "图片背景由容器绘制，正文不能用纯色盖住")
        XCTAssertFalse(cell.textView.isOpaque)
        XCTAssertEqual(cell.textView.backgroundColor, .clear)
    }

    @MainActor
    func testReaderPageContainersExposeExpectedModes() {
        let pageContainer = ReaderPageContainer()
        pageContainer.loadViewIfNeeded()
        pageContainer.apply(theme: .standard)

        XCTAssertEqual(pageContainer.turnPageType, .paged)
        XCTAssertFalse(pageContainer.pageViewController.isDoubleSided)
        XCTAssertTrue(pageContainer.view.isOpaque)
        XCTAssertTrue(pageContainer.pageViewController.view.isOpaque)

        let curlContainer = ReaderPageCurlContainer()
        curlContainer.loadViewIfNeeded()
        curlContainer.apply(theme: .standard)

        XCTAssertEqual(curlContainer.turnPageType, .curl)
        XCTAssertTrue(curlContainer.pageViewController.isDoubleSided)
        XCTAssertEqual(curlContainer.pageViewController.viewControllers?.count, 1)
        XCTAssertNil(curlContainer.currentPageController())
        XCTAssertTrue(
            curlContainer.responds(
                to: NSSelectorFromString("pageViewController:spineLocationForInterfaceOrientation:")
            )
        )
        XCTAssertEqual(
            curlContainer.pageViewController(
                curlContainer.pageViewController,
                spineLocationFor: .portrait
            ),
            .min
        )
    }

    @MainActor
    func testPagedAppearanceUpdatesCachedNeighborWithoutReplacingCurrentPage() throws {
        let container = ReaderPageContainer()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 3)
        let nextModel = readerV2PageModel(pageIndex: 1, pageCount: 3)
        let first = readerV2PageController(pageModel: firstModel)
        var madePages = 0
        container.makePageController = { [weak self] model in
            madePages += 1
            return self?.readerV2PageController(pageModel: model)
        }
        container.adjacentPageModel = { _, _ in nextModel }
        container.display(pageModel: firstModel, pageController: first, direction: .forward)
        let cached = try XCTUnwrap(container.pageController(adjacentTo: first, delta: 1))
        XCTAssertFalse(container.pageViewController.children.contains { $0 === cached })
        let createdBeforeUpdate = madePages
        container.apply(theme: .dark)
        container.updateWidgetVisibility(.hidden)
        for page in [first, cached] {
            XCTAssertEqual(page.view.backgroundColor, ReaderTheme.dark.backgroundColor)
            XCTAssertEqual(page.textView.contentColor, ReaderTheme.dark.contentColor)
            XCTAssertTrue(page.chapterTitleLabel.isHidden)
            XCTAssertTrue(page.bottomWidgetView.progressLabel.isHidden)
        }
        XCTAssertTrue(container.currentPageController() === first)
        XCTAssertEqual(container.currentPageModel, firstModel)
        XCTAssertEqual(madePages, createdBeforeUpdate, "外观变化不得重新创建当前页或邻页")

        let future = try XCTUnwrap(container.pageController(adjacentTo: first, delta: 1))
        XCTAssertFalse(future.isViewLoaded, "邻页配置应保持延迟加载")
        future.loadViewIfNeeded()
        XCTAssertEqual(future.textView.contentColor, ReaderTheme.dark.contentColor)
        XCTAssertTrue(future.chapterTitleLabel.isHidden)
        container.updateWidgetVisibility(.default)
        container.apply(theme: .standard)
        XCTAssertFalse(cached.chapterTitleLabel.isHidden)
        XCTAssertFalse(cached.bottomWidgetView.progressLabel.isHidden)
        XCTAssertEqual(cached.textView.contentColor, ReaderTheme.standard.contentColor)
        XCTAssertTrue(container.currentPageController() === first)
    }

    @MainActor
    func testPendingPageUsesLatestAppearanceBeforeTransitionIncludingCancelledTurn() {
        let container = ReaderPageContainer()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let nextModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let first = readerV2PageController(pageModel: firstModel)
        container.display(pageModel: firstModel, pageController: first, direction: .forward)
        container.apply(theme: .dark)
        container.updateWidgetVisibility(.hidden)
        // 模拟 UIKit 交付未在 children 中的旧外观邻页，在开始横滑前校正。
        let pending = readerV2PageController(pageModel: nextModel)
        container.pageViewController(container.pageViewController, willTransitionTo: [pending])
        XCTAssertFalse(pending.isViewLoaded, "外观同步不应提前创建页面视图")
        pending.loadViewIfNeeded()
        XCTAssertEqual(pending.textView.contentColor, ReaderTheme.dark.contentColor)
        XCTAssertTrue(pending.chapterTitleLabel.isHidden)
        container.pageViewController(container.pageViewController, didFinishAnimating: true,
            previousViewControllers: [pending], transitionCompleted: false)
        XCTAssertTrue(container.currentPageController() === first)
        XCTAssertEqual(container.currentPageModel, firstModel)
        container.apply(theme: .standard)
        container.updateWidgetVisibility(.default)
        XCTAssertEqual(pending.textView.contentColor, ReaderTheme.standard.contentColor)
        XCTAssertFalse(pending.chapterTitleLabel.isHidden)
    }

    @MainActor
    func testReaderPageContainerDisplaysAdjacentPagesAndNotifiesCompletion() {
        let container = ReaderPageContainer()
        container.loadViewIfNeeded()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let secondModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let firstController = readerV2PageController(pageModel: firstModel)
        var completedModel: ReaderPageModel?

        container.makePageController = { [weak self] model in
            self?.readerV2PageController(pageModel: model)
        }
        container.adjacentPageModel = { model, delta in
            guard model.pageIndex == 0, delta == 1 else {
                return nil
            }
            return secondModel
        }
        container.onPageTurnCompleted = { model in
            completedModel = model
        }

        container.display(
            pageModel: firstModel,
            pageController: firstController,
            direction: .forward
        )
        let next = container.pageViewController(
            container.pageViewController,
            viewControllerAfter: firstController
        ) as? ReaderPageViewController

        XCTAssertEqual(container.currentPageModel, Optional(firstModel))
        XCTAssertEqual(next?.pageModel, Optional(secondModel))

        let secondController = readerV2PageController(pageModel: secondModel)
        container.pageViewController.setViewControllers(
            [secondController],
            direction: .forward,
            animated: false
        )
        container.pageViewController(
            container.pageViewController,
            didFinishAnimating: true,
            previousViewControllers: [firstController],
            transitionCompleted: true
        )

        XCTAssertEqual(completedModel, Optional(secondModel))
        XCTAssertEqual(container.currentPageModel, Optional(secondModel))
    }

    @MainActor
    func testCurlUsesCorrectPaperInBothDirectionsAndCancelsWithoutProgress() async throws {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        container.view.layoutIfNeeded()
        let model = readerV2PageModel(pageIndex: 1, pageCount: 3)
        let current = readerV2PageController(pageModel: model)
        container.adjacentPageModel = { page, delta in
            let index = page.pageIndex + delta
            guard (0..<3).contains(index) else { return nil }
            return self.readerV2PageModel(pageIndex: index, pageCount: 3)
        }
        container.makePageController = { self.readerV2PageController(pageModel: $0) }
        container.display(pageModel: model, pageController: current, direction: .forward)
        try await waitForImportUI { !container.isTransitioning }
        container.apply(theme: .dark)
        let reverse = try XCTUnwrap(container.readerViewControllerBefore(current) as? ReaderPageCurlBackViewController)
        let forward = try XCTUnwrap(container.readerViewControllerAfter(current) as? ReaderPageCurlBackViewController)
        let previous = try XCTUnwrap(container.readerViewControllerBefore(reverse) as? ReaderPageViewController)
        let next = try XCTUnwrap(container.readerViewControllerAfter(forward) as? ReaderPageViewController)
        XCTAssertEqual(previous.pageModel?.pageIndex, 0)
        XCTAssertEqual(next.pageModel?.pageIndex, 2)
        XCTAssertTrue(reverse.front === previous)
        XCTAssertTrue(forward.front === current)
        XCTAssertTrue(container.readerViewControllerBefore(forward) === current)
        XCTAssertTrue(container.readerViewControllerAfter(reverse) === current)
        XCTAssertTrue(container.readerViewControllerBefore(reverse) === previous)
        XCTAssertTrue(container.readerViewControllerAfter(forward) === next)
        var commits = 0
        container.onPageTurnCompleted = { _ in commits += 1 }
        for back in [reverse, forward] {
            let paper = try XCTUnwrap(back.view as? ReaderPageBackgroundView)
            paper.frame = container.view.bounds
            paper.setNeedsLayout()
            paper.layoutIfNeeded()
            XCTAssertEqual(paper.backgroundColor, ReaderTheme.dark.backgroundColor)
            XCTAssertEqual(back.front.textView.contentColor, ReaderTheme.dark.contentColor)
            XCTAssertNotNil(back.front.textView.frameRef)
            XCTAssertFalse(previous.isViewLoaded, "回翻只需要上一页的正文，不应提前创建整页视图")
            container.readerWillTransition(to: [back])
            container.invalidateAdjacentPages()
            container.finishBoundarySwipe(to: next, direction: .forward)
            XCTAssertTrue(container.isTransitioning)
            XCTAssertTrue(container.currentPageController() === current)
            container.readerDidFinishPageTurn(in: container.pageViewController, transitionCompleted: false)
            XCTAssertFalse(container.isTransitioning)
            XCTAssertEqual(container.currentPageModel, model)
        }
        XCTAssertEqual(commits, 0)
    }

    @MainActor
    func testCurlBackDrawsMirroredTextAtFullContrast() throws {
        let front = readerV2PageController(pageModel: readerV2PageModel(pageIndex: 0, pageCount: 2))
        let next = readerV2PageController(pageModel: readerV2PageModel(pageIndex: 1, pageCount: 2))
        front.apply(theme: ReaderTheme(contentColor: .black, headerColor: .black, backgroundColor: .white))
        let back = ReaderPageCurlBackViewController(front: front, following: next)
        let paper = try XCTUnwrap(back.view)
        let width = 320, height = 240
        paper.frame = CGRect(x: 0, y: 0, width: width, height: height)
        paper.setNeedsLayout()
        paper.layoutIfNeeded()
        // 白纸黑字，原始短文本在左半边，镜像后只有右半边应有深色笔画。
        var pixels = [UInt8](repeating: 255, count: width * height)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
            paper.layer.render(in: context)
        }
        let darkest = try XCTUnwrap(pixels.min())
        XCTAssertLessThan(darkest, 64)
        XCTAssertFalse(pixels.indices.contains { $0 % width < width / 2 && pixels[$0] < 128 })
    }

    @MainActor
    func testCurlBookBoundariesAndDisabledSystemTaps() async throws {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        container.view.layoutIfNeeded()
        let first = readerV2PageController(pageModel: readerV2PageModel(pageIndex: 0, pageCount: 2))
        let last = readerV2PageController(pageModel: readerV2PageModel(pageIndex: 1, pageCount: 2))
        container.adjacentPageModel = { model, delta in
            let index = model.pageIndex + delta
            guard (0..<2).contains(index) else { return nil }
            return self.readerV2PageModel(pageIndex: index, pageCount: 2)
        }
        container.display(pageModel: first.pageModel!, pageController: first, direction: .forward)
        try await waitForImportUI { !container.isTransitioning }
        XCTAssertNil(container.readerViewControllerBefore(first))
        XCTAssertTrue(container.currentPageController() === first)
        container.display(pageModel: last.pageModel!, pageController: last, direction: .forward)
        XCTAssertNil(container.readerViewControllerAfter(last))
        XCTAssertTrue(container.currentPageController() === last)
        let taps = container.pageViewController.gestureRecognizers.compactMap { $0 as? UITapGestureRecognizer }
        XCTAssertFalse(taps.isEmpty, "仿真容器应覆盖 UIKit 内置点击手势")
        XCTAssertTrue(taps.allSatisfy { !$0.isEnabled })
    }

    @MainActor
    func testAdjacentCacheInvalidationWaitsForCompletedOrCancelledTransition() {
        for completed in [false, true] {
            let container = ReaderPageContainer()
            container.loadViewIfNeeded()
            let first = readerV2PageController(pageModel: readerV2PageModel(pageIndex: 0, pageCount: 2))
            let next = readerV2PageController(pageModel: readerV2PageModel(pageIndex: 1, pageCount: 2))
            var ready = false
            container.adjacentPageModel = { _, _ in ready ? next.pageModel : nil }
            container.makePageController = { _ in next }
            container.display(pageModel: first.pageModel!, pageController: first, direction: .forward)
            XCTAssertNil(container.readerViewControllerAfter(first))
            container.readerWillTransition(to: [next])
            let probe = ReaderPageDataSourceProbe()
            container.pageViewController.dataSource = probe
            ready = true
            container.invalidateAdjacentPages()
            XCTAssertTrue(container.isTransitioning)
            XCTAssertTrue(container.pageViewController.dataSource === probe, "转场中不能重设数据源")
            container.readerDidFinishPageTurn(in: container.pageViewController, transitionCompleted: completed)
            XCTAssertFalse(container.isTransitioning)
            XCTAssertTrue(container.pageViewController.dataSource === container)
            XCTAssertTrue(container.readerViewControllerAfter(first) === next)
        }
    }

    @MainActor
    func testOldPageCompletionCannotEndNewTransition() {
        let container = ReaderPageContainer()
        let old = container.beginPageTransition()
        let current = container.beginPageTransition()
        XCTAssertFalse(container.finishPageTransition(generation: old))
        XCTAssertTrue(container.isTransitioning)
        XCTAssertTrue(container.finishPageTransition(generation: current))
        XCTAssertFalse(container.isTransitioning)
    }

    @MainActor
    func testCurlDefersLatestJumpUntilSwipeEnds() async throws {
        for cancel in [false, true] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: .curl)
            defer { window.isHidden = true; window.rootViewController = nil }
            let curl = try XCTUnwrap(reader.activeContainer as? ReaderPageCurlContainer)
            try await waitForImportUI { !curl.isTransitioning }
            let original = try XCTUnwrap(reader.currentPageModel)
            let result = try XCTUnwrap(reader.pagination.cache[original.chapterIndex])
            XCTAssertGreaterThan(result.pages.count, 3)
            let pages = (1...3).map {
                reader.makePageModel(chapterIndex: original.chapterIndex, pageIndex: $0, result: result)
            }
            curl.readerWillTransition(to: [try XCTUnwrap(reader.makePageViewController(for: pages[0]))])
            var completions: [Int] = []
            for page in pages.suffix(2) {
                reader.open(record: ReaderRecord(chapterIndex: page.chapterIndex, originalByteOffset: page.originalByteOffset)) {
                    completions.append(page.pageIndex)
                }
                try await waitForImportUI { curl.hasPendingDisplay }
                XCTAssertEqual(reader.currentPageModel, original)
                XCTAssertEqual(curl.currentPageController()?.pageModel, original)
                XCTAssertTrue(completions.isEmpty)
            }
            await ReaderProgressWriter.waitForCommittedProgress(repository: reader.repository, bookID: reader.book.id)
            let before = try await reader.repository.fetchReadingProgress(bookID: reader.book.id)
            XCTAssertEqual(before?.chapterOffset, Int64(try XCTUnwrap(original.originalByteOffset)))
            let pending = reader.pagination.openTask
            if cancel { reader.applicationDidEnterBackground() }
            curl.readerDidFinishPageTurn(in: curl.pageViewController, transitionCompleted: !cancel)
            await pending?.value
            XCTAssertFalse(curl.hasPendingDisplay)
            let expected = cancel ? original : pages[2]
            XCTAssertEqual(curl.currentPageController()?.pageModel, expected)
            XCTAssertEqual(reader.currentPageModel, expected)
            XCTAssertEqual(completions, cancel ? [] : [expected.pageIndex])
            await ReaderProgressWriter.waitForCommittedProgress(repository: reader.repository, bookID: reader.book.id)
            let after = try await reader.repository.fetchReadingProgress(bookID: reader.book.id)
            XCTAssertEqual(after?.chapterOffset, Int64(try XCTUnwrap(expected.originalByteOffset)))
        }
    }

    @MainActor
    func testCancelledCurlReflowResumesAtVisibleAnchor() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .curl)
        defer { window.isHidden = true; window.rootViewController = nil }
        let curl = try XCTUnwrap(reader.activeContainer as? ReaderPageCurlContainer)
        try await waitForImportUI { !curl.isTransitioning }
        let original = try XCTUnwrap(reader.currentPageModel)
        let next = try XCTUnwrap(reader.adjacentPageModel(from: original, delta: 1))
        curl.readerWillTransition(to: [try XCTUnwrap(reader.makePageViewController(for: next))])
        var settings = reader.readerSettings
        settings.fontSize += 2
        reader.applyReaderSettings(settings, persists: false)
        try await waitForImportUI { curl.hasPendingDisplay }
        let cancelled = reader.pagination.openTask
        reader.applicationDidEnterBackground()
        await cancelled?.value
        XCTAssertFalse(curl.hasPendingDisplay)
        XCTAssertEqual(reader.currentPageModel, original)
        XCTAssertNotNil(reader.pagination.retainedLayout)
        curl.readerDidFinishPageTurn(in: curl.pageViewController, transitionCompleted: false)
        reader.applicationDidBecomeActive()
        await reader.pagination.openTask?.value
        XCTAssertNil(reader.pagination.retainedLayout)
        XCTAssertEqual(reader.currentPageModel?.originalByteOffset, original.originalByteOffset)
        XCTAssertEqual(reader.currentPageModel, curl.currentPageController()?.pageModel)
    }

    @MainActor
    func testCurlJumpFromCoveredReaderSupersedesInterruptedReflow() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .curl)
        defer { window.isHidden = true; window.rootViewController = nil }
        let curl = try XCTUnwrap(reader.activeContainer as? ReaderPageCurlContainer)
        try await waitForImportUI { !curl.isTransitioning }
        let original = try XCTUnwrap(reader.currentPageModel)
        var settings = reader.readerSettings
        settings.fontSize += 2
        reader.applyReaderSettings(settings, persists: false)
        // 同一主线程回合内用目录遮住阅读页，并在重排任务有机会提交前切后台。
        reader.beginAppearanceTransition(false, animated: false)
        reader.endAppearanceTransition()
        reader.applicationDidEnterBackground()
        reader.applicationDidBecomeActive()
        XCTAssertEqual(reader.pendingInitialRecord?.chapterIndex, original.chapterIndex)
        reader.open(record: ReaderRecord(chapterIndex: 1), showsLoading: false)
        reader.openPendingInitialRecordIfPossible()
        await reader.pagination.openTask?.value
        reader.beginAppearanceTransition(true, animated: false)
        reader.endAppearanceTransition()
        await reader.pagination.openTask?.value
        XCTAssertNil(reader.pendingInitialRecord)
        XCTAssertEqual(reader.currentPageModel?.chapterIndex, 1)
        XCTAssertEqual(curl.currentPageController()?.pageModel, reader.currentPageModel)
        await ReaderProgressWriter.waitForCommittedProgress(repository: reader.repository, bookID: reader.book.id)
        let saved = try await reader.repository.fetchReadingProgress(bookID: reader.book.id)
        XCTAssertEqual(saved?.chapterID, reader.chapters.last?.id)
    }

    @MainActor
    func testCurlAndPagedTapsUseTheSameDirectPageChange() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode)
            defer { window.isHidden = true; window.rootViewController = nil }
            let pages = try XCTUnwrap(reader.activeContainer as? ReaderPageContainer)
            var swipeCommits = 0
            pages.onPageTurnCompleted = { _ in swipeCommits += 1 }
            try await waitForImportUI { !pages.isTransitioning }
            for index in [1, 2, 3, 2, 1, 0] {
                let original = try XCTUnwrap(reader.currentPageModel)
                reader.goToAdjacentPage(delta: index - original.pageIndex)
                await reader.pagination.openTask?.value
                XCTAssertEqual(reader.currentPageModel?.pageIndex, index)
                XCTAssertEqual(pages.currentPageModel, reader.currentPageModel)
                XCTAssertTrue(pages.pageViewController.view.isUserInteractionEnabled)
                XCTAssertEqual(swipeCommits, 0)
                try await waitForImportUI { !pages.isTransitioning }
                XCTAssertEqual(pages.currentPageController()?.pageModel?.pageIndex, index)
                XCTAssertEqual(pages.pageViewController.viewControllers?.count, 1)
            }
        }
    }

    @MainActor
    func testClampedRestoreAlignsAfterAppendUnlessUserStartsDragging() {
        for cancels in [false, true] {
            let container = ReaderScrollContainer()
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = container
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            let first = readerV2PageModel(pageIndex: 0, pageCount: 1)
            var target = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: 1)
            target.chapterCount = 3
            let following = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: 2)
            container.reload(sections: [
                readerV2ScrollSection(chapterIndex: 0, model: first, height: 1100),
                readerV2ScrollSection(chapterIndex: 1, model: target)
            ], layout: .phone, theme: .dark)
            container.view.layoutIfNeeded()
            container.display(pageModel: target)
            let table = container.tableView
            let clamped = table.contentOffset.y
            XCTAssertEqual(container.pendingRestoration, target)
            if cancels { container.scrollViewWillBeginDragging(table) }
            container.appendSections([readerV2ScrollSection(chapterIndex: 2, model: following, height: 1200)])
            let expected = table.rectForRow(at: IndexPath(row: 0, section: 1)).minY - table.adjustedContentInset.top
            XCTAssertGreaterThan(expected, clamped)
            XCTAssertEqual(table.contentOffset.y, cancels ? clamped : expected, accuracy: 0.5)
            XCTAssertNil(container.pendingRestoration)
        }
    }

    @MainActor
    func testShortFinalPageKeepsTargetUntilUserMovesBack() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer { window.isHidden = true; window.rootViewController = nil }
        reader.pagination.cancelAll()
        let scroll = try XCTUnwrap(reader.activeContainer as? ReaderScrollContainer)
        let first = ReaderPageModel(chapterCount: 2, chapterIndex: 1, pageCount: 2, pageIndex: 0,
            chapterProgress: 0, originalByteOffset: 0)
        var last = first
        last.pageIndex = 1
        last.originalByteOffset = 90
        let rows = [first, last].map { model in
            ReaderScrollSection.Row(page: ReaderDivisionPage(attributedText: NSAttributedString(string: "正文"),
                displayRange: NSRange(location: model.pageIndex * 2, length: 2),
                usedHeight: model.pageIndex == 0 ? scroll.readableViewportHeight() : 100), model: model)
        }
        scroll.reload(sections: [ReaderScrollSection(chapterIndex: 1, title: "结尾", rows: rows)],
            layout: reader.layout, theme: reader.theme)
        scroll.display(pageModel: last)
        XCTAssertEqual(scroll.topVisiblePageModel(), first)
        XCTAssertEqual(scroll.pendingRestoration, last)
        scroll.scrollByPage(delta: 1)
        XCTAssertEqual(reader.recordForPageMode(.paged)?.originalByteOffset, 90)
        XCTAssertEqual(reader.recordForPageMode(.curl)?.originalByteOffset, 90)
        reader.saveProgressImmediately()
        await ReaderProgressWriter.waitForCommittedProgress(repository: reader.repository, bookID: reader.book.id)
        let saved = try await reader.repository.fetchReadingProgress(bookID: reader.book.id)
        XCTAssertEqual(saved?.chapterOffset, 90)
        scroll.scrollByPage(delta: -1)
        XCTAssertNil(scroll.pendingRestoration)
        XCTAssertEqual(reader.recordForCurrentPage()?.originalByteOffset, 0)
    }

    @MainActor
    func testFailedBoundaryTapPreservesLastLineUntilActualMovement() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer { window.isHidden = true; window.rootViewController = nil }
        let scroll = try XCTUnwrap(reader.activeContainer as? ReaderScrollContainer)
        let text = try XCTUnwrap(reader.chapterProvider).text(forChapterAt: 0)
        let lastBreak = try XCTUnwrap(text.dropLast().lastIndex(of: "\n"))
        let offset = text[...lastBreak].utf8.count
        scroll.onLoadChapter = { _ in true }
        reader.pagination.invalidateLayout()
        reader.open(record: ReaderRecord(chapterIndex: 0, originalByteOffset: offset))
        await reader.pagination.openTask?.value
        // 只保留本章，模拟补章连续失败，视口无法展示最后一行作为屏首。
        reader.pagination.retainChapters([0])
        let section = try XCTUnwrap(reader.scrollSection(forChapterAt: 0))
        scroll.reload(sections: [section], layout: reader.layout, theme: reader.theme,
                      widgetVisibility: reader.readerSettings.widgetVisibility)
        let target = try XCTUnwrap(reader.currentPageModel)
        scroll.display(pageModel: target)
        for _ in 0..<2 {
            scroll.scrollByPage(delta: 1)
            XCTAssertTrue(scroll.handleChapterLoadFailure(1))
            XCTAssertEqual(scroll.pendingRestoration?.originalByteOffset, offset)
        }
        reader.closeReader()
        await ReaderProgressWriter.waitForCommittedProgress(repository: reader.repository, bookID: reader.book.id)
        let saved = try await reader.repository.fetchReadingProgress(bookID: reader.book.id)
        XCTAssertEqual(saved?.chapterID, reader.chapters.first?.id)
        XCTAssertEqual(saved?.chapterOffset, Int64(offset))
    }

    @MainActor
    func testMissingNeighborSwipeUsesForegroundLoadOnlyAtChapterEdge() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode)
            defer { window.isHidden = true; window.rootViewController = nil }
            let container = try XCTUnwrap(reader.activeContainer as? ReaderPageContainer)
            let first = try XCTUnwrap(reader.pagination.cache[0])
            let page = reader.makePageModel(chapterIndex: 0, pageIndex: first.pageCount - 1, result: first)
            try reader.display(pageModel: page, direction: .forward, savesProgressImmediately: false)
            try await waitForImportUI { !container.isTransitioning }
            reader.pagination.retainChapters([0])
            XCTAssertNil(container.missingChapterDirection(velocity: CGPoint(x: 2, y: 100)))
            XCTAssertNil(container.missingChapterDirection(velocity: CGPoint(x: 90, y: 0)))
            let direction = try XCTUnwrap(container.missingChapterDirection(velocity: CGPoint(x: -90, y: 0)))
            XCTAssertFalse(reader.pagination.isLoading(1))
            container.onMissingChapterSwipe?(direction)
            try await waitForImportUI { reader.currentPageModel?.chapterIndex == 1 }
            XCTAssertEqual(reader.currentPageModel?.pageIndex, 0)
        }
    }

    @MainActor
    func testLastLineRestoredAfterAppendingNextChapterIsSavedOnClose() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer { window.isHidden = true; window.rootViewController = nil }
        let scroll = try XCTUnwrap(reader.activeContainer as? ReaderScrollContainer)
        let provider = try XCTUnwrap(reader.chapterProvider)
        let text = try provider.text(forChapterAt: 0)
        let lastBreak = try XCTUnwrap(text.dropLast().lastIndex(of: "\n"))
        let offset = text[...lastBreak].utf8.count
        reader.pagination.invalidateLayout()
        reader.open(record: ReaderRecord(chapterIndex: 0, originalByteOffset: offset))
        await reader.pagination.openTask?.value
        try await waitForImportUI { scroll.sections.count == 2 && scroll.pendingRestoration == nil }
        XCTAssertTrue(scroll.visibleChapterIndexes.contains(1))
        XCTAssertEqual(scroll.topVisiblePageModel()?.originalByteOffset, offset)
        reader.closeReader()
        await ReaderProgressWriter.waitForCommittedProgress(repository: reader.repository, bookID: reader.book.id)
        let saved = try await reader.repository.fetchReadingProgress(bookID: reader.book.id)
        XCTAssertEqual(saved?.chapterID, reader.chapters.first?.id)
        XCTAssertEqual(saved?.chapterOffset, Int64(offset))
    }

    @MainActor
    func testScrollClearingSectionsRejectsOldRowDuringInsetUpdate() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let page = readerV2PageModel(pageIndex: 0, pageCount: 1)
        let section = readerV2ScrollSection(chapterIndex: 0, model: page, height: 1200)
        container.reload(sections: [section], layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        let path = IndexPath(row: 0, section: 0)
        let table = container.tableView
        XCTAssertEqual(container.tableView(table, heightForRowAt: path), 1200)
        container.reload(sections: [], layout: .notchedPhone, theme: .dark)
        container.view.layoutIfNeeded()
        XCTAssertEqual(table.numberOfSections, 0)
        XCTAssertEqual(container.tableView(table, numberOfRowsInSection: 0), 0)
        XCTAssertEqual(container.tableView(table, heightForRowAt: path), 0)
    }

    @MainActor
    func testScrollInsetsMatchBodyMarginsAndStillProtectWidgetsOutsideThem() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        XCTAssertFalse(container.tableView.insetsContentViewsToSafeArea)
        for preset in ReaderSettings.LayoutPreset.allCases where preset != .custom {
            var settings = ReaderSettings.default
            settings.layoutPreset = preset
            let layout = ReaderThemeManager.layout(from: settings)
            container.reload(sections: [], layout: layout, theme: .dark)
            container.view.layoutIfNeeded()
            let titleBottom = ReaderPageWidgetLayout.titleFrame(screenSize: container.view.bounds.size, layout: layout).maxY
            let footerTop = ReaderPageWidgetLayout.bottomFrame(screenSize: container.view.bounds.size, layout: layout).minY
            XCTAssertEqual(container.tableView.contentInset.top, max(layout.topMargin, titleBottom), accuracy: 0.1)
            XCTAssertEqual(container.tableView.contentInset.bottom, max(layout.bottomMargin, container.view.bounds.height - footerTop), accuracy: 0.1)
            if preset == .standard || preset == .relaxed {
                XCTAssertEqual(container.tableView.contentInset.top, layout.topMargin, accuracy: 0.1)
                XCTAssertEqual(container.tableView.contentInset.bottom, layout.bottomMargin, accuracy: 0.1)
            }
        }
        var layout = ReaderLayout.notchedPhone
        layout.widgetTitleTop = layout.topMargin + 10
        layout.widgetBottom = layout.bottomMargin + 10
        container.reload(sections: [], layout: layout, theme: .dark)
        container.view.layoutIfNeeded()
        XCTAssertGreaterThan(container.tableView.contentInset.top, layout.topMargin)
        XCTAssertGreaterThan(container.tableView.contentInset.bottom, layout.bottomMargin)
    }

    @MainActor
    func testScrollTapMovesReadableScreenWithOverlapInsteadOfSkippingASlice() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer { window.isHidden = true; window.rootViewController = nil }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        let table = scroll.tableView
        let before = table.contentOffset.y
        let viewport = table.bounds.height - table.adjustedContentInset.top - table.adjustedContentInset.bottom
        let layout = ReaderThemeManager.layout(from: .default)
        let tap = ReaderAreaTapTestGesture()
        tap.testPoint = CGPoint(x: reader.view.bounds.width * 0.9, y: reader.view.bounds.height * 0.5)
        reader.perform(NSSelectorFromString("pageTapGestureRecognized:"), with: tap)
        let distance = table.contentOffset.y - before
        XCTAssertEqual(distance, viewport - layout.fontSize - max(0, layout.lineSpacing), accuracy: 1)
        XCTAssertGreaterThan(distance, 0)
        XCTAssertLessThan(distance, viewport, "点击翻屏必须留一行重叠，不能按整屏切片跳过正文")
        tap.testPoint.x = reader.view.bounds.width * 0.1
        reader.perform(NSSelectorFromString("pageTapGestureRecognized:"), with: tap)
        XCTAssertEqual(table.contentOffset.y, before, accuracy: 1)
    }

    @MainActor
    func testRelativeTapCannotInterruptInitialPaginationAndSessionEndRejectsLateResults() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl, .scroll] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode)
            defer { window.isHidden = true; window.rootViewController = nil }
            reader.pagination.invalidateLayout()
            reader.currentPageModel = nil
            reader.open(record: ReaderRecord(chapterIndex: 0))
            let opening = reader.pagination.generation
            let tap = ReaderAreaTapTestGesture()
            tap.testPoint = CGPoint(x: reader.view.bounds.width * 0.9, y: reader.view.bounds.height * 0.5)
            for _ in 0..<3 { reader.perform(NSSelectorFromString("pageTapGestureRecognized:"), with: tap) }
            reader.requestStartAutoReading()
            XCTAssertFalse(reader.isPreparingAutoRead)
            XCTAssertNil(reader.presentedViewController)
            XCTAssertEqual(reader.pagination.generation, opening)
            await reader.pagination.openTask?.value
            XCTAssertEqual(reader.currentPageModel?.chapterIndex, 0)
            let spinner = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? UIActivityIndicatorView }.first)
            XCTAssertFalse(spinner.isAnimating)
            reader.open(record: ReaderRecord(chapterIndex: 1))
            reader.perform(NSSelectorFromString("pageTapGestureRecognized:"), with: tap)
            reader.requestStartAutoReading()
            XCTAssertFalse(reader.isPreparingAutoRead)
            XCTAssertNil(reader.presentedViewController)
            XCTAssertEqual(reader.pagination.openingRecord?.chapterIndex, 1)
            let interrupted = reader.pagination.openTask
            reader.endSession()
            await interrupted?.value
            XCTAssertEqual(reader.currentPageModel?.chapterIndex, 0)
            XCTAssertFalse(spinner.isAnimating)
            XCTAssertNil(reader.presentedViewController)
        }
    }

    @MainActor
    func testDraggingToBoundaryReportsPersistentFailureAndTapRetriesAfterRecovery() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer { window.isHidden = true; window.rootViewController = nil }
        let scroll = try XCTUnwrap(reader.activeContainer as? ReaderScrollContainer)
        reader.pagination.retainChapters([0])
        scroll.retainChapters([0])
        let source = try reader.fileStore.url(forRelativePath: reader.book.sourcePath)
        let data = try Data(contentsOf: source)
        try FileManager.default.removeItem(at: source)
        XCTAssertTrue(reader.loadNextScrollChapterIfNeeded())
        try await waitForImportUI { reader.pagination.failures[1] != nil }
        XCTAssertNil(reader.presentedViewController)
        XCTAssertFalse(reader.loadNextScrollChapterIfNeeded(), "普通预读不能无限重试")

        let table = scroll.tableView
        table.layoutIfNeeded()
        let bottom = table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height
        scroll.scrollViewWillBeginDragging(table)
        table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        table.layoutIfNeeded()
        scroll.scrollViewDidEndDragging(table, willDecelerate: false)
        try await waitForImportUI {
            reader.presentedViewController is UIAlertController && reader.presentedViewController?.isBeingPresented == false
        }
        XCTAssertNil(scroll.pendingBoundary)
        reader.dismiss(animated: false)
        try await waitForImportUI { reader.presentedViewController == nil }
        try data.write(to: source)
        scroll.scrollByPage(delta: 1)
        XCTAssertNil(reader.pagination.failures[1])
        try await waitForImportUI { scroll.sections.last?.chapterIndex == 1 && table.contentOffset.y > bottom }
        XCTAssertNil(scroll.pendingBoundary)
        XCTAssertGreaterThan(table.contentOffset.y, bottom)
        XCTAssertNil(reader.presentedViewController)
    }

    @MainActor
    func testShortChapterOnlyReportsFailuresForRequestedBoundary() {
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let model = ReaderPageModel(chapterCount: 3, chapterIndex: 1, pageCount: 1, pageIndex: 0, chapterProgress: 0)
        container.reload(sections: [readerV2ScrollSection(chapterIndex: 1, model: model)], layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        let table = container.tableView
        table.setContentOffset(CGPoint(x: 0, y: -table.adjustedContentInset.top), animated: false)
        XCTAssertTrue(container.isAtContentEnd)
        container.onLoadChapter = { _ in true }
        XCTAssertFalse(container.handleChapterLoadFailure(2))
        for delta in [-1, 1] {
            container.loadChaptersNearViewport(towardStart: delta < 0)
            XCTAssertFalse(container.handleChapterLoadFailure(1 - delta))
            XCTAssertTrue(container.handleChapterLoadFailure(1 + delta))
            XCTAssertFalse(container.handleChapterLoadFailure(1 + delta))
            container.scrollByPage(delta: delta)
            XCTAssertFalse(container.handleChapterLoadFailure(1 - delta))
            XCTAssertEqual(container.pendingBoundary?.pageStep, delta)
            XCTAssertTrue(container.handleChapterLoadFailure(1 + delta))
        }
    }

    @MainActor
    func testRemovedReplacementDoesNotResaveTheOldPositionWithinTheReplacement() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let result = try XCTUnwrap(reader.pagination.cache[0])
        let old = ReaderRecord(chapterIndex: 0, originalByteOffset: 0, replacementOffset: 200)
        let restored = reader.pageModel(from: old, chapterIndex: 0, result: result)
        XCTAssertEqual(restored.originalByteOffset, 0)
        XCTAssertEqual(restored.replacementOffset, 0)
    }

    @MainActor
    func testReverseSwipeSupersedesBoundaryTapSuccessAndFailure() async throws {
        for fails in [false, true] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
            defer { window.isHidden = true; window.rootViewController = nil }
            let result = try XCTUnwrap(reader.pagination.cache[0])
            XCTAssertGreaterThan(result.pageCount, 1)
            let last = reader.makePageModel(chapterIndex: 0, pageIndex: result.pageCount - 1, result: result)
            let previous = try XCTUnwrap(reader.adjacentPageModel(from: last, delta: -1))
            reader.currentPageModel = last
            reader.pagination.retainChapters([0])
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            let pending = reader.pagination.load(1, operation: {
                await gate.wait()
                if fails { throw ReaderV2Error.pageUnavailable }
                return result
            })
            reader.goToAdjacentPage(delta: 1)
            let opening = try XCTUnwrap(reader.pagination.openTask)
            try await waitForReviewGate(gate)
            reader.pageTurnCompleted(to: previous)
            XCTAssertTrue(opening.isCancelled)
            if fails { reader.pageTurnCompleted(to: last) }
            await gate.release()
            _ = await pending.result
            await opening.value
            XCTAssertEqual(reader.currentPageModel, fails ? last : previous)
            XCTAssertNil(reader.presentedViewController)
        }
    }

    @MainActor
    func testSupersededTapCannotOverrideChapterNavigationOrShowAnError() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let tap = ReaderAreaTapTestGesture()
        tap.testPoint = CGPoint(x: reader.view.bounds.width * 0.9, y: reader.view.bounds.height * 0.5)
        for _ in 0..<4 { reader.perform(NSSelectorFromString("pageTapGestureRecognized:"), with: tap) }
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        menu.onNextChapter?()
        try await waitForImportUI {
            reader.children.compactMap { $0 as? ReaderPageContainer }.first?.currentPageModel?.chapterIndex == 1
        }
        await Task.yield()
        XCTAssertEqual(reader.children.compactMap { $0 as? ReaderPageContainer }.first?.currentPageModel?.chapterIndex, 1)
        XCTAssertNil(reader.presentedViewController)
    }

    @MainActor
    func testManualScrollRefreshesWidgetsAndPreloadsPreviousChapter() throws {
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func section(_ chapter: Int, page: Int) -> ReaderScrollSection {
            let model = ReaderPageModel(chapterCount: 4, chapterIndex: chapter, pageCount: 2,
                pageIndex: page, chapterProgress: 0)
            let text = NSAttributedString(string: "正文", attributes: [.font: UIFont.systemFont(ofSize: 18)])
            let slice = ReaderDivisionPage(attributedText: text, displayRange: NSRange(location: 0, length: text.length), usedHeight: 1000)
            return ReaderScrollSection(chapterIndex: chapter, title: "章节\(chapter)",
                rows: [.init(page: slice, model: model)])
        }
        let sections = [section(1, page: 0), section(2, page: 1)]
        container.reload(sections: sections, layout: .phone, theme: .dark)
        container.view.layoutIfNeeded()
        container.display(pageModel: sections[0].modelAt(0))
        container.scrollByPage(delta: 1)
        let table = container.tableView
        container.scrollViewWillBeginDragging(table)
        let tracking = AutoReadTrackingTestScrollView(frame: table.bounds)
        tracking.simulatedTracking = true
        var finished = 0
        var previousLoads = 0
        container.onManualScrollFinished = { finished += 1 }
        container.onLoadChapter = { delta in
            if delta < 0 { previousLoads += 1 }
            return true
        }
        table.setContentOffset(CGPoint(x: 0, y: 1100), animated: false)
        table.layoutIfNeeded()
        tracking.contentOffset = table.contentOffset
        container.scrollViewDidScroll(tracking)
        XCTAssertEqual(container.currentPageModel?.chapterIndex, 2)
        XCTAssertEqual(container.chapterTitleLabel.text, "章节2")
        XCTAssertEqual(container.bottomWidgetView.progressLabel.text, "2/2")
        XCTAssertEqual(finished, 0, "组件必须在拖动过程中更新，不等停稳")
        table.setContentOffset(CGPoint(x: 0, y: 100), animated: false)
        table.layoutIfNeeded()
        tracking.contentOffset = table.contentOffset
        container.scrollViewDidScroll(tracking)
        XCTAssertEqual(container.chapterTitleLabel.text, "章节1")
        XCTAssertGreaterThan(previousLoads, 0, "接近顶部即可预取，不必先拉进回弹区")
        XCTAssertGreaterThan(table.contentOffset.y, -table.adjustedContentInset.top)
        container.scrollViewDidEndDragging(table, willDecelerate: false)
        XCTAssertEqual(finished, 1)
        let start = table.contentOffset.y
        let distance = table.bounds.height - table.adjustedContentInset.top - table.adjustedContentInset.bottom
            - ReaderLayout.phone.fontSize - ReaderLayout.phone.lineSpacing
        container.scrollByPage(delta: 1)
        XCTAssertEqual(table.contentOffset.y, start + distance, accuracy: 1)
        XCTAssertEqual(finished, 2)
    }

    @MainActor
    func testBoundaryTapWaitsForAppendedChapterAndUserDragCancelsQueuedStep() async throws {
        for cancels in [false, true] {
            let container = ReaderScrollContainer()
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = container
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            func section(_ index: Int) -> ReaderScrollSection {
                let model = ReaderPageModel(chapterCount: 3, chapterIndex: index, pageCount: 1,
                    pageIndex: 0, chapterProgress: 0)
                return readerV2ScrollSection(chapterIndex: index, model: model, height: 1200)
            }
            container.reload(sections: [section(0)], layout: .phone, theme: .dark)
            container.view.layoutIfNeeded()
            let table = container.tableView
            let bottom = table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height
            table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
            var requests = 0
            container.onLoadChapter = { delta in
                XCTAssertEqual(delta, 1)
                requests += 1
                return true
            }
            container.scrollByPage(delta: 1)
            XCTAssertEqual(requests, 1)
            XCTAssertFalse(container.handleChapterLoadFailure(2), "其他章节预读失败不能取消本次翻屏")
            container.appendSections([section(1)])
            let anchor = table.contentOffset.y
            if cancels { container.scrollViewWillBeginDragging(table) }
            let nextTurn = expectation(description: "边界翻屏回调已执行")
            DispatchQueue.main.async { nextTurn.fulfill() }
            await fulfillment(of: [nextTurn], timeout: 2)
            if cancels { XCTAssertEqual(table.contentOffset.y, anchor, accuracy: 0.1) }
            else { XCTAssertGreaterThan(table.contentOffset.y, anchor) }
        }
    }

    @MainActor
    func testScrollDisplayAtSliceStartNeverMovesBeforeTargetRow() throws {
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 650))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let text = "第一行\n第二行\n"
        let map = try ReaderTextFilter.identityFilteredText(for: text + text + text)
        let attributed = NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 18)])
        let length = attributed.length
        let rows = (0..<3).map { index -> ReaderScrollSection.Row in
            let range = NSRange(location: index * length, length: length)
            let page = ReaderDivisionPage(attributedText: attributed, displayRange: range, usedHeight: index == 2 ? 1000 : 300)
            let model = ReaderPageModel(chapterCount: 1, chapterIndex: 0, pageCount: 3,
                pageIndex: index, chapterProgress: Double(index) / 3,
                originalByteOffset: map.originalByteOffset(atDisplayUTF16Index: range.location))
            return .init(page: page, model: model)
        }
        let sections = [ReaderScrollSection(chapterIndex: 0, title: "章节", rows: rows, positionMap: map,
            chapterByteLength: (text + text + text).utf8.count)]
        container.reload(sections: sections, layout: .notchedPhone, theme: .dark)
        container.view.layoutIfNeeded()
        let model = sections[0].modelAt(1)
        container.display(pageModel: model)
        let expected = container.tableView.rectForRow(at: IndexPath(row: 1, section: 0)).minY - container.tableView.adjustedContentInset.top
        XCTAssertEqual(container.tableView.contentOffset.y, expected, accuracy: 0.001)
        var sameFirstLine = model
        sameFirstLine.originalByteOffset = map.originalByteOffset(atDisplayUTF16Index: length + 1)
        container.display(pageModel: sameFirstLine)
        XCTAssertGreaterThanOrEqual(container.tableView.contentOffset.y, expected)
        var secondLine = model
        secondLine.originalByteOffset = map.originalByteOffset(atDisplayUTF16Index: length + 4)
        container.globalProgress = { $0 == secondLine ? 0.42 : 0.1 }
        var visibility = ReaderSettings.WidgetVisibility.default
        visibility.globalProgress = true
        container.updateWidgetVisibility(visibility)
        container.display(pageModel: secondLine)
        let cell = try XCTUnwrap(container.tableView.cellForRow(at: IndexPath(row: 1, section: 0)) as? ReaderScrollPageCell)
        let top = try XCTUnwrap(cell.textView.textLineTop(containingUTF16Index: 4))
        XCTAssertEqual(container.tableView.contentOffset.y, expected + top, accuracy: 0.5)
        XCTAssertEqual(container.topVisiblePageModel()?.originalByteOffset, secondLine.originalByteOffset)
        XCTAssertTrue(container.bottomWidgetView.progressLabel.text?.contains("42.00%") == true)
    }

    @MainActor
    func testReaderScrollContainerLoadsSectionsRowsAndHeights() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let secondModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let section = ReaderScrollSection(
            chapterIndex: 0,
            title: "滚动章节",
            rows: [
                .init(page: .init(attributedText: NSAttributedString(string: "第一页"),
                    displayRange: NSRange(location: 0, length: 3), usedHeight: 120), model: firstModel),
                .init(page: .init(attributedText: NSAttributedString(string: "第二页"),
                    displayRange: NSRange(location: 3, length: 3), usedHeight: 180), model: secondModel)
            ]
        )

        container.reload(
            sections: [section],
            layout: .phone,
            theme: .standard
        )
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        container.view.layoutIfNeeded()

        XCTAssertEqual(container.turnPageType, .scroll)
        XCTAssertFalse(container.tableView.showsVerticalScrollIndicator)
        XCTAssertNil(container.tableView.layer.mask)
        XCTAssertEqual(container.tableView.contentInset.top, ReaderLayout.phone.topMargin, accuracy: 0.1)
        XCTAssertEqual(container.tableView.contentInset.bottom, ReaderLayout.phone.bottomMargin, accuracy: 0.1)
        XCTAssertEqual(container.tableView.estimatedRowHeight, 0, accuracy: 0.1)
        XCTAssertFalse(container.bottomWidgetView.progressLabel.isHidden)
        XCTAssertEqual(container.tableView.numberOfSections, 1)
        XCTAssertEqual(container.tableView.numberOfRows(inSection: 0), 2)
        XCTAssertEqual(
            container.tableView(
                container.tableView,
                heightForRowAt: IndexPath(row: 1, section: 0)
            ),
            180
        )
        XCTAssertEqual(container.indexPath(for: secondModel), Optional(IndexPath(row: 1, section: 0)))

        container.display(pageModel: firstModel)

        XCTAssertEqual(container.currentPageModel, Optional(firstModel))
        XCTAssertEqual(container.chapterTitleLabel.text, Optional("滚动章节"))
    }

    @MainActor
    func testReaderScrollContainerAppendsAndPrependsSections() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: 1)
        let nextModel = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: 2)
        let previousModel = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: 0)
        let first = readerV2ScrollSection(chapterIndex: 1, model: firstModel)
        let next = readerV2ScrollSection(chapterIndex: 2, model: nextModel)
        let previous = readerV2ScrollSection(chapterIndex: 0, model: previousModel)

        container.reload(sections: [first], layout: .phone, theme: .standard)
        container.appendSections([next])
        container.prependSections([previous])
        container.view.layoutIfNeeded()

        XCTAssertEqual(container.tableView.numberOfSections, 3)
        XCTAssertEqual(container.indexPath(for: previousModel), Optional(IndexPath(row: 0, section: 0)))
        XCTAssertEqual(container.indexPath(for: firstModel), Optional(IndexPath(row: 0, section: 1)))
        XCTAssertEqual(container.indexPath(for: nextModel), Optional(IndexPath(row: 0, section: 2)))
    }

    @MainActor
    func testReaderScrollContainerDoesNotNotifyEveryAutoReadProgressTick() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let secondModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let section = ReaderScrollSection(
            chapterIndex: 0,
            title: "Chapter",
            rows: [
                .init(page: .init(attributedText: NSAttributedString(string: "first page text"),
                    displayRange: NSRange(location: 0, length: 15), usedHeight: 300), model: firstModel),
                .init(page: .init(attributedText: NSAttributedString(string: "second page text"),
                    displayRange: NSRange(location: 15, length: 16), usedHeight: 700), model: secondModel)
            ]
        )
        var completedModels: [ReaderPageModel] = []
        container.onPageTurnCompleted = { pageModel in
            completedModels.append(pageModel)
        }

        container.reload(sections: [section], layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.display(pageModel: firstModel)

        container.tableView.contentOffset.y = -container.tableView.adjustedContentInset.top + 80
        container.notifyVisiblePageFromAutoRead()
        XCTAssertTrue(completedModels.isEmpty)

        container.tableView.contentOffset.y = -container.tableView.adjustedContentInset.top + 340
        container.notifyVisiblePageFromAutoRead()
        XCTAssertEqual(completedModels.map(\.pageIndex), [1])
        XCTAssertEqual(container.topVisiblePageModel()?.pageIndex, 1)
    }

    @MainActor
    func testWidgetSnapshotOnlyChangesWhenPageChangesOrWidgetIsEnabled() {
        let device = UIDevice.current
        let original = device.isBatteryMonitoringEnabled
        defer { device.isBatteryMonitoringEnabled = original }
        for prior in [false, true] {
            device.isBatteryMonitoringEnabled = prior
            // 模拟器可能忽略启用请求，采样前后的实际状态必须一致。
            let before = device.isBatteryMonitoringEnabled
            _ = ReaderBatterySnapshot.current
            XCTAssertEqual(device.isBatteryMonitoringEnabled, before)
        }

        var status = ReaderPageStatus()
        var page = readerV2PageModel(pageIndex: 0, pageCount: 3)
        var visibility = ReaderSettings.WidgetVisibility.default
        visibility.time = true
        visibility.batteryIcon = true
        visibility.batteryPercentage = true
        var reads = 0
        let read: @MainActor () -> ReaderBatterySnapshot = {
            reads += 1
            return ReaderBatterySnapshot(level: 0.75, state: .charging)
        }
        XCTAssertTrue(status.update(page: page, visibility: visibility, readBattery: read))
        let first = status.time
        XCTAssertNotNil(first)
        page.originalByteOffset = 36
        XCTAssertFalse(status.update(page: page, visibility: visibility, readBattery: read))
        XCTAssertEqual(first, status.time)
        XCTAssertEqual(reads, 1)
        page.pageIndex = 1
        XCTAssertTrue(status.update(page: page, visibility: visibility, readBattery: read))
        XCTAssertEqual(reads, 2)
        visibility.batteryIcon = false
        visibility.batteryPercentage = false
        XCTAssertTrue(status.update(page: page, visibility: visibility, readBattery: read))
        XCTAssertNil(status.battery)
        XCTAssertEqual(reads, 2)
        visibility.batteryIcon = true
        XCTAssertTrue(status.update(page: page, visibility: visibility, readBattery: read))
        XCTAssertEqual(reads, 3)
    }

    @MainActor
    func testReaderScrollPageCellConfiguresPageModelAndText() {
        let cell = ReaderScrollPageCell(
            style: .default,
            reuseIdentifier: ReaderScrollPageCell.reuseIdentifier
        )
        let model = readerV2PageModel(pageIndex: 0, pageCount: 1)

        cell.configure(
            attributedText: NSAttributedString(string: "visible"),
            pageModel: model,
            layout: .phone,
            theme: .dark
        )
        cell.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        cell.layoutIfNeeded()

        XCTAssertEqual(cell.pageModel, Optional(model))
        XCTAssertEqual(cell.textView.attributedText.string, "visible")
        var layout = ReaderLayout.phone
        layout.leftMargin = 16.4
        layout.rightMargin = 16.5
        cell.updateMargins(layout)
        cell.layoutIfNeeded()
        XCTAssertEqual(cell.textView.frame.width, layout.contentRect(in: cell.contentView.bounds).width)
    }
}

@MainActor
final class ReaderAreaTapTestGesture: UITapGestureRecognizer {
    var testPoint = CGPoint.zero
    override var state: UIGestureRecognizer.State {
        get { .ended }
        set { }
    }
    override func location(in view: UIView?) -> CGPoint { testPoint }
}

@MainActor
private final class ReaderPageDataSourceProbe: NSObject, UIPageViewControllerDataSource {
    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? { nil }
    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? { nil }
}
