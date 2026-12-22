import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

final class ReaderSupportPagesTests: ReaderV2TestCase {

    @MainActor
    func testChangedSearchKeywordImmediatelyRejectsStaleSelection() async throws {
        let fixture = try makeSearchFixture(texts: ["旧词和新词"])
        var selections: [ReaderContentTarget] = []
        let controller = ReaderContentSearchViewController(book: fixture.book, fileStore: fixture.fileStore,
            chapters: fixture.chapters, filter: ReaderTextFilter(), initialKeyword: "旧词", onSelect: { selections.append($0) })
        controller.loadViewIfNeeded()
        let search = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UISearchBar }.first)
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let path = IndexPath(row: 0, section: 0)
        try await waitForImportUI { table.numberOfSections == 1 }
        search.text = "新词"
        controller.searchBar(search, textDidChange: "新词")
        XCTAssertEqual(table.numberOfSections, 0)
        controller.tableView(table, didSelectRowAt: path)
        XCTAssertTrue(selections.isEmpty)
        try await waitForImportUI { table.numberOfSections == 1 }
        controller.tableView(table, didSelectRowAt: path)
        XCTAssertEqual(selections.map(\.offset), ["旧词和".utf8.count])
    }

    @MainActor
    func testUnchangedNormalizedFilterSkipsTrialLayoutUsingLatestRule() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let repository = reader.repository
        let old = try await repository.createFilterRule(bookID: reader.book.id, source: "旧", replacement: nil)
        let editor = ReaderFilterRulesViewController(bookID: reader.book.id, repository: repository, rules: [old]) { _ in
            XCTFail("内容等于最新规则时不得触发试排")
            return { _ in }
        }
        editor.loadViewIfNeeded()
        let latest = try await repository.updateFilterRule(id: old.id, source: "正文", replacement: "替换")
        try await editor.saveRule(old, source: " 正文 ", replacement: "  替换\n")
        let saved = try await repository.fetchFilterRules(bookID: reader.book.id)
        XCTAssertEqual(saved, [latest])
    }

    @MainActor
    func testOversizedFilterChangeKeepsStoredRulesAndCurrentPagination() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged,
            endingText: String(repeating: "甲", count: 3_000))
        defer { window.isHidden = true; window.rootViewController = nil }
        reader.open(record: ReaderRecord(chapterIndex: 1))
        await reader.pagination.openTask?.value
        let editor = ReaderFilterRulesViewController(bookID: reader.book.id,
            repository: reader.repository, rules: []) { try await reader.prepareFilterRules($0) }
        editor.loadViewIfNeeded()
        editor.tableView.reloadData()
        let replacement = String(repeating: "乙", count: 400)
        for editing in [false, true] {
            if editing {
                try await editor.saveRule(nil, source: "甲", replacement: "丙")
                await reader.pagination.openTask?.value
                XCTAssertEqual(reader.filterRules.count, 1)
            }
            let saved = try await reader.repository.fetchFilterRules(bookID: reader.book.id)
            let record = try XCTUnwrap(reader.recordForCurrentPage())
            let generation = reader.pagination.generation
            let page = try XCTUnwrap(reader.currentPageModel)
            XCTAssertEqual(page.chapterIndex, 1)
            do {
                try await editor.saveRule(saved.first, source: "甲", replacement: replacement)
                XCTFail("超限规则不能提交")
            } catch ReaderTextFilter.FilterError.expandedTextTooLarge {}
            let persisted = try await reader.repository.fetchFilterRules(bookID: reader.book.id)
            XCTAssertEqual(persisted, saved)
            XCTAssertEqual(reader.filterRules.map(\.id), saved.map(\.id))
            XCTAssertEqual(reader.pagination.generation, generation)
            XCTAssertEqual(reader.recordForCurrentPage(), record)
            XCTAssertNotNil(reader.adjacentPageModel(from: page, delta: 1))
        }
    }

    @MainActor
    func testClearingAndCancellingSearchRemoveResultsAndRestartAtFirstBatch() async throws {
        let fixture = try makeSearchFixture(texts: [String(repeating: "目标。", count: 45)])
        let controller = ReaderContentSearchViewController(
            book: fixture.book, fileStore: fixture.fileStore, chapters: fixture.chapters,
            filter: ReaderTextFilter(), initialKeyword: "目标", onSelect: { _ in }
        )
        controller.loadViewIfNeeded()
        let search = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UISearchBar }.first)
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let footer = try XCTUnwrap(table.tableFooterView as? UIButton)
        for cancel in [true, false] {
            try await waitForImportUI { table.numberOfSections == 1 && table.numberOfRows(inSection: 0) == 20 }
            XCTAssertTrue(footer.isEnabled)
            if cancel {
                controller.searchBarCancelButtonClicked(search)
            } else {
                search.text = ""
                controller.searchBar(search, textDidChange: "")
            }
            XCTAssertTrue((search.text ?? "").isEmpty)
            XCTAssertEqual(table.numberOfSections, 0)
            XCTAssertNil(table.backgroundView)
            XCTAssertTrue(footer.isHidden)
            XCTAssertFalse(footer.isEnabled)
            if cancel {
                // 文件已替换且长度不变，不能复用取消前的正文缓存。
                let newText = String(repeating: "新目标", count: 45)
                try Data(newText.utf8).write(to: fixture.fileStore.contentURL(for: fixture.book.id), options: .atomic)
                search.text = "新目标"
                controller.searchBar(search, textDidChange: "新目标")
            }
        }
    }

    func testSearchUsesFilteredHeadingAndExactPositionInsideReplacement() throws {
        let title = "第一章 夏"
        let raw = title + "\nX"
        let fixture = try makeSearchFixture(texts: [raw])
        var chapter = fixture.chapters[0]
        chapter.title = title
        let prefix = String(repeating: "🙂一段文字。", count: 120)
        let rules = [("夏", "冬日"), ("X", prefix + "唯一目标")].map {
            TextFilterRule(id: UUID(), bookID: fixture.book.id, source: $0.0, replacement: $0.1, createdAt: Date())
        }
        func results(_ word: String) throws -> [ReaderSearchResult] {
            try ReaderContentSearchViewController.scanBatch(
                book: fixture.book, chapters: [chapter], startPosition: .start, limit: 20, keyword: word,
                filter: ReaderTextFilter(rules), cachedChapter: nil, fileStore: fixture.fileStore
            ).results
        }
        XCTAssertTrue(try results("夏").isEmpty)
        let heading = try XCTUnwrap(results("冬日").first)
        XCTAssertEqual(heading.chapterTitle, "第一章 冬日")
        XCTAssertEqual(heading.offset, "第一章 ".utf8.count)
        let hit = try XCTUnwrap(results("唯一目标").first)
        XCTAssertEqual(hit.offset, (title + "\n").utf8.count)
        XCTAssertEqual(hit.replacementOffset, prefix.utf16.count)
        let source = try ReaderTextFilter(rules).readingFilteredText(to: raw, chapterTitle: title)
        for size in [CGSize(width: 140, height: 150), CGSize(width: 300, height: 240)] {
            let result = try PaibanManager().divideText(source, chapterTitle: title, pageSize: size)
            XCTAssertGreaterThan(result.pages.count, 3)
            let page = result.pageIndex(containingOriginalByteOffset: hit.offset, replacementOffset: hit.replacementOffset)
            let location = (result.positionMap.displayText as NSString).range(of: "唯一目标").location
            XCTAssertTrue(NSLocationInRange(location, result.pages[page].displayRange))
            XCTAssertTrue(result.containsBookmark(offset: hit.offset, replacementOffset: hit.replacementOffset, onPage: page))
            XCTAssertFalse(result.containsBookmark(offset: hit.offset, replacementOffset: hit.replacementOffset, onPage: 0))
            XCTAssertEqual(result.bookmarkPreview(pageIndex: page, originalByteOffset: hit.offset,
                                                 replacementOffset: hit.replacementOffset), "唯一目标")
        }
    }

    @MainActor
    func testSearchSnippetFontScalesOnlyOnceAtAccessibilitySize() throws {
        for category in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            let snippet = ReaderContentSearchViewController.highlightedSnippet("中文正文匹配测试", keyword: "匹配", compatibleWith: traits)
            let font = try XCTUnwrap(snippet.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
            let expected = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17), compatibleWith: traits)
            XCTAssertEqual(font.pointSize, expected.pointSize, accuracy: 0.01)
            XCTAssertEqual(snippet.attribute(.foregroundColor, at: 4, effectiveRange: nil) as? UIColor, .systemRed)
        }
    }

    @MainActor
    func testFailedFirstLayoutRetriesAtSavedOffsetWhenRuleRemoved() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged, endingText: String(repeating: "x", count: 2000))
        defer { window.isHidden = true; window.rootViewController = nil }
        reader.currentPageModel = nil
        reader.filterRules = [TextFilterRule(id: UUID(), bookID: reader.book.id, source: "x",
            replacement: String(repeating: "y", count: 600), createdAt: Date())]
        let record = ReaderRecord(chapterIndex: 1, originalByteOffset: 500)
        reader.open(record: record)
        await reader.pagination.openTask?.value
        XCTAssertEqual(reader.failedOpeningRecord, record)
        XCTAssertNil(reader.currentPageModel)
        if reader.presentedViewController != nil {
            try await waitForImportUI { reader.presentedViewController?.isBeingPresented == false }
            reader.dismiss(animated: false)
        }
        let apply = try await reader.prepareFilterRules([])
        apply([])
        await reader.pagination.openTask?.value
        XCTAssertEqual(reader.currentPageModel?.chapterIndex, 1)
        XCTAssertEqual(reader.currentPageModel?.originalByteOffset, 500)
        XCTAssertNil(reader.failedOpeningRecord)
    }

    func testReplacementAcrossPagesUsesDistinctBookmarkPositionsAtOneOriginalOffset() throws {
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: "x", replacement: "abcdef", createdAt: Date())
        let map = try ReaderTextFilter([rule]).apply(to: "x完")
        let text = NSAttributedString(string: map.displayText)
        let pages = [NSRange(location: 0, length: 3), NSRange(location: 3, length: 3), NSRange(location: 6, length: 1)].map {
            ReaderDivisionPage(attributedText: text.attributedSubstring(from: $0), displayRange: $0, usedHeight: 100)
        }
        let result = ReaderDivisionResult(pages: pages, positionMap: map)
        XCTAssertTrue(result.containsBookmark(offset: 0, onPage: 0))
        XCTAssertFalse(result.containsBookmark(offset: 0, onPage: 1))
        XCTAssertTrue(result.containsBookmark(offset: 0, replacementOffset: 3, onPage: 1))
        XCTAssertFalse(result.containsBookmark(offset: 0, replacementOffset: 3, onPage: 0))
        XCTAssertEqual(result.bookmarkPreview(pageIndex: 1, originalByteOffset: 0, replacementOffset: 3), "def完")
        XCTAssertFalse(result.containsBookmark(offset: 0, onPage: 2))
    }

    func testBookmarkPreviewUsesOriginalAnchorAndContinuesAcrossPageBoundary() throws {
        let prefix = String(repeating: "之前的正文。", count: 20)
        let original = "广告" + prefix + "目标🙂e\u{301}下一页后文" + String(repeating: "结尾。", count: 100)
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: "广告", replacement: nil, createdAt: Date())
        let map = try ReaderTextFilter([rule]).apply(to: original)
        let source = NSAttributedString(string: map.displayText)
        let split = prefix.utf16.count + "目标".utf16.count
        let pages = [NSRange(location: 0, length: split), NSRange(location: split, length: source.length - split)].map {
            ReaderDivisionPage(attributedText: source.attributedSubstring(from: $0), displayRange: $0, usedHeight: 500)
        }
        let result = ReaderDivisionResult(pages: pages, positionMap: map)
        let anchor = "广告".utf8.count + prefix.utf8.count
        let preview = result.bookmarkPreview(pageIndex: 0, originalByteOffset: anchor)
        XCTAssertTrue(preview.hasPrefix("目标🙂e\u{301}下一页后文"))
        XCTAssertEqual(preview.count, 80)
        XCTAssertTrue(result.containsBookmark(offset: anchor, onPage: 0), "同页书签距离页首远超过 12 字节也要匹配")
        let next = anchor + "目标".utf8.count
        XCTAssertFalse(result.containsBookmark(offset: next, onPage: 0))
        XCTAssertTrue(result.containsBookmark(offset: next, onPage: 1))
        XCTAssertTrue(result.bookmarkPreview(pageIndex: 1, originalByteOffset: next).hasPrefix("🙂e\u{301}下一页后文"))
    }

    @MainActor
    func testFilteredChapterTailBookmarkMatchesLastVisibleCharacterAndTogglesOff() async throws {
        let ending = String(repeating: "正文", count: 800) + "👩‍💻广告"
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged, endingText: ending)
        defer { window.isHidden = true; window.rootViewController = nil }
        let chapter = try XCTUnwrap(reader.chapters.last)
        let offset = chapter.byteLength - 1
        let record = try XCTUnwrap(reader.progressBridge?.record(chapterID: chapter.id, offset: offset))
        reader.filterRules = [TextFilterRule(id: UUID(), bookID: reader.book.id, source: "广告", replacement: nil, createdAt: Date())]
        reader.open(record: record)
        await reader.pagination.openTask?.value
        let result = try XCTUnwrap(reader.pagination.cache[record.chapterIndex])
        let model = try XCTUnwrap(reader.currentPageModel)
        XCTAssertEqual(model.pageIndex, result.pageCount - 1)
        XCTAssertTrue(result.containsBookmark(offset: offset, onPage: model.pageIndex))
        XCTAssertEqual(reader.bookmarkPreview(for: model), "👩‍💻")
        await reader.bookmarkStore.loadTask?.value
        reader.toggleBookmark()
        await reader.bookmarkTask?.value
        XCTAssertEqual(reader.currentBookmark?.offset, offset)
        reader.toggleBookmark()
        await reader.bookmarkTask?.value
        let bookmarks = try await reader.repository.fetchBookmarks(bookID: reader.book.id)
        XCTAssertTrue(bookmarks.isEmpty)
    }

    @MainActor
    func testScrollBookmarkRangeTracksOnlyTopVisibleTextLine() throws {
        let text = (0..<100).map { "第\($0)行正文用于书签定位。" }.joined(separator: "\n")
        let map = try ReaderTextFilter.identityFilteredText(for: text)
        let model = readerV2PageModel(pageIndex: 0, pageCount: 1)
        let attributed = NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 18)])
        let section = ReaderScrollSection(chapterIndex: 0, title: "章节",
            rows: [.init(page: ReaderDivisionPage(attributedText: attributed,
                displayRange: NSRange(location: 0, length: attributed.length), usedHeight: 4000), model: model)],
            positionMap: map, chapterByteLength: text.utf8.count)
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        container.reload(sections: [section], layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.tableView.setContentOffset(CGPoint(x: 0, y: 220), animated: false)
        container.tableView.layoutIfNeeded()
        let visibleModel = try XCTUnwrap(container.topVisiblePageModel())
        let offset = try XCTUnwrap(visibleModel.originalByteOffset)
        let range = try XCTUnwrap(container.topVisibleDisplayRange(for: visibleModel))
        XCTAssertTrue(range.contains(map.visibleIndex(forOriginalByteOffset: offset, replacementOffset: visibleModel.replacementOffset)))
        XCTAssertFalse(range.contains(0), "切片开头已经滚走时不能仍高亮页首书签")
        XCTAssertLessThan(range.count, text.utf16.count / 4, "匹配范围应为可视行而非整个切片")
    }

    @MainActor
    func testScrollChapterGapChoosesNextVisibleChapterInsteadOfPreviousTail() throws {
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 650))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let texts = ["上一章末行", String(repeating: "下一章正文。\n", count: 70)]
        let sections = try texts.enumerated().map { index, text in
            let attributed = NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 18)])
            let model = ReaderPageModel(chapterCount: 2, chapterIndex: index, pageCount: 1, pageIndex: 0,
                chapterProgress: 0, originalByteOffset: 0)
            return ReaderScrollSection(chapterIndex: index, title: "章节",
                rows: [.init(page: ReaderDivisionPage(attributedText: attributed,
                displayRange: NSRange(location: 0, length: attributed.length), usedHeight: index == 0 ? 240 : 2000), model: model)],
                positionMap: try ReaderTextFilter.identityFilteredText(for: text), chapterByteLength: text.utf8.count)
        }
        container.reload(sections: sections, layout: .phone, theme: .dark)
        container.view.layoutIfNeeded()
        let table = container.tableView
        let firstCell = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 0, section: 0)) as? ReaderScrollPageCell)
        let textBottom = try XCTUnwrap(firstCell.textView.lastTextLineBottom)
        table.setContentOffset(CGPoint(x: 0, y: textBottom + 30 - table.adjustedContentInset.top), animated: false)
        table.layoutIfNeeded()
        let model = try XCTUnwrap(container.topVisiblePageModel())
        XCTAssertEqual(model.chapterIndex, 1)
        XCTAssertEqual(model.pageIndex, 0)
        XCTAssertTrue(try XCTUnwrap(container.topVisibleDisplayRange(for: model)).contains(0))
    }

    @MainActor
    func testBookmarksReadFailureOffersRetryAndSharesLoadedData() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let loadedChapters = try await repository.fetchChapters(bookID: book.id)
        let chapter = try XCTUnwrap(loadedChapters.first)
        let bookmark = try await repository.createBookmark(bookID: book.id, chapterID: chapter.id, offset: 0, preview: "正文")
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, bookmarkReadGate: gate, bookmarkReadAttempts: TagLoadAttempts())
        let store = ReaderBookmarkStore(bookID: book.id, repository: delayed)
        let controller = ReaderContentsViewController(bookmarkStore: store, chapters: [chapter],
            selectedChapterIndex: 0, onSelect: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let segments = try XCTUnwrap(controller.navigationItem.titleView as? UISegmentedControl)
        segments.selectedSegmentIndex = 1
        segments.sendActions(for: .valueChanged)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 0)
        XCTAssertTrue(table.backgroundView is UIActivityIndicatorView)
        try await waitForReviewGate(gate)
        await gate.release()
        await store.loadTask?.value
        let stack = try XCTUnwrap(table.backgroundView?.subviews.compactMap { $0 as? UIStackView }.first)
        let retry = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UIButton }.first)
        retry.sendActions(for: .touchUpInside)
        await store.loadTask?.value
        XCTAssertEqual(store.items.map(\.id), [bookmark.id])
        XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
        XCTAssertNil(table.backgroundView)
        let other = ReaderContentsViewController(bookmarkStore: store, chapters: [chapter],
            selectedChapterIndex: 0, onSelect: { _ in })
        other.loadViewIfNeeded()
        XCTAssertNil(store.loadTask)
    }

    @MainActor
    func testFailedBookmarkDeletionAfterCatalogReleaseDoesNotEraseReaderBookmark() async throws {
        let fixture = makeBookFixture()
        let chapter = try XCTUnwrap(fixture.chapters.first)
        let bookmark = Bookmark(id: UUID(), bookID: fixture.book.id, chapterID: chapter.id,
                                offset: 0, preview: "正文", createdAt: Date())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: PreviewLibraryRepository(),
            failedBookmarkDeletionID: bookmark.id, bookmarkFailureGate: gate)
        let store = ReaderBookmarkStore(bookID: fixture.book.id, repository: repository)
        store.load()
        await store.loadTask?.value
        store.insert(bookmark)
        weak var released: ReaderContentsViewController?
        do {
            let controller = ReaderContentsViewController(bookmarkStore: store,
                chapters: fixture.chapters, selectedChapterIndex: 0, onSelect: { _ in })
            released = controller
            controller.loadViewIfNeeded()
            let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
            let segments = try XCTUnwrap(controller.navigationItem.titleView as? UISegmentedControl)
            segments.selectedSegmentIndex = 1
            segments.sendActions(for: .valueChanged)
            let path = IndexPath(row: 0, section: 0)
            let action = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path)?.actions.first)
            action.handler(action, UIView()) { XCTAssertTrue($0) }
            try await waitForReviewGate(gate)
        }
        try await waitForImportUI { released == nil }
        XCTAssertEqual(store.items, [bookmark])
        await gate.release()
        await repository.readerWrites.wait(for: .bookmark, bookID: fixture.book.id)
        XCTAssertNotNil(repository.readerWrites.takeFailure(.bookmark, bookID: fixture.book.id))
        XCTAssertEqual(store.items, [bookmark])
    }

    @MainActor
    func testBookmarkDeleteUsesCapturedIDAndOnlyRestoresFailedItem() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await repository.fetchChapters(bookID: book.id)
        for offset in [0, 3] {
            _ = try await repository.createBookmark(bookID: book.id, chapterID: chapters[0].id, offset: offset, preview: "书签")
        }
        let initial = try await repository.fetchBookmarks(bookID: book.id)
        let failed = initial[0]
        let succeeded = initial[1]
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, failedBookmarkDeletionID: failed.id, bookmarkFailureGate: gate)
        let store = ReaderBookmarkStore(bookID: book.id, repository: delayed)
        let controller = ReaderContentsViewController(bookmarkStore: store, chapters: chapters,
            selectedChapterIndex: 0, onSelect: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let segments = try XCTUnwrap(controller.navigationItem.titleView as? UISegmentedControl)
        segments.selectedSegmentIndex = 1
        segments.sendActions(for: .valueChanged)
        await store.loadTask?.value
        let a = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: IndexPath(row: 0, section: 0))?.actions.first)
        let b = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: IndexPath(row: 1, section: 0))?.actions.first)
        a.handler(a, UIView()) { XCTAssertTrue($0) }
        try await waitForReviewGate(gate)
        b.handler(b, UIView()) { XCTAssertTrue($0) }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 0)
        // B 的旧行号已越界，再点同一个动作也只能安全拒绝。
        b.handler(b, UIView()) { XCTAssertFalse($0) }
        let pending = try await repository.fetchBookmarks(bookID: book.id)
        XCTAssertTrue(pending.contains { $0.id == succeeded.id }, "同一本书的写入应按提交顺序完成")
        await gate.release()
        await repository.readerWrites.wait(for: .bookmark, bookID: book.id)
        let persisted = try await repository.fetchBookmarks(bookID: book.id)
        XCTAssertEqual(persisted.map(\.id), [failed.id])
        try await waitForImportUI { table.numberOfRows(inSection: 0) == 1 }
        XCTAssertEqual(store.items.map(\.id), [failed.id])
    }

    @MainActor
    func testCatalogJumpReadFailurePresentsErrorOnVisibleContentsPage() async throws {
        let fixture = try makeFileBackedBookFixture()
        let text = (1...10).map { "第\($0)章 新章节\n" + String(repeating: "章节正文。", count: 150) }.joined(separator: "\n")
        try text.write(to: fixture.fileStore.contentURL(for: fixture.book.id), atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await repository.fetchChapters(bookID: book.id)
        XCTAssertGreaterThan(chapters.count, 5)
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        let navigation = UINavigationController(rootViewController: reader)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        let idleTimer = UIApplication.shared.isIdleTimerDisabled
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; UIApplication.shared.isIdleTimerDisabled = idleTimer }
        try await waitForImportUI { reader.viewIfLoaded?.window != nil }
        reader.view.layoutIfNeeded()
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        try await waitForImportUI { menu.catalogButton.isEnabled }
        // 章节加载是异步的，以阅读历史写入确认正文已打开。
        let deadline = Date().addingTimeInterval(10)
        while try await repository.fetchReadingHistory(limit: 1).isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        menu.catalogButton.sendActions(for: .touchUpInside)
        try await waitForImportUI { navigation.topViewController is ReaderContentsViewController && navigation.transitionCoordinator == nil }
        let contents = try XCTUnwrap(navigation.topViewController as? ReaderContentsViewController)
        let table = try XCTUnwrap(contents.view.subviews.compactMap { $0 as? UITableView }.first)
        try FileManager.default.removeItem(at: fixture.fileStore.contentURL(for: book.id))
        contents.tableView(table, didSelectRowAt: IndexPath(row: chapters.count - 1, section: 0))
        try await waitForImportUI {
            contents.presentedViewController is UIAlertController
                && contents.presentedViewController?.viewIfLoaded?.window === window
        }
        XCTAssertTrue(navigation.topViewController === contents)
        let alert = try XCTUnwrap(contents.presentedViewController as? UIAlertController)
        // UIKit 可将子页面的呈现交给导航容器，底层页也可能查询到同一个弹窗。
        XCTAssertTrue(alert.presentingViewController === contents || alert.presentingViewController === navigation)
        XCTAssertEqual(alert.title, NSLocalizedString("reader.error.title", comment: ""))
    }

    @MainActor
    func testSelectedFilterTextStartsEditingReplacementWithoutFocusingSourceFirst() async throws {
        let controller = ReaderFilterRulesViewController(bookID: UUID(), repository: PreviewLibraryRepository(),
            rules: [], initialSource: "  已选文字  ") { _ in { _ in } }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let focus = FilterEditorFocus()
        NotificationCenter.default.addObserver(focus, selector: #selector(FilterEditorFocus.didBeginEditing(_:)),
            name: UITextField.textDidBeginEditingNotification, object: nil)
        defer {
            NotificationCenter.default.removeObserver(focus)
            window.isHidden = true
            window.rootViewController = nil
        }
        window.rootViewController = controller
        window.makeKeyAndVisible()
        try await waitForImportUI {
            guard let fields = (controller.presentedViewController as? UIAlertController)?.textFields else { return false }
            return fields.first?.isEnabled == true && fields.last?.isFirstResponder == true
        }
        let alert = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        let source = try XCTUnwrap(alert.textFields?.first)
        let replacement = try XCTUnwrap(alert.textFields?.last)
        XCTAssertEqual(source.text, "已选文字")
        XCTAssertTrue(focus.first === replacement)
        XCTAssertTrue(source.becomeFirstResponder(), "带入的原文仍可点击修改")
    }

    @MainActor
    func testFilterRuleColumnsStayEqualOnReuseAndTruncateIndependently() throws {
        let cell = ReaderFilterRuleCell(style: .default, reuseIdentifier: "filterRule")
        cell.frame = CGRect(x: 0, y: 0, width: 280, height: 44)
        let long = String(repeating: "过滤文本", count: 50)
        var width: CGFloat?
        let examples: [(String, String?)] = [(long, "短"), ("短", long), (long, long), ("空", nil)]
        for (source, replacement) in examples {
            cell.configure(TextFilterRule(id: UUID(), bookID: UUID(), source: source, replacement: replacement, createdAt: Date()))
            cell.layoutIfNeeded()
            let labels = cell.contentView.subviews.compactMap { $0 as? UILabel }
            let left = try XCTUnwrap(labels.first { $0.textAlignment == .left })
            let right = try XCTUnwrap(labels.first { $0.textAlignment == .right })
            XCTAssertEqual(left.text, source)
            XCTAssertEqual(right.text, replacement)
            XCTAssertGreaterThan(left.bounds.width, 0)
            XCTAssertEqual(left.bounds.width, right.bounds.width, accuracy: 1)
            XCTAssertEqual(right.frame.minX - left.frame.maxX, 12, accuracy: 1)
            if let width { XCTAssertEqual(left.bounds.width, width, accuracy: 1) }
            width = left.bounds.width
            for label in [left, right] {
                XCTAssertEqual(label.numberOfLines, 1)
                XCTAssertEqual(label.lineBreakMode, .byTruncatingTail)
                XCTAssertTrue(label.adjustsFontForContentSizeCategory)
            }
        }
    }

    @MainActor
    func testFilterSwipeImmediatelyFollowedByClosingReaderStillDeletesRule() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let repository = reader.repository
        let id = reader.book.id
        let rule = try await repository.createFilterRule(bookID: id, source: "正文", replacement: nil)
        reader.filterRules = [rule]
        let editor = ReaderFilterRulesViewController(bookID: id, repository: repository,
            rules: [rule], prepareChange: reader.prepareFilterRules)
        editor.loadViewIfNeeded()
        let table = try XCTUnwrap(editor.tableView)
        table.reloadData()
        let path = IndexPath(row: 0, section: 0)
        let action = try XCTUnwrap(editor.tableView(table, trailingSwipeActionsConfigurationForRowAt: path)?.actions.first)
        action.handler(action, UIView()) { XCTAssertTrue($0) }
        reader.endSession()
        await repository.readerWrites.waitForFilterChange(bookID: id)
        let stored = try await repository.fetchFilterRules(bookID: id)
        XCTAssertTrue(stored.isEmpty)
        XCTAssertTrue(reader.pagination.cache.isEmpty, "已关闭的阅读器不能被写入回调重新打开")
    }

    @MainActor
    func testReaderSearchWaitsForFilterDeletionAndUsesCommittedRules() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        _ = try await base.createFilterRule(bookID: book.id, source: "第二行", replacement: "旧替换词")
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, filterDeleteGate: gate)
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        let navigation = UINavigationController(rootViewController: reader)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { reader.currentPageModel != nil && navigation.transitionCoordinator == nil }
        reader.showFilterRules(initialSource: nil)
        try await waitForImportUI {
            navigation.topViewController is ReaderFilterRulesViewController && navigation.transitionCoordinator == nil
        }
        let editor = try XCTUnwrap(navigation.topViewController as? ReaderFilterRulesViewController)
        let table = try XCTUnwrap(editor.tableView)
        let path = IndexPath(row: 0, section: 0)
        let action = try XCTUnwrap(editor.tableView(table, trailingSwipeActionsConfigurationForRowAt: path)?.actions.first)
        action.handler(action, UIView()) { XCTAssertTrue($0) }
        try await waitForReviewGate(gate)
        navigation.popViewController(animated: false)
        try await waitForImportUI {
            reader.isViewVisible && !reader.closesMenuAfterAuxiliaryReturn && navigation.transitionCoordinator == nil
        }

        // 收起菜单时取消目录请求，之后的选词搜索仍需等到写入完成。
        reader.setMenuVisible(true, animated: false)
        reader.showContents()
        let contentsTask = try XCTUnwrap(reader.chapterPageTask)
        reader.setMenuVisible(false, animated: false)
        XCTAssertTrue(contentsTask.isCancelled)
        reader.showContentSearch(initialKeyword: "旧替换词")
        XCTAssertTrue(navigation.topViewController === reader)
        await gate.release()
        await reader.chapterPageTask?.value
        let search = try XCTUnwrap(navigation.topViewController as? ReaderContentSearchViewController)
        search.loadViewIfNeeded()
        let results = try XCTUnwrap(search.view.subviews.compactMap { $0 as? UITableView }.first)
        let bar = try XCTUnwrap(search.view.subviews.compactMap { $0 as? UISearchBar }.first)
        await search.searchTask?.value
        XCTAssertEqual(results.numberOfSections, 0)
        bar.text = "第二行"
        search.searchBar(bar, textDidChange: "第二行")
        try await waitForImportUI { results.numberOfSections == 1 }
        XCTAssertEqual(results.numberOfRows(inSection: 0), 1)
    }

    @MainActor
    func testFilterCommitKeepsLatestChapterJumpAndCompletion() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let rule = TextFilterRule(id: UUID(), bookID: reader.book.id, source: "最后一章",
            replacement: "新结局", createdAt: Date())
        let apply = try await reader.prepareFilterRules([rule])
        let target = ReaderRecord(chapterIndex: 1, originalByteOffset: 42)
        var completions = 0
        reader.open(record: target, showsLoading: false) { completions += 1 }
        apply([rule])
        await reader.pagination.openTask?.value
        XCTAssertEqual(reader.currentPageModel?.chapterIndex, 1)
        XCTAssertEqual(reader.currentPageModel?.originalByteOffset, 42)
        XCTAssertEqual(completions, 1)
        XCTAssertTrue(reader.pagination.cache[1]?.positionMap.displayText.contains("新结局") == true)
    }

    @MainActor
    func testFilterDeletionUsesCapturedIdentityRejectsConcurrentActionsAndReportsFailure() async throws {
        for fails in [false, true] {
            let fixture = try makeFileBackedBookFixture()
            let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
            let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
                .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
            let first = try await repository.createFilterRule(bookID: book.id, source: "第一个", replacement: nil)
            let second = try await repository.createFilterRule(bookID: book.id, source: "第二个", replacement: nil)
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            let delayed = ModuleReviewRepository(base: repository, filterDeleteGate: gate,
                failedFilterDeletionID: fails ? second.id : nil)
            var updates: [[TextFilterRule]] = []
            let controller = ReaderFilterRulesViewController(bookID: book.id, repository: delayed,
                rules: [first, second], prepareChange: { _ in { updates.append($0) } })
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            let navigation = UINavigationController(rootViewController: UIViewController())
            navigation.pushViewController(controller, animated: false)
            window.rootViewController = navigation
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            controller.view.layoutIfNeeded()
            let table = try XCTUnwrap(controller.tableView)
            let path = IndexPath(row: 0, section: 0)
            XCTAssertNil(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: IndexPath(row: 99, section: 0)))
            let configuration = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path))
            let action = try XCTUnwrap(configuration.actions.first)
            XCTAssertTrue(configuration.performsFirstActionWithFullSwipe)
            XCTAssertEqual(action.style, .destructive)
            XCTAssertEqual(action.backgroundColor, UIColor.systemRed)
            var completions: [Bool] = []
            action.handler(action, UIView()) { success in
                XCTAssertEqual(table.numberOfRows(inSection: 0), 1, "结束侧滑前应已同步删行")
                completions.append(success)
            }
            XCTAssertEqual(completions, [true], "侧滑不等待规则写入")
            try await waitForReviewGate(gate)
            let reopened = ReaderFilterRulesViewController(bookID: book.id, repository: delayed,
                rules: [first, second], prepareChange: { _ in { updates.append($0) } })
            try await reopened.saveRule(nil, source: "并发", replacement: nil)
            XCTAssertTrue(updates.isEmpty)
            XCTAssertFalse(controller.navigationItem.hidesBackButton)
            XCTAssertTrue(navigation.topViewController === controller)
            XCTAssertNil(controller.navigationItem.leftBarButtonItem)
            XCTAssertEqual(controller.navigationItem.rightBarButtonItem?.isEnabled, false)
            action.handler(action, UIView()) { completions.append($0) }
            XCTAssertEqual(completions, [true, false])
            XCTAssertNil(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path))
            controller.tableView(table, didSelectRowAt: path)
            XCTAssertNil(controller.presentedViewController)
            XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
            await gate.release()
            try await waitForImportUI { controller.navigationItem.rightBarButtonItem?.isEnabled == true }
            XCTAssertFalse(controller.navigationItem.hidesBackButton)
            let attempts = await gate.entries
            XCTAssertEqual(attempts, 1)
            if fails {
                try await waitForImportUI { controller.presentedViewController is UIAlertController }
                XCTAssertEqual(completions, [true, false])
                XCTAssertEqual(table.numberOfRows(inSection: 0), 2)
                XCTAssertTrue(updates.isEmpty)
                XCTAssertEqual((controller.presentedViewController as? UIAlertController)?.message,
                    NSError(domain: "过滤删除测试", code: 1).localizedDescription)
            } else {
                XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
                XCTAssertEqual(updates.last?.map(\.id), [first.id])
                action.handler(action, UIView()) { XCTAssertFalse($0) }
                let last = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path)?.actions.first)
                last.handler(last, UIView()) { XCTAssertTrue($0) }
                XCTAssertEqual(table.numberOfRows(inSection: 0), 0)
                XCTAssertFalse(controller.navigationItem.hidesBackButton)
                XCTAssertTrue(navigation.popViewController(animated: false) === controller)
                try await waitForImportUI { controller.navigationItem.rightBarButtonItem?.isEnabled == true }
                XCTAssertEqual(updates.last?.count, 0)
                XCTAssertNotNil(table.backgroundView)
                try await reopened.saveRule(nil, source: "新规则", replacement: nil)
                XCTAssertEqual(updates.last?.map(\.source), ["新规则"], "旧页面提交前必须重新读取规则")
            }
        }
    }

    @MainActor
    func testFilterDeleteFailureAfterReturnReachesReader() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let rule = try await repository.createFilterRule(bookID: book.id, source: "原文", replacement: nil)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, filterDeleteGate: gate, failedFilterDeletionID: rule.id)
        let controller = ReaderFilterRulesViewController(bookID: book.id, repository: delayed, rules: [rule]) { _ in
            { _ in XCTFail("写入失败时不能应用删除") }
        }
        var reported: Error?
        controller.onErrorAfterReturn = { reported = $0 }
        let navigation = UINavigationController(rootViewController: controller)
        let root = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        root.present(navigation, animated: false)
        try await waitForImportUI { controller.viewIfLoaded?.window === window }
        let table = try XCTUnwrap(controller.tableView)
        table.reloadData()
        let path = IndexPath(row: 0, section: 0)
        let action = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path)?.actions.first)
        action.handler(action, UIView()) { XCTAssertTrue($0) }
        try await waitForReviewGate(gate)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 0)
        XCTAssertNil(table.backgroundView, "删除还未写入时不提前显示空状态")
        XCTAssertEqual(controller.navigationItem.leftBarButtonItem?.isEnabled, true)
        XCTAssertFalse(navigation.isModalInPresentation)
        navigation.dismiss(animated: false)
        try await waitForImportUI { controller.viewIfLoaded?.window == nil }
        await gate.release()
        try await waitForImportUI { reported != nil }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
        XCTAssertFalse(delayed.readerWrites.isSavingFilters(bookID: book.id))
    }

    @MainActor
    func testCatalogFilteringKeepsOriginalChapterSelection() async throws {
        let fixture = makeBookFixture()
        var selections: [ReaderContentTarget] = []
        let controller = ReaderContentsViewController(
            bookmarkStore: ReaderBookmarkStore(bookID: fixture.book.id, repository: PreviewLibraryRepository()), chapters: fixture.chapters,
            selectedChapterIndex: 0, onSelect: { selections.append($0) }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        XCTAssertNil(table.tableHeaderView)
        let search = try XCTUnwrap(controller.view.subviews.flatMap(\.subviews).compactMap { $0 as? ReaderSearchBar }.first)
        XCTAssertFalse(search.searchTextField.isFirstResponder)
        XCTAssertTrue(search.searchTextField.becomeFirstResponder())
        search.searchTextField.setMarkedText("zhang", selectedRange: NSRange(location: 5, length: 0))
        XCTAssertNotNil(search.searchTextField.markedTextRange)
        controller.tableView(table, didSelectRowAt: IndexPath(row: 0, section: 0))
        XCTAssertEqual(selections.map(\.chapterID), [fixture.chapters[0].id], "组词期间可以直接打开所见章节")
        selections.removeAll()
        search.searchTextField.unmarkText()
        search.text = fixture.chapters[1].title
        controller.searchBar(search, textDidChange: fixture.chapters[1].title)
        controller.tableView(table, didSelectRowAt: IndexPath(row: 0, section: 0))
        XCTAssertTrue(selections.isEmpty, "不能在防抖期间选中旧结果")
        try await waitForImportUI { controller.tableView(table, numberOfRowsInSection: 0) == 1 }
        XCTAssertEqual(controller.tableView(table, numberOfRowsInSection: 0), 1)
        let cell = controller.tableView(table, cellForRowAt: IndexPath(row: 0, section: 0))
        XCTAssertEqual(cell.textLabel?.text, "2.\(fixture.chapters[1].title)")
        let first = IndexPath(row: 0, section: 0)
        controller.tableView(table, didSelectRowAt: first)
        search.text = ""
        controller.searchBar(search, textDidChange: "")
        XCTAssertEqual(controller.tableView(table, numberOfRowsInSection: 0), fixture.chapters.count)
        controller.tableView(table, didSelectRowAt: first)
        search.text = fixture.chapters[1].title
        controller.searchBar(search, textDidChange: fixture.chapters[1].title)
        try await waitForImportUI { controller.tableView(table, numberOfRowsInSection: 0) == 1 }
        controller.tableView(table, didSelectRowAt: first)
        XCTAssertEqual(selections.map(\.chapterID), [fixture.chapters[1].id, fixture.chapters[0].id, fixture.chapters[1].id])
        XCTAssertEqual(selections.map(\.offset), [0, 0, 0])
    }

    @MainActor
    func testCatalogSearchStaysBelowNavigationWhileScrollingAndCollapsesForBookmarks() throws {
        let fixture = makeBookFixture()
        let chapters = (0..<80).map { index in
            Chapter(id: UUID(), bookID: fixture.book.id, title: "章节 \(index)",
                    startOffset: index * 10, endOffset: (index + 1) * 10,
                    sortOrder: index, source: fixture.chapters[0].source)
        }
        for size in [CGSize(width: 375, height: 812), CGSize(width: 812, height: 375)] {
            let controller = ReaderContentsViewController(
                bookmarkStore: ReaderBookmarkStore(bookID: fixture.book.id, repository: PreviewLibraryRepository()), chapters: chapters,
                selectedChapterIndex: 50, onSelect: { _ in }
            )
            let navigation = UINavigationController(rootViewController: controller)
            let window = makeTestWindow(frame: CGRect(origin: .zero, size: size))
            window.rootViewController = navigation
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            controller.loadViewIfNeeded()
            navigation.view.layoutIfNeeded()
            controller.view.layoutIfNeeded()
            let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
            let search = try XCTUnwrap(controller.view.subviews.flatMap(\.subviews).compactMap { $0 as? UISearchBar }.first)
            search.layoutIfNeeded()
            XCTAssertGreaterThanOrEqual(search.searchTextField.bounds.height, SearchFieldStyle.height - 1,
                "目录搜索输入框不能被背景图压缩")
            let container = try XCTUnwrap(search.superview)
            let originalFrame = search.convert(search.bounds, to: controller.view)
            XCTAssertNil(table.tableHeaderView)
            XCTAssertEqual(container.frame.minY, controller.view.safeAreaLayoutGuide.layoutFrame.minY, accuracy: 1)
            XCTAssertEqual(table.frame.minY, container.frame.maxY, accuracy: 1, "列表不能被固定搜索栏覆盖")
            table.setContentOffset(CGPoint(x: 0, y: 600), animated: false)
            controller.view.layoutIfNeeded()
            XCTAssertEqual(search.convert(search.bounds, to: controller.view), originalFrame, "章节滚动不能带走搜索栏")
            let offset = table.contentOffset
            controller.searchBarTextDidBeginEditing(search)
            XCTAssertEqual(table.contentOffset, offset, "开始搜索不应再触发旧版卷动表头的逻辑")
            let segments = try XCTUnwrap(controller.navigationItem.titleView as? UISegmentedControl)
            segments.selectedSegmentIndex = 1
            segments.sendActions(for: .valueChanged)
            controller.view.layoutIfNeeded()
            XCTAssertTrue(container.isHidden)
            XCTAssertEqual(table.frame.minY, controller.view.safeAreaLayoutGuide.layoutFrame.minY, accuracy: 1,
                           "切到书签后必须回收搜索栏占位")
            segments.selectedSegmentIndex = 0
            segments.sendActions(for: .valueChanged)
            controller.view.layoutIfNeeded()
            XCTAssertFalse(container.isHidden)
            XCTAssertEqual(search.convert(search.bounds, to: controller.view), originalFrame)
            XCTAssertEqual(table.frame.minY, container.frame.maxY, accuracy: 1)
        }
    }

    @MainActor
    func testSearchFieldsShareOpaqueFillInLightDarkAndHighContrast() throws {
        for style in [UIUserInterfaceStyle.light, .dark] {
            for contrast in [UIAccessibilityContrast.normal, .high] {
                let traits = UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceStyle: style),
                    UITraitCollection(accessibilityContrast: contrast), UITraitCollection(displayScale: 2)])
                let bar = ReaderSearchBar(frame: CGRect(x: 0, y: 0, width: 390, height: 52))
                let parent = UIViewController()
                let child = UIViewController()
                parent.addChild(child)
                parent.view.addSubview(child.view)
                child.didMove(toParent: parent)
                let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
                window.rootViewController = parent
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                parent.setOverrideTraitCollection(traits, forChild: child)
                child.view.addSubview(bar)
                parent.view.layoutIfNeeded()
                bar.layoutIfNeeded()
                XCTAssertEqual(bar.traitCollection.userInterfaceStyle, style)
                XCTAssertEqual(bar.traitCollection.accessibilityContrast, contrast)
                let fieldImage = try XCTUnwrap(bar.searchFieldBackgroundImage(for: .normal))
                XCTAssertEqual(fieldImage.size.height, SearchFieldStyle.height,
                    "搜索框背景图必须保留完整输入高度，不能使用过矮的方形切片")
                XCTAssertGreaterThanOrEqual(bar.searchTextField.bounds.height, SearchFieldStyle.height - 1)
                let expected = SearchFieldStyle.fillColor.resolvedColor(with: traits)
                XCTAssertEqual(expected.cgColor.alpha, 1)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let rendered = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 30), format: format).image { _ in
                    fieldImage.draw(in: CGRect(x: 0, y: 0, width: 30, height: 30))
                }
                let cgImage = try XCTUnwrap(rendered.cgImage)
                var pixel = [UInt8](repeating: 0, count: 4)
                try pixel.withUnsafeMutableBytes { bytes in
                    let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.translateBy(x: -15, y: -15)
                    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 30, height: 30))
                }
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
                expected.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
                XCTAssertEqual(CGFloat(pixel[0]) / 255, red, accuracy: 0.02)
                XCTAssertEqual(CGFloat(pixel[1]) / 255, green, accuracy: 0.02)
                XCTAssertEqual(CGFloat(pixel[2]) / 255, blue, accuracy: 0.02)
                XCTAssertEqual(pixel[3], 255)
                XCTAssertEqual(bar.searchTextField.backgroundColor, .clear)
                XCTAssertNotNil(bar.searchFieldBackgroundImage(for: .selected))
            }
        }
        XCTAssertEqual(NSLocalizedString("search.field.placeholder", comment: ""), "搜索书名")
    }

    @MainActor
    func testCatalogLastChapterStartsWithJumpTopAndCancelReturnsToCurrentChapter() async throws {
        let book = makeBookFixture().book
        let chapters = (0..<100).map { index in
            Chapter(id: UUID(), bookID: book.id, title: "第\(index)章",
                    startOffset: index * 10, endOffset: (index + 1) * 10, sortOrder: index, source: .regex)
        }
        let controller = ReaderContentsViewController(bookmarkStore: ReaderBookmarkStore(bookID: book.id, repository: PreviewLibraryRepository()), chapters: chapters,
            selectedChapterIndex: 99, onSelect: { _ in })
        controller.loadViewIfNeeded()
        controller.view.frame = .zero
        controller.viewDidLayoutSubviews()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        table.layoutIfNeeded()
        XCTAssertTrue(table.indexPathsForVisibleRows?.contains(IndexPath(row: 99, section: 0)) == true)
        XCTAssertEqual(controller.navigationItem.rightBarButtonItem?.title, NSLocalizedString("reader.catalog.jumpTop", comment: ""))
        let search = try XCTUnwrap(controller.view.subviews.flatMap(\.subviews).compactMap { $0 as? UISearchBar }.first)
        XCTAssertEqual(search.searchTextField.backgroundColor, .clear)
        XCTAssertNotNil(search.searchFieldBackgroundImage(for: .normal))
        controller.searchBar(search, textDidChange: "第0章")
        try await waitForImportUI { table.numberOfRows(inSection: 0) == 1 }
        controller.searchBarCancelButtonClicked(search)
        table.layoutIfNeeded()
        XCTAssertEqual(table.numberOfRows(inSection: 0), 100)
        XCTAssertTrue(table.indexPathsForVisibleRows?.contains(IndexPath(row: 99, section: 0)) == true)
    }

    @MainActor
    func testSearchBatchResumesInsideChapterWithoutDuplicatesAndKeepsOriginalByteOffsets() throws {
        let first = String(repeating: "前🙂目标e\u{301}。", count: 43)
        let second = "下一章目标。"
        let fixture = try makeSearchFixture(texts: [first, "没有匹配的章节", second])
        var position = SearchPosition.start
        var cache: SearchChapterCache?
        var found: [ReaderSearchResult] = []
        var counts: [Int] = []
        repeat {
            let batch = try ReaderContentSearchViewController.scanBatch(
                book: fixture.book, chapters: fixture.chapters, startPosition: position, limit: 20,
                keyword: "目标", filter: ReaderTextFilter(), cachedChapter: cache, fileStore: fixture.fileStore
            )
            counts.append(batch.results.count)
            found.append(contentsOf: batch.results)
            position = batch.nextPosition
            cache = batch.cachedChapter
        } while position.chapterIndex < fixture.chapters.count
        XCTAssertEqual(counts, [20, 20, 4])
        let unitLength = "前🙂目标e\u{301}。".utf8.count
        XCTAssertEqual(Array(found.prefix(43)).map(\.offset), (0..<43).map { $0 * unitLength + "前🙂".utf8.count })
        XCTAssertTrue(found.prefix(43).allSatisfy { $0.chapterID == fixture.chapters[0].id })
        XCTAssertEqual(found.last?.chapterID, fixture.chapters[2].id)
        XCTAssertEqual(found.last?.offset, "下一章".utf8.count)
    }

    @MainActor
    func testSearchContinuesCachedChapterWithoutReopeningFile() throws {
        let fixture = try makeSearchFixture(texts: [String(repeating: "目标。", count: 43)])
        let first = try ReaderContentSearchViewController.scanBatch(
            book: fixture.book, chapters: fixture.chapters, startPosition: .start, limit: 20,
            keyword: "目标", filter: ReaderTextFilter(), cachedChapter: nil, fileStore: fixture.fileStore)
        try FileManager.default.removeItem(at: fixture.fileStore.contentURL(for: fixture.book.id))
        let next = try ReaderContentSearchViewController.scanBatch(
            book: fixture.book, chapters: fixture.chapters, startPosition: first.nextPosition, limit: 20,
            keyword: "目标", filter: ReaderTextFilter(), cachedChapter: first.cachedChapter, fileStore: fixture.fileStore)
        XCTAssertEqual(next.results.count, 20)
        XCTAssertEqual(next.results.first?.offset, 20 * "目标。".utf8.count)
    }

    @MainActor
    func testSearchReadFailureKeepsRowsAndRetriesFromUncommittedPosition() async throws {
        let first = String(repeating: "目标。", count: 21)
        let second = "下一章目标。"
        let fixture = try makeSearchFixture(texts: [first, second])
        let url = fixture.fileStore.contentURL(for: fixture.book.id)
        let controller = ReaderContentSearchViewController(book: fixture.book, fileStore: fixture.fileStore,
            chapters: fixture.chapters, filter: ReaderTextFilter(), initialKeyword: "目标", onSelect: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let footer = try XCTUnwrap(table.tableFooterView as? UIButton)
        try await waitForImportUI { table.numberOfSections == 1 && table.numberOfRows(inSection: 0) == 20 }
        try Data(first.utf8).write(to: url, options: .atomic)
        footer.sendActions(for: .touchUpInside)
        try await waitForImportUI { controller.presentedViewController is UIAlertController }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        XCTAssertEqual(footer.accessibilityLabel, NSLocalizedString("common.retry", comment: ""))
        XCTAssertTrue(footer.isEnabled)
        controller.dismiss(animated: false)
        try Data((first + second).utf8).write(to: url, options: .atomic)
        footer.sendActions(for: .touchUpInside)
        try await waitForImportUI { table.numberOfSections == 2 }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 21)
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
        XCTAssertFalse(footer.isEnabled)
    }

    @MainActor
    func testSearchSkipsUnmatchedUnfilteredChaptersButStillFindsFilteredJoinsAndReplacements() throws {
        let fixture = try makeSearchFixture(texts: ["青广告冥剑 提示", "CAFE café cafe\u{301} 🙂"])
        let miss = try ReaderContentSearchViewController.scanBatch(
            book: fixture.book, chapters: fixture.chapters, startPosition: .start, limit: 20,
            keyword: "不存在", filter: ReaderTextFilter(), cachedChapter: nil, fileStore: fixture.fileStore
        )
        XCTAssertTrue(miss.results.isEmpty)
        XCTAssertNil(miss.cachedChapter, "未命中章不构建或缓存偏移映射")
        XCTAssertEqual(miss.nextPosition.chapterIndex, 2)
        let insensitive = try ReaderContentSearchViewController.scanBatch(
            book: fixture.book, chapters: fixture.chapters, startPosition: .start, limit: 20,
            keyword: "cafe", filter: ReaderTextFilter(), cachedChapter: nil, fileStore: fixture.fileStore
        )
        XCTAssertEqual(insensitive.results.map(\.offset), [0, "CAFE ".utf8.count, "CAFE café ".utf8.count])
        let rules = [("广告", Optional<String>.none), ("提示", "通知")].map {
            TextFilterRule(id: UUID(), bookID: fixture.book.id, source: $0.0, replacement: $0.1, createdAt: Date())
        }
        for (keyword, offset) in [("青冥剑", 0), ("通知", "青广告冥剑 ".utf8.count)] {
            let batch = try ReaderContentSearchViewController.scanBatch(
                book: fixture.book, chapters: fixture.chapters, startPosition: .start, limit: 20,
                keyword: keyword, filter: ReaderTextFilter(rules), cachedChapter: nil, fileStore: fixture.fileStore
            )
            XCTAssertEqual(batch.results.count, 1)
            XCTAssertEqual(batch.results.first?.offset, offset)
            XCTAssertTrue(batch.results.first?.snippet.contains(keyword) == true)
        }
        let handle = try FileHandle(forReadingFrom: fixture.fileStore.contentURL(for: fixture.book.id))
        defer { try? handle.close() }
        // 共用句柄支持任意章节顺序，不关闭调用方的句柄。
        for index in [1, 0, 1] {
            let text = try ChapterTextReader.readText(chapter: fixture.chapters[index], using: handle)
            XCTAssertEqual(text, index == 0 ? "青广告冥剑 提示" : "CAFE café cafe\u{301} 🙂")
        }
    }

    @MainActor
    func testSearchBatchCancellationStopsBeforeReadingFile() async throws {
        let fixture = try makeSearchFixture(texts: ["正文目标"])
        // 若先打开文件再检查取消，必然抛出文件不存在，而非 CancellationError。
        try FileManager.default.removeItem(at: fixture.fileStore.contentURL(for: fixture.book.id))
        let worker = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            return try ReaderContentSearchViewController.scanBatch(
                book: fixture.book, chapters: fixture.chapters, startPosition: .start, limit: 20,
                keyword: "目标", filter: ReaderTextFilter(), cachedChapter: nil, fileStore: fixture.fileStore
            )
        }
        worker.cancel()
        do {
            _ = try await worker.value
            XCTFail("已取消的扫描不应继续返回结果")
        } catch is CancellationError {
        }
    }

    func testSearchSnippetKeepsKeywordNearFrontAndDoesNotBorrowOtherParagraphs() throws {
        for newline in ["\n", "\r\n", "\r", "\u{2028}"] {
            let text = "上一段无关内容" + newline + "　　萧炎深吸一口气。" + newline + "下一段不应该显示"
            let range = try XCTUnwrap(text.range(of: "萧炎"))
            XCTAssertEqual(ReaderContentSearchViewController.snippet(in: text, around: range), "萧炎深吸一口气。")
        }
        for keyword in ["青冥剑", "太古星辰引气诀", "👨‍👩‍👧‍👦", "e\u{301}"] {
            let text = String(repeating: "前", count: 80) + keyword + String(repeating: "后", count: 80)
            let range = try XCTUnwrap(text.range(of: keyword))
            let snippet = ReaderContentSearchViewController.snippet(in: text, around: range)
            XCTAssertTrue(snippet.hasPrefix("…"))
            let match = try XCTUnwrap(snippet.range(of: keyword))
            XCTAssertLessThanOrEqual(snippet.distance(from: snippet.startIndex, to: match.lowerBound), 13)
            XCTAssertEqual(snippet.distance(from: match.upperBound, to: snippet.endIndex), 56)
        }
    }

    @MainActor
    func testSearchPullWaitsForReleaseAndReboundAndCoexistsWithClickLoading() async throws {
        let fixture = try makeSearchFixture(texts: [String(repeating: "目标。", count: 75)])
        let controller = ReaderContentSearchViewController(
            book: fixture.book, fileStore: fixture.fileStore, chapters: fixture.chapters,
            filter: ReaderTextFilter(), initialKeyword: "目标", onSelect: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let footer = try XCTUnwrap(table.tableFooterView as? UIButton)
        let stack = try XCTUnwrap(footer.subviews.compactMap { $0 as? UIStackView }.first)
        let label = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UILabel }.first)
        let spinner = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UIActivityIndicatorView }.first)
        func waitForCount(_ count: Int) async throws {
            for _ in 0..<200 {
                if table.numberOfSections == 1 && table.numberOfRows(inSection: 0) == count && footer.isEnabled { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTFail("搜索批次未按期显示 \(count) 条结果")
        }
        try await waitForCount(20)
        XCTAssertFalse(spinner.isAnimating)
        XCTAssertEqual(footer.bounds.height, 44)
        let scroll = SearchPullTestScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 300))
        scroll.contentInsetAdjustmentBehavior = .never
        controller.view.addSubview(scroll)
        scroll.layoutIfNeeded()
        scroll.contentSize = CGSize(width: 320, height: 2000)
        // 惯性到达底部不能触发；实际手指上拉期间只更新提示，松手前不扫描。
        scroll.testDragging = true
        controller.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 1720
        controller.scrollViewDidScroll(scroll)
        XCTAssertEqual(label.text, NSLocalizedString("reader.search.pullMore", comment: ""))
        scroll.testDragging = false
        controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
        scroll.contentOffset.y = 1800
        controller.scrollViewDidScroll(scroll)
        controller.scrollViewDidEndDecelerating(scroll)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        scroll.testDragging = true
        controller.scrollViewWillBeginDragging(scroll)
        controller.scrollViewDidScroll(scroll)
        XCTAssertEqual(label.text, NSLocalizedString("reader.search.releaseMore", comment: ""))
        // 拉够后又收回到阈值内，松手不能加载。
        scroll.contentOffset.y = 1730
        controller.scrollViewDidScroll(scroll)
        scroll.testDragging = false
        controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
        controller.scrollViewDidEndDecelerating(scroll)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        scroll.testDragging = true
        controller.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 1800
        controller.scrollViewDidScroll(scroll)
        XCTAssertEqual(label.text, NSLocalizedString("reader.search.releaseMore", comment: ""))
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        scroll.testDragging = false
        controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
        XCTAssertTrue(spinner.isAnimating)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20, "回弹结束前不扫描")
        scroll.contentOffset.y = 1700
        controller.scrollViewDidEndDecelerating(scroll)
        try await waitForCount(40)
        controller.scrollViewDidScroll(scroll)
        controller.scrollViewDidEndDecelerating(scroll)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 40, "同一轮回弹不能连续加载")
        footer.sendActions(for: .touchUpInside)
        XCTAssertTrue(spinner.isAnimating)
        try await waitForCount(60)
        // 不产生减速的松手也在回弹动画完成后继续加载。
        scroll.testDragging = true
        controller.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 1760
        controller.scrollViewDidScroll(scroll)
        scroll.testDragging = false
        controller.scrollViewDidEndDragging(scroll, willDecelerate: false)
        for _ in 0..<200 {
            if table.numberOfRows(inSection: 0) == 75 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 75)
        XCTAssertFalse(spinner.isAnimating)
        XCTAssertFalse(footer.isEnabled)
        let header = try XCTUnwrap(controller.tableView(table, viewForHeaderInSection: 0))
        XCTAssertEqual(header.backgroundColor, .systemBackground)
        XCTAssertEqual(header.subviews.filter { $0.backgroundColor == .separator }.count, 1)
    }

    @MainActor
    func testSearchNoResultsOnlyShowsCenteredMessageAndFooterAdaptsToLargeText() async throws {
        let fixture = try makeSearchFixture(texts: ["正文内容"])
        let controller = ReaderContentSearchViewController(
            book: fixture.book, fileStore: fixture.fileStore, chapters: fixture.chapters,
            filter: ReaderTextFilter(), initialKeyword: "不存在", onSelect: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        let search = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UISearchBar }.first)
        search.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(search.searchTextField.bounds.height, SearchFieldStyle.height - 1,
            "内容搜索输入框不能被背景图压缩")
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let footer = try XCTUnwrap(table.tableFooterView as? UIButton)
        for _ in 0..<200 {
            if table.backgroundView is UILabel { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let message = try XCTUnwrap(table.backgroundView as? UILabel)
        XCTAssertEqual(message.text, String(format: NSLocalizedString("reader.search.empty", comment: ""), "不存在"))
        XCTAssertEqual(message.textAlignment, .center)
        XCTAssertTrue(footer.isHidden)
        XCTAssertEqual(footer.bounds.height, 0)
        let stack = try XCTUnwrap(footer.subviews.compactMap { $0 as? UIStackView }.first)
        let label = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UILabel }.first)
        XCTAssertNil(label.text)
        XCTAssertFalse(stack.arrangedSubviews.compactMap { $0 as? UIActivityIndicatorView }.contains { $0.isAnimating })

        let content = try makeSearchFixture(texts: [String(repeating: "目标。", count: 30)])
        let large = ReaderContentSearchViewController(
            book: content.book, fileStore: content.fileStore, chapters: content.chapters,
            filter: ReaderTextFilter(), initialKeyword: "目标", onSelect: { _ in }
        )
        controller.addChild(large)
        controller.setOverrideTraitCollection(UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge), forChild: large)
        controller.view.addSubview(large.view)
        large.view.frame = controller.view.bounds
        large.didMove(toParent: controller)
        large.view.layoutIfNeeded()
        let largeTable = try XCTUnwrap(large.view.subviews.compactMap { $0 as? UITableView }.first)
        let largeFooter = try XCTUnwrap(largeTable.tableFooterView as? UIButton)
        for _ in 0..<200 {
            if largeFooter.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(largeFooter.isEnabled)
        XCTAssertGreaterThan(largeFooter.bounds.height, 44)
    }

    @MainActor
    func testInterruptedSearchPullRestoresFooterWithoutLoadingAndIgnoresOldCompletion() async throws {
        let fixture = try makeSearchFixture(texts: [String(repeating: "目标。", count: 45)])
        let controller = ReaderContentSearchViewController(
            book: fixture.book, fileStore: fixture.fileStore, chapters: fixture.chapters,
            filter: ReaderTextFilter(), initialKeyword: "目标", onSelect: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let footer = try XCTUnwrap(table.tableFooterView as? UIButton)
        let stack = try XCTUnwrap(footer.subviews.compactMap { $0 as? UIStackView }.first)
        let spinner = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UIActivityIndicatorView }.first)
        for _ in 0..<200 {
            if footer.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        let scroll = SearchPullTestScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 300))
        scroll.contentInsetAdjustmentBehavior = .never
        controller.view.addSubview(scroll)
        scroll.layoutIfNeeded()
        scroll.contentSize = CGSize(width: 320, height: 2000)
        func startRebound() -> (Bool) -> Void {
            scroll.testDragging = true
            controller.scrollViewWillBeginDragging(scroll)
            scroll.contentOffset.y = 1780
            controller.scrollViewDidScroll(scroll)
            scroll.testDragging = false
            // 先进入等待回弹态，再显式驱动生产代码使用的动画完成回调。
            controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
            return controller.makePullReboundCompletion()
        }
        let interrupted = startRebound()
        XCTAssertTrue(spinner.isAnimating)
        XCTAssertFalse(footer.isEnabled)
        // 不依赖模拟器是否启用动画或某一帧的执行时机。
        interrupted(false)
        XCTAssertTrue(footer.isEnabled)
        XCTAssertFalse(spinner.isAnimating)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        let staleCompletion = startRebound()
        // 新交互使旧 completion 失效，完成和中断都不能清掉新的 armed 提示。
        scroll.testDragging = true
        controller.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 1780
        controller.scrollViewDidScroll(scroll)
        staleCompletion(false)
        staleCompletion(true)
        let label = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UILabel }.first)
        XCTAssertEqual(label.text, NSLocalizedString("reader.search.releaseMore", comment: ""))
        XCTAssertFalse(spinner.isAnimating)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
        XCTAssertTrue(spinner.isAnimating)
        scroll.testDragging = false
        scroll.contentOffset.y = 1700
        controller.scrollViewDidEndDecelerating(scroll)
        for _ in 0..<200 {
            if table.numberOfRows(inSection: 0) == 40 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 40)
    }

    @MainActor
    func testContentSearchCancelsDebounceDuringMarkedTextAndSearchesCommittedText() async throws {
        let fixture = try makeSearchFixture(texts: ["目标正文。"])
        let controller = ReaderContentSearchViewController(book: fixture.book, fileStore: fixture.fileStore,
            chapters: fixture.chapters, filter: ReaderTextFilter(), onSelect: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        let bar = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UISearchBar }.first)
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        try await waitForImportUI { bar.searchTextField.isFirstResponder }
        bar.text = "目标"
        controller.searchBar(bar, textDidChange: "目标")
        XCTAssertTrue(bar.showsCancelButton)
        bar.searchTextField.setMarkedText("mubiao", selectedRange: NSRange(location: 6, length: 0))
        XCTAssertNotNil(bar.searchTextField.markedTextRange)
        controller.searchBar(bar, textDidChange: "mubiao")
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(table.numberOfSections, 0, "组词期间不能提交旧防抖结果或拼音扫描")
        bar.searchTextField.unmarkText()
        bar.text = "目标"
        controller.searchBar(bar, textDidChange: "目标")
        try await waitForImportUI { table.numberOfSections == 1 && table.numberOfRows(inSection: 0) == 1 }
    }

    @MainActor
    func testSearchFirstBatchBeforeLayoutThenAppendsRowsAndSectionsTogether() async throws {
        let fixture = try makeSearchFixture(texts: [
            String(repeating: "目标。", count: 22), "目标。", "目标。目标。"
        ])
        let controller = ReaderContentSearchViewController(
            book: fixture.book, fileStore: fixture.fileStore, chapters: fixture.chapters,
            filter: ReaderTextFilter(), initialKeyword: "目标", onSelect: { _ in }
        )
        // 模拟首批先于 UIKit 的首次布局完成，等待期间不向表格查询分区数。
        controller.loadViewIfNeeded()
        let first = try XCTUnwrap(controller.searchTask)
        await first.value
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        XCTAssertNil(table.window)
        XCTAssertEqual(table.numberOfSections, 1)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)

        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        let footer = try XCTUnwrap(table.tableFooterView as? UIButton)
        footer.sendActions(for: .touchUpInside)
        let second = try XCTUnwrap(controller.searchTask)
        await second.value
        XCTAssertEqual(table.numberOfSections, 3)
        XCTAssertEqual((0..<table.numberOfSections).map { table.numberOfRows(inSection: $0) }, [22, 1, 2])
        XCTAssertFalse(footer.isEnabled)
    }

    @MainActor
    func testSearchRestartsWhenKeywordChangesBeforeInitialScanCompletes() async throws {
        let fixture = try makeFileBackedBookFixture()
        for fails in [false, true] {
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            var selected: ReaderContentTarget?
            let controller = ReaderContentSearchViewController(
                chapterCount: fixture.chapters.count, initialKeyword: "Chapter",
                scan: { keyword, position, cache in
                    let batch = try ReaderContentSearchViewController.scanBatch(
                        book: fixture.book, chapters: fixture.chapters, startPosition: position, limit: 20,
                        keyword: keyword, filter: ReaderTextFilter(), cachedChapter: cache, fileStore: fixture.fileStore
                    )
                    if keyword == "Chapter" {
                        // 旧扫描已完成读取，故意忽略取消，在新结果显示后才交回结果或错误。
                        await gate.wait()
                        if fails { throw NSError(domain: "旧搜索错误", code: 1) }
                    }
                    return batch
                }, onSelect: { selected = $0 }
            )
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            let searchBar = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UISearchBar }.first)
            let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
            try await waitForReviewGate(gate)
            let stale = try XCTUnwrap(controller.searchTask)
            searchBar.text = "下一页"
            controller.searchBar(searchBar, textDidChange: "下一页")
            try await waitForImportUI { table.numberOfSections == 1 && table.numberOfRows(inSection: 0) == 1 }
            await gate.release()
            await stale.value
            XCTAssertNil(controller.presentedViewController)
            XCTAssertEqual(table.numberOfSections, 1)
            XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
            let path = IndexPath(row: 0, section: 0)
            let cell = controller.tableView(table, cellForRowAt: path)
            XCTAssertEqual(cell.contentView.subviews.compactMap { $0 as? UILabel }.first?.text, "下一页。")
            controller.tableView(table, didSelectRowAt: path)
            XCTAssertEqual(selected?.chapterID, fixture.chapters[1].id)
            XCTAssertEqual(selected?.offset, "Chapter two line.\n".utf8.count)
        }
    }

    @MainActor
    func testBookDetailIntroUsesNativeTruncationWithin160Points() throws {
        let fixture = makeBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        for text in ["短简介。", String(repeating: "完整简介应保留，只有展示受高度限制。\n", count: 40),
                     String(repeating: "🙂e\u{301}中文混排不会突破简介高度。", count: 80)] {
            var book = fixture.book
            book.intro = text
            let page = ReaderBookDetailViewController(book: book, repository: repository, chapters: fixture.chapters,
                selectedChapterIndex: 0, bookmarkStore: ReaderBookmarkStore(bookID: book.id, repository: repository),
                onBookUpdated: { _ in }, onSelectCatalogTarget: { _ in })
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = page
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            page.view.layoutIfNeeded()
            func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
            let label = try XCTUnwrap(views(page.view).compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "book-detail-intro" })
            XCTAssertEqual(label.text, text.trimmingCharacters(in: .whitespacesAndNewlines))
            XCTAssertLessThanOrEqual(label.bounds.height, 160)
            XCTAssertEqual(label.lineBreakMode, .byTruncatingTail)
            XCTAssertGreaterThan(label.numberOfLines, 0)
            let textBounds = CGRect(x: 0, y: 0, width: label.bounds.width, height: .greatestFiniteMagnitude)
            XCTAssertLessThanOrEqual(ceil(label.textRect(forBounds: textBounds, limitedToNumberOfLines: label.numberOfLines).height), 160,
                                     "实际文字行必须完整容纳，不能只靠高度约束压住")
            XCTAssertFalse(views(page.view).contains { $0.accessibilityIdentifier == "book-detail-intro-toggle" })
            XCTAssertNil(page.navigationItem.leftBarButtonItem, "返回项应由系统导航栏生成")
            XCTAssertEqual(page.navigationItem.backButtonTitle, NSLocalizedString("common.back", comment: ""))
            XCTAssertEqual(book.intro, text)
        }
    }

    @MainActor
    func testDetailDoesNotFillEmptyIntroWhenEditingOtherMetadata() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let imported = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let book = try await repository.updateBookDetails(id: imported.id, title: imported.title, author: nil, intro: nil, tagIDs: nil)
        var saved: Book?
        let page = ReaderBookDetailViewController(book: book, repository: repository,
            chapters: fixture.chapters, selectedChapterIndex: 0,
            bookmarkStore: ReaderBookmarkStore(bookID: book.id, repository: repository),
            onBookUpdated: { saved = $0 }, onSelectCatalogTarget: { _ in })
        let navigation = UINavigationController(rootViewController: page)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        page.view.layoutIfNeeded()
        _ = page.perform(try XCTUnwrap(page.navigationItem.rightBarButtonItem?.action))
        let editor = try XCTUnwrap(navigation.topViewController as? ReaderBookDetailEditViewController)
        editor.loadViewIfNeeded()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let intro = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextView }.first)
        XCTAssertTrue(intro.text.isEmpty)
        let title = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextField }.first)
        title.text = "只改书名"
        title.sendActions(for: .editingChanged)
        for _ in 0..<200 {
            if editor.navigationItem.rightBarButtonItem?.isEnabled == true { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        _ = editor.perform(try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action))
        for _ in 0..<200 {
            if saved != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(saved?.title, "只改书名")
        XCTAssertNil(saved?.intro)
    }

    @MainActor
    func testBookTagsFitCardAndReflowWhenContainerWidthChanges() throws {
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        let wrap = ReaderTagBubbleWrapView()
        host.addSubview(wrap)
        let width = wrap.widthAnchor.constraint(equalToConstant: 340)
        NSLayoutConstraint.activate([wrap.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                                     wrap.topAnchor.constraint(equalTo: host.topAnchor), width])
        wrap.configure(tags: [String(repeating: "长标签🙂", count: 30), "玄幻", "修仙", "冒险", "奇幻"].map {
            BookTag(id: UUID(), name: $0, createdAt: Date())
        })
        host.layoutIfNeeded()
        let oldHeight = wrap.bounds.height
        width.constant = 100
        host.setNeedsLayout()
        host.layoutIfNeeded()
        host.layoutIfNeeded()
        XCTAssertGreaterThan(wrap.bounds.height, oldHeight)
        XCTAssertEqual(wrap.bounds.height, wrap.intrinsicContentSize.height)
        for label in wrap.subviews.compactMap({ $0 as? UILabel }) {
            XCTAssertLessThanOrEqual(label.frame.maxX, wrap.bounds.width)
            XCTAssertLessThanOrEqual(label.frame.maxY, wrap.bounds.height)
            XCTAssertEqual(label.lineBreakMode, .byTruncatingTail)
            XCTAssertTrue(label.textColor.isEqual(try XCTUnwrap(UIColor(named: "AccentColor"))))
        }
        wrap.tintColor = .red
        XCTAssertTrue(wrap.subviews.compactMap { $0 as? UILabel }.allSatisfy { $0.textColor.isEqual(UIColor.red) })
    }

    @MainActor
    func testBookEditorWarnsOnDirtyBackAndEdgeSwipeButLeavesUnchangedDraftDirectly() async throws {
        let fixture = makeBookFixture()
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        let originalDelegate = BookEditorNavigationTestDelegate()
        navigation.delegate = originalDelegate
        let transitions = LibraryNavigationTransitions()
        transitions.install(on: navigation, root: root)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        var book = fixture.book
        book.intro = String(repeating: "长简介内容。\n", count: 80)
        let editor = ReaderBookDetailEditViewController(book: book, repository: PreviewLibraryRepository(), onSaved: { _ in })
        XCTAssertFalse(editor.isViewLoaded)
        XCTAssertFalse(editor.hasUnsavedChanges, "尚未加载的输入控件不代表用户清空了正文")
        navigation.pushViewController(editor, animated: false)
        try await waitForImportUI { editor.viewIfLoaded?.window != nil && navigation.transitionCoordinator == nil }
        editor.view.layoutIfNeeded()
        XCTAssertFalse(editor.hasUnsavedChanges)
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let intro = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextView }.first)
        XCTAssertGreaterThan(intro.bounds.height, 200)
        XCTAssertFalse(intro.isScrollEnabled)
        XCTAssertEqual(intro.contentOffset.y, 0, accuracy: 1)
        XCTAssertNil(editor.navigationItem.leftBarButtonItem, "不得用自定义箭头替代系统返回")
        XCTAssertEqual(editor.navigationItem.backButtonTitle, NSLocalizedString("common.back", comment: ""))
        let fields = views(editor.view).compactMap { $0 as? UITextField }
        let author = try XCTUnwrap(fields.last)
        author.text = "修改后的作者"
        XCTAssertTrue(editor.hasUnsavedChanges)
        XCTAssertTrue(navigation.delegate === editor, "离场起手前必须由编辑页保护导航")
        // 模拟旋转和 SwiftUI 重绘反复安装书架代理，不能抢占编辑页或改变原代理链。
        for _ in 0..<3 {
            transitions.install(on: navigation, root: root)
            XCTAssertTrue(navigation.delegate === editor)
            XCTAssertEqual(editor.navigationControllerSupportedInterfaceOrientations(navigation), .portrait)
            XCTAssertEqual(editor.navigationControllerPreferredInterfaceOrientationForPresentation(navigation), .portrait)
            XCTAssertNil(editor.navigationController(navigation, animationControllerFor: .push, from: editor, to: UIViewController()))
        }
        navigation.popViewController(animated: true)
        try await waitForImportUI { editor.presentedViewController is UIAlertController && navigation.transitionCoordinator == nil }
        let alert = try XCTUnwrap(editor.presentedViewController as? UIAlertController)
        XCTAssertTrue(navigation.topViewController === editor, "取消离场必须恢复编辑页及导航栈")
        XCTAssertTrue(navigation.delegate === editor, "取消离场后必须继续保护下一次返回")
        XCTAssertEqual(alert.title, NSLocalizedString("reader.bookDetail.unsavedTitle", comment: ""))
        XCTAssertEqual(Set(alert.actions.map(\.style.rawValue)), Set([UIAlertAction.Style.cancel.rawValue, UIAlertAction.Style.destructive.rawValue]))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            editor.dismiss(animated: false) { continuation.resume() }
        }
        XCTAssertFalse(editor.gestureRecognizerShouldBegin(try XCTUnwrap(navigation.interactivePopGestureRecognizer)))
        XCTAssertTrue(navigation.topViewController === editor)
        XCTAssertNotNil(editor.presentedViewController as? UIAlertController)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            editor.dismiss(animated: false) { continuation.resume() }
        }
        author.text = fixture.book.author ?? ""
        XCTAssertFalse(editor.hasUnsavedChanges)
        navigation.popViewController(animated: true)
        try await waitForImportUI { navigation.topViewController === root && navigation.transitionCoordinator == nil }
        XCTAssertTrue(navigation.delegate === transitions, "真正离场后应归还书架代理")
        transitions.install(on: navigation, root: root)
        XCTAssertEqual(transitions.navigationControllerSupportedInterfaceOrientations(navigation), .portrait)
        XCTAssertEqual(transitions.navigationControllerPreferredInterfaceOrientationForPresentation(navigation), .portrait)
        XCTAssertGreaterThan(originalDelegate.orientationQueries, 3, "最初的代理必须保留并继续接收转发")
    }

    @MainActor
    func testBookEditorKeepsNativeReturnBlockedUntilDelayedSaveCompletes() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, bookDetailsSaveGate: gate)
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        var saved: Book?
        let editor = ReaderBookDetailEditViewController(book: book, repository: delayed) { saved = $0 }
        navigation.pushViewController(editor, animated: false)
        try await waitForImportUI { editor.navigationItem.rightBarButtonItem?.isEnabled == true }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let title = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextField }.first)
        title.text = "延迟写入的新书名"
        title.sendActions(for: .editingChanged)
        _ = editor.perform(try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action))
        try await waitForReviewGate(gate)
        XCTAssertTrue(views(editor.view).compactMap { $0 as? UITextField }.allSatisfy { !$0.isEnabled })
        XCTAssertFalse(try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextView }.first).isEditable)
        let tags = try XCTUnwrap(views(editor.view).compactMap { $0 as? UIButton }.first {
            $0.configuration?.title == NSLocalizedString("tags.none", comment: "")
        })
        XCTAssertFalse(tags.isEnabled)
        tags.sendActions(for: .touchUpInside)
        XCTAssertTrue(navigation.topViewController === editor)
        XCTAssertNotNil(editor.navigationController(navigation, animationControllerFor: .pop, from: editor, to: root))
        navigation.popViewController(animated: true)
        try await waitForImportUI { navigation.transitionCoordinator == nil && navigation.topViewController === editor }
        XCTAssertNil(editor.presentedViewController, "保存途中阻止返回，不弹出放弃保存提示")
        XCTAssertNil(saved)
        XCTAssertFalse(editor.gestureRecognizerShouldBegin(try XCTUnwrap(navigation.interactivePopGestureRecognizer)))
        await gate.release()
        try await waitForImportUI { saved != nil && navigation.topViewController === root && navigation.transitionCoordinator == nil }
        XCTAssertEqual(saved?.title, "延迟写入的新书名")
        XCTAssertNil(navigation.delegate)
    }

    @MainActor
    func testBookEditorRemainsEditableWhenSaveCompletesUnderAnotherScreen() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, bookDetailsSaveGate: gate)
        var saved: Book?
        let editor = ReaderBookDetailEditViewController(book: book, repository: delayed) { saved = $0 }
        let navigation = UINavigationController(rootViewController: UIViewController())
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        navigation.pushViewController(editor, animated: false)
        try await waitForImportUI { editor.navigationItem.rightBarButtonItem?.isEnabled == true }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let title = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextField }.first)
        title.text = "  新书名  "
        _ = editor.perform(try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action))
        try await waitForReviewGate(gate)
        let next = UIViewController()
        navigation.pushViewController(next, animated: false)
        await gate.release()
        try await waitForImportUI { saved != nil && editor.navigationItem.rightBarButtonItem?.isEnabled == true }
        XCTAssertTrue(navigation.topViewController === next)
        navigation.popViewController(animated: false)
        XCTAssertTrue(title.isEnabled)
        XCTAssertEqual(title.text, saved?.title)
        XCTAssertFalse(editor.hasUnsavedChanges)
        title.text = "再次编辑"
        XCTAssertNotNil(editor.navigationController(navigation, animationControllerFor: .pop, from: editor, to: navigation.viewControllers[0]))
    }

    @MainActor
    func testBookEditorReenablesDraftAfterFailedSave() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let editor = ReaderBookDetailEditViewController(book: book, repository: repository) { _ in XCTFail("保存应失败") }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = editor
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { editor.navigationItem.rightBarButtonItem?.isEnabled == true }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let intro = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextView }.first)
        intro.text = "待保存的简介"
        try await repository.deleteBooks(ids: [book.id], scope: .all)
        _ = editor.perform(try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action))
        try await waitForImportUI { editor.presentedViewController is UIAlertController }
        XCTAssertTrue(intro.isEditable)
        XCTAssertEqual(intro.text, "待保存的简介")
        XCTAssertTrue(views(editor.view).compactMap { $0 as? UITextField }.allSatisfy { $0.isEnabled })
        XCTAssertTrue(try XCTUnwrap(editor.navigationItem.rightBarButtonItem).isEnabled)
    }

    @MainActor
    func testBookEditorOuterScrollFollowsCaretAfterGrowingIntroAndMovingSelection() async throws {
        let fixture = makeBookFixture()
        let editor = ReaderBookDetailEditViewController(book: fixture.book, repository: PreviewLibraryRepository(), onSaved: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = editor
        window.makeKeyAndVisible()
        defer { editor.view.endEditing(true); window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { editor.viewIfLoaded?.window != nil }
        editor.view.layoutIfNeeded()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let intro = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextView }.first)
        let scroll = try XCTUnwrap(editor.view.subviews.compactMap { $0 as? UIScrollView }.first)
        XCTAssertTrue(intro.becomeFirstResponder())
        intro.text = String(repeating: "持续输入的长简介。\n", count: 100)
        intro.selectedRange = NSRange(location: (intro.text as NSString).length, length: 0)
        editor.textViewDidChange(intro)
        editor.view.layoutIfNeeded()
        let end = try XCTUnwrap(intro.selectedTextRange?.end)
        let bottomCaret = intro.convert(intro.caretRect(for: end), to: scroll)
        XCTAssertGreaterThanOrEqual(scroll.contentSize.height, bottomCaret.maxY)
        XCTAssertFalse(scroll.hasAmbiguousLayout)
        XCTAssertLessThanOrEqual(bottomCaret.maxY, scroll.bounds.maxY + 1)
        XCTAssertGreaterThan(scroll.contentOffset.y, 0)
        intro.selectedRange = NSRange(location: 0, length: 0)
        editor.textViewDidChangeSelection(intro)
        let start = try XCTUnwrap(intro.selectedTextRange?.end)
        let topCaret = intro.convert(intro.caretRect(for: start), to: scroll)
        XCTAssertGreaterThanOrEqual(topCaret.minY, scroll.bounds.minY - 1)
        XCTAssertFalse(intro.isScrollEnabled)
    }

    @MainActor
    func testReaderCancelledReturnToLibraryClosesMenu() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
                                            onClose: {}, onStatusBarHiddenChange: { _ in })
        let navigation = UINavigationController(rootViewController: UIViewController())
        let driver = ReaderAuxiliaryReturnTestDriver()
        navigation.delegate = driver
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        let originalIdleTimer = UIApplication.shared.isIdleTimerDisabled
        defer {
            navigation.delegate = nil
            window.isHidden = true
            window.rootViewController = nil
            UIApplication.shared.isIdleTimerDisabled = originalIdleTimer
        }
        navigation.pushViewController(reader, animated: false)
        try await waitForImportUI { reader.viewIfLoaded?.window != nil && navigation.transitionCoordinator == nil }
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        menu.setMenuVisible(true, animated: false)
        driver.interaction = UIPercentDrivenInteractiveTransition()
        navigation.popViewController(animated: true)
        try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
        driver.interaction?.update(0.3)
        driver.interaction?.cancel()
        try await waitForImportUI { navigation.transitionCoordinator == nil && !menu.isMenuVisible }
        XCTAssertTrue(navigation.topViewController === reader)
        XCTAssertFalse(menu.isMenuVisible)
    }

    @MainActor
    func testBookEditorRetriesTagsValidatesTitleAndBoundsIntroHeight() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let imported = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let book = try await repository.updateBookDetails(id: imported.id, title: imported.title, author: nil, intro: nil, tagIDs: nil)
        let tag = try await repository.createTag(name: "原有标签").tag
        _ = try await repository.updateBookDetails(id: book.id, title: book.title, author: book.author, intro: book.intro, tagIDs: [tag.id])
        let attempts = TagLoadAttempts()
        let delayed = ModuleReviewRepository(base: repository, tagLoadAttempts: attempts)
        var saved: Book?
        let editor = ReaderBookDetailEditViewController(book: book, repository: delayed) { saved = $0 }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = editor
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        editor.view.layoutIfNeeded()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let intro = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextView }.first)
        let placeholder = try XCTUnwrap(intro.subviews.compactMap { $0 as? UILabel }.first)
        XCTAssertEqual(intro.bounds.height, 120)
        XCTAssertFalse(placeholder.isHidden)
        intro.text = String(repeating: "长简介正文。\n", count: 80)
        editor.textViewDidChange(intro)
        editor.view.layoutIfNeeded()
        XCTAssertGreaterThan(intro.bounds.height, 200)
        XCTAssertFalse(intro.isScrollEnabled)
        XCTAssertTrue(placeholder.isHidden)
        intro.text = "短简介"
        editor.textViewDidChange(intro)
        editor.view.layoutIfNeeded()
        XCTAssertEqual(intro.bounds.height, 120)
        XCTAssertFalse(intro.isScrollEnabled)
        for _ in 0..<200 {
            if editor.presentedViewController is UIAlertController { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let alert = try XCTUnwrap(editor.presentedViewController as? UIAlertController)
        XCTAssertTrue(alert.actions.contains { $0.title == NSLocalizedString("common.retry", comment: "") })
        XCTAssertFalse(try XCTUnwrap(editor.navigationItem.rightBarButtonItem).isEnabled)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            editor.dismiss(animated: false) { continuation.resume() }
        }
        let tags = try XCTUnwrap(views(editor.view).compactMap { $0 as? UIButton }.first {
            $0.configuration?.title == NSLocalizedString("reader.bookDetail.retryTags", comment: "")
        })
        XCTAssertNotNil(tags.configuration?.image)
        XCTAssertEqual(tags.configuration?.titleLineBreakMode, .byTruncatingTail)
        XCTAssertNotNil(tags.configuration?.titleTextAttributesTransformer)
        tags.sendActions(for: .touchUpInside)
        for _ in 0..<200 {
            if editor.navigationItem.rightBarButtonItem?.isEnabled == true { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(try XCTUnwrap(editor.navigationItem.rightBarButtonItem).isEnabled)
        let title = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextField }.first)
        title.text = "　 \n"
        title.sendActions(for: .editingChanged)
        XCTAssertFalse(try XCTUnwrap(editor.navigationItem.rightBarButtonItem).isEnabled)
        _ = editor.perform(try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action))
        XCTAssertNil(saved)
        title.text = "新书名"
        title.sendActions(for: .editingChanged)
        _ = editor.perform(try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action))
        for _ in 0..<200 {
            if saved != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(saved?.title, "新书名")
        XCTAssertEqual(saved?.intro, "短简介")
        let tagsAfterSaving = try await repository.fetchTags(bookID: book.id)
        XCTAssertEqual(tagsAfterSaving.map(\.id), [tag.id])
    }

    @MainActor
    func testBookEditorWaitsForExistingTagsBeforeSaving() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let tag = try await repository.createTag(name: "已有标签").tag
        _ = try await repository.updateBookDetails(id: book.id, title: book.title, author: book.author, intro: book.intro, tagIDs: [tag.id])
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, tagsGate: gate)
        var didSave = false
        let controller = ReaderBookDetailEditViewController(book: book, repository: delayed) { _ in didSave = true }
        controller.loadViewIfNeeded()
        let button = try XCTUnwrap(controller.navigationItem.rightBarButtonItem)
        XCTAssertFalse(button.isEnabled)
        _ = controller.perform(try XCTUnwrap(button.action))
        XCTAssertFalse(didSave)
        await gate.release()
        for _ in 0..<200 {
            if button.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(button.isEnabled)
        _ = controller.perform(try XCTUnwrap(button.action))
        for _ in 0..<200 {
            if didSave { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(didSave)
        let savedTags = try await repository.fetchTags(bookID: book.id)
        XCTAssertEqual(savedTags.map(\.id), [tag.id])
    }

    func testFilterRejectsExcessiveExpansionWithoutTruncation() throws {
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: "x",
                                  replacement: String(repeating: "x", count: 1024), createdAt: Date())
        XCTAssertThrowsError(try ReaderTextFilter([rule, rule, rule]).apply(to: "xx")) {
            XCTAssertTrue($0 is ReaderTextFilter.FilterError)
        }
    }

    func testFilterBlankLinesAndCanonicalBreaksPreserveOffsets() throws {
        for (input, expected) in [("甲\n乙", "甲\n乙"), (" \r\n 甲\n \n乙 \r\n", "甲\n乙"),
                                  ("甲 \t\r\n 乙", "甲\n乙"), ("\n甲\n\n", "甲"), ("甲\u{2028}乙", "甲\n乙")] {
            let filtered = try ReaderTextFilter().readingFilteredText(to: input)
            let text = try ReaderTextFilter.paginationText(from: filtered, chapterTitle: "")
            XCTAssertEqual(text.displayText, expected)
            XCTAssertEqual(text.originalByteOffsetsByUTF16Index.count, expected.utf16.count + 1)
            for value in ["甲", "乙"] where expected.contains(value) {
                let range = try XCTUnwrap(input.range(of: value))
                let location = (expected as NSString).range(of: value).location
                XCTAssertEqual(text.originalByteOffset(atDisplayUTF16Index: location), input[..<range.lowerBound].utf8.count)
            }
        }
    }

    func testFilterOptimizationPreservesChainedRulesAndOriginalEndpoints() throws {
        func apply(_ text: String, _ pairs: [(String, String?)]) throws -> FilteredReaderText {
            try ReaderTextFilter(pairs.map {
                TextFilterRule(id: UUID(), bookID: UUID(), source: $0.0, replacement: $0.1, createdAt: Date())
            }).apply(to: text)
        }
        let chained = try apply("广告", [("广告", "提示"), ("提示", "通知")])
        XCTAssertEqual(chained.displayText, "通知")
        XCTAssertEqual(chained.originalByteOffsetsByUTF16Index, [0, 0, 6])
        let oldFirst = try apply("广告", [("广告", "提示"), ("广告", "通知")])
        XCTAssertEqual(oldFirst.displayText, "提示")
        let gap = try apply("ABC", [("B", nil), ("C", nil)])
        XCTAssertEqual(gap.displayText, "A")
        XCTAssertEqual(gap.originalByteOffsetsByUTF16Index, [0, 1])
        let shortenedReplacement = try apply("广告", [("广告", "AB"), ("B", nil)])
        XCTAssertEqual(shortenedReplacement.displayText, "A")
        XCTAssertEqual(shortenedReplacement.originalByteOffsetsByUTF16Index, [0, 6])
        let emptied = try apply("ABC", [("C", nil), ("AB", nil)])
        XCTAssertEqual(emptied.displayText, "")
        XCTAssertEqual(emptied.originalByteOffsetsByUTF16Index, [3])
        let joined = try apply("唐广告三", [("广告", nil), ("唐三", nil)])
        XCTAssertEqual(joined.displayText, "")
        XCTAssertEqual(joined.originalByteOffsetsByUTF16Index, [12])
        let combined = try apply("e\u{301}广告", [("é", "提示"), ("提示", "通知")])
        XCTAssertEqual(combined.displayText, "通知广告")
        XCTAssertEqual(combined.originalByteOffsetsByUTF16Index, [0, 0, 3, 6, 9])
        let equivalent = try apply("é", [("e\u{301}", "A")])
        XCTAssertEqual(equivalent.displayText, "A")
        XCTAssertEqual(equivalent.originalByteOffsetsByUTF16Index, [0, 2])
        let flag = try apply("🇨X🇳", [("X", nil), ("🇨🇳", "中国")])
        XCTAssertEqual(flag.displayText, "中国")
        XCTAssertEqual(flag.originalByteOffsetsByUTF16Index, [0, 0, 9])
        let regrouped = try apply("🇨X🇳🇺🇸", [("X", nil), ("🇺🇸", "美")])
        XCTAssertEqual(regrouped.displayText, "🇨🇳美")
        XCTAssertEqual(regrouped.originalByteOffsetsByUTF16Index, [0, 0, 0, 0, 5, 17])
        let accented = try apply("eX", [("X", "\u{301}"), ("é", "音")])
        XCTAssertEqual(accented.displayText, "音")
        XCTAssertEqual(accented.originalByteOffsetsByUTF16Index, [0, 2])
        let unsplittable = try apply("👨‍👩‍👧‍👦", [("👨", nil)])
        XCTAssertEqual(unsplittable.displayText, "👨‍👩‍👧‍👦")
    }

    func testFilterMatchesReferenceTextAndEveryOffset() throws {
        // 独立按原文范围逐字匹配，每轮重新按完整字符分段。
        func reference(_ text: String, _ rules: [TextFilterRule]) -> FilteredReaderText {
            var byteOffset = 0
            var values: [(text: String, start: Int, end: Int)] = text.map {
                let value = String($0)
                let start = byteOffset
                byteOffset += value.utf8.count
                return (value, start, byteOffset)
            }
            for rule in rules where !rule.source.isEmpty {
                let source = rule.source.map(String.init)
                var result: [(text: String, start: Int, end: Int)] = []
                var index = 0
                while index < values.count {
                    if index + source.count <= values.count,
                       source.indices.allSatisfy({ values[index + $0].text == source[$0] }) {
                        for character in rule.replacement ?? "" {
                            result.append((String(character), values[index].start, values[index + source.count - 1].end))
                        }
                        index += source.count
                    } else {
                        result.append(values[index])
                        index += 1
                    }
                }
                let spans = result.flatMap { Array(repeating: ($0.start, $0.end), count: $0.text.utf8.count) }
                var cursor = 0
                values = result.map(\.text).joined().map { character in
                    let start = spans[cursor].0
                    cursor += character.utf8.count
                    return (String(character), start, spans[cursor - 1].1)
                }
            }
            var offsets = values.flatMap { value in Array(repeating: value.start, count: value.text.utf16.count) }
            offsets.append(values.last?.end ?? byteOffset)
            return FilteredReaderText(displayText: values.map(\.text).joined(), originalByteOffsetsByUTF16Index: offsets)
        }
        let sources = ["", "A", "B", "AB", "广告", "提示", "唐三", "🙂", "👨", "👨‍👩‍👧‍👦", "é", "e\u{301}", "\r", "\n", "\r\n"]
        let replacements: [String?] = [nil, "", "提示", "AB", "🙂", "e\u{301}", "\r", "\n"]
        let texts = ["", "ABC", "ABABABA", "唐广告三广告", "é e\u{301}🙂👨‍👩‍👧‍👦", "A\r\nB\n", "eX", "👨X👩"]
        var seed: UInt64 = 0x1234_5678
        func next(_ count: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Int((seed >> 32) % UInt64(count))
        }
        for iteration in 0..<600 {
            var text = texts[next(texts.count)]
            if iteration % 3 == 0 { text += texts[next(texts.count)] }
            let rules = (0..<(1 + next(8))).map { _ in
                TextFilterRule(id: UUID(), bookID: UUID(), source: sources[next(sources.count)],
                               replacement: replacements[next(replacements.count)], createdAt: Date())
            }
            let expected = reference(text, rules)
            let actual = try ReaderTextFilter(rules).apply(to: text)
            XCTAssertEqual(Array(actual.displayText.utf8), Array(expected.displayText.utf8), "case \(iteration)")
            XCTAssertEqual(actual.originalByteOffsetsByUTF16Index, expected.originalByteOffsetsByUTF16Index, "case \(iteration)")
        }
        let noMatches = (0..<20).map {
            TextFilterRule(id: UUID(), bookID: UUID(), source: "无命中广告\($0)", replacement: nil, createdAt: Date())
        }
        let large = String(repeating: "正文🙂e\u{301}。\n", count: 4_000)
        let actual = try ReaderTextFilter(noMatches).apply(to: large)
        let expected = reference(large, noMatches)
        XCTAssertEqual(Array(actual.displayText.utf8), Array(expected.displayText.utf8))
        XCTAssertEqual(actual.originalByteOffsetsByUTF16Index, expected.originalByteOffsetsByUTF16Index)
    }

    func testSearchAnchorFindsFilteredTextAfterRemovingLongPrefix() throws {
        let prefix = String(repeating: "广告", count: 2000)
        let bodyPrefix = String(repeating: "正文内容。", count: 200)
        let rawText = prefix + bodyPrefix + "唯一目标🙂" + String(repeating: "结尾。", count: 200)
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: prefix, replacement: nil, createdAt: Date())
        let filtered = try ReaderTextFilter([rule]).readingFilteredText(to: rawText)
        let originalOffset = prefix.utf8.count + bodyPrefix.utf8.count
        for size in [CGSize(width: 240, height: 260), CGSize(width: 300, height: 440)] {
            let result = try PaibanManager().divideText(filtered, chapterTitle: "伪章节", pageSize: size)
            let map = try XCTUnwrap(result.positionMap)
            let location = try XCTUnwrap(map.displayText.range(of: "唯一目标🙂"))
                .lowerBound.utf16Offset(in: map.displayText)
            XCTAssertEqual(result.pages.map { $0.attributedText.string }.joined(), map.displayText)
            let index = result.pageIndex(containingOriginalByteOffset: originalOffset)
            XCTAssertTrue(NSLocationInRange(location, result.pages[index].displayRange))
        }
    }
}

@MainActor
private final class SearchPullTestScrollView: UIScrollView {
    var testDragging = false
    override var isDragging: Bool { testDragging }
}

@MainActor
private final class BookEditorNavigationTestDelegate: NSObject, UINavigationControllerDelegate {
    var orientationQueries = 0
    func navigationControllerSupportedInterfaceOrientations(_ navigationController: UINavigationController) -> UIInterfaceOrientationMask {
        orientationQueries += 1
        return .portrait
    }
    func navigationControllerPreferredInterfaceOrientationForPresentation(_ navigationController: UINavigationController) -> UIInterfaceOrientation {
        .portrait
    }
}

@MainActor
private final class FilterEditorFocus: NSObject {
    private(set) weak var first: UITextField?

    @objc func didBeginEditing(_ notification: Notification) {
        if first == nil { first = notification.object as? UITextField }
    }
}
