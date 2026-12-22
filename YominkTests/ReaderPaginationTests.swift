import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

final class ReaderPaginationTests: ReaderV2TestCase {

    @MainActor
    func testReplacementPositionSurvivesSavingReadingProgressAndBookmarks() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await repository.fetchChapters(bookID: book.id)
        let chapter = try XCTUnwrap(chapters.first)
        let bridge = ReaderProgressBridge(book: book, chapters: chapters)
        let model = ReaderPageModel(chapterCount: chapters.count, chapterIndex: 0, pageCount: 5,
            pageIndex: 3, chapterProgress: 0, originalByteOffset: 0, replacementOffset: 1410)
        let progress = try XCTUnwrap(bridge.readingProgress(from: model))
        try await repository.saveReadingProgress(progress, openedAt: Date())
        _ = try await repository.createBookmark(bookID: book.id, chapterID: chapter.id, offset: 0,
            replacementOffset: 1410, preview: "替换末段")
        let stored = try await repository.fetchReadingProgress(bookID: book.id)
        let bookmarks = try await repository.fetchBookmarks(bookID: book.id)
        let bookmark = try XCTUnwrap(bookmarks.first)
        let target = ReaderContentTarget(chapterID: chapter.id, offset: bookmark.offset,
                                         replacementOffset: bookmark.replacementOffset)
        XCTAssertEqual(stored, progress)
        XCTAssertEqual(stored?.chapterOffset, 0)
        XCTAssertEqual(bridge.record(from: stored).replacementOffset, 1410)
        XCTAssertEqual(bridge.record(from: target), bridge.record(from: stored))
    }

    @MainActor
    func testReopeningBeforeFavoriteCommitUsesSavedStateForNextToggle() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, favoriteGate: gate)
        @MainActor func makeReader() -> ReaderV2ViewController {
            ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: delayed,
                                   onClose: {}, onStatusBarHiddenChange: { _ in })
        }
        let first = makeReader()
        first.toggleFavorite()
        try await waitForReviewGate(gate)
        first.endSession()
        let reopened = makeReader()
        reopened.loadViewIfNeeded()
        defer { reopened.endSession() }
        XCTAssertFalse(reopened.menuView.favoriteButton.isEnabled)
        await gate.release()
        await reopened.favoriteTask?.value
        XCTAssertTrue(reopened.book.isFavorite)
        XCTAssertTrue(reopened.menuView.favoriteButton.isEnabled)
        reopened.toggleFavorite()
        await reopened.favoriteTask?.value
        let persisted = try await base.fetchFavoriteDate(bookID: book.id)
        XCTAssertNil(persisted)
        XCTAssertFalse(reopened.book.isFavorite)
    }

    @MainActor
    func testBookmarkWriteSurvivesReaderReleaseAndReopenWaitsForCommit() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await base.fetchChapters(bookID: book.id)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, bookmarkCreateGate: gate)
        @MainActor func makeReader() -> ReaderV2ViewController {
            ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: delayed,
                onClose: {}, onStatusBarHiddenChange: { _ in })
        }
        weak var released: ReaderV2ViewController?
        do {
            let first = makeReader()
            released = first
            first.progressBridge = ReaderProgressBridge(book: book, chapters: chapters)
            first.currentPageModel = ReaderPageModel(chapterCount: chapters.count, chapterIndex: 0,
                pageCount: 1, pageIndex: 0, chapterProgress: 0, originalByteOffset: 0)
            first.bookmarkStore.load()
            await first.bookmarkStore.loadTask?.value
            first.toggleBookmark()
            try await waitForReviewGate(gate)
            first.endSession()
        }
        try await waitForImportUI { released == nil }
        let reopened = makeReader()
        reopened.loadViewIfNeeded()
        defer { reopened.endSession() }
        await gate.release()
        await reopened.loadTask?.value
        await reopened.bookmarkStore.loadTask?.value
        let saved = try await base.fetchBookmarks(bookID: book.id)
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(reopened.bookmarkStore.items.map(\.id), saved.map(\.id))
    }

    @MainActor
    func testShelfReceivesFilterFailureAfterClosingBeforeWriteCompletes() async {
        let queue = ReaderWriteQueue()
        let id = UUID()
        queue.beginFilterChange(bookID: id)
        let collect = Task { await queue.collectFailures(bookID: id, title: "过滤测试") }
        await Task.yield()
        queue.recordFilterFailure(NSError(domain: "过滤测试", code: 1), bookID: id)
        queue.endFilterChange(bookID: id)
        await collect.value
        XCTAssertNotNil(queue.takeNextFailure()?.filterError)
        XCTAssertNil(queue.takeNextFailure())
    }

    @MainActor
    func testShelfCollectsFailuresAcrossBooksAndDropsResolvedOrDeletedEntries() async throws {
        let queue = ReaderWriteQueue()
        let a = UUID(), b = UUID()
        let error = NSError(domain: "测试", code: 1)
        await queue.save(.bookmark, bookID: a) { throw error }.value
        await queue.save(.favorite, bookID: a) { throw error }.value
        await queue.collectFailures(bookID: a, title: "前一本")
        await queue.save(.favorite, bookID: b) { throw error }.value
        await queue.collectFailures(bookID: b, title: "后一本")
        await queue.save(.favorite, bookID: b) {}.value
        let report = try XCTUnwrap(queue.takeNextFailure())
        XCTAssertEqual(report.bookTitle, "前一本")
        XCTAssertNotNil(report.bookmarkError)
        XCTAssertNotNil(report.favoriteError)
        XCTAssertNil(report.progress)
        XCTAssertNil(queue.takeNextFailure())
        await queue.save(.bookmark, bookID: a) { throw error }.value
        await queue.collectFailures(bookID: a, title: "待删除")
        queue.discardDeletedBooks([a])
        XCTAssertNil(queue.takeNextFailure())
    }

    @MainActor
    func testShelfWaitsForFavoriteAfterReaderIsReleased() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, favoriteGate: gate)
        var reader: ReaderV2ViewController? = ReaderV2ViewController(book: book,
            fileStore: fixture.fileStore, repository: delayed, onClose: {}, onStatusBarHiddenChange: { _ in })
        reader?.toggleFavorite()
        try await waitForReviewGate(gate)
        reader?.endSession()
        reader = nil
        let pending = Task { await repository.readerWrites.wait(for: .favorite, bookID: book.id) }
        await gate.release()
        await pending.value
        let error = repository.readerWrites.takeFailure(.favorite, bookID: book.id)
        XCTAssertNil(error)
        let books = try await repository.fetchBooks(scope: .favorites, sortOrder: .importedAt)
        XCTAssertEqual(books.map(\.id), [book.id])
    }

    @MainActor
    func testProgressWriterFinishesOpenRegistrationAfterOwnerAndWaiterExit() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await repository.fetchChapters(bookID: book.id)
        let chapter = try XCTUnwrap(chapters.first)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, progressSaveGate: gate)
        var writer: ReaderProgressWriter? = ReaderProgressWriter(repository: delayed, openedAt: Date(timeIntervalSince1970: 1234))
        let first = try XCTUnwrap(writer).save(ReadingProgress(bookID: book.id, chapterID: chapter.id, chapterOffset: 0, globalProgress: 0))
        try await waitForReviewGate(gate)
        let final = try XCTUnwrap(writer).save(ReadingProgress(bookID: book.id, chapterID: chapter.id, chapterOffset: 9, globalProgress: 0.5))
        let waiter = Task { try await first.value }
        waiter.cancel()
        writer = nil
        await gate.release()
        try await final.value
        _ = await waiter.result
        let progress = try await repository.fetchReadingProgress(bookID: book.id)
        let history = try await repository.fetchReadingHistory(limit: 30)
        XCTAssertEqual(progress?.chapterOffset, 9, "退出保存必须排在旧快照后面")
        XCTAssertEqual(history.first?.book.id, book.id)
        XCTAssertEqual(history.first?.readAt, Date(timeIntervalSince1970: 1234))
    }

    @MainActor
    func testNewReadingSessionWaitsForPreviousWriteThenRejectsStaleUpdates() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, progressSaveGate: gate)
        let old = ReaderProgressWriter(repository: delayed, openedAt: Date(timeIntervalSince1970: 10))
        let first = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 4, globalProgress: 0.2)
        let moved = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 9, globalProgress: 0.5)
        let pending = old.save(first)
        try await waitForReviewGate(gate)
        let nextRepository = GRDBLibraryRepository(database: database)
        let reopened = Task {
            await ReaderProgressWriter.waitForPendingSave(repository: nextRepository, bookID: book.id)
            return try await nextRepository.fetchReadingProgress(bookID: book.id)
        }
        await gate.release()
        try await pending.value
        let restored = try await reopened.value
        XCTAssertEqual(restored?.chapterOffset, first.chapterOffset)
        let next = ReaderProgressWriter(repository: nextRepository, openedAt: Date(timeIntervalSince1970: 20))
        try await next.save(moved).value
        let stale = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 7, globalProgress: 0.3)
        try await old.save(stale).value
        let saved = try await repository.fetchReadingProgress(bookID: book.id)
        let history = try await repository.fetchReadingHistory(limit: 30)
        XCTAssertEqual(saved?.chapterOffset, moved.chapterOffset)
        XCTAssertEqual(history.first?.readAt, Date(timeIntervalSince1970: 20))
    }

    @MainActor
    func testProgressWriterRetriesFailedOpenRegistrationWithoutDuplicateHistory() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let initial = try await repository.fetchReadingProgress(bookID: book.id)
        let progress = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 5, globalProgress: 0.25)
        let writer = ReaderProgressWriter(repository: repository, openedAt: Date())
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_open BEFORE INSERT ON reading_history BEGIN SELECT RAISE(ABORT, '测试登记失败'); END")
        }
        do {
            try await writer.save(progress).value
            XCTFail("首次登记必须失败")
        } catch {}
        let rolledBack = try await repository.fetchReadingProgress(bookID: book.id)
        XCTAssertEqual(rolledBack, initial, "登记失败时首次进度写入也应回滚")
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER reject_open") }
        try await writer.save(progress).value
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_duplicate_open BEFORE INSERT ON reading_history BEGIN SELECT RAISE(ABORT, '不能重复登记'); END")
        }
        let moved = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 9, globalProgress: 0.5)
        try await writer.save(moved).value
        let stored = try await repository.fetchReadingProgress(bookID: book.id)
        XCTAssertEqual(stored, moved)
        let history = try await repository.fetchReadingHistory(limit: 30)
        XCTAssertEqual(history.map { $0.book.id }, [book.id])
    }

    @MainActor
    func testProgressWriterSkipsUnchangedSuccessfulSavesAndRetriesFailedSave() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let writer = ReaderProgressWriter(repository: repository, openedAt: Date())
        let initial = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 0, globalProgress: 0)
        try await writer.save(initial).value
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_progress BEFORE UPDATE ON reading_progress BEGIN SELECT RAISE(ABORT, '测试重复或失败写入'); END")
        }
        // 已成功的同一位置不应再触发任何更新。
        try await writer.save(initial).value
        let moved = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 5, globalProgress: 0.5)
        do { try await writer.save(moved).value; XCTFail("变化的位置应尝试写入并报告失败") }
        catch { }
        let queue = repository.readerWrites
        let failure = try XCTUnwrap(queue.failedProgress[book.id])
        XCTAssertEqual(failure.progress, moved)
        XCTAssertNil(failure.openedAt)
        await queue.save(.favorite, bookID: book.id) {
            throw NSError(domain: "收藏", code: 1, userInfo: [NSLocalizedDescriptionKey: "收藏写入错误"])
        }.value
        await queue.collectFailures(bookID: book.id, title: book.title)
        let alert = try XCTUnwrap(queue.takeNextFailure())
        XCTAssertTrue(alert.message.contains(failure.message))
        XCTAssertTrue(alert.message.contains("收藏写入错误"))
        XCTAssertEqual(alert.progress?.id, failure.id)
        XCTAssertNil(queue.takeNextFailure())
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER reject_progress") }
        await queue.retry(failure, repository: repository)
        XCTAssertNil(queue.failedProgress[book.id])
        let saved = try await repository.fetchReadingProgress(bookID: book.id)
        XCTAssertEqual(saved?.chapterOffset, 5, "失败的请求不能被当成已经保存")
        let fresh = ReaderProgressWriter(repository: repository, openedAt: Date())
        try await fresh.save(initial).value
        await queue.retry(failure, repository: repository)
        let latest = try await repository.fetchReadingProgress(bookID: book.id)
        XCTAssertEqual(latest, initial, "旧提示不能覆盖新会话的进度")
    }

    @MainActor
    func testProgressWriterCoalescesQueuedSnapshotsAndReportsLatestFailureToAllWaiters() async throws {
        for failsFinalSave in [false, true] {
            let fixture = try makeFileBackedBookFixture()
            let database = try AppDatabase.inMemory()
            let repository = GRDBLibraryRepository(database: database)
            let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
                .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            let delayed = ModuleReviewRepository(base: repository, progressSaveGate: gate)
            let writer = ReaderProgressWriter(repository: delayed, openedAt: Date())
            let rejectedOffset = failsFinalSave ? 9 : 0
            try await database.writer.write { db in
                try db.execute(sql: "CREATE TRIGGER reject_snapshot BEFORE UPDATE ON reading_progress WHEN NEW.chapterOffset = \(rejectedOffset) BEGIN SELECT RAISE(ABORT, '测试进度失败'); END")
            }
            let first = writer.save(ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 0, globalProgress: 0))
            try await waitForReviewGate(gate)
            var waiters = [first]
            for offset in 1...9 {
                waiters.append(writer.save(ReadingProgress(bookID: book.id, chapterID: nil,
                    chapterOffset: Int64(offset), globalProgress: Double(offset) / 10)))
            }
            await gate.release()
            // 连最早的等待者也必须等最新快照落盘，不得在被覆盖的中间位置提前完成。
            for waiter in waiters {
                do {
                    try await waiter.value
                    XCTAssertFalse(failsFinalSave, "最新写入失败必须传递给所有等待者")
                } catch {
                    XCTAssertTrue(failsFinalSave, "旧快照失败不能阻止已排队的最新快照")
                }
                let stored = try await repository.fetchReadingProgress(bookID: book.id)
                XCTAssertEqual(stored?.chapterOffset, failsFinalSave ? 0 : 9)
            }
            let entries = await gate.entries
            XCTAssertEqual(entries, 2, "只应尝试在途快照和最后一份快照，不逐条写入中间进度")
            try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER reject_snapshot") }
            try await writer.save(ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 9, globalProgress: 0.9)).value
            let stored = try await repository.fetchReadingProgress(bookID: book.id)
            XCTAssertEqual(stored?.chapterOffset, 9)
            let finalEntries = await gate.entries
            XCTAssertEqual(finalEntries, failsFinalSave ? 3 : 2, "失败可重试，成功快照不重复写入")
            let history = try await repository.fetchReadingHistory(limit: 30)
            XCTAssertEqual(history.filter { $0.book.id == book.id }.count, 1)
        }
    }

    @MainActor
    func testPreloaderCancelledTaskCannotClearReplacement() async throws {
        let preloader = ReaderPaginationSession()
        let oldGate = ModuleReviewGate()
        let newGate = ModuleReviewGate()
        addTeardownBlock { await oldGate.release(); await newGate.release() }
        let oldReturned = expectation(description: "旧预加载返回")
        let newLoaded = expectation(description: "新预加载完成")
        var loadedCount = 0
        preloader.load(1) {
            await oldGate.wait()
            oldReturned.fulfill()
            return ReaderDivisionResult(pages: [], positionMap: try ReaderTextFilter.identityFilteredText(for: ""))
        } onLoaded: { _ in
            XCTFail("取消的预加载不能回写")
        } onError: { _ in XCTFail("取消不应报告错误") }
        for _ in 0..<200 {
            let entered = await oldGate.entered
            if entered { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        preloader.cancelAll()
        preloader.load(1) {
            await newGate.wait()
            return ReaderDivisionResult(pages: [], positionMap: try ReaderTextFilter.identityFilteredText(for: ""))
        } onLoaded: { _ in
            loadedCount += 1
            newLoaded.fulfill()
        } onError: { _ in XCTFail("替代任务不应失败") }
        await oldGate.release()
        await fulfillment(of: [oldReturned], timeout: 2)
        XCTAssertTrue(preloader.isLoading(1))
        await newGate.release()
        await fulfillment(of: [newLoaded], timeout: 2)
        XCTAssertEqual(loadedCount, 1)
        XCTAssertFalse(preloader.isLoading(1))
    }

    @MainActor
    func testPreloaderForegroundWaitersShareResultWithoutCancellingEachOther() async throws {
        let preloader = ReaderPaginationSession()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let started = expectation(description: "共享分页开始")
        let joining = expectation(description: "前台开始等待")
        let loaded = expectation(description: "预加载交付结果")
        var operationCount = 0
        var deliveryCount = 0
        preloader.load(2) {
            operationCount += 1
            started.fulfill()
            await gate.wait()
            return ReaderDivisionResult(pages: [], pageSize: CGSize(width: 240, height: 300), positionMap: try ReaderTextFilter.identityFilteredText(for: ""))
        } onLoaded: { _ in
            deliveryCount += 1
            loaded.fulfill()
        } onError: { _ in XCTFail("等待者取消不能影响共享分页") }
        await fulfillment(of: [started], timeout: 2)
        let cancelledWaiter = Task { @MainActor in
            joining.fulfill()
            return try await preloader.result(for: 2) {
                XCTFail("同一章节不得重复排版")
                throw ReaderV2Error.pageUnavailable
            }
        }
        await fulfillment(of: [joining], timeout: 2)
        cancelledWaiter.cancel()
        let foregroundJoining = expectation(description: "第二个等待者加入")
        let foreground = Task { @MainActor in
            foregroundJoining.fulfill()
            return try await preloader.result(for: 2) {
                XCTFail("同一章节不得重复排版")
                throw ReaderV2Error.pageUnavailable
            }
        }
        await fulfillment(of: [foregroundJoining], timeout: 2)
        await gate.release()
        let result = try await foreground.value
        XCTAssertEqual(result.pageSize, CGSize(width: 240, height: 300))
        do {
            _ = try await cancelledWaiter.value
            XCTFail("取消的等待者不能交付页面")
        } catch is CancellationError {} catch { XCTFail("应返回取消错误：\(error)") }
        await fulfillment(of: [loaded], timeout: 2)
        XCTAssertEqual(operationCount, 1)
        XCTAssertEqual(deliveryCount, 1)
        XCTAssertFalse(preloader.isLoading(2))
    }

    @MainActor
    func testPreloaderJoinPropagatesFailureAndEviction() async throws {
        for evicted in [false, true] {
            let preloader = ReaderPaginationSession()
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            let started = expectation(description: "分页开始")
            let joining = expectation(description: "等待分页结果")
            var errors = 0
            preloader.load(3) {
                started.fulfill()
                await gate.wait()
                if !evicted { throw NSError(domain: "章节预加载测试", code: 1) }
                return ReaderDivisionResult(pages: [], positionMap: try ReaderTextFilter.identityFilteredText(for: ""))
            } onLoaded: { _ in XCTFail("失败或淘汰的结果不能回写") } onError: { _ in errors += 1 }
            await fulfillment(of: [started], timeout: 2)
            let waiter = Task { @MainActor in
                joining.fulfill()
                return try await preloader.result(for: 3) {
                    XCTFail("同一章节不得重复排版")
                    throw ReaderV2Error.pageUnavailable
                }
            }
            await fulfillment(of: [joining], timeout: 2)
            if evicted { preloader.cancel(3) }
            await gate.release()
            do {
                _ = try await waiter.value
                XCTFail("失败或淘汰必须结束等待并抛错")
            } catch {
                XCTAssertEqual(error is CancellationError, evicted)
                if !evicted {
                    XCTAssertEqual((error as NSError).domain, "章节预加载测试")
                    XCTAssertEqual((error as NSError).code, 1)
                }
            }
            XCTAssertEqual(errors, evicted ? 0 : 1)
            XCTAssertFalse(preloader.isLoading(3))
        }
    }

    @MainActor
    func testOpenReusesTargetWhileLayoutInvalidationDropsAllCachedAndInFlightPages() async throws {
        let session = ReaderPaginationSession()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let map = try ReaderTextFilter.identityFilteredText(for: "章节")
        let result = ReaderDivisionResult(pages: [], positionMap: map)
        var delivered = 0
        session.load(1) {
            await gate.wait()
            return result
        } onLoaded: { _ in delivered += 1 } onError: { _ in XCTFail("有效预读不应失败") }
        try await waitForReviewGate(gate)
        let first = session.beginOpen(record: ReaderRecord(chapterIndex: 1))
        XCTAssertTrue(session.isLoading(1))
        await gate.release()
        _ = try await session.result(for: 1) {
            XCTFail("跳往正在预读的章节不应重复排版")
            return result
        }
        XCTAssertEqual(delivered, 1)
        XCTAssertNotNil(session.cache[1])
        let deferred = session.load(2, operation: { result })
        session.invalidateLayout()
        _ = await deferred.result
        XCTAssertGreaterThan(session.generation, first)
        XCTAssertTrue(session.cache.isEmpty)
        XCTAssertNil(session.openingRecord)
        XCTAssertFalse(session.isLoading(2))
    }

    @MainActor
    func testPreloaderDeduplicatesAndCancelsEvictedChapter() async throws {
        let preloader = ReaderPaginationSession()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let returned = expectation(description: "被淘汰的任务返回")
        preloader.load(8) {
            await gate.wait()
            returned.fulfill()
            return ReaderDivisionResult(pages: [], positionMap: try ReaderTextFilter.identityFilteredText(for: ""))
        } onLoaded: { _ in XCTFail("淘汰的章节不能回写") } onError: { _ in XCTFail("淘汰不应报告错误") }
        preloader.load(8) {
            XCTFail("相同章节不能重复加载")
            return ReaderDivisionResult(pages: [], positionMap: try ReaderTextFilter.identityFilteredText(for: ""))
        } onLoaded: { _ in XCTFail("重复任务不能回写") } onError: { _ in XCTFail("重复任务不能启动") }
        for _ in 0..<200 {
            let entered = await gate.entered
            if entered { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        preloader.retainChapters([1, 2, 3])
        XCTAssertFalse(preloader.isLoading(8))
        await gate.release()
        await fulfillment(of: [returned], timeout: 2)
    }

    func testPaginationMapPreservesOriginalOffsetsThroughFilteringAndTitleFormatting() throws {
        let rawText = "广告广告\r\n\r\n  第一章  \r\n  中文🙂é 正文  \r\n\r\n  目标段落  \r\n"
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: "广告广告", replacement: nil, createdAt: Date())
        let filtered = try ReaderTextFilter([rule]).readingFilteredText(to: rawText)
        let map = try ReaderTextFilter.paginationText(from: filtered, chapterTitle: "第一章")
        XCTAssertEqual(map.displayText, "第一章\n中文🙂é 正文\n目标段落")
        XCTAssertEqual(map.originalByteOffsetsByUTF16Index.count, map.displayText.utf16.count + 1)
        XCTAssertEqual(map.originalByteOffsetsByUTF16Index, map.originalByteOffsetsByUTF16Index.sorted())
        for word in ["中文", "🙂", "é", "目标段落"] {
            let originalRange = try XCTUnwrap(rawText.range(of: word))
            let displayRange = try XCTUnwrap(map.displayText.range(of: word))
            let originalOffset = rawText[..<originalRange.lowerBound].utf8.count
            let displayOffset = displayRange.lowerBound.utf16Offset(in: map.displayText)
            XCTAssertEqual(map.originalByteOffset(atDisplayUTF16Index: displayOffset), originalOffset)
            XCTAssertEqual(map.displayUTF16Index(containingOriginalByteOffset: originalOffset), displayOffset)
        }
    }

    func testRepaginationRestoresLastPageByOriginalAnchorInsteadOfOneHundredPercent() throws {
        let fixture = makeBookFixture()
        let rawText = String(repeating: "正文中的中文和 English 混排。\n", count: 240)
        let oldResult = try PaibanManager().divideText(
            ReaderTextFilter().readingFilteredText(to: rawText), chapterTitle: "第一章", pageSize: CGSize(width: 280, height: 500)
        )
        let lastPage = try XCTUnwrap(oldResult.pages.last)
        let oldMap = oldResult.positionMap
        let anchor = oldMap.originalByteOffset(atDisplayUTF16Index: lastPage.displayRange.location)
        var chapter = fixture.chapters[0]
        chapter.endOffset = rawText.utf8.count
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: [chapter])
        let saved = try XCTUnwrap(bridge.readingProgress(from: ReaderPageModel(
            chapterCount: 1, chapterIndex: 0, pageCount: oldResult.pageCount,
            pageIndex: oldResult.pageCount - 1, chapterProgress: 1,
            originalByteOffset: anchor
        )))
        XCTAssertEqual(saved.chapterOffset, Int64(anchor))
        let record = bridge.record(from: saved)
        XCTAssertEqual(record.originalByteOffset, anchor)
        var largerLayout = ReaderLayout.notchedPhone
        largerLayout.fontSize = 28
        let newResult = try PaibanManager(layout: largerLayout).divideText(
            ReaderTextFilter().readingFilteredText(to: rawText), chapterTitle: "第一章", pageSize: CGSize(width: 200, height: 160)
        )
        let newMap = newResult.positionMap
        let location = newMap.displayUTF16Index(containingOriginalByteOffset: anchor)
        let restoredIndex = newResult.pageIndex(for: record)
        XCTAssertTrue(NSLocationInRange(location, newResult.pages[restoredIndex].displayRange))
        XCTAssertLessThan(saved.globalProgress, 1)
    }

    func testPaginationMapMatchesRenderedTextIncludingEmptyAndSyntheticTitles() throws {
        for (text, title) in [("", "第一章"), ("\n\t", ""), ("正文🙂", "伪章节"), ("第一 章\r\n正文", "第一章")] {
            let result = try PaibanManager().divideText(
                ReaderTextFilter().readingFilteredText(to: text), chapterTitle: title, pageSize: CGSize(width: 200, height: 300)
            )
            let map = result.positionMap
            XCTAssertEqual(map.displayText, result.pages.map { $0.attributedText.string }.joined())
            XCTAssertEqual(map.originalByteOffsetsByUTF16Index.count, map.displayText.utf16.count + 1)
        }
    }

    func testIdentityMappingPreservesWholeGraphemeAnchorsWithoutTemporaryStrings() throws {
        let text = "Ae\u{301}👩🏽‍💻🇨🇳\r\nZ"
        let map = try ReaderTextFilter.identityFilteredText(for: text)
        let expected = [0, 1, 1] + Array(repeating: 4, count: 7)
            + Array(repeating: 19, count: 4) + [27, 27, 29, 30]
        XCTAssertEqual(map.displayText, text)
        XCTAssertEqual(map.originalByteOffsetsByUTF16Index, expected)
        XCTAssertEqual(map.originalByteOffsetsByUTF16Index.count, text.utf16.count + 1)
        XCTAssertEqual(map.displayUTF16Index(containingOriginalByteOffset: 4), 3)
        for offset in 4..<19 {
            let index = map.displayUTF16Index(containingOriginalByteOffset: offset)
            XCTAssertEqual(map.originalByteOffset(atDisplayUTF16Index: index), 4)
        }
        XCTAssertEqual(map.originalByteOffset(atDisplayUTF16Index: text.utf16.count), text.utf8.count)
        XCTAssertEqual(try ReaderTextFilter.identityFilteredText(for: "").originalByteOffsetsByUTF16Index, [0])
    }

    func testPaginationRangesRemainContinuousAtTinyViewportAndUnicodeBoundaries() throws {
        let text = String(repeating: "组合e\u{301}👩🏽‍💻🇨🇳\n短句。\n", count: 8)
        for size in [CGSize(width: 1, height: 1), CGSize(width: 42, height: 26), CGSize(width: 240, height: 300)] {
            for returnsHeights in [false, true] {
                let result = try PaibanManager().divideText(ReaderTextFilter().readingFilteredText(to: text), chapterTitle: "标题",
                    pageSize: size, returnsHeights: returnsHeights)
                let map = result.positionMap
                let nsText = map.displayText as NSString
                var end = 0
                XCTAssertFalse(result.pages.isEmpty)
                for page in result.pages {
                    XCTAssertEqual(page.displayRange.location, end)
                    XCTAssertGreaterThan(page.displayRange.length, 0)
                    end = NSMaxRange(page.displayRange)
                    XCTAssertLessThanOrEqual(end, nsText.length)
                    XCTAssertEqual(page.attributedText.string, nsText.substring(with: page.displayRange))
                    XCTAssertNotNil(Range(page.displayRange, in: map.displayText), "分页不能截断组合字符")
                }
                XCTAssertEqual(end, nsText.length)
                XCTAssertEqual(result.pages.map { $0.attributedText.string }.joined(), map.displayText)
                XCTAssertEqual(result.pageIndex(for: ReaderRecord(chapterIndex: 0, originalByteOffset: text.utf8.count)), result.pages.count - 1)
            }
        }
    }

    func testPaginationStylesMappedTextWithoutRemovingRepeatedTitlesOrUnicodeBreaks() throws {
        for separator in ["\n", "\r\n", "\r", "\u{0085}", "\u{2028}", "\u{2029}", "\u{000B}", "\u{000C}"] {
            let raw = "第一章" + separator + "第一章" + separator + "  正文🙂e\u{301}  " + separator + "  目标段落  "
            for returnsHeights in [false, true] {
                let result = try PaibanManager().divideText(ReaderTextFilter().readingFilteredText(to: raw), chapterTitle: "第一章",
                    pageSize: CGSize(width: 160, height: 100), returnsHeights: returnsHeights)
                let map = result.positionMap
                XCTAssertEqual(map.displayText, "第一章\n第一章\n正文🙂e\u{301}\n目标段落")
                XCTAssertEqual(result.pages.map { $0.attributedText.string }.joined(), map.displayText)
                XCTAssertEqual(map.originalByteOffsetsByUTF16Index.count, map.displayText.utf16.count + 1)
                var nextLocation = 0
                for page in result.pages {
                    XCTAssertEqual(page.displayRange.location, nextLocation)
                    XCTAssertEqual(page.attributedText.length, page.displayRange.length)
                    nextLocation = NSMaxRange(page.displayRange)
                }
                XCTAssertEqual(nextLocation, map.displayText.utf16.count)
                let target = try XCTUnwrap(map.displayText.range(of: "目标段落"))
                let index = target.lowerBound.utf16Offset(in: map.displayText)
                let rawTarget = try XCTUnwrap(raw.range(of: "目标段落"))
                XCTAssertEqual(map.originalByteOffset(atDisplayUTF16Index: index), raw[..<rawTarget.lowerBound].utf8.count)
                let pageIndex = result.pageIndex(containingOriginalByteOffset: raw[..<rawTarget.lowerBound].utf8.count)
                XCTAssertTrue(NSLocationInRange(index, result.pages[pageIndex].displayRange))
            }
        }
    }

    func testOriginalByteAnchorAndChapterStartResolveToTheirPages() throws {
        let text = String(repeating: "a", count: 1000)
        let source = NSAttributedString(string: text)
        let result = ReaderDivisionResult(
            pages: (0..<10).map { index in
                let range = NSRange(location: index * 100, length: 100)
                return ReaderDivisionPage(
                    attributedText: source.attributedSubstring(from: range),
                    displayRange: range, usedHeight: 100
                )
            },
            positionMap: try ReaderTextFilter.identityFilteredText(for: text)
        )
        let record = ReaderRecord(chapterIndex: 0, originalByteOffset: 500)
        XCTAssertEqual(result.pageIndex(for: record), 5)
        XCTAssertEqual(result.pageIndex(for: ReaderRecord(chapterIndex: 0, originalByteOffset: 999)), 9)
        XCTAssertEqual(result.pageIndex(for: ReaderRecord(chapterIndex: 0)), 0)
    }

    func testChapterCacheWindowStaysBoundedDuringLongReading() {
        var cached: Set<Int> = []
        for index in 0..<1000 {
            cached.insert(index)
            cached.formIntersection(ReaderPageCalculator.cachedChapterIndexes(around: index, chapterCount: 1000))
            XCTAssertLessThanOrEqual(cached.count, 5)
            XCTAssertTrue(cached.contains(index))
        }
        let retained = ReaderPageCalculator.cachedChapterIndexes(
            around: 50, chapterCount: 100, visibleIndexes: [49, 50, 51, 52, 53, -1, 100]
        )
        XCTAssertEqual(retained, Set(47...55))
        XCTAssertTrue(ReaderPageCalculator.cachedChapterIndexes(around: 0, chapterCount: 0).isEmpty)
    }

    @MainActor
    func testBackgroundNotificationFlushesManualReadingProgress() async throws {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        try ("第一章 开始\n" + String(repeating: "用足够长的正文验证手动滚动后退后台保存精确位置。\n", count: 160))
            .write(to: source, atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let book = try await service.importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await repository.fetchChapters(bookID: book.id)
        try await repository.saveReaderSettings(ReaderSettings(pageMode: .scroll))
        let controller = ReaderV2ViewController(
            book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { controller.viewIfLoaded?.window != nil }
        controller.view.layoutIfNeeded()
        // 首次进度写入完成后移动真实视口，验证后台保存最新的行锚点。
        let openDeadline = Date().addingTimeInterval(10)
        while try await repository.fetchReadingHistory(limit: 1).isEmpty, Date() < openDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let progressAfterOpening = try await repository.fetchReadingProgress(bookID: book.id)
        let openedProgress = try XCTUnwrap(progressAfterOpening)
        let historyAfterOpening = try await repository.fetchReadingHistory(limit: 1)
        XCTAssertFalse(historyAfterOpening.isEmpty)
        let scroll = try XCTUnwrap(controller.children.compactMap { $0 as? ReaderScrollContainer }.first)
        scroll.tableView.setContentOffset(CGPoint(x: 0, y: 180), animated: false)
        scroll.tableView.layoutIfNeeded()
        let visible = try XCTUnwrap(scroll.topVisiblePageModel())
        let expected = try XCTUnwrap(ReaderProgressBridge(book: book, chapters: chapters).readingProgress(from: visible))
        XCTAssertNotEqual(expected.chapterOffset, openedProgress.chapterOffset)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        var restoredOffset: Int64?
        for _ in 0..<200 {
            restoredOffset = try await repository.fetchReadingProgress(bookID: book.id)?.chapterOffset
            if restoredOffset == expected.chapterOffset { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(restoredOffset, expected.chapterOffset)
    }

    func testFilteredTrailingBookmarkResolvesToLastVisibleCharacter() throws {
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: "广告", replacement: nil, createdAt: Date())
        let source = try ReaderTextFilter([rule]).apply(to: "正文广告")
        let result = try PaibanManager().divideText(source, chapterTitle: "", pageSize: CGSize(width: 240, height: 300))
        let offset = "正文广".utf8.count
        let page = result.pageIndex(containingOriginalByteOffset: offset)
        XCTAssertTrue(result.containsBookmark(offset: offset, onPage: page))
        XCTAssertEqual(result.bookmarkPreview(pageIndex: page, originalByteOffset: offset), "文")
    }

    func testProgressBridgeMapsStoredProgressToReaderRecord() {
        let fixture = makeBookFixture()
        let bookID = fixture.book.id
        let secondChapterID = fixture.chapters[1].id
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let record = bridge.record(
            from: ReadingProgress(
                bookID: bookID,
                chapterID: secondChapterID,
                chapterOffset: 50,
                globalProgress: 0.5
            )
        )

        XCTAssertEqual(record.chapterIndex, 1)
        XCTAssertEqual(record.originalByteOffset, 50)
    }

    func testProgressBridgeFallsBackToGlobalProgressWhenChapterIDIsMissing() {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let record = bridge.record(
            from: ReadingProgress(
                bookID: fixture.book.id,
                chapterID: nil,
                chapterOffset: 0,
                globalProgress: 0.5
            )
        )

        XCTAssertEqual(record.chapterIndex, 1)
        XCTAssertEqual(record.originalByteOffset, 50)
    }

    func testProgressBridgeIgnoresProgressFromAnotherBook() {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let record = bridge.record(
            from: ReadingProgress(
                bookID: UUID(),
                chapterID: fixture.chapters[1].id,
                chapterOffset: 50,
                globalProgress: 0.5
            )
        )

        XCTAssertEqual(record.chapterIndex, 0)
        XCTAssertNil(record.originalByteOffset)
    }

    func testProgressBridgeMapsReaderPageModelBackToStoredProgress() {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let progress = bridge.readingProgress(
            from: ReaderPageModel(
                chapterCount: fixture.chapters.count,
                chapterIndex: 1,
                pageCount: 10,
                pageIndex: 3,
                chapterProgress: 0.33,
                originalByteOffset: 66
            )
        )

        XCTAssertEqual(progress?.bookID, fixture.book.id)
        XCTAssertEqual(progress?.chapterID, fixture.chapters[1].id)
        XCTAssertEqual(progress?.chapterOffset, 66)
        XCTAssertEqual(progress?.globalProgress ?? 0, Double(166) / Double(300), accuracy: 0.0001)
    }

    func testPaibanManagerBuildsTitleAndBodyAttributes() throws {
        var layout = ReaderLayout.phone
        layout.fontSize = 22
        layout.fontWeight = 0
        layout.titleFontWeight = 3
        layout.wordSpacing = 1.5
        layout.titleWordSpacing = 2.5
        let manager = PaibanManager(layout: layout, theme: .standard)
        let attributed = try styledText(manager, text: "正文第一行\n正文第二行",
            chapterTitle: "标题"
        )
        let titleAttributes = attributed.attributes(at: 0, effectiveRange: nil)
        let bodyIndex = ("标题\n" as NSString).length
        let bodyAttributes = attributed.attributes(at: bodyIndex, effectiveRange: nil)

        XCTAssertEqual((titleAttributes[.font] as? UIFont)?.pointSize ?? 0, 23, accuracy: 0.0001)
        XCTAssertEqual((bodyAttributes[.font] as? UIFont)?.pointSize ?? 0, 22, accuracy: 0.0001)
        XCTAssertNil(titleAttributes[.strokeWidth])
        XCTAssertNil(bodyAttributes[.strokeWidth])
        XCTAssertTrue((titleAttributes[.foregroundColor] as? UIColor)?.isEqual(ReaderTheme.standard.contentColor) == true)
        XCTAssertTrue((bodyAttributes[.foregroundColor] as? UIColor)?.isEqual(ReaderTheme.standard.contentColor) == true)
        XCTAssertEqual((titleAttributes[.kern] as? NSNumber)?.doubleValue ?? 0, 2.5, accuracy: 0.0001)
        XCTAssertEqual((bodyAttributes[.kern] as? NSNumber)?.doubleValue ?? 0, 1.5, accuracy: 0.0001)

        let bodyParagraph = bodyAttributes[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(bodyParagraph?.firstLineHeadIndent ?? 0, 44, accuracy: 0.0001)
    }

    func testPaibanManagerRemovesDuplicateBodyTitleAndLeadingWhitespace() throws {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let attributed = try styledText(manager, text: "  Chapter 1  \n\u{3000}\tFirst paragraph\n  Second paragraph",
            chapterTitle: "Chapter 1"
        )

        XCTAssertEqual(
            attributed.string,
            "Chapter 1\nFirst paragraph\nSecond paragraph"
        )
        XCTAssertFalse(attributed.string.contains("Chapter 1\nChapter 1"))
        XCTAssertEqual(
            try styledText(manager, text: " Chapter 1 ", chapterTitle: "Chapter 1").string,
            "Chapter 1"
        )
    }

    func testPaibanManagerRemovesContinuationPageFirstLineIndent() throws {
        var layout = ReaderLayout.phone
        layout.fontSize = 20
        layout.headIndent = 2
        layout.lineSpacing = 0
        layout.paragraphSpacing = 0
        let manager = PaibanManager(layout: layout, theme: .standard)
        let text = Array(repeating: "word", count: 160).joined(separator: " ")
        let result = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: text),
            chapterTitle: "",
            pageSize: CGSize(width: 180, height: 42)
        )

        let sourceText = result.pages.map { $0.attributedText.string }.joined()
        guard let continuationPage = result.pages.first(where: { page in
            guard page.displayRange.location > 0 else {
                return false
            }
            let previous = (sourceText as NSString).substring(
                with: NSRange(location: page.displayRange.location - 1, length: 1)
            )
            return previous != "\n"
        }) else {
            XCTFail("Expected at least one continuation page")
            return
        }

        let continuationParagraph = continuationPage.attributedText.attribute(
            .paragraphStyle,
            at: 0,
            effectiveRange: nil
        ) as? NSParagraphStyle
        XCTAssertEqual(continuationParagraph?.firstLineHeadIndent ?? -1, 0, accuracy: 0.0001)

        let originalParagraph = try styledText(manager, text: text, chapterTitle: "").attribute(
            .paragraphStyle,
            at: continuationPage.displayRange.location,
            effectiveRange: nil
        ) as? NSParagraphStyle
        XCTAssertEqual(originalParagraph?.firstLineHeadIndent ?? 0, 40, accuracy: 0.0001)
    }

    func testPaibanManagerNormalizesScrollPageTailSpacingForContinuation() throws {
        var layout = ReaderLayout.phone
        layout.fontSize = 20
        layout.headIndent = 2
        layout.lineSpacing = 6
        layout.paragraphSpacing = 30
        let manager = PaibanManager(layout: layout, theme: .standard)
        let text = Array(repeating: "word", count: 180).joined(separator: " ")
        let result = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: text),
            chapterTitle: "",
            pageSize: CGSize(width: 180, height: 48),
            returnsHeights: true
        )

        guard let firstPage = result.pages.first,
              result.pages.count > 1 else {
            XCTFail("Expected a continued paragraph split across pages")
            return
        }

        let tailParagraph = firstPage.attributedText.attribute(
            .paragraphStyle,
            at: firstPage.attributedText.length - 1,
            effectiveRange: nil
        ) as? NSParagraphStyle
        XCTAssertEqual(tailParagraph?.paragraphSpacing ?? -1, 0, accuracy: 0.0001)
        let textHeight = readerV2MeasuredTextHeight(
            firstPage.attributedText,
            fittingWidth: 180,
            fallback: 48
        )
        XCTAssertEqual(
            firstPage.usedHeight,
            ceil(textHeight) + layout.lineSpacing,
            accuracy: 0.0001
        )
        XCTAssertLessThan(
            firstPage.usedHeight - ceil(textHeight),
            layout.paragraphSpacing
        )

        let continuationParagraph = result.pages[1].attributedText.attribute(
            .paragraphStyle,
            at: 0,
            effectiveRange: nil
        ) as? NSParagraphStyle
        XCTAssertEqual(continuationParagraph?.firstLineHeadIndent ?? -1, 0, accuracy: 0.0001)
    }

    func testPaibanManagerUsesParagraphSpacingForScrollParagraphBoundary() throws {
        var layout = ReaderLayout.phone
        layout.fontSize = 20
        layout.headIndent = 2
        layout.lineSpacing = 4
        layout.paragraphSpacing = 32
        let manager = PaibanManager(layout: layout, theme: .standard)
        let text = [
            "第一段短句。",
            "第二段短句。",
            "第三段短句。",
            "第四段短句。"
        ].joined(separator: "\n")
        let result = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: text),
            chapterTitle: "",
            pageSize: CGSize(width: 260, height: 32),
            returnsHeights: true
        )
        let source = result.pages.map { $0.attributedText.string }.joined()
        let nsSource = source as NSString

        guard let boundaryPage = result.pages.first(where: { page in
            let end = page.displayRange.location + page.displayRange.length
            guard end > page.displayRange.location,
                  end < nsSource.length else {
                return false
            }
            let previous = nsSource.substring(with: NSRange(location: end - 1, length: 1))
            let current = nsSource.substring(with: NSRange(location: end, length: 1))
            return previous.rangeOfCharacter(from: .newlines) != nil
                || current.rangeOfCharacter(from: .newlines) != nil
        }) else {
            XCTFail("Expected a scroll page ending at a paragraph boundary")
            return
        }

        let tailParagraph = boundaryPage.attributedText.attribute(
            .paragraphStyle,
            at: boundaryPage.attributedText.length - 1,
            effectiveRange: nil
        ) as? NSParagraphStyle
        XCTAssertEqual(
            tailParagraph?.paragraphSpacing ?? -1,
            0,
            accuracy: 0.0001
        )
        let textHeight = readerV2MeasuredTextHeight(
            boundaryPage.attributedText,
            fittingWidth: 260,
            fallback: 32
        )
        XCTAssertEqual(
            boundaryPage.usedHeight,
            ceil(textHeight) + layout.lineSpacing + layout.paragraphSpacing,
            accuracy: 0.0001
        )
    }

    func testScrollParagraphBoundariesUseActualBodyAndTitleSpacingWithoutClippingText() throws {
        for (lineSpacing, paragraphSpacing) in [(CGFloat(12), CGFloat(0)), (16, 4), (14, 14)] {
            var layout = ReaderLayout.phone
            layout.fontSize = 20
            layout.lineSpacing = lineSpacing
            layout.paragraphSpacing = paragraphSpacing
            layout.titleLineSpacing = 3
            layout.titleParagraphSpacing = 27
            let result = try PaibanManager(layout: layout).divideText(
                ReaderTextFilter().readingFilteredText(to: Array(repeating: "短句正文。", count: 8).joined(separator: "\n")),
                chapterTitle: "标题",
                pageSize: CGSize(width: 260, height: 40), returnsHeights: true)
            let source = try styledText(PaibanManager(layout: layout), text: Array(repeating: "短句正文。", count: 8).joined(separator: "\n"), chapterTitle: "标题")
            let nsText = source.string as NSString
            var checkedBody = false
            var checkedTitle = false
            for page in result.pages {
                // 用交付给绘制器的真实切片和高度建帧，验证去掉建议尺寸测量后仍完整容纳正文。
                let framesetter = CTFramesetterCreateWithAttributedString(page.attributedText)
                let path = CGPath(rect: CGRect(x: 0, y: 0, width: 260, height: page.usedHeight), transform: nil)
                let frame = CTFramesetterCreateFrame(framesetter,
                    CFRange(location: 0, length: page.attributedText.length), path, nil)
                XCTAssertEqual(CTFrameGetVisibleStringRange(frame).length, page.attributedText.length)
                let end = NSMaxRange(page.displayRange)
                guard end < source.length else { continue }
                let boundary = nsText.substring(with: NSRange(location: end - 1, length: 1)) == "\n"
                    || nsText.substring(with: NSRange(location: end, length: 1)) == "\n"
                guard boundary else { continue }
                let style = try XCTUnwrap(source.attribute(.paragraphStyle, at: end - 1, effectiveRange: nil) as? NSParagraphStyle)
                let textHeight = readerV2MeasuredTextHeight(page.attributedText, fittingWidth: 260, fallback: 40)
                XCTAssertEqual(page.usedHeight - ceil(textHeight), style.lineSpacing + style.paragraphSpacing, accuracy: 0.0001)
                if end <= "标题\n".utf16.count { checkedTitle = true } else { checkedBody = true }
            }
            XCTAssertTrue(checkedBody, "应覆盖正文段落跨切片")
            XCTAssertTrue(checkedTitle, "标题跨切片应使用标题的行距和段距")
        }
    }

    func testPaibanManagerPaginatesSingleChapterIntoContinuousRanges() throws {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let text = readerV2LongText(repeating: 90)
        let result = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: text),
            chapterTitle: "第一章",
            pageSize: CGSize(width: 240, height: 320)
        )

        XCTAssertGreaterThan(result.pageCount, 1)
        XCTAssertEqual(result.pages.first?.displayRange.location, 0)
        for index in 1..<result.pages.count {
            let previous = result.pages[index - 1].displayRange
            let current = result.pages[index].displayRange
            XCTAssertEqual(current.location, previous.location + previous.length)
        }
        XCTAssertEqual(
            result.pages.map(\.attributedText.string).joined(),
            try styledText(manager, text: text, chapterTitle: "第一章").string
        )
    }

    func testPaibanManagerReturnsPlaceholderPageForEmptyChapter() throws {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let result = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: ""),
            chapterTitle: "Empty",
            pageSize: CGSize(width: 260, height: 360)
        )

        XCTAssertGreaterThan(result.pageCount, 0)
        XCTAssertGreaterThan(result.pages[0].attributedText.length, 0)
        XCTAssertGreaterThan(result.pages[0].displayRange.length, 0)
    }

    func testPaibanManagerReflowsWhenFontMarginsOrLineSpacingChange() throws {
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let text = readerV2LongText(repeating: 160)
        let baseLayout = ReaderLayout.phone
        let baseResult = try PaibanManager(layout: baseLayout, theme: .standard).divideText(
            ReaderTextFilter().readingFilteredText(to: text),
            chapterTitle: "重排测试",
            pageSize: baseLayout.contentRect(in: bounds).size
        )

        var largeLayout = baseLayout
        largeLayout.fontSize = 28
        largeLayout.lineSpacing = 18
        let largeResult = try PaibanManager(layout: largeLayout, theme: .standard).divideText(
            ReaderTextFilter().readingFilteredText(to: text),
            chapterTitle: "重排测试",
            pageSize: largeLayout.contentRect(in: bounds).size
        )

        var narrowLayout = baseLayout
        narrowLayout.leftMargin = 64
        narrowLayout.rightMargin = 64
        let narrowSize = narrowLayout.contentRect(in: bounds).size
        let narrowResult = try PaibanManager(layout: narrowLayout, theme: .standard).divideText(
            ReaderTextFilter().readingFilteredText(to: text),
            chapterTitle: "重排测试",
            pageSize: narrowSize
        )

        XCTAssertGreaterThan(largeResult.pageCount, baseResult.pageCount)
        XCTAssertLessThan(narrowSize.width, baseLayout.contentRect(in: bounds).width)
        XCTAssertGreaterThanOrEqual(narrowResult.pageCount, baseResult.pageCount)
    }

    func testPaibanManagerReturnsMeasuredHeightsForVerticalMode() throws {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let fixed = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: "短正文。"),
            chapterTitle: "高度",
            pageSize: CGSize(width: 260, height: 360),
            returnsHeights: false
        )
        let measured = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: "短正文。"),
            chapterTitle: "高度",
            pageSize: CGSize(width: 260, height: 360),
            returnsHeights: true
        )

        XCTAssertEqual(fixed.pages.first?.usedHeight ?? 0, 360, accuracy: 0.0001)
        XCTAssertTrue(measured.pages.allSatisfy { $0.usedHeight > 0 })
        XCTAssertGreaterThan(measured.pages.first?.usedHeight ?? 0, 90)
        XCTAssertLessThan(measured.pages.first?.usedHeight ?? 360, 360)
    }

    @MainActor
    func testPaibanManagerMeasuredVerticalHeightsFitRenderedText() throws {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let result = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: readerV2LongText(repeating: 30)),
            chapterTitle: "高度验证",
            pageSize: CGSize(width: 180, height: 260),
            returnsHeights: true
        )

        XCTAssertFalse(result.pages.isEmpty)
        for page in result.pages.prefix(6) {
            let view = TextReadView(
                frame: CGRect(x: 0, y: 0, width: 180, height: page.usedHeight)
            )
            view.usesBoundsAsContentRect = true
            view.setAttributedText(page.attributedText)
            view.layoutIfNeeded()

            view.ensureFrameForCurrentLayout()
            guard let frame = view.frameRef else {
                XCTFail("Expected text frame for measured scroll page")
                continue
            }
            let visible = CTFrameGetVisibleStringRange(frame)
            XCTAssertEqual(visible.location, 0)
            XCTAssertGreaterThanOrEqual(
                visible.location + visible.length,
                page.attributedText.length
            )
        }
    }

    @MainActor
    func testExtremeLandscapeMarginsLeaveVisibleLinesWithoutChangingPreferences() throws {
        let size = CGSize(width: 667, height: 320)
        var layout = ReaderLayout.notchedPhone
        layout.topMargin = 160
        layout.bottomMargin = 140
        layout.fontSize = 28
        layout.titleFontSizeOffset = 8
        layout.titleLineSpacing = 28
        layout.lineSpacing = 28
        let resolved = ReaderPageWidgetLayout.resolved(layout: layout, size: size,
            safeArea: UIEdgeInsets(top: 0, left: 44, bottom: 21, right: 44), visibility: .default)
        let bounds = CGRect(origin: .zero, size: size)
        let content = resolved.contentRect(in: bounds)
        XCTAssertGreaterThanOrEqual(content.minY, 21)
        XCTAssertGreaterThanOrEqual(content.minX, 44)
        XCTAssertEqual(layout.topMargin, 160)
        XCTAssertEqual(layout.bottomMargin, 140)
        let text = String(repeating: "横屏排版测试👩🏽‍💻。", count: 25)
        let result = try PaibanManager(layout: resolved).divideText(
            ReaderTextFilter().readingFilteredText(to: text), chapterTitle: "横屏", pageSize: content.size)
        XCTAssertLessThan(result.pageCount, text.count / 2)
        let view = TextReadView(frame: bounds)
        view.layout = resolved
        for page in result.pages {
            view.setAttributedText(page.attributedText)
            view.ensureFrameForCurrentLayout()
            let frame = try XCTUnwrap(view.frameRef)
            XCTAssertGreaterThan(CTFrameGetVisibleStringRange(frame).length, 0)
            XCTAssertGreaterThan(CFArrayGetCount(CTFrameGetLines(frame)), 0)
            XCTAssertNotNil(Range(page.displayRange, in: result.positionMap.displayText))
        }
    }

    func testPaginationStopsWhenCoreTextCannotShowAnyLineInALongChapter() throws {
        let text = try ReaderTextFilter().readingFilteredText(to: String(repeating: "文", count: 2_000))
        for returnsHeights in [false, true] {
            XCTAssertThrowsError(try PaibanManager().divideText(text, chapterTitle: "",
                pageSize: CGSize(width: 1, height: 1), returnsHeights: returnsHeights)) { error in
                guard case ReaderV2Error.layoutUnavailable = error else {
                    return XCTFail("应报告排版区域不可用，实际为 \(error)")
                }
            }
        }
    }

    func testPaibanManagerTinyPageStillConsumesText() throws {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let text = "一二三四五六"
        let result = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: text),
            chapterTitle: "",
            pageSize: CGSize(width: 0, height: 0)
        )

        XCTAssertGreaterThan(result.pageCount, 0)
        XCTAssertTrue(result.pages.allSatisfy { $0.displayRange.length > 0 })
        XCTAssertEqual(
            result.pages.map(\.attributedText.string).joined(),
            try styledText(manager, text: text, chapterTitle: "").string
        )
    }

    @MainActor
    func testTextReadViewRefreshesContentColor() {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.contentColor = .red
        view.setAttributedText(NSAttributedString(string: "正文颜色"))

        let red = view.attributedText.attribute(
            .foregroundColor,
            at: 0,
            effectiveRange: nil
        ) as? UIColor
        XCTAssertTrue(red?.isEqual(UIColor.red) ?? false)

        view.contentColor = .blue
        let blue = view.attributedText.attribute(
            .foregroundColor,
            at: 0,
            effectiveRange: nil
        ) as? UIColor
        XCTAssertTrue(blue?.isEqual(UIColor.blue) ?? false)
    }

    @MainActor
    func testTextReadViewReusesFrameUntilGeometryOrTextChanges() throws {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.usesBoundsAsContentRect = true
        view.setAttributedText(NSAttributedString(string: readerV2LongText(repeating: 20)))
        view.layoutIfNeeded()
        XCTAssertNil(view.frameRef, "配置与布局只置脏，首次查询或绘制才创建排版")
        view.ensureFrameForCurrentLayout()
        let originalFrame = try XCTUnwrap(view.frameRef)
        for _ in 0..<60 {
            view.setNeedsLayout()
            view.layoutIfNeeded()
            view.ensureFrameForCurrentLayout()
            XCTAssertTrue(view.frameRef === originalFrame)
        }
        view.bounds.size.width = 240
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertNil(view.frameRef)
        view.ensureFrameForCurrentLayout()
        let resizedFrame = try XCTUnwrap(view.frameRef)
        XCTAssertFalse(resizedFrame === originalFrame)
        view.setAttributedText(NSAttributedString(string: "新的正文"))
        XCTAssertFalse(view.frameRef === resizedFrame)
    }

    @MainActor
    func testTextReadViewBuildsDecorationRectsAndReflowsOnBoundsChange() throws {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let attributed = try styledText(manager, text: readerV2LongText(repeating: 20),
            chapterTitle: "绘制测试"
        )
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 340, height: 520))
        view.layout = .phone
        view.setAttributedText(attributed)
        view.layoutIfNeeded()

        let range = NSRange(location: 0, length: min(220, view.attributedText.length))
        let wideRects = view.textRects(for: range)

        XCTAssertNotNil(view.frameRef)
        XCTAssertFalse(wideRects.isEmpty)
        XCTAssertTrue(wideRects.allSatisfy { view.bounds.insetBy(dx: -1, dy: -1).intersects($0) })

        view.frame = CGRect(x: 0, y: 0, width: 220, height: 520)
        view.layoutIfNeeded()
        let narrowRects = view.textRects(for: range)

        XCTAssertNotNil(view.frameRef)
        XCTAssertFalse(narrowRects.isEmpty)
        XCTAssertTrue(narrowRects.allSatisfy { view.bounds.insetBy(dx: -1, dy: -1).intersects($0) })
        XCTAssertGreaterThanOrEqual(narrowRects.count, wideRects.count)
    }

    @MainActor
    func testTextReadViewSelectsPageSliceUsingLocalIndexes() throws {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let result = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: readerV2LongText(repeating: 80)),
            chapterTitle: "Display Range",
            pageSize: CGSize(width: 220, height: 260)
        )
        guard result.pages.count > 1 else {
            XCTFail("Expected multiple pages")
            return
        }
        let page = result.pages[1]
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 220, height: 260))
        view.usesBoundsAsContentRect = true
        view.setAttributedText(page.attributedText)
        view.layoutIfNeeded()

        let rects = view.textRects(for: NSRange(location: 0, length: 1))

        XCTAssertNotNil(view.frameRef)
        XCTAssertGreaterThan(page.displayRange.location, 0)
        XCTAssertEqual(view.selectableTextRange, NSRange(location: 0, length: page.attributedText.length))
        XCTAssertFalse(rects.isEmpty)
    }

    @MainActor
    func testVerticalLineAnchorFindsIndentedShortDialogueAndAlwaysUsesLineStart() throws {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = 44
        let text = "“好。”\n" + String(repeating: "这是一整行用于验证不会锚定行中的正文。", count: 5)
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 350, height: 400))
        view.usesBoundsAsContentRect = true
        view.setAttributedText(NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 22), .paragraphStyle: style]))
        let short = try XCTUnwrap(view.textRects(for: NSRange(location: 0, length: 1)).first)
        XCTAssertEqual(view.textLineStart(atOrBelow: short.midY), 0)
        let secondStart = ("“好。”\n" as NSString).length
        let second = try XCTUnwrap(view.textRects(for: NSRange(location: secondStart, length: 1)).first)
        XCTAssertEqual(view.textLineStart(atOrBelow: second.midY), secondStart)
        let bottom = try XCTUnwrap(view.lastTextLineBottom)
        let lastStart = try XCTUnwrap(view.textLineStart(atOrBelow: bottom + 40))
        XCTAssertEqual(view.textLineRange(containingUTF16Index: lastStart)?.location, lastStart)
    }

    @MainActor
    func testTextHitRectsUseFrameRelativeOriginsWithNegativeIndentAndNonzeroMargins() throws {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 420))
        view.layout.leftMargin = 42
        view.layout.bottomMargin = 63
        view.layout.topMargin = 77
        view.layout.rightMargin = 48
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = -16
        style.headIndent = -16
        let text = NSAttributedString(string: "斜体与负缩进的命中定位正文。", attributes: [
            .font: UIFont.italicSystemFont(ofSize: 20), .paragraphStyle: style
        ])
        view.setAttributedText(text)
        view.ensureFrameForCurrentLayout()
        let frame = try XCTUnwrap(view.frameRef)
        let lines = CTFrameGetLines(frame)
        XCTAssertGreaterThan(CFArrayGetCount(lines), 0)
        let line = unsafeBitCast(CFArrayGetValueAtIndex(lines, 0), to: CTLine.self)
        var origin = CGPoint.zero
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 1), &origin)
        let bounds = CTFrameGetPath(frame).boundingBox
        let range = CTLineGetStringRange(line)
        let rect = try XCTUnwrap(view.textRects(for: NSRange(location: range.location, length: 1)).first)
        var ascent: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, nil, nil)
        XCTAssertEqual(rect.minX, bounds.minX + origin.x + CTLineGetOffsetForStringIndex(line, range.location, nil), accuracy: 1)
        XCTAssertEqual(rect.minY, view.bounds.height - bounds.minY - origin.y - ascent - 1, accuracy: 2)
        XCTAssertEqual(view.textLineStart(atOrBelow: rect.midY), range.location)
    }

    @MainActor
    func testDeferredTextFramePreservesUniformColorAndSupportsQueriesBeforeDrawing() throws {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        view.usesBoundsAsContentRect = true
        view.contentColor = .red
        let uniform = NSAttributedString(string: "第一行正文\n第二行正文", attributes: [.font: UIFont.systemFont(ofSize: 18), .foregroundColor: UIColor.red])
        view.setAttributedText(uniform)
        XCTAssertTrue(view.attributedText === uniform, "整段颜色一致的不可变文本应复用")
        XCTAssertNil(view.frameRef)
        let rect = try XCTUnwrap(view.textRects(for: NSRange(location: 0, length: 1)).first)
        XCTAssertNotNil(view.characterIndex(at: CGPoint(x: rect.midX, y: rect.midY)))
        let frame = try XCTUnwrap(view.frameRef)
        let unchangedLayout = view.layout
        view.layout = unchangedLayout
        view.layoutIfNeeded()
        XCTAssertTrue(view.frameRef === frame, "等值布局设置不应废弃排版")
        let mixed = NSMutableAttributedString(attributedString: uniform)
        mixed.addAttribute(.foregroundColor, value: UIColor.blue, range: NSRange(location: 1, length: 2))
        view.setAttributedText(mixed)
        XCTAssertNil(view.frameRef)
        XCTAssertEqual(view.attributedText.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? UIColor, .red)
        mixed.mutableString.setString("外部修改")
        XCTAssertNotEqual(view.attributedText.string, mixed.string, "可变输入必须与外部写入隔离")
    }

    @MainActor
    func testTextReadViewClampsSelectionAndClearsItOnReuse() {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.setAttributedText(NSAttributedString(string: "abcdef"))

        XCTAssertEqual(view.selectedString(in: NSRange(location: 2, length: 99)), "cdef")
        XCTAssertTrue(view.textRects(for: NSRange(location: 20, length: 1)).isEmpty)
        view.setAttributedText(NSAttributedString(string: ""))
        XCTAssertNil(view.selectableTextRange)
        XCTAssertNil(view.frameRef)
    }

    @MainActor
    func testSelectionHandleCrossingStopsAtFixedEndAndCanMoveBack() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let textView = TextReadView(frame: root.view.bounds)
        textView.usesBoundsAsContentRect = true
        textView.setAttributedText(NSAttributedString(string: "ABCDEFGH", attributes: [
            .font: UIFont.monospacedSystemFont(ofSize: 24, weight: .regular)
        ]))
        root.view.addSubview(textView)
        let controller = ReaderTextSelectionController(
            hostView: root.view, menuResponder: root,
            targetProvider: { _ in textView }, isSelectionEnabled: { true }, menuItems: []
        )
        defer { controller.clearSelection(); window.isHidden = true }
        func point(at index: Int) throws -> CGPoint {
            let rect = try XCTUnwrap(textView.textRects(for: NSRange(location: index, length: 1)).first)
            textView.ensureFrameForCurrentLayout()
            let frame = try XCTUnwrap(textView.frameRef)
            let lines = CTFrameGetLines(frame)
            let line = unsafeBitCast(CFArrayGetValueAtIndex(lines, 0), to: CTLine.self)
            // 使用实际字边界，避免选区矩形取整后把测试落点移到前一个字符。
            return CGPoint(x: CTLineGetOffsetForStringIndex(line, index, nil) + 0.01, y: rect.midY)
        }
        // 注入长按起手，再通过真实覆盖层回调走控制器的拖动生命周期。
        let press = ReaderSelectionLongPressTestGesture()
        press.testPoint = try point(at: 0)
        let selector = NSSelectorFromString("longPressRecognized:")
        XCTAssertTrue(controller.responds(to: selector))
        _ = controller.perform(selector, with: press)
        let overlay = try XCTUnwrap(textView.subviews.compactMap { $0 as? ReaderTextSelectionOverlayView }.first)
        XCTAssertEqual(controller.selectedTextForCopy(), "ABCDEFGH")
        overlay.onHandlePan?(.end, try point(at: 7), .began)
        overlay.onHandlePan?(.end, try point(at: 4), .changed)
        overlay.onHandlePan?(.end, try point(at: 4), .ended)
        XCTAssertEqual(controller.selectedTextForCopy(), "ABCD")
        overlay.onHandlePan?(.start, try point(at: 0), .began)
        for index in [4, 6, 7] {
            overlay.onHandlePan?(.start, try point(at: index), .changed)
            XCTAssertEqual(controller.selectedTextForCopy(), "D", "左端越界不能推着固定右端移动")
        }
        overlay.onHandlePan?(.start, try point(at: 1), .changed)
        XCTAssertEqual(controller.selectedTextForCopy(), "BCD")
        overlay.onHandlePan?(.start, try point(at: 1), .cancelled)
        // 新一次拖动必须固定当前的左端 1，不能沿用上次固定的右端 4。
        overlay.onHandlePan?(.end, try point(at: 4), .began)
        for index in [1, 0, 0] {
            overlay.onHandlePan?(.end, try point(at: index), .changed)
            XCTAssertEqual(controller.selectedTextForCopy(), "B")
        }
        overlay.onHandlePan?(.end, try point(at: 5), .changed)
        XCTAssertEqual(controller.selectedTextForCopy(), "BCDE")
        overlay.onHandlePan?(.end, try point(at: 5), .ended)
    }

    @MainActor
    func testSelectionHandleMinimumRangePreservesEmojiAndCombiningCharactersOnDisplayedPage() throws {
        for character in ["🙂", "e\u{301}", "👨‍👩‍👧‍👦"] {
            let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            let range = NSRange(location: 0, length: character.utf16.count)
            view.setAttributedText(NSAttributedString(string: character))
            for index in [NSMaxRange(range), NSMaxRange(range) + 1, 100] {
                let actual = try XCTUnwrap(view.selectionRange(dragging: .start, to: index, fixedBoundary: NSMaxRange(range)))
                XCTAssertEqual(actual, range)
                XCTAssertEqual(view.selectedString(in: actual), character)
            }
            for index in [-100, 0, range.location] {
                let actual = try XCTUnwrap(view.selectionRange(dragging: .end, to: index, fixedBoundary: range.location))
                XCTAssertEqual(actual, range)
                XCTAssertEqual(view.selectedString(in: actual), character)
            }
        }
    }

    @MainActor
    func testSelectionDragClampsMarginsAndLineGapsWithoutChangingLongPressHitTesting() throws {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 500))
        view.layout.leftMargin = 40
        view.layout.rightMargin = 40
        view.layout.bottomMargin = 40
        view.layout.topMargin = 40
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 40
        let text = "第一行\n末行🙂"
        view.setAttributedText(NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: 24), .paragraphStyle: paragraph
        ]))
        view.layoutIfNeeded()
        let first = try XCTUnwrap(view.textRects(for: NSRange(location: 0, length: 3)).first)
        let last = try XCTUnwrap(view.textRects(for: NSRange(location: 4, length: 4)).last)
        XCTAssertGreaterThan(last.minY, first.maxY)
        // 严格长按仍拒绝空白和页边距；拖动在相同位置必须吸附当前行，而不是整页首尾。
        for x in [CGFloat(-100), 300, 1000] {
            XCTAssertNil(view.characterIndex(at: CGPoint(x: x, y: first.midY)))
            XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: x, y: first.midY)), x < 0 ? 0 : 4)
            XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: x, y: last.midY)), x < 0 ? 4 : 8)
        }
        let gap = last.minY - first.maxY
        XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: -100, y: first.maxY + gap * 0.25)), 0)
        XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: -100, y: first.maxY + gap * 0.75)), 4)
        XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: 1000, y: first.minY - 30)), 0)
        XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: -100, y: last.maxY + 30)), 8)
        let range = try XCTUnwrap(view.normalizedSelectionRange(start: 4, end: 7))
        XCTAssertEqual(view.selectedString(in: range), "末行🙂")
    }

    @MainActor
    func testSelectionHandlesFollowTextHeightAndChooseNearestOverlappingTouchArea() throws {
        let overlay = ReaderTextSelectionOverlayView(frame: CGRect(x: 0, y: 0, width: 320, height: 500))
        for height in [CGFloat(18), 48, 72] {
            let first = CGRect(x: 80, y: 100, width: 120, height: height)
            let last = CGRect(x: 80, y: 260, width: 80, height: height)
            overlay.update(rects: [last, first])
            XCTAssertEqual(overlay.menuTargetRect, first.union(last))
            let start = try XCTUnwrap(overlay.subviews.first)
            let end = try XCTUnwrap(overlay.subviews.last)
            XCTAssertEqual(start.frame.midX, first.minX - 1)
            XCTAssertEqual(start.frame.minY, first.minY - 11)
            XCTAssertEqual(start.frame.maxY, first.maxY)
            XCTAssertEqual(end.frame.midX, last.maxX + 1)
            XCTAssertEqual(end.frame.minY, last.minY)
            XCTAssertEqual(end.frame.maxY, last.maxY + 11)
            XCTAssertEqual(overlay.handle(at: CGPoint(x: first.minX - 21, y: first.minY - 12)), .start)
            XCTAssertEqual(overlay.handle(at: CGPoint(x: last.maxX + 21, y: last.maxY + 12)), .end)
        }
        overlay.update(rects: [CGRect(x: 80, y: 100, width: 8, height: 20)])
        XCTAssertEqual(overlay.handle(at: CGPoint(x: 80, y: 110)), .start)
        XCTAssertEqual(overlay.handle(at: CGPoint(x: 88, y: 110)), .end)
        XCTAssertNil(overlay.handle(at: CGPoint(x: 200, y: 110)))
        let pan = try XCTUnwrap(overlay.gestureRecognizers?.compactMap { $0 as? UIPanGestureRecognizer }.first)
        let scroll = UIScrollView(frame: overlay.bounds)
        scroll.addSubview(overlay)
        XCTAssertTrue(overlay.gestureRecognizer(pan, shouldBeRequiredToFailBy: scroll.panGestureRecognizer))
        overlay.update(rects: [])
        XCTAssertNil(overlay.menuTargetRect)
        XCTAssertNil(overlay.handle(at: CGPoint(x: 80, y: 110)))
    }

    @MainActor
    func testSelectionMagnifierIncludesBlueSelectionAndHandleAndExcludesItself() throws {
        let source = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        source.backgroundColor = .white
        source.overrideUserInterfaceStyle = .light
        let overlay = ReaderTextSelectionOverlayView(frame: source.bounds)
        source.addSubview(overlay)
        overlay.update(rects: [CGRect(x: 150, y: 180, width: 40, height: 40)])
        source.layer.displayIfNeeded()
        overlay.layer.displayIfNeeded()
        overlay.subviews.forEach { $0.layer.displayIfNeeded() }
        let lens = ReaderSelectionMagnifierView()
        lens.backgroundColor = .red
        lens.center = CGPoint(x: 170, y: 200)
        source.addSubview(lens)
        lens.isHidden = true
        lens.update(sourceView: source, sourcePoint: lens.center)
        XCTAssertTrue(lens.isHidden)
        XCTAssertFalse(overlay.isHidden)
        lens.isHidden = false
        // 放大镜位于采样范围内，连续更新也不能将自身红底或上一帧镜片拍进去。
        for _ in 0..<2 { lens.update(sourceView: source, sourcePoint: lens.center) }
        XCTAssertFalse(lens.isHidden)
        lens.layer.displayIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: lens.bounds).image { lens.layer.render(in: $0.cgContext) }
        let cgImage = try XCTUnwrap(image.cgImage)
        func pixel(_ point: CGPoint) throws -> [UInt8] {
            let cropped = try XCTUnwrap(cgImage.cropping(to: CGRect(
                x: point.x * image.scale, y: point.y * image.scale, width: 1, height: 1
            )))
            var rgba = [UInt8](repeating: 0, count: 4)
            try rgba.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                    bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            return rgba
        }
        let blue = try pixel(CGPoint(x: 56, y: 56))
        XCTAssertGreaterThan(Int(blue[2]) - Int(blue[0]), 30)
        let handle = try pixel(CGPoint(x: 24.5, y: 56))
        XCTAssertGreaterThan(Int(handle[2]) - Int(handle[0]), 100)
        let outside = try pixel(CGPoint(x: 91, y: 56))
        XCTAssertGreaterThan(outside[0], 240)
        XCTAssertGreaterThan(outside[1], 240)
        XCTAssertGreaterThan(outside[2], 240)
    }

    func testTitleFilteringPreservesBodyOffsetsAndNeverRestoresDeletedHeading() throws {
        let title = "第一章 夏"
        let body = "正文内容"
        let source = title + "\r\n  " + body
        for (word, replacement, expectedTitle) in [("夏", "漫长的冬夜", "第一章 漫长的冬夜"),
                                                   ("夏", "", "第一章"), (title, "", "")] {
            let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: word, replacement: replacement, createdAt: Date())
            let text = try ReaderTextFilter([rule]).readingFilteredText(to: source, chapterTitle: title)
            XCTAssertEqual(try ReaderTextFilter([rule]).filteredTitle(title), expectedTitle)
            let result = try PaibanManager(layout: .phone).divideText(
                text, chapterTitle: title, pageSize: CGSize(width: 420, height: 640)
            )
            let prefix = expectedTitle.isEmpty ? "" : expectedTitle + "\n"
            let page = try XCTUnwrap(result.pages.first)
            XCTAssertEqual(page.attributedText.string, prefix + body)
            XCTAssertEqual(result.positionMap.originalByteOffset(atDisplayUTF16Index: prefix.utf16.count),
                           (title + "\r\n  ").utf8.count)
            let bodyFont = try XCTUnwrap(page.attributedText.attribute(.font, at: prefix.utf16.count, effectiveRange: nil) as? UIFont)
            XCTAssertEqual(bodyFont.pointSize, ReaderLayout.phone.fontSize)
            if !expectedTitle.isEmpty {
                let headingFont = try XCTUnwrap(page.attributedText.attribute(.font, at: expectedTitle.utf16.count - 1,
                                                                               effectiveRange: nil) as? UIFont)
                XCTAssertEqual(headingFont.pointSize, ReaderLayout.phone.fontSize + ReaderLayout.phone.titleFontSizeOffset)
            }
        }
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: "夏", replacement: "冬", createdAt: Date())
        let repeated = try ReaderTextFilter([rule]).readingFilteredText(to: title + "\n" + title, chapterTitle: title)
        XCTAssertEqual(try ReaderTextFilter.paginationText(from: repeated, chapterTitle: title).displayText, "第一章 冬\n第一章 冬")
        let synthetic = try ReaderTextFilter([rule]).readingFilteredText(to: body, chapterTitle: title)
        XCTAssertEqual(try ReaderTextFilter.paginationText(from: synthetic, chapterTitle: title).displayText, "第一章 冬\n正文内容")
    }

    func testFilteredHeadingMatchesCatalogAfterLineBreaksAndCompleteDeletion() throws {
        let title = "第一章 夏"
        for (replacement, expected) in [("冬  \r\n \n　初雪", "冬\n初雪"), ("", "")] {
            let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: title,
                                      replacement: replacement, createdAt: Date())
            let heading = try ReaderTextFilter([rule]).filteredTitle(title)
            XCTAssertEqual(heading, expected)
            for source in [title, title + "\n正文"] {
                let text = try ReaderTextFilter([rule]).readingFilteredText(to: source, chapterTitle: title)
                let map = try ReaderTextFilter.paginationText(from: text, chapterTitle: title)
                XCTAssertEqual(map.chapterTitle, heading)
                XCTAssertFalse(map.displayText.contains(title))
                if source != title {
                    let index = (map.displayText as NSString).range(of: "正文").location
                    XCTAssertNotEqual(index, NSNotFound)
                    XCTAssertEqual(map.originalByteOffset(atDisplayUTF16Index: index), (title + "\n").utf8.count)
                }
            }
        }
    }

    func testFilterProtectsOnlyOriginalHeadingBreakAcrossChainedRules() throws {
        let title = "第一章 夏"
        for separator in ["\n", "\r\n", "\u{2028}"] {
            let raw = [title, "正文开头", "夏", "正文末尾"].joined(separator: separator)
            for (source, expectedBody) in [
                ("夏" + separator + "正文", "正文开头\n冬末尾"),
                (separator + "正文", "正文开头\n夏冬末尾"),
                (separator, "正文开头冬夏冬正文末尾")
            ] {
                let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: source, replacement: "冬", createdAt: Date())
                let text = try ReaderTextFilter([rule]).readingFilteredText(to: raw, chapterTitle: title)
                let map = try ReaderTextFilter.paginationText(from: text, chapterTitle: title)
                XCTAssertEqual(map.displayText, title + "\n" + expectedBody)
                XCTAssertEqual(map.chapterTitle, try ReaderTextFilter([rule]).filteredTitle(title))
                XCTAssertEqual(map.originalByteOffset(atDisplayUTF16Index: (title + "\n").utf16.count),
                               (title + separator).utf8.count)
            }
            let rules = [("夏", "漫长的冬夜"), ("冬夜" + separator + "正文", "晨光")].map {
                TextFilterRule(id: UUID(), bookID: UUID(), source: $0.0, replacement: $0.1, createdAt: Date())
            }
            let text = try ReaderTextFilter(rules).readingFilteredText(to: raw, chapterTitle: title)
            let map = try ReaderTextFilter.paginationText(from: text, chapterTitle: title)
            XCTAssertEqual(map.chapterTitle, try ReaderTextFilter(rules).filteredTitle(title))
            XCTAssertEqual(map.displayText, "第一章 漫长的冬夜\n正文开头\n漫长的晨光末尾")
        }
    }

    func testLongReplacementPageAnchorsSurviveReflowAndStayWithinGraphemeBoundaries() throws {
        let replacement = String(repeating: "🙂e\u{301}长替换文字。\n", count: 100)
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: "X", replacement: replacement, createdAt: Date())
        let text = try ReaderTextFilter([rule]).readingFilteredText(to: "X结尾", chapterTitle: "伪章节")
        let manager = PaibanManager()
        let result = try manager.divideText(text, chapterTitle: "伪章节", pageSize: CGSize(width: 180, height: 180))
        let reflow = try manager.divideText(text, chapterTitle: "伪章节", pageSize: CGSize(width: 240, height: 300))
        let map = result.positionMap
        XCTAssertGreaterThan(result.pageCount, 3)
        for (index, page) in result.pages.enumerated() {
            let location = page.displayRange.location
            let record = ReaderRecord(chapterIndex: 0, originalByteOffset: map.originalByteOffset(atDisplayUTF16Index: location),
                                      replacementOffset: map.replacementOffset(atDisplayUTF16Index: location))
            XCTAssertEqual(result.pageIndex(for: record), index)
            XCTAssertTrue(NSLocationInRange(location, reflow.pages[reflow.pageIndex(for: record)].displayRange))
        }
        let short = try ReaderTextFilter.identityFilteredText(for: "🙂e\u{301}结尾")
        for index in [1, 3] {
            XCTAssertEqual(short.replacementOffset(atDisplayUTF16Index: index), 0)
        }
        XCTAssertEqual(short.visibleIndex(forOriginalByteOffset: 2), 0)
        XCTAssertEqual(short.visibleIndex(forOriginalByteOffset: 5), 2)
        XCTAssertEqual(short.visibleIndex(forOriginalByteOffset: 0, replacementOffset: 1), 0)
        XCTAssertEqual(short.visibleIndex(forOriginalByteOffset: 4, replacementOffset: 1), 2)
        XCTAssertEqual(short.visibleIndex(forOriginalByteOffset: 0, replacementOffset: 2), 0)
        XCTAssertEqual(short.visibleIndex(forOriginalByteOffset: 4, replacementOffset: Int.max), 2)
    }

    @MainActor
    func testLongPressUsesVisibleFirstAndLastLinesWithAsymmetricMargins() throws {
        let text = String(repeating: "长按测试正文\n", count: 80)
        for top in [CGFloat(60), 140] {
            let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 500))
            var layout = ReaderLayout.phone
            layout.topMargin = top
            layout.bottomMargin = 200 - top
            view.layout = layout
            view.setAttributedText(NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 20)]))
            view.ensureFrameForCurrentLayout()
            let frame = try XCTUnwrap(view.frameRef)
            let lines = CTFrameGetLines(frame)
            let count = CFArrayGetCount(lines)
            guard count > 1 else { return XCTFail("需要可见的首尾两行") }
            for lineIndex in [0, count - 1] {
                let line = unsafeBitCast(CFArrayGetValueAtIndex(lines, lineIndex), to: CTLine.self)
                let index = CTLineGetStringRange(line).location
                let rect = try XCTUnwrap(view.textRects(for: NSRange(location: index, length: 1)).first)
                XCTAssertEqual(view.characterIndex(at: CGPoint(x: rect.minX + 2, y: rect.midY)), index)
                XCTAssertNil(view.characterIndex(at: CGPoint(x: 300, y: rect.midY)))
            }
            XCTAssertNil(view.characterIndex(at: CGPoint(x: 24, y: top - 30)))
            XCTAssertNil(view.characterIndex(at: CGPoint(x: 24, y: view.bounds.height - layout.bottomMargin + 30)))
        }
    }

    @MainActor
    func testSelectionSearchFindsOriginalRepeatedSpacesAndNormalizedLineBreaks() throws {
        let raw = "前言\r\n  甲  乙  \r\n\r\n　丙丁"
        let fixture = try makeSearchFixture(texts: [raw])
        let displayed = try ReaderTextFilter().readingFilteredText(to: raw).displayText
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let view = TextReadView(frame: root.view.bounds)
        view.usesBoundsAsContentRect = true
        root.view.addSubview(view)
        view.setAttributedText(NSAttributedString(string: displayed, attributes: [.font: UIFont.systemFont(ofSize: 20)]))
        let controller = ReaderTextSelectionController(hostView: root.view, menuResponder: root,
                                                      targetProvider: { _ in view }, isSelectionEnabled: { true }, menuItems: [])
        defer { controller.clearSelection(); window.isHidden = true; window.rootViewController = nil }
        let rect = try XCTUnwrap(view.textRects(for: (displayed as NSString).range(of: "甲")).first)
        let press = ReaderSelectionLongPressTestGesture()
        press.testPoint = CGPoint(x: rect.midX, y: rect.midY)
        _ = controller.perform(NSSelectorFromString("longPressRecognized:"), with: press)
        let overlay = try XCTUnwrap(view.subviews.compactMap { $0 as? ReaderTextSelectionOverlayView }.first)
        for expected in ["甲  乙", "甲  乙\n丙丁"] {
            if expected.contains("\n") {
                let end = CGPoint(x: 300, y: 420)
                overlay.onHandlePan?(.end, end, .began)
                overlay.onHandlePan?(.end, end, .changed)
                overlay.onHandlePan?(.end, end, .ended)
            }
            let keyword = controller.selectedTextForSearch()
            XCTAssertEqual(keyword, expected)
            let batch = try ReaderContentSearchViewController.scanBatch(
                book: fixture.book, chapters: fixture.chapters, startPosition: .start, limit: 20, keyword: keyword,
                filter: ReaderTextFilter(), cachedChapter: nil, fileStore: fixture.fileStore
            )
            XCTAssertEqual(batch.results.map(\.offset), ["前言\r\n  ".utf8.count])
        }
    }

    @MainActor
    func testTextReadViewSelectionTextTrimsEdgesAndKeepsInternalWhitespace() {
        let text = "  first line\nsecond line  "
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.setAttributedText(NSAttributedString(string: text))

        let range = NSRange(location: 0, length: (text as NSString).length)

        XCTAssertEqual(
            view.selectedString(in: range),
            "first line\nsecond line"
        )
    }

    @MainActor
    func testTextReadViewParagraphSelectionTrimsVisibleParagraphEdges() {
        let text = "  first paragraph  \nsecond paragraph"
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.setAttributedText(NSAttributedString(string: text))

        let firstIndex = (text as NSString).range(of: "first").location
        let range = view.paragraphRange(containing: firstIndex)

        XCTAssertEqual(
            range.map { view.selectedString(in: $0, trimsWhitespace: false) },
            Optional("first paragraph")
        )
    }

    @MainActor
    func testTextReadViewSelectionRangeKeepsComposedCharactersWhole() {
        let flag = "\u{1F1E8}\u{1F1F3}"
        let text = "A\(flag)B"
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.setAttributedText(NSAttributedString(string: text))

        let flagRange = (text as NSString).range(of: flag)
        let range = view.normalizedSelectionRange(
            start: flagRange.location + 1,
            end: flagRange.location + 2
        )

        XCTAssertEqual(
            range.map { view.selectedString(in: $0, trimsWhitespace: false) },
            Optional(flag)
        )
    }

    @MainActor
    func testReaderPageViewControllerAppliesThemeAndPreservesSelectableText() throws {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let result = try manager.divideText(
            ReaderTextFilter().readingFilteredText(to: readerV2LongText(repeating: 10)),
            chapterTitle: "页面",
            pageSize: CGSize(width: 260, height: 360)
        )
        guard let page = result.pages.first else {
            XCTFail("Expected at least one rendered page")
            return
        }
        let model = ReaderPageModel(
            chapterCount: 1,
            chapterIndex: 0,
            pageCount: result.pageCount,
            pageIndex: 0,
            chapterProgress: 0
        )
        let controller = ReaderPageViewController()

        controller.configure(
            page: page,
            pageModel: model,
            layout: .phone,
            theme: .standard
        )
        controller.loadViewIfNeeded()

        XCTAssertEqual(controller.backgroundView.displayedImageName, "theme_bg5")
        XCTAssertTrue(controller.view.backgroundColor?.isEqual(ReaderTheme.standard.backgroundColor) ?? false)
        XCTAssertTrue(controller.view.isOpaque)
        XCTAssertTrue(controller.textView.contentColor.isEqual(ReaderTheme.standard.contentColor))
        XCTAssertEqual(controller.textView.selectableTextRange?.length, controller.textView.attributedText.length)

        controller.configure(
            page: page,
            pageModel: model,
            layout: .phone,
            theme: .dark
        )

        XCTAssertNil(controller.backgroundView.displayedImageName)
        XCTAssertTrue(controller.view.backgroundColor?.isEqual(ReaderTheme.dark.backgroundColor) ?? false)
        XCTAssertTrue(controller.view.isOpaque)
        XCTAssertTrue(controller.textView.contentColor.isEqual(ReaderTheme.dark.contentColor))
    }

    func testProgressBridgeDistinguishesChapterStartAndExplicitZeroOffset() {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        XCTAssertEqual(bridge.record(from: nil), ReaderRecord(chapterIndex: 0))
        let record = bridge.record(chapterID: fixture.chapters[1].id, offset: 0, replacementOffset: 3)
        XCTAssertEqual(record, ReaderRecord(chapterIndex: 1, originalByteOffset: 0, replacementOffset: 3))
    }

    func testChapterProviderReadsUTF8ChapterText() throws {
        let fixture = try makeFileBackedBookFixture()
        let provider = ReaderChapterProvider(
            book: fixture.book,
            chapters: fixture.chapters,
            fileStore: fixture.fileStore
        )

        XCTAssertEqual(try provider.text(forChapterAt: 0), fixture.firstText)
        XCTAssertEqual(try provider.text(forChapterAt: 1), fixture.secondText)
    }

    func testChapterProviderThrowsForMissingChapter() throws {
        let fixture = try makeFileBackedBookFixture()
        let provider = ReaderChapterProvider(
            book: fixture.book,
            chapters: fixture.chapters,
            fileStore: fixture.fileStore
        )

        XCTAssertThrowsError(try provider.text(forChapterAt: 9)) { error in
            XCTAssertEqual(error as? ReaderChapterProviderError, .missingChapter)
        }
    }

    func testProgressBridgeMapsContentTargetsToReaderRecords() {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let target = ReaderContentTarget(
            chapterID: fixture.chapters[1].id,
            offset: 50
        )

        XCTAssertEqual(bridge.record(from: target)?.chapterIndex, 1)
        XCTAssertEqual(bridge.record(from: target)?.originalByteOffset, 50)
        XCTAssertNil(bridge.record(chapterID: UUID(), offset: 0))
    }
}
