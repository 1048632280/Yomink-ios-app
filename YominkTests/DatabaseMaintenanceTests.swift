import Foundation
import GRDB
import XCTest
@testable import Yomink

final class DatabaseMaintenanceTests: ReaderV2TestCase {
    func testThresholdsAndInMemoryDatabase() throws {
        XCTAssertNil(try AppDatabase.inMemory().maintenance)
        XCTAssertFalse(AppDatabase.shouldVacuum(pageSize: 4096, pageCount: 300, freePages: 255))
        XCTAssertTrue(AppDatabase.shouldVacuum(pageSize: 4096, pageCount: 1024, freePages: 256))
        XCTAssertFalse(AppDatabase.shouldVacuum(pageSize: 4096, pageCount: 1025, freePages: 256))
        XCTAssertTrue(AppDatabase.shouldVacuum(pageSize: 16_384, pageCount: 4096, freePages: 256))
    }

    func testSmallDeletionTruncatesWALWithoutRebuildingDatabase() async throws {
        let (store, repository) = try makeDatabase()
        let book = try await insertBook(repository)
        try await repository.deleteBooks(ids: [book.id], scope: .all)
        XCTAssertGreaterThan(try fileBytes(store, suffix: "-wal"), 0)
        let result = await AppDatabase.reclaimDatabaseSpace(writer: repository.database.writer) {
            XCTFail("未达到阈值时不需要查询设备空间")
            return nil
        }
        XCTAssertEqual(result, .checkpointed)
        XCTAssertEqual(try fileBytes(store, suffix: "-wal"), 0)
    }

