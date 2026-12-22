import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

final class ReaderAutoReadTests: ReaderV2TestCase {

    @MainActor
    func testAutoReadPaginationPauseDoesNotResumeInBackgroundOrAfterStop() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scroll.contentSize = CGSize(width: 100, height: 1000)
        let controller = ReaderAutoReadController()
        controller.start(scrollView: scroll, speed: 60)
        controller.pauseForPagination()
        controller.pauseForBackground()
        controller.resumeAfterPaginationIfNeeded(scrollView: scroll)
        XCTAssertFalse(controller.hasDisplayLink)
        controller.advance()
        XCTAssertEqual(scroll.contentOffset.y, 0)
        controller.resumeAfterBackgroundIfNeeded(scrollView: scroll)
        XCTAssertTrue(controller.hasDisplayLink)
        controller.pauseForPagination()
        controller.stop()
        controller.resumeAfterPaginationIfNeeded(scrollView: scroll)
        XCTAssertFalse(controller.hasDisplayLink)
        XCTAssertFalse(controller.isReading)
    }

    @MainActor
    func testAutoReadWaitsForNativeTouchAndStartupDelayAndRechecksAppendedContent() async throws {
        let scroll = AutoReadTrackingTestScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scroll.contentSize = CGSize(width: 100, height: 1000)
        let controller = ReaderAutoReadController()
        defer { controller.stop() }
        controller.start(scrollView: scroll, speed: 60)
        scroll.simulatedTracking = true
        controller.advance()
        XCTAssertEqual(scroll.contentOffset.y, 0)
        scroll.simulatedTracking = false
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(controller.hasDisplayLink, "轻触结束不能跳过剩余启动延时")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(controller.hasDisplayLink)
        controller.pauseForPagination()
        controller.resumeAfterPaginationIfNeeded(scrollView: scroll)
        scroll.contentOffset.y = 900
        var reachedEnd = false
        controller.onScrollTick = { scroll.contentSize.height = 2000 }
        controller.onReachedEnd = { reachedEnd = true }
        controller.advance()
        XCTAssertFalse(reachedEnd, "追加章节后必须按新的最大偏移判断触底")
        scroll.simulatedTracking = true
        let offset = scroll.contentOffset
        controller.advance()
        XCTAssertEqual(scroll.contentOffset, offset)
    }

    @MainActor
    func testAutoReadUsesPointsPerSecondAtThirtySixtyAnd120FramesPerSecond() {
        func distance(frames: Int, speed: Double) -> CGFloat {
            let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
            scroll.contentSize = CGSize(width: 100, height: 10000)
            let controller = ReaderAutoReadController()
            controller.start(scrollView: scroll, speed: speed)
            defer { controller.stop() }
            for _ in 0..<frames { controller.advance(elapsedTime: 1.0 / Double(frames)) }
            return scroll.contentOffset.y
        }
        for speed in [20.0, 30, 60, ReaderSettings.maximumAutoReadSpeed] {
            for frames in [30, 60, 120] {
                XCTAssertEqual(distance(frames: frames, speed: speed), CGFloat(speed), accuracy: 1 / max(UIScreen.main.scale, 1) + 0.000_001)
            }
        }
    }

    @MainActor
    func testAutoReadNearestPixelDiffusionAvoidsZeroDoubleStepAtIntegerPixelSpeeds() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scroll.contentSize = CGSize(width: 100, height: 10000)
        let controller = ReaderAutoReadController()
        defer { controller.stop() }
        controller.start(scrollView: scroll, speed: 60)
        for frame in 0..<300 {
            let before = scroll.contentOffset.y
            controller.advance(elapsedTime: 1.0 / 60 + (frame.isMultiple(of: 2) ? 0.00008 : -0.00008))
            XCTAssertEqual(scroll.contentOffset.y - before, 1, accuracy: 0.000_001)
        }
    }

    @MainActor
    func testAutoReadOffsetsStayOnPhysicalPixelsWithoutSpeedDriftOrEndOverscroll() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scroll.contentSize = CGSize(width: 100, height: 10000)
        let controller = ReaderAutoReadController()
        defer { controller.stop() }
        let scale = max(UIScreen.main.scale, 1)
        controller.start(scrollView: scroll, speed: 31)
        for _ in 0..<1200 {
            controller.advance(elapsedTime: 1.0 / 120)
            let pixels = scroll.contentOffset.y * scale
            XCTAssertEqual(pixels, pixels.rounded(), accuracy: 0.000_001)
        }
        XCTAssertEqual(scroll.contentOffset.y, 310, accuracy: 1 / scale + 0.000_001)
        scroll.contentSize.height = scroll.bounds.height + 1.17
        // 非整像素尺寸和偏移可能被 UIKit 对齐；以原生滚动视图实际接受的末尾偏移为准。
        let bottom = max(-scroll.adjustedContentInset.top,
            scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        XCTAssertGreaterThan(bottom, 1)
        XCTAssertLessThan(bottom, 2)
        scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        let nativeBottom = scroll.contentOffset.y
        XCTAssertEqual(nativeBottom, bottom, accuracy: 0.5 / scale + 0.000_001)
        scroll.contentOffset.y = 1
        for _ in 0..<10 {
            controller.advance()
            XCTAssertEqual(scroll.contentOffset.y, nativeBottom, accuracy: 0.000_001, "到达原生末尾偏移后应保持停住，不得继续前进")
        }
    }

    @MainActor
    func testAutoReadCapsLongFrameGapAndHonorsBackgroundPause() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scroll.contentSize = CGSize(width: 100, height: 10000)
        let controller = ReaderAutoReadController()
        controller.start(scrollView: scroll, speed: 60)
        defer { controller.stop() }
        controller.advance(elapsedTime: 10)
        XCTAssertEqual(scroll.contentOffset.y, 2, accuracy: 0.001)
        let before = scroll.contentOffset.y
        controller.advance(elapsedTime: .nan)
        controller.pauseForBackground()
        controller.advance(elapsedTime: 1.0 / 30)
        XCTAssertEqual(scroll.contentOffset.y, before)
        controller.resumeAfterBackgroundIfNeeded(scrollView: scroll)
        controller.advance(elapsedTime: 1.0 / 60)
        XCTAssertEqual(scroll.contentOffset.y - before, 1, accuracy: 0.001)
        controller.pauseForPagination()
        controller.advance(elapsedTime: 1)
        XCTAssertEqual(scroll.contentOffset.y, before + 1, accuracy: 0.001)
        controller.resumeAfterPaginationIfNeeded(scrollView: scroll)
        controller.updateSpeed(120)
        controller.advance(elapsedTime: 1.0 / 60)
        XCTAssertEqual(scroll.contentOffset.y, before + 3, accuracy: 0.001)
    }

    @MainActor
    func testAutoReadSpeedSaveFailureStopsBeforeAlertAndRestoresPersistedSpeed() async throws {
        for mode in [ReaderSettings.PageMode.scroll, .paged] {
            let database = try AppDatabase.inMemory()
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode, databaseOverride: database)
            defer { window.isHidden = true; window.rootViewController = nil }
            reader.requestStartAutoReading()
            try await waitForImportUI { reader.isAutoReading }
            try await database.writer.write { db in
                try db.execute(sql: "CREATE TRIGGER reject_auto_speed BEFORE UPDATE ON app_settings WHEN NEW.key = 'reader.settings' BEGIN SELECT RAISE(ABORT, '测试自动阅读调速保存失败'); END")
            }
            let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
            panel.speedSlider.value = ReaderV2AutoReadPanelView.sliderValue(forSpeed: 100)
            panel.speedSlider.sendActions(for: .touchUpInside)
            try await waitForImportUI { reader.presentedViewController is UIAlertController }
            XCTAssertFalse(reader.isAutoReading, "错误弹窗背后正文必须停止")
            XCTAssertEqual(panel.speedSlider.value, ReaderV2AutoReadPanelView.sliderValue(forSpeed: ReaderSettings.defaultAutoReadSpeed))
            XCTAssertTrue(reader.children.contains {
                ($0 as? any ReaderContainerProtocol)?.turnPageType == mode
            })
            let spinner = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? UIActivityIndicatorView }.first)
            XCTAssertFalse(spinner.isAnimating)
        }
    }

    @MainActor
    func testAutoReadAtShortFinalPagedOrCurlPageKeepsOriginalPageAndProgress() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl] {
            let database = try AppDatabase.inMemory()
            var bookID: UUID?
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode, endingText: "故事结束。\n", databaseOverride: database) { book, _ in
                bookID = book.id
            }
            let repository = GRDBLibraryRepository(database: database)
            let id = try XCTUnwrap(bookID)
            defer { window.isHidden = true; window.rootViewController = nil }
            let container = try XCTUnwrap(reader.activeContainer as? ReaderPageContainer)
            var target = try XCTUnwrap(container.currentPageModel)
            try await waitForImportUI {
                for _ in 0..<100 {
                    if target.chapterIndex == target.chapterCount - 1, target.pageIndex == target.pageCount - 1 { return true }
                    guard let next = container.adjacentPageModel?(target, 1) else { return false }
                    target = next
                }
                return false
            }
            let page = try XCTUnwrap(container.makePageController?(target))
            container.display(pageModel: target, pageController: page, direction: .forward)
            container.onPageTurnCompleted?(target)
            XCTAssertTrue(page.textView.attributedText.string.contains("故事结束"))
            // 首章和尾章的首屏偏移都可能为零，必须同时等待章节标识写入。
            let expectedID = reader.chapters[target.chapterIndex].id
            let expectedOffset = Int64(try XCTUnwrap(target.originalByteOffset))
            var before: ReadingProgress?
            for _ in 0..<200 {
                before = try await repository.fetchReadingProgress(bookID: id)
                if before?.chapterID == expectedID, before?.chapterOffset == expectedOffset { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTAssertEqual(before?.chapterID, expectedID)
            XCTAssertEqual(before?.chapterOffset, expectedOffset)
            reader.requestStartAutoReading()
            try await waitForImportUI { !reader.isPreparingAutoRead }
            XCTAssertFalse(reader.isAutoReading)
            XCTAssertTrue(reader.children.contains { $0 === container.viewController })
            XCTAssertEqual(container.currentPageModel?.chapterIndex, target.chapterIndex)
            XCTAssertEqual(container.currentPageModel?.pageIndex, target.pageIndex)
            let after = try await repository.fetchReadingProgress(bookID: id)
            XCTAssertEqual(after, before)
        }
    }

    @MainActor
    func testAutoReadNaturalEndRestoresFullyVisibleShortFinalPage() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged, endingText: "故事结束。\n")
        defer { window.isHidden = true; window.rootViewController = nil }
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        try await waitForImportUI { scroll.sections.last?.chapterIndex == 1 }
        let table = scroll.tableView
        let bottom = max(-table.adjustedContentInset.top, table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height)
        table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        table.layoutIfNeeded()
        XCTAssertEqual(scroll.fullyVisibleLastPageModel()?.chapterIndex, 1)
        try await waitForImportUI {
            guard !reader.isAutoReading, let container = reader.children.compactMap({ $0 as? ReaderPageContainer }).first else { return false }
            return container.currentPageModel?.chapterIndex == 1 && container.currentPageModel?.pageIndex == 0
        }
    }

    @MainActor
    func testScrollBookEndBookmarksTopLineAndMovingBackClearsCompletion() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll, endingText: "故事结束。\n")
        defer { window.isHidden = true; window.rootViewController = nil }
        let scroll = try XCTUnwrap(reader.activeContainer as? ReaderScrollContainer)
        try await waitForImportUI { scroll.sections.last?.chapterIndex == 1 }
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        let table = scroll.tableView
        let bottom = table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height
        table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        table.layoutIfNeeded()
        try await waitForImportUI { !reader.isAutoReading }
        XCTAssertEqual(reader.completedAutoReadPage?.chapterIndex, 1)
        let top = try XCTUnwrap(scroll.topVisiblePageModel())
        XCTAssertEqual(top.chapterIndex, 0)
        let chapter = reader.chapters[top.chapterIndex]
        let offset = try XCTUnwrap(top.originalByteOffset)
        let preview = reader.bookmarkPreview(for: top)
        await reader.bookmarkStore.loadTask?.value
        reader.toggleBookmark()
        await reader.bookmarkTask?.value
        let bookmarks = try await reader.repository.fetchBookmarks(bookID: reader.book.id)
        XCTAssertEqual(bookmarks.count, 1)
        XCTAssertEqual(bookmarks.first?.chapterID, chapter.id)
        XCTAssertEqual(bookmarks.first?.offset, offset)
        XCTAssertEqual(bookmarks.first?.preview, preview)
        await reader.bookmarkStore.loadTask?.value
        reader.toggleBookmark()
        await reader.bookmarkTask?.value
        let remaining = try await reader.repository.fetchBookmarks(bookID: reader.book.id)
        XCTAssertTrue(remaining.isEmpty)
        scroll.scrollByPage(delta: 1)
        XCTAssertEqual(reader.completedAutoReadPage?.chapterIndex, 1)
        scroll.scrollByPage(delta: -1)
        XCTAssertNil(reader.completedAutoReadPage)
        let moved = try XCTUnwrap(scroll.topVisiblePageModel())
        let movedOffset = try XCTUnwrap(moved.originalByteOffset)
        XCTAssertLessThan(movedOffset, offset)
        reader.applicationDidEnterBackground()
        reader.endSession()
        let reopened = ReaderV2ViewController(book: reader.book, fileStore: reader.fileStore, repository: reader.repository,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        window.rootViewController = reopened
        try await waitForImportUI {
            reopened.view.layoutIfNeeded()
            return reopened.currentPageModel != nil
        }
        XCTAssertEqual(reopened.currentPageModel?.chapterIndex, moved.chapterIndex)
        XCTAssertEqual(reopened.currentPageModel?.originalByteOffset, movedOffset)
    }

    @MainActor
    func testSizeAndFontReflowUseCachedText() async throws {
        for resize in [false, true] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
            defer { window.isHidden = true; window.rootViewController = nil }
            let url = try reader.fileStore.url(forRelativePath: reader.book.sourcePath)
            let original = try XCTUnwrap(reader.currentPageModel)
            let size = reader.lastPaginationSize
            let map = try XCTUnwrap(reader.pagination.cache[original.chapterIndex]?.positionMap)
            try FileManager.default.removeItem(at: url)
            if resize {
                reader.view.frame.size.width -= 40
                reader.view.setNeedsLayout()
                reader.view.layoutIfNeeded()
            } else {
                var settings = reader.readerSettings
                settings.fontSize += 2
                reader.applyReaderSettings(settings)
            }
            await reader.pagination.openTask?.value
            let result = try XCTUnwrap(reader.pagination.cache[original.chapterIndex])
            if resize { XCTAssertLessThan(result.pageSize.width, size.width) }
            XCTAssertEqual(result.pageSize, reader.currentPaginationSize())
            XCTAssertEqual(result.positionMap.displayText, map.displayText)
            XCTAssertEqual(result.positionMap.originalByteOffsetsByUTF16Index, map.originalByteOffsetsByUTF16Index)
            XCTAssertEqual(reader.currentPageModel?.originalByteOffset, original.originalByteOffset)
            XCTAssertNil(reader.pagination.retainedLayout)
            XCTAssertNil(reader.presentedViewController)
            let first = try XCTUnwrap(result.pages.first)
            let next = try XCTUnwrap(result.pages.dropFirst().first)
            let text = TextReadView(frame: reader.view.bounds)
            text.layout = reader.layout
            text.setAttributedText(first.attributedText)
            text.ensureFrameForCurrentLayout()
            let frame = try XCTUnwrap(text.frameRef)
            XCTAssertEqual(CTFrameGetVisibleStringRange(frame).length, next.displayRange.location)
        }
    }

    @MainActor
    func testFailedReflowKeepsOldPagesUntilRetry() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let original = try XCTUnwrap(reader.currentPageModel)
        let layout = reader.layout
        let size = reader.lastPaginationSize
        let provider = try XCTUnwrap(reader.chapterProvider)
        reader.chapterProvider = nil
        var settings = reader.readerSettings
        settings.fontSize += 2
        reader.applyReaderSettings(settings)
        await reader.pagination.openTask?.value
        reader.chapterProvider = provider
        try await waitForImportUI { reader.presentedViewController is UIAlertController && reader.transitionCoordinator == nil }
        let alert = try XCTUnwrap(reader.presentedViewController as? UIAlertController)
        XCTAssertTrue(alert.actions.contains { $0.title == NSLocalizedString("common.retry", comment: "") })
        XCTAssertEqual(reader.currentPageModel, original)
        XCTAssertEqual(reader.pagination.retainedLayout?.layout, layout)
        XCTAssertEqual(reader.pagination.retainedLayout?.size, size)
        let next = try XCTUnwrap(reader.adjacentPageModel(from: original, delta: 1))
        alert.dismiss(animated: false)
        try await waitForImportUI { reader.presentedViewController == nil }
        reader.goToAdjacentPage(delta: 1)
        await reader.pagination.openTask?.value
        XCTAssertEqual(reader.currentPageModel, next)
        reader.open(record: try XCTUnwrap(reader.recordForCurrentPage()))
        await reader.pagination.openTask?.value
        XCTAssertNil(reader.pagination.retainedLayout)
        XCTAssertEqual(reader.currentPageModel?.originalByteOffset, next.originalByteOffset)
    }

    @MainActor
    func testPagedAndCurlSwitchReusePreparedPages() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try XCTUnwrap(reader.currentPageModel)
        let text = try XCTUnwrap(reader.pagination.cache[page.chapterIndex]?.pages[page.pageIndex].attributedText)
        for target in [ReaderSettings.PageMode.curl, .paged] {
            var next = reader.readerSettings
            next.pageMode = target
            reader.applyReaderSettings(next)
            await reader.pagination.openTask?.value
            XCTAssertEqual(reader.currentPageModel, page)
            XCTAssertEqual(reader.activePageMode, target)
            XCTAssertTrue(reader.pagination.cache[page.chapterIndex]?.pages[page.pageIndex].attributedText === text)
            XCTAssertNil(reader.pagination.retainedLayout)
        }
    }

    @MainActor
    func testCompletedSwipeSupersedesAutoReadPreparation() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let page = try XCTUnwrap(reader.currentPageModel)
        let next = try XCTUnwrap(reader.adjacentPageModel(from: page, delta: 1))
        reader.requestStartAutoReading()
        XCTAssertTrue(reader.isPreparingAutoRead)
        let preparing = reader.pagination.openTask
        reader.pageTurnCompleted(to: next)
        await preparing?.value
        XCTAssertFalse(reader.isPreparingAutoRead)
        XCTAssertFalse(reader.isAutoReading)
        XCTAssertEqual(reader.currentPageModel, next)
        XCTAssertTrue(reader.activeContainer is ReaderPageContainer)
    }

    @MainActor
    func testCancelledReflowClearsSpinnerAndFailedModeRestoreCanRetrySameSetting() async throws {
        let database = try AppDatabase.inMemory()
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged, databaseOverride: database)
        defer { window.isHidden = true; window.rootViewController = nil }
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        let provider = try XCTUnwrap(reader.chapterProvider)
        reader.chapterProvider = nil
        var changed = reader.readerSettings
        changed.fontSize += 2
        reader.applyReaderSettings(changed, persists: false)
        let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
        panel.exitButton.sendActions(for: .touchUpInside)
        let spinner = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? UIActivityIndicatorView }.first)
        XCTAssertFalse(spinner.isAnimating, "新任务接手时必须清除旧任务的 loading")
        try await waitForImportUI { reader.presentedViewController is UIAlertController }
        XCTAssertTrue(reader.children.contains { $0 is ReaderScrollContainer })
        reader.chapterProvider = provider
        reader.presentedViewController?.dismiss(animated: false)
        try await waitForImportUI { reader.presentedViewController == nil }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        scroll.tableView.setContentOffset(CGPoint(x: 0, y: 180), animated: false)
        scroll.tableView.layoutIfNeeded()
        scroll.scrollViewDidEndDragging(scroll.tableView, willDecelerate: false)
        let expected = try XCTUnwrap(scroll.topVisiblePageModel()?.originalByteOffset)
        XCTAssertGreaterThan(expected, 0)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let repository = GRDBLibraryRepository(database: database)
        var savedOffset: Int64?
        for _ in 0..<200 {
            savedOffset = try await repository.fetchReadingProgress(bookID: reader.book.id)?.chapterOffset
            if savedOffset == Int64(expected) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(savedOffset, Int64(expected), "恢复失败后拖动和后台保存不能再被旧恢复锚点阻断")
        XCTAssertTrue(reader.children.contains { $0 is ReaderScrollContainer }, "回前台不能自动跳回失败前的陈旧位置")
        let settings = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2SettingsPanelView }.first)
        XCTAssertEqual(settings.pageModeControl.selectedSegmentIndex,
                       try XCTUnwrap(ReaderSettings.PageMode.allCases.firstIndex(of: .scroll)))
        settings.pageModeControl.selectedSegmentIndex = try XCTUnwrap(ReaderSettings.PageMode.allCases.firstIndex(of: .paged))
        settings.pageModeControl.sendActions(for: .valueChanged)
        try await waitForImportUI {
            reader.children.contains { $0 is ReaderPageContainer && ($0 as? ReaderPageContainer)?.currentPageModel != nil }
        }
        XCTAssertFalse(spinner.isAnimating)
    }

    @MainActor
    func testAutoReadStartsInPlaceAndStopsAtFinalChapterReleasingIdleTimer() async throws {
        let originalIdle = UIApplication.shared.isIdleTimerDisabled
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            UIApplication.shared.isIdleTimerDisabled = originalIdle
        }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        let path = try XCTUnwrap(scroll.tableView.indexPathsForVisibleRows?.first)
        let cell = try XCTUnwrap(scroll.tableView.cellForRow(at: path))
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        XCTAssertTrue(scroll.tableView.cellForRow(at: path) === cell, "原地启动不能重建可见 cell")
        XCTAssertFalse(reader.view.gestureRecognizers?.contains { $0 is UILongPressGestureRecognizer && ($0 as? UILongPressGestureRecognizer)?.minimumPressDuration == 0 } ?? false)
        try await waitForImportUI { scroll.sections.last?.chapterIndex == 1 }
        let table = scroll.tableView
        let bottom = max(-table.adjustedContentInset.top, table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height)
        table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        try await waitForImportUI { !reader.isAutoReading }
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "末章停止后必须释放自动阅读的常亮请求")
    }

    @MainActor
    func testAutoReadChapterFailureInBackgroundIsReportedOnlyAfterReturningToEnd() async throws {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        let text = (1...6).map { "第\($0)章 正文\n" + String(repeating: "验证后台章节失败提示和前台恢复的正文。\n", count: 100) }.joined()
        try text.write(to: source, atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository).importFixture(from: source)
        try await repository.saveReaderSettings(ReaderSettings(pageMode: .scroll))
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = reader
        window.makeKeyAndVisible()
        reader.beginAppearanceTransition(true, animated: false)
        reader.endAppearanceTransition()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        }
        try await waitForImportUI {
            reader.view.layoutIfNeeded()
            return reader.children.compactMap { $0 as? ReaderScrollContainer }.first?.currentPageModel != nil
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        try await waitForImportUI { scroll.sections.contains { $0.chapterIndex == 1 } }
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        // 开书和启动自动阅读都可能预读邻章。暂停后等在途任务完成，以真实缓存末尾为准。
        try await waitForImportUI {
            !reader.chapters.indices.contains { reader.pagination.isLoading($0) }
        }
        let next = try XCTUnwrap(scroll.sections.last?.chapterIndex) + 1
        XCTAssertTrue(reader.chapters.indices.contains(next))
        XCTAssertNil(reader.pagination.cache[next])
        try FileManager.default.removeItem(at: fixture.fileStore.contentURL(for: book.id))
        let table = scroll.tableView
        let bottom = max(-table.adjustedContentInset.top, table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height)
        table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        table.layoutIfNeeded()
        scroll.notifyVisiblePageFromAutoRead()
        _ = scroll.onLoadChapter?(1)
        try await waitForImportUI { reader.pagination.failures[next] != nil }
        XCTAssertFalse(reader.isApplicationActive)
        XCTAssertTrue(reader.autoReadController.isPausedForBackground)
        XCTAssertNil(reader.presentedViewController, "后台失败不能弹出阅读错误框")
        XCTAssertTrue(reader.isAutoReading, "后台只记录错误，前台触底再停止")
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await waitForImportUI { !reader.isAutoReading && reader.presentedViewController is UIAlertController }
    }

    @MainActor
    func testAutoReadViewportReflowStaysPausedInBackgroundAndResumesAfterDisplay() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        }
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        reader.view.frame.size.width = 350
        reader.view.setNeedsLayout()
        reader.view.layoutIfNeeded()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        // 重排可以在后台完成，但绝不能重启时钟或移动新旧列表。
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(reader.isAutoReading)
        let afterDisplay = scroll.tableView.contentOffset
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(scroll.tableView.contentOffset, afterDisplay)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let beforeResume = scroll.tableView.contentOffset.y
        try await waitForImportUI { scroll.tableView.contentOffset.y > beforeResume + 1 }
        let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
        panel.exitButton.sendActions(for: .touchUpInside)
        XCTAssertFalse(reader.isAutoReading)
    }

    @MainActor
    func testAutoReadEntryFromPagedAndCurlLaysOutBeforeRestoringLastPageTextAnchor() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode)
            defer { window.isHidden = true; window.rootViewController = nil }
            let original = try XCTUnwrap(reader.activeContainer as? ReaderPageContainer)
            var target = try XCTUnwrap(original.currentPageModel)
            // 直接选择本章末页，更容易暴露零尺寸视口造成的越界与下一帧弹跳。
            for _ in 0..<target.pageCount {
                guard let next = original.adjacentPageModel?(target, 1), next.chapterIndex == target.chapterIndex else { break }
                target = next
            }
            XCTAssertGreaterThan(target.pageIndex, 0)
            let page = try XCTUnwrap(original.makePageController?(target))
            original.display(pageModel: target, pageController: page, direction: .forward)
            original.onPageTurnCompleted?(target)
            reader.requestStartAutoReading()
            try await waitForImportUI { reader.isAutoReading }
            let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
            let table = scroll.tableView
            XCTAssertFalse(table.bounds.isEmpty)
            let model = try XCTUnwrap(scroll.currentPageModel)
            let path = try XCTUnwrap(scroll.indexPath(for: model))
            let section = scroll.sections[path.section]
            let map = try XCTUnwrap(section.positionMap)
            let byteOffset = try XCTUnwrap(target.originalByteOffset)
            let index = map.displayUTF16Index(containingOriginalByteOffset: byteOffset) - section.pages[path.row].displayRange.location
            let cell = try XCTUnwrap(table.cellForRow(at: path) as? ReaderScrollPageCell)
            let rect = try XCTUnwrap(cell.textView.textRects(for: NSRange(location: index, length: 1)).first)
            let lineY = cell.textView.convert(rect, to: table).minY
            let localIndex = index
            let rowTop = table.rectForRow(at: path).minY
            let expectedTop = localIndex == 0 ? rowTop : max(rowTop, lineY)
            XCTAssertEqual(table.contentOffset.y + table.adjustedContentInset.top, expectedTop, accuracy: 1)
            let offset = table.contentOffset
            reader.view.setNeedsLayout()
            reader.view.layoutIfNeeded()
            XCTAssertEqual(table.contentOffset.y, offset.y, accuracy: 1, "下一轮布局不能再弹跳修正")
            let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
            panel.exitButton.sendActions(for: .touchUpInside)
        }
    }

    @MainActor
    func testRestartAutoReadStartsAtDisplayedPageTopInsteadOfInterruptedLine() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode)
            defer { window.isHidden = true; window.rootViewController = nil }
            reader.requestStartAutoReading()
            try await waitForImportUI { reader.isAutoReading }
            let scroll = try XCTUnwrap(reader.activeContainer as? ReaderScrollContainer)
            let top = scroll.tableView.contentOffset.y
            scroll.tableView.contentOffset.y = top + 180
            scroll.tableView.layoutIfNeeded()
            let interrupted = try XCTUnwrap(scroll.topVisiblePageModel())
            XCTAssertGreaterThan(interrupted.originalByteOffset ?? 0, 0)
            reader.stopAutoReading(animated: false)
            try await waitForImportUI { reader.activeContainer is ReaderPageContainer && !reader.isRestoringAutoReadMode }
            XCTAssertEqual(reader.currentPageModel?.pageIndex, interrupted.pageIndex)
            reader.requestStartAutoReading()
            try await waitForImportUI { reader.isAutoReading }
            let restarted = try XCTUnwrap(reader.activeContainer as? ReaderScrollContainer)
            XCTAssertEqual(restarted.tableView.contentOffset.y, top, accuracy: 1)
            reader.stopAutoReading(animated: false)
            await reader.pagination.openTask?.value
        }
    }

    @MainActor
    func testAutoReadExitKeepsScrollContainerUntilPagedOrCurlPageIsReady() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode)
            defer { window.isHidden = true; window.rootViewController = nil }
            reader.requestStartAutoReading()
            try await waitForImportUI { reader.isAutoReading }
            let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
            let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
            panel.exitButton.sendActions(for: .touchUpInside)
            XCTAssertFalse(reader.isAutoReading)
            XCTAssertTrue(reader.children.contains { $0 === scroll }, "目标页尚未分页完成前保留原画面")
            try await waitForImportUI {
                reader.view.layoutIfNeeded()
                return reader.children.contains {
                    guard let container = $0 as? any ReaderContainerProtocol else { return false }
                    return container.turnPageType == mode
                        && container.currentPageModel != nil
                }
            }
        }
    }

    @MainActor
    func testAutoReadPreparationCannotStartAfterLeavingOrBackgrounding() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let controller = ReaderV2ViewController(
            book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        // 等待实际页面显示，冷启动时不能把历史写入或固定延迟当作页面就绪信号。
        var didDisplayPage = false
        for _ in 0..<1000 {
            controller.view.frame = window.bounds
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            didDisplayPage = controller.children.contains { child in
                (child as? any ReaderContainerProtocol)?.currentPageModel != nil
            }
            if didDisplayPage { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard didDisplayPage else {
            XCTFail("阅读页面未能在测试启动期限内显示")
            return
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        controller.requestStartAutoReading()
        XCTAssertTrue(controller.isPreparingAutoRead)
        controller.beginAppearanceTransition(false, animated: false)
        controller.endAppearanceTransition()
        XCTAssertFalse(controller.isPreparingAutoRead)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(controller.isAutoReading)
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        controller.requestStartAutoReading()
        XCTAssertTrue(controller.isPreparingAutoRead)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(controller.isPreparingAutoRead)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(controller.isAutoReading)
    }

    @MainActor
    func testAutoReadPanelSurvivesAppSwitcherWhileScrollingPauses() async throws {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        try ("第一章 开始\n" + String(repeating: "用长正文验证切后台时保留自动阅读面板，不提前触发全书结束。\n", count: 180))
            .write(to: source, atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let controller = ReaderV2ViewController(
            book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let originalIdleTimer = UIApplication.shared.isIdleTimerDisabled
        defer {
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            window.isHidden = true
            window.rootViewController = nil
            UIApplication.shared.isIdleTimerDisabled = originalIdleTimer
        }
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        try await waitForImportUI {
            controller.view.frame = window.bounds
            controller.view.layoutIfNeeded()
            return controller.children.contains {
                ($0 as? any ReaderContainerProtocol)?.currentPageModel != nil
            }
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        controller.requestStartAutoReading()
        try await waitForImportUI { controller.isAutoReading }
        let panel = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
        let scroll = try XCTUnwrap(controller.children.compactMap { $0 as? ReaderScrollContainer }.first?.tableView)
        // 直接操作可见性，测试覆盖真实生命周期回调，不依赖合成屏幕触摸。
        for visible in [true, false] {
            panel.setPanelVisible(visible, animated: false)
            NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
            XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "系统失活时不能继续持有自动阅读常亮")
            let offset = scroll.contentOffset
            XCTAssertEqual(panel.isPanelVisible, visible)
            XCTAssertEqual(panel.isHidden, !visible)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(scroll.contentOffset, offset, "进入后台缩放期间正文必须暂停")
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            XCTAssertEqual(panel.isPanelVisible, visible)
            XCTAssertEqual(panel.isHidden, !visible)
            XCTAssertTrue(controller.isAutoReading, "后台只暂停，不能退出自动阅读")
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            XCTAssertEqual(panel.isPanelVisible, visible)
            XCTAssertEqual(panel.isHidden, !visible)
            XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        }
        panel.exitButton.sendActions(for: .touchUpInside)
        XCTAssertFalse(controller.isAutoReading)
        XCTAssertFalse(panel.isPanelVisible)
    }

    func testAutoReadStitchingKeepsPagedBreaksInsteadOfFullHeightRepagination() throws {
        let layout = ReaderLayout.notchedPhone
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let pagedSize = layout.contentRect(in: bounds).size
        let fullHeightSize = CGSize(width: pagedSize.width, height: bounds.height)
        let text = readerV2LongText(repeating: 120)
        let manager = PaibanManager(layout: layout, theme: .standard)

        let paged = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: text),
            chapterTitle: "拼接",
            pageSize: pagedSize,
            returnsHeights: true
        )
        let fullHeight = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: text),
            chapterTitle: "拼接",
            pageSize: fullHeightSize,
            returnsHeights: true
        )

        XCTAssertGreaterThan(paged.pageCount, fullHeight.pageCount)
        XCTAssertGreaterThan(
            fullHeight.pages.first?.displayRange.length ?? 0,
            paged.pages.first?.displayRange.length ?? 0
        )
        XCTAssertEqual(
            paged.pages.dropFirst().first?.displayRange.location,
            (paged.pages.first?.displayRange.location ?? 0)
                + (paged.pages.first?.displayRange.length ?? 0)
        )
    }

    @MainActor
    func testSwitchingPagedAndCurlToScrollKeepsVisiblePageStartAndBreaks() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode)
            defer { window.isHidden = true; window.rootViewController = nil }
            let result = try XCTUnwrap(reader.pagination.cache[0])
            let size = reader.layout.contentRect(in: reader.view.bounds).size
            XCTAssertGreaterThan(result.pageCount, 3)
            let start = reader.makePageModel(chapterIndex: 0, pageIndex: 2, result: result)
            let range = result.pages[2].displayRange
            let middle = result.positionMap.originalByteOffset(atDisplayUTF16Index: range.location + range.length / 2)
            reader.open(record: ReaderRecord(chapterIndex: 0, originalByteOffset: middle))
            await reader.pagination.openTask?.value
            XCTAssertEqual(reader.currentPageModel?.originalByteOffset, middle)
            XCTAssertEqual(reader.currentPageModel?.pageIndex, start.pageIndex)

            var settings = reader.readerSettings
            settings.pageMode = .scroll
            reader.applyReaderSettings(settings, persists: false)
            await reader.pagination.openTask?.value
            let scroll = try XCTUnwrap(reader.activeContainer as? ReaderScrollContainer)
            scroll.view.layoutIfNeeded()
            let restored = try XCTUnwrap(reader.pagination.cache[0])
            XCTAssertEqual(reader.currentPaginationSize(), size)
            XCTAssertEqual(restored.pages.map(\.displayRange), result.pages.map(\.displayRange))
            XCTAssertEqual(scroll.topVisiblePageModel()?.originalByteOffset, start.originalByteOffset)
            XCTAssertEqual(reader.currentPageModel, start)
            XCTAssertEqual(reader.recordForCurrentPage()?.originalByteOffset, start.originalByteOffset)
            await ReaderProgressWriter.waitForCommittedProgress(repository: reader.repository, bookID: reader.book.id)
            let saved = try await reader.repository.fetchReadingProgress(bookID: reader.book.id)
            XCTAssertEqual(saved?.chapterOffset, Int64(try XCTUnwrap(start.originalByteOffset)))
        }
    }

    @MainActor
    func testReaderAutoReadControllerLifecycleAndAdvance() {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scrollView.contentSize = CGSize(width: 100, height: 1_000)
        let controller = ReaderAutoReadController()
        var saveCount = 0
        controller.onProgressSaveNeeded = {
            saveCount += 1
        }

        controller.start(scrollView: scrollView, speed: ReaderSettings.defaultAutoReadSpeed)
        XCTAssertTrue(controller.isReading)
        XCTAssertFalse(controller.hasDisplayLink)

        controller.advance()
        XCTAssertGreaterThan(scrollView.contentOffset.y, 0)

        controller.pauseForBackground()
        XCTAssertTrue(controller.isReading)
        XCTAssertTrue(controller.isPausedForBackground)
        XCTAssertFalse(controller.hasDisplayLink)
        XCTAssertGreaterThanOrEqual(saveCount, 1)

        controller.resumeAfterBackgroundIfNeeded(scrollView: scrollView)
        XCTAssertTrue(controller.isReading)
        XCTAssertFalse(controller.isPausedForBackground)
        XCTAssertTrue(controller.hasDisplayLink)

        controller.stop()
        XCTAssertFalse(controller.isReading)
        XCTAssertFalse(controller.hasDisplayLink)
    }

    @MainActor
    func testReaderAutoReadSpeedRangeUsesDeviceIndependentPointsPerSecond() {
        XCTAssertEqual(ReaderSettings.minimumAutoReadSpeed, 20)
        XCTAssertEqual(ReaderSettings.defaultAutoReadSpeed, 50)
        XCTAssertEqual(ReaderSettings.maximumAutoReadSpeed, 250)
        for invalid in [Double.nan, .infinity, 5, 19, 251] {
            XCTAssertEqual(ReaderAutoReadController.normalizedSpeed(invalid), 50)
        }
        XCTAssertEqual(ReaderAutoReadController.normalizedSpeed(30.75), 31)
        XCTAssertEqual(ReaderAutoReadController.normalizedSpeed(20), 20)
        XCTAssertEqual(ReaderAutoReadController.normalizedSpeed(250), 250)
    }

    @MainActor
    func testAutoReadThrottlesMaintenanceAndProgressWithoutThrottlingMovement() {
        for frames in [30, 60, 120] {
            let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
            scroll.contentSize = CGSize(width: 100, height: 10000)
            let controller = ReaderAutoReadController()
            var ticks = 0
            var saves = 0
            controller.onScrollTick = { ticks += 1 }
            controller.onProgressSaveNeeded = { saves += 1 }
            controller.start(scrollView: scroll, speed: 60)
            for _ in 0..<(frames * 10) {
                controller.advance(elapsedTime: 1.0 / Double(frames))
            }
            XCTAssertEqual(scroll.contentOffset.y, 600, accuracy: 1 / max(UIScreen.main.scale, 1) + 0.000_001)
            XCTAssertEqual(ticks, 100)
            XCTAssertEqual(saves, 2)
            controller.pauseForBackground()
            XCTAssertEqual(saves, 3)
            controller.stop()
        }
    }

    @MainActor
    func testAutoReadSliderRoundTripsEverySpeedAndExpandsLowSpeedRange() {
        for speed in stride(from: 20.0, through: 250.0, by: 1.0) {
            let value = ReaderV2AutoReadPanelView.sliderValue(forSpeed: speed)
            XCTAssertEqual(ReaderV2AutoReadPanelView.speed(forSliderValue: value), speed)
        }
        XCTAssertEqual(ReaderV2AutoReadPanelView.speed(forSliderValue: 0), 20)
        XCTAssertEqual(ReaderV2AutoReadPanelView.speed(forSliderValue: 1), 250)
        XCTAssertLessThan(ReaderV2AutoReadPanelView.sliderValue(forSpeed: 60), 0.5)
        let panel = ReaderV2AutoReadPanelView()
        panel.setSpeed(30.75)
        XCTAssertEqual(panel.speedSlider.value, ReaderV2AutoReadPanelView.sliderValue(forSpeed: 31))
        XCTAssertEqual(panel.speedSlider.accessibilityValue, String(
            format: NSLocalizedString("reader.autoRead.speedValue", comment: ""), 31.0
        ))
    }

    @MainActor
    func testReaderAutoReadControllerStopsWhenOwnerConfirmsFinalContentEnd() {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scrollView.contentSize = CGSize(width: 100, height: 1000)
        let controller = ReaderAutoReadController()
        var reachedEndCount = 0
        controller.onReachedEnd = { [weak controller] in
            reachedEndCount += 1
            controller?.stop()
        }

        controller.start(scrollView: scrollView, speed: ReaderSettings.defaultAutoReadSpeed)
        scrollView.contentOffset.y = 900
        controller.advance()

        XCTAssertEqual(reachedEndCount, 1)
        XCTAssertFalse(controller.isReading)
        XCTAssertFalse(controller.hasDisplayLink)
    }

    @MainActor
    func testReaderAutoReadControllerKeepsDisplayLinkAtLoadedEndWhenContinuationStarts() {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scrollView.contentSize = CGSize(width: 100, height: 95)
        let controller = ReaderAutoReadController()
        defer { controller.stop() }
        var reachedEndCount = 0
        controller.onReachedEnd = {
            reachedEndCount += 1
        }

        controller.start(scrollView: scrollView, speed: ReaderSettings.defaultAutoReadSpeed)
        controller.pauseForBackground()
        controller.resumeAfterBackgroundIfNeeded(scrollView: scrollView)
        XCTAssertTrue(controller.hasDisplayLink)

        controller.advance()

        XCTAssertEqual(reachedEndCount, 1)
        XCTAssertTrue(controller.isReading)
        XCTAssertTrue(controller.hasDisplayLink)
    }

    @MainActor
    func testAutoReadPanelGrowsForAccessibilityTextAndKeepsExitButtonVisible() throws {
        let host = UIViewController()
        let child = UIViewController()
        host.addChild(child)
        host.view.addSubview(child.view)
        child.didMove(toParent: host)
        let panel = ReaderV2AutoReadPanelView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        child.view.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: child.view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: child.view.trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: child.view.bottomAnchor),
            panel.topAnchor.constraint(greaterThanOrEqualTo: child.view.safeAreaLayoutGuide.topAnchor)
        ])
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        child.view.frame = host.view.bounds
        panel.setPanelVisible(true, animated: false)
        host.view.layoutIfNeeded()
        let normalHeight = panel.bounds.height
        host.setOverrideTraitCollection(UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge), forChild: child)
        panel.invalidateIntrinsicContentSize()
        child.view.layoutIfNeeded()
        panel.layoutIfNeeded()
        let label = try XCTUnwrap(panel.exitButton.titleLabel)
        XCTAssertGreaterThan(panel.bounds.height, normalHeight)
        XCTAssertGreaterThanOrEqual(panel.exitButton.bounds.height, label.font.lineHeight + 20 - 1)
        let buttonRect = panel.exitButton.convert(panel.exitButton.bounds, to: panel)
        XCTAssertLessThanOrEqual(buttonRect.maxY, panel.bounds.height - child.view.safeAreaInsets.bottom + 1)
    }

    @MainActor
    func testReaderV2AutoReadPanelEmitsSpeedAndExit() {
        let panel = ReaderV2AutoReadPanelView()
        var liveSpeed: Double?
        var finishedSpeed: Double?
        var exitCount = 0
        panel.onSpeedChange = { liveSpeed = $0 }
        panel.onSpeedChangeFinished = { speed in
            finishedSpeed = speed
        }
        panel.onExit = {
            exitCount += 1
        }

        panel.setSpeed(ReaderSettings.maximumAutoReadSpeed + 1)
        XCTAssertEqual(panel.speedSlider.value, ReaderV2AutoReadPanelView.sliderValue(forSpeed: ReaderSettings.defaultAutoReadSpeed))
        XCTAssertGreaterThan(panel.intrinsicContentSize.height, 0)
        XCTAssertNil(panel.speedSlider.minimumValueImage)
        XCTAssertNil(panel.speedSlider.maximumValueImage)
        XCTAssertEqual(panel.exitButton.layer.cornerRadius, CGFloat(21))

        panel.speedSlider.sendActions(for: .touchDown)
        panel.speedSlider.value = ReaderV2AutoReadPanelView.sliderValue(forSpeed: 45)
        panel.speedSlider.sendActions(for: .valueChanged)
        XCTAssertEqual(liveSpeed, 45)
        XCTAssertNil(finishedSpeed)
        panel.speedSlider.sendActions(for: .touchUpInside)
        XCTAssertEqual(finishedSpeed, 45)

        panel.exitButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(exitCount, 1)

        panel.setPanelVisible(true, animated: false)
        XCTAssertTrue(panel.isPanelVisible)
        panel.setPanelVisible(false, animated: false)
        XCTAssertFalse(panel.isPanelVisible)
    }

    @MainActor
    func testAutoReadSpeedAdjustmentWithoutTouchCommitsImmediately() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer { window.isHidden = true; window.rootViewController = nil }
        let slider = reader.autoReadPanelView.speedSlider
        slider.value = ReaderV2AutoReadPanelView.sliderValue(forSpeed: 45)
        slider.sendActions(for: .valueChanged)
        await GlobalReaderSettingsModel.waitForPendingSaves(repository: reader.repository)
        let saved = try await reader.repository.fetchReaderSettings()
        XCTAssertEqual(saved.autoReadSpeed, 45)
    }
}
