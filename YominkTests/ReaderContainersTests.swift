import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

final class ReaderContainersTests: ReaderV2TestCase {

    @MainActor
    func testScrollReloadAppendingChapterPreservesVisiblePosition() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let sections = (0..<3).map { index -> ReaderScrollSection in
            let model = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: index)
            var section = readerV2ScrollSection(chapterIndex: index, model: model)
            section.heights = [1200]
            return section
        }
        container.reload(sections: Array(sections.prefix(2)), layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.tableView.setContentOffset(CGPoint(x: 0, y: 300), animated: false)
        container.tableView.layoutIfNeeded()
        let visible = container.visibleChapterIndexes
        let oldOffset = container.tableView.contentOffset.y
        container.reload(sections: sections, layout: .phone, theme: .standard, preservesVisualPosition: true)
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
            var section = readerV2ScrollSection(chapterIndex: index, model: model)
            section.heights = [1200]
            return section
        }
        container.reload(sections: Array(sections.suffix(2)), layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        let oldRect = container.tableView.rectForRow(at: IndexPath(row: 0, section: 0))
        container.tableView.setContentOffset(CGPoint(x: 0, y: oldRect.minY + 300), animated: false)
        container.tableView.layoutIfNeeded()
        let visible = container.visibleChapterIndexes
        container.reload(sections: sections, layout: .phone, theme: .standard, preservesVisualPosition: true)
        let newRect = container.tableView.rectForRow(at: IndexPath(row: 0, section: 1))
        XCTAssertEqual(container.visibleChapterIndexes, visible)
        XCTAssertEqual(container.tableView.contentOffset.y - newRect.minY, 300, accuracy: 0.5)
    }

    @MainActor
    func testScrollChapterEvictionPreservesVisibleRowPosition() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let sections = (0..<8).map { index -> ReaderScrollSection in
            let model = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: index)
            var section = readerV2ScrollSection(chapterIndex: index, model: model)
            section.heights = [1200]
            return section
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

        XCTAssertNil(cell.textView.contentRectOverride)
        XCTAssertNil(cell.textView.frameRef)

        cell.frame = CGRect(x: 0, y: 0, width: 320, height: 420)
        cell.contentView.frame = cell.bounds
        cell.setNeedsLayout()
        cell.layoutIfNeeded()

        XCTAssertNil(cell.textView.contentRectOverride)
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

        XCTAssertEqual(pageContainer.turnPageType, .horizontalScroll)
        XCTAssertFalse(pageContainer.pageViewController.isDoubleSided)
        XCTAssertTrue(pageContainer.view.isOpaque)
        XCTAssertTrue(pageContainer.pageViewController.view.isOpaque)

        let curlContainer = ReaderPageCurlContainer()
        curlContainer.loadViewIfNeeded()
        curlContainer.apply(theme: .standard)

        XCTAssertEqual(curlContainer.turnPageType, .pageCurl)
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
        container.display(pageModel: firstModel, pageController: first, direction: .forward, animated: false)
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
        container.display(pageModel: firstModel, pageController: first, direction: .forward, animated: false)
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
            direction: .forward,
            animated: false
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
    func testReaderPageCurlContainerAlternatesBackPageAndContentPage() {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        container.view.layoutIfNeeded()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let secondModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let firstController = readerV2PageController(pageModel: firstModel)

        container.makePageController = { [weak self] model in
            self?.readerV2PageController(pageModel: model)
        }
        container.adjacentPageModel = { model, delta in
            guard model.pageIndex == 0, delta == 1 else {
                return nil
            }
            return secondModel
        }

        container.display(
            pageModel: firstModel,
            pageController: firstController,
            direction: .forward,
            animated: false
        )
        container.pageViewController.view.layoutIfNeeded()
        firstController.view.frame = container.pageViewController.view.bounds
        firstController.view.layoutIfNeeded()
        let backPage = container.pageViewController(
            container.pageViewController,
            viewControllerAfter: firstController
        ) as? ReaderPageCurlBackViewController
        let repeatedBackPage = container.pageViewController(
            container.pageViewController,
            viewControllerAfter: firstController
        ) as? ReaderPageCurlBackViewController
        let next = backPage.flatMap {
            container.pageViewController(
                container.pageViewController,
                viewControllerAfter: $0
            ) as? ReaderPageViewController
        }

        XCTAssertNotNil(backPage?.mirroredImage)
        XCTAssertEqual(backPage?.mirroredImage?.imageOrientation, .upMirrored)
        XCTAssertTrue(backPage?.view.backgroundColor?.isEqual(ReaderTheme.standard.backgroundColor) ?? false)
        XCTAssertEqual(backPage?.view.isOpaque, true)
        XCTAssertTrue(backPage === repeatedBackPage)
        XCTAssertEqual(next?.pageModel, Optional(secondModel))
    }

    @MainActor
    func testReaderPageCurlContainerUsesBackPageSourceForReversePage() {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        container.view.layoutIfNeeded()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let secondModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let secondController = readerV2PageController(pageModel: secondModel)

        container.makePageController = { [weak self] model in
            self?.readerV2PageController(pageModel: model)
        }
        container.adjacentPageModel = { model, delta in
            guard model.pageIndex == 1, delta == -1 else {
                return nil
            }
            return firstModel
        }

        container.display(
            pageModel: secondModel,
            pageController: secondController,
            direction: .forward,
            animated: false
        )
        container.pageViewController.view.layoutIfNeeded()
        secondController.view.frame = container.pageViewController.view.bounds
        secondController.view.layoutIfNeeded()
        let backPage = container.pageViewController(
            container.pageViewController,
            viewControllerBefore: secondController
        ) as? ReaderPageCurlBackViewController
        let previous = backPage.flatMap {
            container.pageViewController(
                container.pageViewController,
                viewControllerBefore: $0
            ) as? ReaderPageViewController
        }

        XCTAssertNotNil(backPage?.mirroredImage)
        XCTAssertEqual(previous?.pageModel, Optional(firstModel))
        XCTAssertTrue(backPage?.sourcePageController === previous, "回翻纸背必须来自上一页")
        if let backPage, let previous {
            XCTAssertTrue(container.readerViewControllerBefore(backPage) === previous, "重复查询不能创建另一份正文")
            XCTAssertTrue(container.readerViewControllerAfter(backPage) === secondController, "取消回翻应回到原来的当前页")
            XCTAssertEqual(previous.view.bounds.size, container.pageViewController.view.bounds.size)
        }
    }

    @MainActor
    func testCurlBookBoundariesNeverVendOrLeaveReaderOnABackPage() {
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
        container.display(pageModel: first.pageModel!, pageController: first, direction: .forward, animated: false)
        XCTAssertNil(container.readerViewControllerBefore(first))
        XCTAssertTrue(container.currentPageController() === first)
        container.display(pageModel: last.pageModel!, pageController: last, direction: .forward, animated: false)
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
            container.display(pageModel: first.pageModel!, pageController: first, direction: .forward, animated: false)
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
    func testOldPageAnimationCompletionCannotEndNewTransition() {
        let container = ReaderPageContainer()
        let old = container.beginPageTransition()
        let current = container.beginPageTransition()
        XCTAssertFalse(container.finishPageTransition(generation: old))
        XCTAssertTrue(container.isTransitioning)
        XCTAssertTrue(container.finishPageTransition(generation: current))
        XCTAssertFalse(container.isTransitioning)
    }

    @MainActor
    func testCurlCancelledTurnReleasesIdlePagesAndInvalidationRebuildsFollowingPage() throws {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        container.view.layoutIfNeeded()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let nextModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let first = readerV2PageController(pageModel: firstModel)
        var made = 0
        container.adjacentPageModel = { model, delta in model.pageIndex == 0 && delta == 1 ? nextModel : nil }
        container.makePageController = { model in made += 1; return self.readerV2PageController(pageModel: model) }
        container.display(pageModel: firstModel, pageController: first, direction: .forward, animated: false)
        first.view.frame = container.pageViewController.view.bounds
        first.view.layoutIfNeeded()
        let back = try XCTUnwrap(container.readerViewControllerAfter(first) as? ReaderPageCurlBackViewController)
        var next = container.readerViewControllerAfter(back) as? ReaderPageViewController
        weak var weakNext: ReaderPageViewController? = next
        XCTAssertNotNil(back.followingPageController)
        container.readerWillTransition(to: [back])
        container.readerDidFinishPageTurn(in: container.pageViewController, transitionCompleted: false)
        next = nil
        XCTAssertNil(back.sourcePageController, "空闲纸背不能长持有整页")
        XCTAssertNil(back.followingPageController)
        XCTAssertNil(weakNext)
        let reused = try XCTUnwrap(container.readerViewControllerAfter(first) as? ReaderPageCurlBackViewController)
        XCTAssertTrue(reused === back)
        _ = container.readerViewControllerAfter(reused)
        let count = made
        container.invalidateAdjacentPages()
        let refreshed = try XCTUnwrap(container.readerViewControllerAfter(first) as? ReaderPageCurlBackViewController)
        XCTAssertNil(refreshed.followingPageController)
        let following = try XCTUnwrap(container.readerViewControllerAfter(refreshed) as? ReaderPageViewController)
        XCTAssertEqual(following.pageModel, nextModel)
        XCTAssertEqual(made, count + 1, "缓存失效后必须重取邻页")
    }

    @MainActor
    func testScrollAnimationDefersTableMutationsAndKeepsTopAnchorAfterFinishing() throws {
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func section(_ chapter: Int) -> ReaderScrollSection {
            let model = ReaderPageModel(chapterCount: 4, chapterIndex: chapter, pageCount: 1,
                pageIndex: 0, chapterProgress: 0, usesPageIndex: false)
            return ReaderScrollSection(chapterIndex: chapter, title: "章节\(chapter)",
                items: [NSAttributedString(string: String(repeating: "测试正文用于精确滚动锚点。\n", count: 80),
                    attributes: [.font: UIFont.systemFont(ofSize: 18)])], heights: [2400], pageModels: [model], fullProgresses: [0])
        }
        container.reload(sections: [section(1)], layout: .phone, theme: .dark)
        container.view.layoutIfNeeded()
        let table = container.tableView
        table.setContentOffset(CGPoint(x: 0, y: 800), animated: false)
        let distance = table.bounds.height - table.adjustedContentInset.top - table.adjustedContentInset.bottom
            - ReaderLayout.phone.fontSize - ReaderLayout.phone.lineSpacing
        let target = CGPoint(x: 0, y: 800 - distance)
        var previousLoads = 0
        var saves = 0
        container.onLoadPreviousChapter = { previousLoads += 1 }
        container.onManualScrollFinished = { saves += 1 }
        container.scrollByPage(delta: -1, animated: true)
        XCTAssertEqual(previousLoads, 0, "动画未结束时不应同步插入上一章")
        container.prependSections([section(0)])
        container.appendSections([section(2)])
        container.retainChapters([0, 1, 2])
        container.updateWidgetVisibility(.hidden)
        XCTAssertEqual(container.sections.map(\.chapterIndex), [1])
        table.setContentOffset(target, animated: false)
        table.layoutIfNeeded()
        container.scrollViewDidEndScrollingAnimation(table)
        XCTAssertEqual(container.sections.map(\.chapterIndex), [0, 1, 2])
        XCTAssertTrue(container.chapterTitleLabel.isHidden)
        let currentRect = table.rectForRow(at: IndexPath(row: 0, section: 1))
        XCTAssertEqual(table.contentOffset.y - currentRect.minY, target.y, accuracy: 1)
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(previousLoads, 0, "上一章已在动画结束后插入，不应再从新全局偏移误触发加载")
        let before = table.contentOffset.y
        container.scrollByPage(delta: 1, animated: false)
        XCTAssertGreaterThan(table.contentOffset.y, before)
        XCTAssertEqual(saves, 2, "同步更新结束不能留下幽灵动画状态")
    }

    @MainActor
    func testReaderPageContainerFiltersCurlBackPageWhenFindingContentPage() {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        let model = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let pageController = readerV2PageController(pageModel: model)
        let backPage = ReaderPageCurlBackViewController()
        backPage.mirror(from: pageController.view)

        XCTAssertEqual(
            container.contentPageController(in: [backPage, pageController])?.pageModel,
            Optional(model)
        )
    }

    @MainActor
    func testScrollInsetsMatchBodyMarginsAndStillProtectWidgetsOutsideThem() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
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
    func testManualScrollRefreshesWidgetsAndPreloadsPreviousChapterAfterInterruptingAnimation() throws {
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func section(_ chapter: Int, page: Int) -> ReaderScrollSection {
            let model = ReaderPageModel(chapterCount: 4, chapterIndex: chapter, pageCount: 2,
                pageIndex: page, chapterProgress: 0, usesPageIndex: true)
            return ReaderScrollSection(chapterIndex: chapter, title: "章节\(chapter)",
                items: [NSAttributedString(string: "正文", attributes: [.font: UIFont.systemFont(ofSize: 18)])],
                heights: [1000], pageModels: [model], fullProgresses: [0])
        }
        let sections = [section(1, page: 0), section(2, page: 1)]
        container.reload(sections: sections, layout: .phone, theme: .dark)
        container.view.layoutIfNeeded()
        let initial = sections[0].pageModels[0]
        container.display(pageModel: initial, pageController: readerV2PageController(pageModel: initial), direction: .forward, animated: false)
        container.scrollByPage(delta: 1, animated: true)
        let table = container.tableView
        container.scrollViewWillBeginDragging(table)
        let tracking = AutoReadTrackingTestScrollView(frame: table.bounds)
        tracking.simulatedTracking = true
        var finished = 0
        var previousLoads = 0
        container.onManualScrollFinished = { finished += 1 }
        container.onLoadPreviousChapter = { previousLoads += 1 }
        // 明确交付一次被拖动打断后的旧动画回调，不能提前保存或改变拖动态。
        container.scrollViewDidEndScrollingAnimation(table)
        XCTAssertEqual(finished, 0)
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
        container.scrollByPage(delta: 1, animated: true)
        table.setContentOffset(CGPoint(x: 0, y: start + distance), animated: false)
        container.scrollViewDidEndScrollingAnimation(table)
        XCTAssertEqual(finished, 2, "有效的程序滚动结束仍须保存")
        container.scrollViewDidEndScrollingAnimation(table)
        XCTAssertEqual(finished, 2, "重复动画回调不能再次报告完成")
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
                    pageIndex: 0, chapterProgress: 0, usesPageIndex: false)
                return ReaderScrollSection(chapterIndex: index, title: "章节",
                    items: [NSAttributedString(string: "正文")], heights: [1200], pageModels: [model], fullProgresses: [0])
            }
            container.reload(sections: [section(0)], layout: .phone, theme: .dark)
            container.view.layoutIfNeeded()
            let table = container.tableView
            let bottom = table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height
            table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
            var requests = 0
            container.onLoadNextChapter = { requests += 1 }
            container.scrollByPage(delta: 1, animated: false)
            XCTAssertEqual(requests, 1)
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
        let map = ReaderTextFilter.identityFilteredText(for: text + text + text)
        let attributed = NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 18)])
        let length = attributed.length
        let sections = [ReaderScrollSection(chapterIndex: 0, title: "章节",
            items: [attributed, attributed, attributed], heights: [300, 300, 1000],
            pageModels: (0..<3).map { ReaderPageModel(chapterCount: 1, chapterIndex: 0, pageCount: 3,
                pageIndex: $0, chapterProgress: Double($0) / 3, usesPageIndex: false,
                originalByteOffset: map.originalByteOffset(atDisplayUTF16Index: $0 * length)) },
            fullProgresses: [0, 0.33, 0.66],
            sourceRanges: (0..<3).map { NSRange(location: $0 * length, length: length) },
            sourceLengths: [length * 3, length * 3, length * 3], positionMap: map,
            chapterByteLength: (text + text + text).utf8.count)]
        container.reload(sections: sections, layout: .notchedPhone, theme: .dark)
        container.view.layoutIfNeeded()
        let model = sections[0].pageModels[1]
        container.display(pageModel: model, pageController: readerV2PageController(pageModel: model), direction: .forward, animated: false)
        let expected = container.tableView.rectForRow(at: IndexPath(row: 1, section: 0)).minY - container.tableView.adjustedContentInset.top
        XCTAssertEqual(container.tableView.contentOffset.y, expected, accuracy: 0.001)
        var sameFirstLine = model
        sameFirstLine.originalByteOffset = map.originalByteOffset(atDisplayUTF16Index: length + 1)
        container.display(pageModel: sameFirstLine, pageController: readerV2PageController(pageModel: sameFirstLine), direction: .forward, animated: false)
        XCTAssertGreaterThanOrEqual(container.tableView.contentOffset.y, expected)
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
            items: [
                NSAttributedString(string: "第一页"),
                NSAttributedString(string: "第二页")
            ],
            heights: [120, 180],
            pageModels: [firstModel, secondModel],
            fullProgresses: [0.1, 0.2],
            bookTitle: "Book Title"
        )

        container.reload(
            sections: [section],
            layout: .phone,
            theme: .standard
        )
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        container.view.layoutIfNeeded()

        XCTAssertEqual(container.turnPageType, .verticalContinuous)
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

        container.display(
            pageModel: firstModel,
            pageController: readerV2PageController(pageModel: firstModel),
            direction: .forward,
            animated: false
        )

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
    func testReaderScrollContainerDoesNotNotifyNonNormalVisiblePage() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let loadingModel = ReaderPageModel(
            chapterCount: 1,
            chapterIndex: 0,
            pageCount: 1,
            pageIndex: 0,
            chapterProgress: 0,
            usesPageIndex: true,
            pageStatus: .loading
        )
        let section = readerV2ScrollSection(chapterIndex: 0, model: loadingModel)
        var completedModel: ReaderPageModel?
        container.onPageTurnCompleted = { pageModel in
            completedModel = pageModel
        }

        container.reload(sections: [section], layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.notifyVisiblePageFromAutoRead()

        XCTAssertNil(completedModel)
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
            items: [
                NSAttributedString(string: "first page text"),
                NSAttributedString(string: "second page text")
            ],
            heights: [300, 300],
            pageModels: [firstModel, secondModel],
            fullProgresses: [0, 0.5],
            sourceRanges: [
                NSRange(location: 0, length: 100),
                NSRange(location: 100, length: 100)
            ],
            sourceLengths: [200, 200]
        )
        var completedModels: [ReaderPageModel] = []
        container.onPageTurnCompleted = { pageModel in
            completedModels.append(pageModel)
        }

        container.reload(sections: [section], layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.display(
            pageModel: firstModel,
            pageController: readerV2PageController(pageModel: firstModel),
            direction: .forward,
            animated: false
        )

        container.tableView.contentOffset.y = -container.tableView.adjustedContentInset.top + 80
        container.notifyVisiblePageFromAutoRead()
        XCTAssertTrue(completedModels.isEmpty)

        container.tableView.contentOffset.y = -container.tableView.adjustedContentInset.top + 340
        container.notifyVisiblePageFromAutoRead()
        XCTAssertEqual(completedModels.map(\.pageIndex), [1])
        XCTAssertTrue(completedModels.last?.usesPageIndex == true)
        XCTAssertFalse(container.topVisiblePageModel()?.usesPageIndex ?? true)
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
        XCTAssertNil(cell.textView.displayRange)
    }
}

@MainActor
private final class ReaderAreaTapTestGesture: UITapGestureRecognizer {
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