    func testVacuumReclaimsChapterPagesAndPreservesRelationshipsDuringConcurrentReads() async throws {
        let (store, repository) = try makeDatabase()
        let kept = try await insertBook(repository)
        let chapters = try await repository.fetchChapters(bookID: kept.id)
        let chapter = try XCTUnwrap(chapters.first)
        let progress = ReadingProgress(bookID: kept.id, chapterID: chapter.id, chapterOffset: 5, globalProgress: 0.5)
        try await repository.saveReadingProgress(progress)
        let bookmark = try await repository.createBookmark(bookID: kept.id, chapterID: chapter.id, offset: 5, preview: "保留书签")
        let (tag, _) = try await repository.createTag(name: "保留标签")
        _ = try await repository.updateBookDetails(id: kept.id, title: kept.title, author: nil, intro: nil, tagIDs: [tag.id])
        try await repository.saveSearchKeyword("甲")
        try await repository.saveSearchKeyword("乙")
        try await repository.saveSearchKeyword("甲")
        let history = try await repository.fetchSearchHistory()
        let removed = try await insertBook(repository, large: true)
        let originalSize = try fileBytes(store)
        try await repository.deleteBooks(ids: [removed.id], scope: .all)
        let writer = repository.database.writer
        let freeBefore = try await freePages(writer)
        XCTAssertGreaterThan(freeBefore, 0)

        async let maintenance = AppDatabase.reclaimDatabaseSpace(writer: writer) { Int64.max }
        try await withThrowingTaskGroup(of: [UUID].self) { group in
            for _ in 0..<16 {
                group.addTask {
                    let books = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
                    return books.map(\.id)
                }
            }
            for try await ids in group { XCTAssertEqual(ids, [kept.id]) }
        }
        let result = await maintenance
        XCTAssertEqual(result, .vacuumed)
        let freeAfter = try await freePages(writer)
        XCTAssertEqual(freeAfter, 0)
        XCTAssertLessThan(try fileBytes(store), originalSize / 2)
        XCTAssertEqual(try fileBytes(store, suffix: "-wal"), 0)
        try await writer.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "PRAGMA integrity_check"), ["ok"])
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
        let keptChapters = try await repository.fetchChapters(bookID: kept.id)
        let keptProgress = try await repository.fetchReadingProgress(bookID: kept.id)
        let bookmarks = try await repository.fetchBookmarks(bookID: kept.id)
        let tags = try await repository.fetchTags(bookID: kept.id)
        let keptHistory = try await repository.fetchSearchHistory()
        XCTAssertEqual(keptChapters, chapters)
        XCTAssertEqual(keptProgress, progress)
        XCTAssertEqual(bookmarks.map(\.id), [bookmark.id])
        XCTAssertEqual(bookmarks.first?.chapterID, chapter.id)
        XCTAssertEqual(tags.map(\.id), [tag.id])
        XCTAssertEqual(keptHistory.map(\.id), history.map(\.id))
    }

    func testInsufficientOrUnknownCapacityKeepsFreePagesAndStillTruncatesWAL() async throws {
        let (store, repository) = try makeDatabase()
        let book = try await insertBook(repository, large: true)
        try await repository.deleteBooks(ids: [book.id], scope: .all)
        let writer = repository.database.writer
        let freeBefore = try await freePages(writer)
        let required = 2 * (try fileBytes(store)) + 32 * 1_024 * 1_024
        for capacity in [required - 1, nil] {
            let result = await AppDatabase.reclaimDatabaseSpace(writer: writer) { capacity }
            XCTAssertEqual(result, .insufficientSpace)
            XCTAssertEqual(try fileBytes(store, suffix: "-wal"), 0)
            let freeAfter = try await freePages(writer)
            XCTAssertEqual(freeAfter, freeBefore)
        }
        let result = await AppDatabase.reclaimDatabaseSpace(writer: writer) { required }
        XCTAssertEqual(result, .vacuumed)
    }

    @MainActor
    func testCancelledImportLeavesMaintenanceRunning() async throws {
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let maintenance = DatabaseMaintenance {
            await gate.wait()
            return .vacuumed
        }
        let worker = maintenance.request()
        try await waitForReviewGate(gate)
        var cancelled = false
        let pending = Task {
            do {
                try await maintenance.withBatchImport { XCTFail("已取消的批次不能进入正文导入") }
            } catch is CancellationError {
                cancelled = true
            } catch { XCTFail(error.localizedDescription) }
        }
        await Task.yield()
        pending.cancel()
        try await waitForImportUI { cancelled }
        XCTAssertFalse(worker.isCancelled)
        XCTAssertNotNil(maintenance.worker)
        await gate.release()
        let outcome = await worker.value
        XCTAssertEqual(outcome, .vacuumed)
        await pending.value
    }

    @MainActor
    func testRequestsCoalesceAndDeletionDuringMaintenanceSchedulesAnotherPass() async throws {
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let maintenance = DatabaseMaintenance {
            await gate.wait()
            return .checkpointed
        }
        let task = maintenance.request()
        maintenance.request()
        try await waitForReviewGate(gate)
        maintenance.request()
        maintenance.request()
        await gate.release()
        let result = await task.value
        let count = await gate.entries
        XCTAssertEqual(result, .checkpointed)
        XCTAssertEqual(count, 2)
        XCTAssertNil(maintenance.worker)
        XCTAssertNil(maintenance.taskForStorageScan(databaseBytes: 10_000_000))
    }

    @MainActor
    func testPendingCheckpointRetriesOnlyOnNextStorageVisit() async throws {
        let attempts = ModuleReviewGate()
        await attempts.release()
        let maintenance = DatabaseMaintenance {
            await attempts.wait()
            let count = await attempts.entries
            return count == 1 ? .vacuumedWithPendingCheckpoint : .checkpointed
        }
        let first = await maintenance.request().value
        XCTAssertEqual(first, .vacuumedWithPendingCheckpoint)
        XCTAssertNil(maintenance.worker)
        let retry = try XCTUnwrap(maintenance.taskForStorageScan(databaseBytes: 0))
        let result = await retry.value
        XCTAssertEqual(result, .checkpointed)
        XCTAssertNil(maintenance.taskForStorageScan(databaseBytes: 0))
        let count = await attempts.entries
        XCTAssertEqual(count, 2)
    }

    @MainActor
    func testBatchCancellationReleasesDeferredDeletionAcrossRepositoryCopies() async throws {
        let (store, repository) = try makeDatabase()
        let other = GRDBLibraryRepository(database: repository.database)
        let book = try await insertBook(repository, large: true)
        let maintenance = try XCTUnwrap(other.databaseMaintenance)
        XCTAssertTrue(maintenance === repository.databaseMaintenance)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let service = ImportService(fileStore: store, libraryRepository: other)
        let importing = Task {
            try await service.importBooks(in: store.booksURL) { progress in
                if progress.phase == .scanning { await gate.wait() }
            }
        }
        try await waitForReviewGate(gate)
        try await BookDeletionService.deleteBooks(ids: [book.id], scope: .all, fileStore: store, repository: repository)
        let task = try XCTUnwrap(maintenance.worker)
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertGreaterThan(try fileBytes(store, suffix: "-wal"), 0)
        importing.cancel()
        await gate.release()
        do {
            _ = try await importing.value
            XCTFail("扫描中取消后应退出批量导入")
        } catch is CancellationError { }
        let result = await task.value
        XCTAssertEqual(result, .vacuumed)
        XCTAssertEqual(try fileBytes(store, suffix: "-wal"), 0)
    }

    @MainActor
    func testStorageRemovesDeletedRowBeforeRefreshingAllocatedDatabaseBytes() async throws {
        let (store, repository) = try makeDatabase()
        let loader = StorageUsageLoader(repository: repository, fileStore: store)
        let model = StorageManagementModel(repository: repository, fileStore: store, loader: loader)
        let book = try await insertBook(repository)
        await model.reloadStorage()
        let maintenance = try XCTUnwrap(repository.databaseMaintenance)
        _ = await maintenance.worker?.value
        try await addChapters(to: book, writer: repository.database.writer)
        let original = await StorageUsageScanner.databaseBytes(fileStore: store)
        try await model.deleteBook(book)
        XCTAssertEqual(model.snapshot?.bookCount, 0)
        XCTAssertEqual(loader.cached?.bookCount, 0)
        XCTAssertFalse(model.isDeleting)
        // 不触发第二次全量扫描，设置页缓存与详情应自行更新。
        let task = try XCTUnwrap(maintenance.worker)
        let result = await task.value
        XCTAssertEqual(result, .vacuumed)
        let updated = await StorageUsageScanner.databaseBytes(fileStore: store)
        XCTAssertLessThan(updated, original)
        try await waitForImportUI {
            model.snapshot?.categories.first(where: { $0.kind == .database })?.bytes == updated
        }
        let summary = try await loader.load()
        XCTAssertEqual(summary.categories.first(where: { $0.kind == .database })?.bytes, updated)
        XCTAssertEqual(model.snapshot?.totalBytes, summary.totalBytes)
        XCTAssertEqual(model.snapshot?.bookCount, 0)
        XCTAssertNil(model.refreshError)
    }

    @MainActor
    func testStorageCanReclaimSpaceLeftByAnEarlierDeletionWithoutDeletingAnotherBook() async throws {
        let (store, repository) = try makeDatabase()
        let book = try await insertBook(repository, large: true)
        try await repository.deleteBooks(ids: [book.id], scope: .all)
        let model = StorageManagementModel(repository: repository, fileStore: store)
        let maintenance = try XCTUnwrap(repository.databaseMaintenance)
        XCTAssertNil(maintenance.worker)
        await model.reloadStorage()
        let task = try XCTUnwrap(maintenance.worker)
        // 在回收结束前刷新，旧扫描的回调不能覆盖新快照。
        let added = try await insertBook(repository)
        await model.reloadStorage()
        let result = await task.value
        XCTAssertEqual(result, .vacuumed)
        let updated = await StorageUsageScanner.databaseBytes(fileStore: store)
        try await waitForImportUI {
            model.snapshot?.categories.first(where: { $0.kind == .database })?.bytes == updated
        }
        XCTAssertEqual(model.snapshot?.books.map(\.id), [added.id])
        await model.reloadStorage()
        XCTAssertNil(maintenance.worker)
    }

    @MainActor
    func testMaintenanceFailureNeverRestoresFilesOrRollsBackCommittedDeletion() async throws {
        let (store, repository) = try makeDatabase()
        let book = try await insertBook(repository)
        let contentURL = store.contentURL(for: book.id)
        try FileManager.default.createDirectory(at: contentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "已删除正文".write(to: contentURL, atomically: true, encoding: .utf8)
        let maintenance = try XCTUnwrap(repository.databaseMaintenance)
        // 提交后、整理前关闭连接，确定性模拟独占写失败。
        try await maintenance.withBatchImport {
            try await BookDeletionService.deleteBooks(ids: [book.id], scope: .all, fileStore: store, repository: repository)
            try repository.database.writer.close()
        }
        let task = try XCTUnwrap(maintenance.worker)
        let result = await task.value
        XCTAssertEqual(result, .failed)
        XCTAssertNil(maintenance.worker)
        XCTAssertFalse(FileManager.default.fileExists(atPath: contentURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.booksURL.appendingPathComponent(".deleting").path))
        let reopened = try AppDatabase(fileStore: store)
        defer { try? reopened.writer.close() }
        let books = try await GRDBLibraryRepository(database: reopened).fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertTrue(books.isEmpty)
    }

    private func makeDatabase() throws -> (AppFileStore, GRDBLibraryRepository) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try AppFileStore.preview(rootURL: root)
        let database = try AppDatabase(fileStore: store)
        addTeardownBlock {
            try? database.writer.close()
            try? FileManager.default.removeItem(at: root)
        }
        return (store, GRDBLibraryRepository(database: database))
    }

    private func insertBook(_ repository: GRDBLibraryRepository, large: Bool = false) async throws -> Book {
        let id = UUID()
        let chapter = ImportedChapterDraft(id: UUID(), title: "第一章", startOffset: 0, endOffset: 10,
            sortOrder: 0, source: .regex)
        let book = try await repository.insertImportedBook(ImportedBookDraft(
            id: id, title: "测试书籍", author: nil, intro: nil, fileName: "test.txt", fileSize: 10,
            encoding: "utf-8", wordCount: 10, contentHash: id.uuidString, chapters: [chapter],
            importedAt: Date(), sourcePath: "Books/\(id.uuidString.lowercased())/content.txt"
        ))
        if large { try await addChapters(to: book, writer: repository.database.writer) }
        return book
    }

    private func addChapters(to book: Book, writer: DatabaseWriter) async throws {
        try await writer.write { db in
            try db.execute(sql: """
                WITH RECURSIVE numbers(n) AS (VALUES(1) UNION ALL SELECT n + 1 FROM numbers WHERE n < 2048)
                INSERT INTO chapters (id, bookId, title, startOffset, endOffset, sortOrder, source)
                SELECT printf('00000000-0000-4000-8000-%012d', n), ?, hex(zeroblob(512)), n, n+1, n, 'regex'
                FROM numbers
                """, arguments: [book.id.uuidString])
        }
        // 先将测试数据写入主库，再测量删书后的实际缩小量。
        try await writer.barrierWriteWithoutTransaction { db in
            _ = try db.checkpoint(.truncate)
        }
    }

    private func freePages(_ writer: DatabaseWriter) async throws -> Int64 {
        try await writer.read { db in try Int64.fetchOne(db, sql: "PRAGMA freelist_count") ?? 0 }
    }

    private func fileBytes(_ store: AppFileStore, suffix: String = "") throws -> Int64 {
        let path = store.databaseURL.path + suffix
        guard FileManager.default.fileExists(atPath: path) else { return 0 }
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        return try XCTUnwrap(attributes[.size] as? NSNumber).int64Value
    }
}
