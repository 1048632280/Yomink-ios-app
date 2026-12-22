import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

final class LibraryPagesAndTagsTests: ReaderV2TestCase {
    func testStorageUnreadFilterOnlyIncludesNeverOpenedBooks() {
        let now = Date()
        let unopened = makeBookFixture().book
        var backAtStart = makeBookFixture().book
        backAtStart.lastReadAt = now
        var justStarted = makeBookFixture().book
        justStarted.lastReadAt = now
        justStarted.fileSize = 30 * 1_024 * 1_024
        justStarted.progressPercentage = 2_048 / Double(justStarted.fileSize)
        let usage = [unopened, backAtStart, justStarted].map { StorageBookUsage(book: $0, bytes: $0.fileSize) }
        let unread = usage.filter { StorageBookFilter.unread.includes($0, groups: [], now: now) }
        XCTAssertEqual(unread.map(\.id), [unopened.id])
    }

    @MainActor
    func testStorageLoadingAndLoadedContentKeepSameNativeListAndNavigation() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: base)
        for i in 0..<2 {
            let source = fixture.fileStore.applicationSupportURL.appendingPathComponent("统计\(i).txt")
            try Data("第一章\n统计正文 \(i)".utf8).write(to: source)
            try await service.importFixture(from: source)
        }
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, storageReadGate: gate)
        let host = UIHostingController(rootView: StorageManagementPage(repository: repository, fileStore: fixture.fileStore,
            onOpenBook: { _ in }, onLibraryChanged: {}))
        let navigation = UINavigationController(rootViewController: host)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func lists(_ view: UIView) -> [UIScrollView] {
            if view is UITableView || view is UICollectionView { return [view as! UIScrollView] }
            return view.subviews.flatMap { lists($0) }
        }
        func bookSectionRowCount() -> Int? {
            host.view.layoutIfNeeded()
            let list = lists(host.view).first
            if let table = list as? UITableView, table.numberOfSections == 3 { return table.numberOfRows(inSection: 2) }
            if let collection = list as? UICollectionView, collection.numberOfSections == 3 {
                return collection.numberOfItems(inSection: 2)
            }
            return nil
        }
        try await waitForReviewGate(gate)
        // 第三区域从筛选器和占位行变为筛选器和两本书，不能只依据分区数量判断完成。
        try await waitForImportUI { bookSectionRowCount() == 2 }
        let list = try XCTUnwrap(lists(host.view).first)
        await gate.release()
        try await waitForImportUI { bookSectionRowCount() == 3 }
        XCTAssertTrue(lists(host.view).first === list, "统计完成应在原列表内展示，不能更换整个页面")
        XCTAssertEqual(navigation.viewControllers.count, 1)
        XCTAssertTrue(navigation.topViewController === host)
    }

    @MainActor
    func testRevisionBookmarkInsertionIsIdempotentAtSameOriginalOffset() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await base.fetchChapters(bookID: book.id)
        let chapter = try XCTUnwrap(chapters.first)
        async let first = base.createBookmark(bookID: book.id, chapterID: chapter.id, offset: 0, preview: "第一页")
        async let second = base.createBookmark(bookID: book.id, chapterID: chapter.id, offset: 0, preview: "第二页")
        let pair = try await (first, second)
        XCTAssertEqual(pair.0.id, pair.1.id)
        let later = try await base.createBookmark(bookID: book.id, chapterID: chapter.id, offset: 0,
                                                  replacementOffset: 37, preview: "替换段内下一页")
        let retry = try await base.createBookmark(bookID: book.id, chapterID: chapter.id, offset: 0,
                                                  replacementOffset: 37, preview: "同一位置")
        XCTAssertNotEqual(later.id, pair.0.id)
        XCTAssertEqual(retry.id, later.id)
        XCTAssertEqual(retry.replacementOffset, 37)
        let stored = try await base.fetchBookmarks(bookID: book.id)
        XCTAssertEqual(stored.map(\.replacementOffset).sorted(), [0, 37])
    }

    @MainActor
    func testRevisionStorageKeepsVisibleSnapshotUntilCommittedImportIsCounted() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads()
        let repo = ModuleReviewRepository(base: base, storageReadAttempts: attempts)
        let loader = StorageUsageLoader(repository: repo, fileStore: fixture.fileStore)
        let first = try await loader.load()
        XCTAssertEqual(first.bookCount, 0)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        XCTAssertEqual(loader.cached, first)
        XCTAssertEqual(loader.totalText, StorageByteCountFormatter.string(from: first.totalBytes))
        let model = StorageManagementModel(repository: repo, fileStore: fixture.fileStore, loader: loader)
        await model.reloadStorage(force: false)
        XCTAssertEqual(model.snapshot?.books.map(\.id), [book.id])
        XCTAssertGreaterThan(model.snapshot?.books.first?.bytes ?? 0, 0)
        _ = try await loader.load()
        let reads = await attempts.count
        XCTAssertEqual(reads, 2)
    }

    @MainActor
    func testRevisionStorageReusesScanAndPublishesOnlyChangedCapacity() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, storageReadGate: gate, storageReadAttempts: attempts)
        let loader = StorageUsageLoader(repository: repository, fileStore: fixture.fileStore)
        var displayed: [String?] = []
        let observation = loader.$totalText.sink { displayed.append($0) }
        defer { observation.cancel() }
        loader.beginSettingsAccess()
        try await waitForReviewGate(gate)
        XCTAssertNil(loader.totalText)
        loader.beginSettingsAccess()
        await gate.release()
        try await waitForImportUI { loader.cached != nil }
        let first = try XCTUnwrap(loader.cached)
        let value = StorageByteCountFormatter.string(from: first.totalBytes)
        loader.beginSettingsAccess()
        _ = try await loader.load()
        let visits = await attempts.count
        XCTAssertEqual(visits, 1)
        await loader.refresh()
        XCTAssertEqual(displayed, [nil, value], "相同容量不重复发布")
        let model = StorageManagementModel(repository: repository, fileStore: fixture.fileStore, loader: loader)
        await attempts.failNextRead()
        await model.reloadStorage()
        XCTAssertNotNil(model.refreshError)
        XCTAssertEqual(model.snapshot, first)
        XCTAssertEqual(loader.cached, first)
        XCTAssertEqual(displayed, [nil, value])
        await model.reloadStorage(force: false)
        XCTAssertNil(model.refreshError)
        let reads = await attempts.count
        XCTAssertEqual(reads, 4)
        loader.endSettingsAccess()
        XCTAssertNil(loader.cached)
        XCTAssertEqual(loader.totalText, value)
        loader.beginSettingsAccess()
        XCTAssertEqual(loader.totalText, value)
        try await waitForImportUI { loader.cached != nil }
        let afterReentry = await attempts.count
        XCTAssertEqual(afterReentry, 5)
        XCTAssertEqual(displayed, [nil, value])
    }

    @MainActor
    func testStoragePublishesFirstScanBeforeRefreshingConcurrentInsertions() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, storageReadGate: gate, storageReadAttempts: attempts)
        let loader = StorageUsageLoader(repository: repository, fileStore: fixture.fileStore)
        let model = StorageManagementModel(repository: repository, fileStore: fixture.fileStore, loader: loader)
        var publishedCounts: [Int] = []
        let observation = loader.snapshotUpdates.sink { publishedCounts.append($0.bookCount) }
        defer { observation.cancel() }
        let first = Task { await model.reloadStorage(force: false) }
        try await waitForReviewGate(gate)
        // 首次读取已经拿到空书库，入库事件必须等这轮扫描发布后再统一补扫。
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        for _ in 0..<5 { base.bookInsertions.publish(book) }
        await gate.release()
        await first.value
        XCTAssertEqual(publishedCounts.first, 0)
        XCTAssertNotNil(model.snapshot)
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.loadError)
        try await waitForImportUI { model.snapshot?.books.map(\.id) == [book.id] }
        let reads = await attempts.count
        XCTAssertEqual(reads, 2)
    }

    @MainActor
    func testRevisionStorageCoalescesInsertionsAndUpdatesShelfDeletionWithoutRescan() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads()
        let repository = ModuleReviewRepository(base: base, storageReadAttempts: attempts)
        let shelf = LibraryViewModel()
        let loader = shelf.storageUsage(repository: repository, fileStore: fixture.fileStore)
        loader.beginSettingsAccess()
        try await waitForImportUI { loader.cached != nil }
        let first = loader.cached
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: base)
        let book = try await service.importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        for _ in 0..<5 { base.bookInsertions.publish(book) }
        XCTAssertEqual(loader.cached, first)
        try await waitForImportUI { loader.cached?.bookCount == 1 }
        let reads = await attempts.count
        XCTAssertEqual(reads, 2)
        let loaded = try XCTUnwrap(loader.cached)
        let bytes = try XCTUnwrap(loaded.books.first?.bytes)
        loader.endSettingsAccess()
        await shelf.reloadCurrentBooks(repository: base)
        shelf.deleteBooks(PendingBookDeletion(ids: [book.id], revision: shelf.scopeRevision),
                          repository: base, fileStore: fixture.fileStore)
        try await waitForImportUI { !shelf.isMutating }
        XCTAssertTrue(shelf.books.isEmpty)
        XCTAssertEqual(loader.totalText, StorageByteCountFormatter.string(from: loaded.totalBytes - bytes))
        let afterDelete = await attempts.count
        XCTAssertEqual(afterDelete, 2)
    }

    @MainActor
    func testRevisionStorageRefreshesSummaryAfterImportOutsideSettings() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads(failsFirst: true)
        let repository = ModuleReviewRepository(base: base, storageReadAttempts: attempts)
        let loader = StorageUsageLoader(repository: repository, fileStore: fixture.fileStore)
        let model = StorageManagementModel(repository: repository, fileStore: fixture.fileStore, loader: loader)
        await model.reloadStorage()
        XCTAssertNil(loader.totalText)
        XCTAssertNotNil(model.loadError)
        loader.beginSettingsAccess()
        try await waitForImportUI { loader.totalText != nil }
        let first = loader.totalText
        loader.endSettingsAccess()
        let source = fixture.fileStore.applicationSupportURL.appendingPathComponent("新书.txt")
        try Data(String(repeating: "新书正文\n", count: 10_000).utf8).write(to: source)
        _ = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base).importFixture(from: source)
        XCTAssertEqual(loader.totalText, first)
        try await waitForImportUI { loader.totalText != first && loader.cached == nil }
        let reads = await attempts.count
        XCTAssertEqual(reads, 2, "离开设置后只读取变化的正文和数据库文件")
    }

    @MainActor
    func testLeavingFirstStorageScanDiscardsPendingChangesUntilReentry() async throws {
        let fixture = try makeFileBackedBookFixture()
        let fileStore = fixture.fileStore
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fileStore, libraryRepository: base)
        let removed = try await service.importFixture(from: fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let reads = StartupSettingsReads()
        let repository = ModuleReviewRepository(base: base, storageReadGate: gate, storageReadAttempts: reads)
        let loader = StorageUsageLoader(repository: repository, fileStore: fileStore)
        loader.beginSettingsAccess()
        try await waitForReviewGate(gate)
        let source = fileStore.applicationSupportURL.appendingPathComponent("新提交.txt")
        try Data("第一章\n首次统计期间导入".utf8).write(to: source)
        let added = try await service.importFixture(from: source)
        loader.endSettingsAccess()
        await gate.release()
        try await loader.trackDeletion(ids: [removed.id]) {
            try await BookDeletionService.deleteBooks(ids: [removed.id], scope: .all, fileStore: fileStore, repository: base)
        }
        let unexpected = expectation(description: "尚无基线时离开设置不能发布后台扫描")
        unexpected.isInverted = true
        let observer = loader.snapshotUpdates.sink { _ in unexpected.fulfill() }
        await fulfillment(of: [unexpected], timeout: 0.7)
        observer.cancel()
        XCTAssertNil(loader.cached)
        XCTAssertNil(loader.totalText)
        let backgroundReads = await reads.count
        XCTAssertEqual(backgroundReads, 1)
        loader.beginSettingsAccess()
        try await waitForImportUI { loader.cached?.books.map(\.id) == [added.id] }
        let afterReentry = await reads.count
        XCTAssertEqual(afterReentry, 2)
    }

    @MainActor
    func testStorageScanBeforeImportCommitCountsContentOnlyAfterCommit() async throws {
        let fixture = try makeFileBackedBookFixture()
        let fileStore = fixture.fileStore
        let source = fileStore.applicationSupportURL.appendingPathComponent("等待提交.txt")
        try Data(String(repeating: "等待提交的正文\n", count: 10_000).utf8).write(to: source)
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let reads = StartupSettingsReads()
        let repository = ModuleReviewRepository(base: base, storageReadAttempts: reads,
            importInsertGate: gate, gatedImportFileName: source.lastPathComponent)
        let loader = StorageUsageLoader(repository: repository, fileStore: fileStore)
        let before = try await StorageUsageScanner.snapshot(fileStore: fileStore, books: [], groups: [])
        let service = ImportService(fileStore: fileStore, libraryRepository: repository)
        let importing = Task { try await service.importFixture(from: source) }
        try await waitForReviewGate(gate)
        XCTAssertEqual(try fileStore.pendingImports().count, 1)
        loader.beginSettingsAccess()
        try await waitForImportUI { loader.cached != nil }
        let during = try XCTUnwrap(loader.cached)
        XCTAssertTrue(during.books.isEmpty)
        for kind in [StorageUsageKind.txt, .indexCache, .other] {
            XCTAssertEqual(during.categories.first { $0.kind == kind }, before.categories.first { $0.kind == kind })
        }
        XCTAssertGreaterThan(during.categories.first { $0.kind == .indexCache }?.bytes ?? 0, 0,
                             "未登记待提交标记的独立正文仍应归入缓存")
        loader.endSettingsAccess()
        await gate.release()
        let book = try await importing.value
        let full = try await StorageUsageScanner.snapshot(fileStore: fileStore, books: [book], groups: [])
        let expected = StorageByteCountFormatter.string(from: full.totalBytes)
        try await waitForImportUI { loader.totalText == expected }
        XCTAssertNil(loader.cached)
        let completedReads = await reads.count
        XCTAssertEqual(completedReads, 1, "提交后只需更新摘要，不再遍历书库")
    }

    @MainActor
    func testStorageSummaryMatchesFullScanAfterRestoreRepeatedCommitsAndDeletion() async throws {
        let fixture = try makeFileBackedBookFixture()
        let fileStore = fixture.fileStore
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fileStore, libraryRepository: base)
        let source = fileStore.applicationSupportURL.appendingPathComponent("待恢复.txt")
        try Data(String(repeating: "待恢复正文\n", count: 10_000).utf8).write(to: source)
        let original = try await service.importFixture(from: source)
        let removed = try await service.importFixture(from: fileStore.contentURL(for: fixture.book.id))
        try FileManager.default.removeItem(at: fileStore.contentURL(for: original.id))
        let attempts = StartupSettingsReads()
        let repository = ModuleReviewRepository(base: base, storageReadAttempts: attempts)
        let loader = StorageUsageLoader(repository: repository, fileStore: fileStore)
        loader.beginSettingsAccess()
        try await waitForImportUI { loader.cached != nil }
        XCTAssertEqual(loader.cached?.books.first(where: { $0.id == original.id })?.bytes, 0)
        loader.endSettingsAccess()

        let restored = try await service.importFixture(from: source)
        XCTAssertEqual(restored.id, original.id)
        for _ in 0..<5 { base.bookInsertions.publish(restored) }
        base.bookInsertions.publish(removed)
        try await loader.trackDeletion(ids: [removed.id]) {
            try await BookDeletionService.deleteBooks(ids: [removed.id], scope: .all, fileStore: fileStore, repository: base)
        }
        let full = try await StorageUsageScanner.snapshot(fileStore: fileStore, books: [restored], groups: [])
        let expected = StorageByteCountFormatter.string(from: full.totalBytes)
        try await waitForImportUI { loader.totalText == expected }
        XCTAssertNil(loader.cached)
        let reads = await attempts.count
        XCTAssertEqual(reads, 1, "恢复、重复提交及另一本书删除只更新摘要")
        loader.beginSettingsAccess()
        try await waitForImportUI { loader.cached != nil }
        XCTAssertEqual(loader.cached?.books, full.books)
        XCTAssertEqual(loader.totalText, expected)
    }

    @MainActor
    func testSettingsAndStorageShareOneScanUntilExplicitRefresh() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, storageReadGate: gate, storageReadAttempts: attempts)
        let loader = StorageUsageLoader(repository: delayed, fileStore: fixture.fileStore)
        let summary = Task { try await loader.load() }
        try await waitForReviewGate(gate)
        let model = StorageManagementModel(repository: delayed, fileStore: fixture.fileStore, loader: loader)
        model.refresh()
        await gate.release()
        _ = try await summary.value
        try await waitForImportUI { !model.isLoading && model.snapshot != nil }
        _ = try await loader.load()
        let sharedReads = await attempts.count
        XCTAssertEqual(sharedReads, 1)
        await model.reloadStorage()
        let refreshedReads = await attempts.count
        XCTAssertEqual(refreshedReads, 2)
    }

    @MainActor
    func testStorageLoadFailureCanRetryAndStaleGroupFilterResets() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads(failsFirst: true)
        let delayed = ModuleReviewRepository(base: repository, storageReadAttempts: attempts)
        let model = StorageManagementModel(repository: delayed, fileStore: fixture.fileStore)
        await model.reloadStorage()
        XCTAssertNil(model.snapshot)
        XCTAssertNotNil(model.loadError)
        XCTAssertNil(model.refreshError)
        XCTAssertFalse(model.isLoading)
        model.filter = .group(UUID())
        await model.reloadStorage()
        XCTAssertNotNil(model.snapshot)
        XCTAssertNil(model.loadError)
        XCTAssertEqual(model.filter, .all)
    }

    @MainActor
    func testStorageOlderReloadCannotReplaceNewSnapshotAndCancellationStaysSilent() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, storageReadGate: gate, storageReadAttempts: attempts)
        let model = StorageManagementModel(repository: delayed, fileStore: fixture.fileStore)
        let old = Task { await model.reloadStorage() }
        try await waitForReviewGate(gate)
        _ = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        await model.reloadStorage()
        XCTAssertEqual(model.snapshot?.bookCount, 1)
        await gate.release()
        await old.value
        XCTAssertEqual(model.snapshot?.bookCount, 1, "旧扫描不能覆盖新快照")
        let cancelled = Task { await model.reloadStorage() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertNil(model.refreshError)
        XCTAssertNil(model.loadError)
        XCTAssertEqual(model.snapshot?.bookCount, 1)
    }

    @MainActor
    func testSettingsStorageRefreshPreservesLastValueAndClearsErrorOnRetry() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads()
        let repository = ModuleReviewRepository(base: base, storageReadAttempts: attempts)
        let loader = StorageUsageLoader(repository: repository, fileStore: fixture.fileStore)
        await loader.refresh()
        let value = try XCTUnwrap(loader.totalText)
        let previous = try XCTUnwrap(loader.cached)
        let model = StorageManagementModel(repository: repository, fileStore: fixture.fileStore, loader: loader)
        await attempts.failNextRead()
        await loader.refresh()
        XCTAssertNotNil(loader.refreshError)
        XCTAssertEqual(model.refreshError, loader.refreshError)
        XCTAssertEqual(loader.totalText, value)
        XCTAssertEqual(loader.cached, previous)

        await loader.refresh()
        XCTAssertNil(loader.refreshError, "容量不变也应清除失败提示")
        XCTAssertNil(model.refreshError)
        let cancelled = Task { await loader.refresh() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertNil(loader.refreshError)
        XCTAssertEqual(loader.totalText, value)
        let reads = await attempts.count
        XCTAssertEqual(reads, 3)
    }

    @MainActor
    func testStorageDiscardsScanThatReadShelfBeforeDeletion() async throws {
        let fixture = try makeFileBackedBookFixture()
        let store = fixture.fileStore
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: store, libraryRepository: base)
            .importFixture(from: store.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let attempts = StartupSettingsReads()
        let repository = ModuleReviewRepository(base: base, storageReadGate: gate, storageReadAttempts: attempts)
        let loader = StorageUsageLoader(repository: repository, fileStore: store)
        let model = StorageManagementModel(repository: repository, fileStore: store, loader: loader)
        let old = Task { await loader.refresh() }
        try await waitForReviewGate(gate)
        try await model.deleteBook(book)
        try await waitForImportUI { loader.cached?.bookCount == 0 }
        await gate.release()
        await old.value
        let fresh = try await StorageUsageScanner.snapshot(fileStore: store, books: [], groups: [])
        XCTAssertEqual(loader.cached, fresh)
        XCTAssertNil(loader.refreshError)
        let reads = await attempts.count
        XCTAssertEqual(reads, 2)
    }

    @MainActor
    func testStorageDefersScansUntilOverlappingShelfAndDetailDeletionsFinish() async throws {
        let fixture = try makeFileBackedBookFixture()
        let store = fixture.fileStore
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: store, libraryRepository: base)
        let removed = try await service.importFixture(from: store.contentURL(for: fixture.book.id))
        let source = store.applicationSupportURL.appendingPathComponent("回滚.txt")
        try Data("第二本书的正文".utf8).write(to: source)
        let kept = try await service.importFixture(from: source)
        let shelfGate = ModuleReviewGate()
        let detailGate = ModuleReviewGate()
        addTeardownBlock { await shelfGate.release(); await detailGate.release() }
        let reads = StartupSettingsReads()
        let shelf = LibraryViewModel()
        await shelf.loadBooks(repository: base, scope: .all)
        let loader = shelf.storageUsage(repository: ModuleReviewRepository(base: base, storageReadAttempts: reads), fileStore: store)
        let first = try await loader.load()
        let model = StorageManagementModel(repository: ModuleReviewRepository(base: base, deletionGate: detailGate),
                                           fileStore: store, loader: loader)
        shelf.deleteBooks(PendingBookDeletion(ids: [removed.id], revision: shelf.scopeRevision),
                          repository: ModuleReviewRepository(base: base, deletionGate: shelfGate), fileStore: store)
        try await waitForReviewGate(shelfGate)
        let deletion = Task { try await model.deleteBook(kept) }
        try await waitForReviewGate(detailGate)
        // 新文件只有补扫后才能出现，不能让纯增量扣减碰巧等于完整扫描。
        try Data(repeating: 1, count: 32_768).write(to: store.applicationSupportURL.appendingPathComponent("新增文件"))
        await loader.refresh()
        XCTAssertNil(loader.refreshError)
        XCTAssertEqual(loader.cached, first, "暂存正文不能被发布为索引缓存")
        await shelfGate.release()
        try await waitForImportUI { !shelf.isMutating }
        XCTAssertEqual(loader.cached?.books.map(\.id), [kept.id])
        let during = await reads.count
        XCTAssertEqual(during, 1, "另一批仍在暂存，不能抢先补扫")
        deletion.cancel()
        await detailGate.release()
        do { try await deletion.value; XCTFail("取消的删除应回滚") }
        catch is CancellationError {}

        let books = try await base.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        let expected = try await StorageUsageScanner.snapshot(fileStore: store, books: books, groups: [])
        try await waitForImportUI { loader.cached == expected }
        XCTAssertGreaterThan(expected.books.first?.bytes ?? 0, 0)
        XCTAssertEqual(model.snapshot, expected)
        let after = await reads.count
        XCTAssertEqual(after, 2)
    }

    @MainActor
    func testStorageDeletionLocksReentryAndRemovesRowOnlyAfterCommit() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, deletionGate: gate)
        let model = StorageManagementModel(repository: delayed, fileStore: fixture.fileStore)
        await model.reloadStorage()
        let deleting = Task { try await model.deleteBook(book) }
        try await waitForReviewGate(gate)
        XCTAssertTrue(model.isDeleting)
        XCTAssertEqual(model.snapshot?.bookCount, 1)
        do { try await model.deleteBook(book); XCTFail("删除中不得重复进入") }
        catch is CancellationError { }
        await gate.release()
        try await deleting.value
        XCTAssertFalse(model.isDeleting)
        XCTAssertEqual(model.snapshot?.bookCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.fileStore.contentURL(for: book.id).path))
    }

    @MainActor
    func testDelayedHistoryDeletionKeepsReopenedBook() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let progress = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 0, globalProgress: 0)
        try await base.saveReadingProgress(progress, openedAt: Date())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let model = ReadingHistoryModel(repository: ModuleReviewRepository(base: base, historyDeleteGate: gate))
        await model.reload()
        let previous = try XCTUnwrap(model.items.first)
        model.delete(previous)
        try await waitForReviewGate(gate)
        try await base.saveReadingProgress(progress, openedAt: Date())
        await gate.release()
        await model.waitForPendingMutations()
        let current = try await base.fetchReadingHistory(limit: 2)
        XCTAssertEqual(current.count, 1)
        XCTAssertNotEqual(current.first?.id, previous.id)
        XCTAssertEqual(model.items, current)
    }

    @MainActor
    func testHistoryDeleteFailureCannotRestoreRowsAfterClear() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        try await repository.markBookOpened(id: book.id, at: Date())
        let secondSource = fixture.fileStore.contentURL(for: fixture.book.id).deletingLastPathComponent().appendingPathComponent("另一本.txt")
        try "第一章\n另一本书的正文。".write(to: secondSource, atomically: true, encoding: .utf8)
        let secondBook = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository).importFixture(from: secondSource)
        try await repository.markBookOpened(id: secondBook.id, at: Date())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, historyDeleteGate: gate, failsHistoryDelete: true)
        let model = ReadingHistoryModel(repository: delayed)
        await model.reload()
        XCTAssertEqual(model.items.count, 2)
        let item = try XCTUnwrap(model.items.first)
        model.delete(item)
        try await waitForReviewGate(gate)
        model.clear()
        await gate.release()
        await model.waitForPendingMutations()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertNotNil(model.errorMessage)
        let history = try await repository.fetchReadingHistory(limit: 30)
        XCTAssertTrue(history.isEmpty)
    }

    @MainActor
    func testHistoryFirstLoadFailureRetriesAndCancellationDoesNotBecomeError() async throws {
        let reads = StartupSettingsReads(failsFirst: true)
        let model = ReadingHistoryModel(repository: ModuleReviewRepository(base: PreviewLibraryRepository(), historyReads: reads))
        await model.reload()
        XCTAssertFalse(model.hasLoadedData)
        XCTAssertFalse(model.isLoading)
        XCTAssertNotNil(model.loadError)
        XCTAssertNil(model.errorMessage)
        await model.reload()
        XCTAssertTrue(model.hasLoadedData)
        XCTAssertNil(model.loadError)
        let cancelled = ReadingHistoryModel(repository: ModuleReviewRepository(base: PreviewLibraryRepository(), cancelsHistoryRead: true))
        await cancelled.reload()
        XCTAssertFalse(cancelled.hasLoadedData)
        XCTAssertFalse(cancelled.isLoading)
        XCTAssertNil(cancelled.loadError)
        XCTAssertNil(cancelled.errorMessage)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let suspended = ReadingHistoryModel(repository: ModuleReviewRepository(base: PreviewLibraryRepository(), historyReadGate: gate))
        let load = Task { await suspended.reload() }
        try await waitForReviewGate(gate)
        XCTAssertTrue(suspended.isLoading)
        load.cancel()
        await gate.release()
        await load.value
        XCTAssertFalse(suspended.hasLoadedData, "仓储未抛取消也不能发布离场结果")
        XCTAssertFalse(suspended.isLoading)
        XCTAssertNil(suspended.loadError)
    }

    @MainActor
    func testHistoryRejectsDuplicateDeleteAndClearWhileWritesArePending() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        try await base.markBookOpened(id: book.id, at: Date())
        let deleteGate = ModuleReviewGate()
        let clearGate = ModuleReviewGate()
        addTeardownBlock { await deleteGate.release(); await clearGate.release() }
        let deletes = StartupSettingsReads()
        let clears = StartupSettingsReads()
        let model = ReadingHistoryModel(repository: ModuleReviewRepository(base: base, historyDeleteGate: deleteGate,
            historyClearGate: clearGate, historyClearCalls: clears, historyDeleteCalls: deletes))
        await model.reload()
        let item = try XCTUnwrap(model.items.first)
        model.delete(item)
        model.delete(item)
        try await waitForReviewGate(deleteGate)
        XCTAssertTrue(model.isMutating)
        XCTAssertTrue(model.items.isEmpty, "模型立即删除，表无需等待写库才能完成左滑")
        model.clear()
        model.clear()
        await deleteGate.release()
        try await waitForReviewGate(clearGate)
        XCTAssertTrue(model.isClearing)
        model.delete(item)
        await clearGate.release()
        await model.waitForPendingMutations()
        let deleteCount = await deletes.count
        let clearCount = await clears.count
        XCTAssertEqual(deleteCount, 1)
        XCTAssertEqual(clearCount, 1)
        XCTAssertFalse(model.isMutating)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.hasLoadedData)
    }

    @MainActor
    func testHistoryNativeSwipeCapturesBookAndKeepsTableWhenLastRowIsDeleted() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        try await repository.markBookOpened(id: book.id, at: Date())
        let model = ReadingHistoryModel(repository: repository)
        await model.reload()
        let controller = ReadingHistoryTableController()
        func render() {
            UIView.performWithoutAnimation {
                controller.render(items: model.items, isClearing: model.isClearing, onOpenBook: { _ in }, onDelete: { model.delete($0) })
                controller.tableView.layoutIfNeeded()
            }
        }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        render()
        let table = try XCTUnwrap(controller.tableView)
        let configuration = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: IndexPath(row: 0, section: 0)))
        XCTAssertTrue(configuration.performsFirstActionWithFullSwipe)
        let action = try XCTUnwrap(configuration.actions.first)
        XCTAssertEqual(action.style, .destructive)
        XCTAssertEqual(action.backgroundColor, .systemRed)
        XCTAssertNil(action.image)
        action.handler(action, UIView()) { XCTAssertTrue($0) }
        XCTAssertTrue(model.items.isEmpty, "无需等待数据库即可完成滑动删除")
        XCTAssertEqual(table.numberOfRows(inSection: 0), 0, "原生动作内已同步删行，无需桥接再触发一次折叠")
        render()
        XCTAssertTrue(controller.tableView === table)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 0)
        await model.waitForPendingMutations()
        render()
        action.handler(action, UIView()) { XCTAssertFalse($0) }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 0)
    }

    @MainActor
    func testHistoryLongTitleIsDisplayOnlyAndLeavesTimeVisibleOnNarrowScreen() throws {
        var book = makeBookFixture().book
        book.title = String(repeating: "超长小说书名🙂", count: 12)
        let item = ReadingHistoryItem(id: UUID(), book: book, readAt: Date())
        let cell = ReadingHistoryCell(style: .default, reuseIdentifier: nil)
        cell.configure(item: item, dateText: "3分钟前")
        cell.frame = CGRect(x: 0, y: 0, width: 320, height: 60)
        cell.setNeedsLayout()
        cell.layoutIfNeeded()
        let labels = cell.contentView.subviews.compactMap { $0 as? UILabel }
        let title = try XCTUnwrap(labels.first { $0.text?.hasSuffix("…") == true })
        let time = try XCTUnwrap(labels.first { $0.text == "3分钟前" })
        XCTAssertEqual(title.text, String(book.title.prefix(16)) + "…")
        XCTAssertGreaterThan(time.bounds.width, 0)
        XCTAssertLessThanOrEqual(title.frame.maxX + 12, time.frame.minX + 1)
        XCTAssertLessThanOrEqual(time.frame.maxX, cell.contentView.bounds.maxX - 15)
        XCTAssertTrue(cell.accessibilityLabel?.contains(book.title) == true)
        XCTAssertEqual(ReadingHistoryCell.displayTitle("短书名"), "短书名")
    }

    @MainActor
    func testHistorySecondDeleteDuringFailedDeleteRecoveryStillRestoresFirstRow() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        for index in 0..<2 {
            try "第一章\n足迹测试\(index)".write(to: source, atomically: true, encoding: .utf8)
            let book = try await service.importFixture(from: source)
            try await repository.markBookOpened(id: book.id, at: Date())
        }
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, historyReads: StartupSettingsReads(),
            historyRecoveryGate: gate, historyDeleteCalls: StartupSettingsReads(failsFirst: true))
        let model = ReadingHistoryModel(repository: delayed)
        await model.reload()
        let first = try XCTUnwrap(model.items.first)
        let second = try XCTUnwrap(model.items.last)
        XCTAssertNotEqual(first.book.id, second.book.id)
        model.delete(first)
        try await waitForReviewGate(gate)
        model.delete(second)
        await gate.release()
        await model.waitForPendingMutations()
        XCTAssertEqual(model.items.map(\.book.id), [first.book.id])
        XCTAssertFalse(model.isMutating)
        XCTAssertNil(model.loadError)
    }

    @MainActor
    func testHistoryOptimisticDeleteFailureRestoresOnlyDatabaseState() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        try await repository.markBookOpened(id: book.id, at: Date())
        let model = ReadingHistoryModel(repository: ModuleReviewRepository(base: repository, failsHistoryDelete: true))
        await model.reload()
        let item = try XCTUnwrap(model.items.first)
        model.delete(item)
        XCTAssertTrue(model.items.isEmpty)
        await model.waitForPendingMutations()
        XCTAssertEqual(model.items.map(\.book.id), [book.id])
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isMutating)
    }

    @MainActor
    func testIndependentLibraryPagesUseSystemBackAndAllowEdgeSwipe() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let screens: [(String, AnyView)] = [
            ("设置", AnyView(LibrarySettingsPage(repository: repository, statisticsStore: ReadingStatisticsStore(repository: repository),
                fileStore: fixture.fileStore,
                storageLoader: StorageUsageLoader(repository: repository, fileStore: fixture.fileStore),
                settings: .constant(.default), onOpenBook: { _ in }, onLibraryChanged: {}))),
            ("阅读设置", AnyView(GlobalReaderSettingsPage(repository: repository))),
            ("存储管理", AnyView(StorageManagementPage(repository: repository, fileStore: fixture.fileStore,
                                                    onOpenBook: { _ in }, onLibraryChanged: {}))),
            ("标签", AnyView(LibraryTagsPage(repository: repository, sortOrder: .lastReadAt, onOpenBook: { _ in }))),
            ("标签选择", AnyView(BookTagPickerPage(repository: repository, selection: BookTagSelection()))),
            ("足迹", AnyView(ReadingHistoryPage(repository: repository, onOpenBook: { _ in }))),
            ("分组", AnyView(LibraryGroupsPage(repository: repository, onGroupsChanged: { _ in }))),
            ("随机抽取", AnyView(RandomBookPickerPage(repository: repository, onOpenBook: { _ in }))),
            ("统计", AnyView(RandomPickerStatsPage(books: [], pickerState: .default, onOpenBook: { _ in }))),
            ("书架视图", AnyView(SettingsViewModePage(selection: .constant(.list)))),
            ("关于", AnyView(SettingsAboutPage())),
            ("搜索", AnyView(GlobalBookSearchView(repository: repository, sortOrder: .lastReadAt, onOpenBook: { _ in }))),
            ("导入编辑", AnyView(ImportBookEditPage(preview: ImportBookPreview(sourceURL: fixture.fileStore.contentURL(for: fixture.book.id),
                                                                             fileName: "测试.txt", title: "测试"),
                                                 importService: service, repository: repository, onCommitted: {}, onImported: {}, onOpenExistingBook: { _ in })))
        ]
        func descendants(_ controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap { descendants($0) }
        }
        for (name, screen) in screens {
            let state = LibraryDrawerNavigationTestState()
            let root = UIHostingController(rootView: NativeLibraryReturnTestPage(state: state, screen: screen))
            let window = makeTestWindow(frame: UIScreen.main.bounds)
            window.rootViewController = root
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            try await waitForImportUI {
                descendants(root).compactMap { $0 as? UINavigationController }
                    .contains { $0.delegate is LibraryNavigationTransitions && $0.view.window != nil }
            }
            let navigation = try XCTUnwrap(descendants(root).compactMap { $0 as? UINavigationController }.first)
            let gesture = try XCTUnwrap(navigation.interactivePopGestureRecognizer)
            let transitions = try XCTUnwrap(navigation.delegate as? LibraryNavigationTransitions)
            let systemDelegate = gesture.delegate
            let shelf = try XCTUnwrap(navigation.viewControllers.first)
            XCTAssertEqual(shelf.navigationItem.backButtonTitle, NSLocalizedString("common.back", comment: ""))
            XCTAssertFalse(transitions.gestureRecognizerShouldBegin(gesture), "书架根页不能侧滑出空导航栈")
            state.isActive = true
            try await waitForImportUI { navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil }
            let top = try XCTUnwrap(navigation.topViewController)
            XCTAssertFalse(top.navigationItem.hidesBackButton, name)
            XCTAssertTrue(top.navigationItem.leftBarButtonItems?.isEmpty != false, "\(name)不能用左工具栏替换系统返回")
            XCTAssertNotNil(navigation.navigationBar.backItem, name)
            XCTAssertFalse(navigation.isNavigationBarHidden, name)
            XCTAssertTrue(gesture.isEnabled, name)
            XCTAssertTrue(navigation.interactivePopGestureRecognizer === gesture, "\(name)必须复用系统识别器")
            XCTAssertTrue(gesture.delegate === transitions, "\(name)需要接入共用的侧滑启动判断")
            XCTAssertTrue(gesture.delegate?.gestureRecognizerShouldBegin?(gesture) == true, "\(name)侧滑必须允许启动")
            if name == "设置" || name == "随机抽取" {
                let nested: UIViewController = name == "设置"
                    ? UIHostingController(rootView: SettingsViewModePage(selection: .constant(.list)))
                    : UIHostingController(rootView: RandomPickerStatsPage(books: [], pickerState: .default, onOpenBook: { _ in }))
                navigation.pushViewController(nested, animated: true)
                try await waitForImportUI { navigation.topViewController === nested && navigation.transitionCoordinator == nil }
                let expectedBackTitle = NSLocalizedString(name == "设置" ? "settings.title" : "randomPicker.title", comment: "")
                let backItem = try XCTUnwrap(navigation.navigationBar.backItem)
                XCTAssertEqual(backItem.backButtonTitle ?? backItem.title, expectedBackTitle,
                               "二级页面返回文字应继续由上一页标题决定")
                XCTAssertTrue(gesture.delegate?.gestureRecognizerShouldBegin?(gesture) == true, "二级页面也必须允许侧滑")
                navigation.popViewController(animated: true)
                try await waitForImportUI { navigation.topViewController === top && navigation.transitionCoordinator == nil }
            }
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.viewControllers.count == 1 && navigation.transitionCoordinator == nil }
            XCTAssertTrue(gesture.delegate === systemDelegate, "回到书架后交还原代理")
            XCTAssertFalse(transitions.gestureRecognizerShouldBegin(gesture))
        }
    }

    @MainActor
    func testSettingsSiblingLabelRemainsReadableWhenNavigationRowIsDisabled() async throws {
        func darkPixelCount(in view: UIView) throws -> Int {
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { context in
                view.layer.render(in: context.cgContext)
            }
            let cgImage = try XCTUnwrap(image.cgImage)
            let width = cgImage.width
            let height = cgImage.height
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            try rgba.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: height,
                                                     bitsPerComponent: 8, bytesPerRow: width * 4,
                                                     space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            }
            return stride(from: 0, to: rgba.count, by: 4).filter {
                rgba[$0] < 60 && rgba[$0 + 1] < 60 && rgba[$0 + 2] < 60 && rgba[$0 + 3] > 240
            }.count
        }
        func render(disabled: Bool) async throws -> Int {
            let host = UIHostingController(rootView: NavigationView {
                LibraryGroupedList {
                    SettingsNavigationRow {
                        Text("目标页")
                    } label: {
                        SettingsListRow(title: "settings.sortOrder", value: "common.back")
                    }
                    .disabled(disabled)
                }
                .navigationBarHidden(true)
            }.navigationViewStyle(.stack))
            host.overrideUserInterfaceStyle = .light
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 200))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            try await Task.sleep(nanoseconds: 200_000_000)
            host.view.layoutIfNeeded()
            return try darkPixelCount(in: host.view)
        }
        let normal = try await render(disabled: false)
        let disabled = try await render(disabled: true)
        XCTAssertGreaterThan(normal, 100)
        XCTAssertEqual(Double(disabled), Double(normal), accuracy: Double(normal) * 0.08,
                       "并列可见内容保持可读，透明 NavigationLink 继续遵守禁用状态")
    }

    @MainActor
    func testSettingsNavigationLabelKeepsContrastDuringInteractiveReturn() async throws {
        func darkPixelCount(in view: UIView) throws -> Int {
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { context in
                view.layer.render(in: context.cgContext)
            }
            let cgImage = try XCTUnwrap(image.cgImage)
            let width = cgImage.width
            let height = cgImage.height
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            try rgba.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: height,
                                                     bitsPerComponent: 8, bytesPerRow: width * 4,
                                                     space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            }
            return stride(from: 0, to: rgba.count, by: 4).filter {
                rgba[$0] < 60 && rgba[$0 + 1] < 60 && rgba[$0 + 2] < 60 && rgba[$0 + 3] > 240
            }.count
        }
        let state = LibraryDrawerNavigationTestState()
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let root = UIHostingController(rootView: SettingsNavigationReturnTestPage(state: state, repository: repository,
            fileStore: fixture.fileStore, loader: StorageUsageLoader(repository: repository, fileStore: fixture.fileStore)))
        root.overrideUserInterfaceStyle = .light
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 667))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func descendants(_ controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap { descendants($0) }
        }
        try await waitForImportUI { descendants(root).contains { $0 is UINavigationController } }
        let navigation = try XCTUnwrap(descendants(root).compactMap { $0 as? UINavigationController }.first)
        state.isActive = true
        try await waitForImportUI { navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil }
        let page = try XCTUnwrap(navigation.topViewController)
        try await Task.sleep(nanoseconds: 200_000_000)
        let before = try darkPixelCount(in: page.view)
        XCTAssertGreaterThan(before, 100)
        let driver = ReaderAuxiliaryReturnTestDriver()
        let originalDelegate = navigation.delegate
        driver.previousDelegate = originalDelegate
        navigation.delegate = driver
        defer { navigation.delegate = originalDelegate }
        for cancel in [true, false] {
            driver.interaction = UIPercentDrivenInteractiveTransition()
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
            driver.interaction?.update(0.3)
            try await Task.sleep(nanoseconds: 50_000_000)
            let during = try darkPixelCount(in: page.view)
            let screenshot = XCTAttachment(image: UIGraphicsImageRenderer(bounds: page.view.bounds).image { context in
                page.view.layer.render(in: context.cgContext)
            })
            screenshot.name = "settings_native_rows_\(cancel ? "cancel" : "finish")"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            XCTAssertEqual(Double(during), Double(before), accuracy: Double(before) * 0.08,
                           "交互式返回期间可见设置行不能变灰")
            if cancel { driver.interaction?.cancel() }
            else { driver.interaction?.finish() }
            try await waitForImportUI { navigation.transitionCoordinator == nil }
            XCTAssertEqual(navigation.viewControllers.count, cancel ? 2 : 1)
            driver.interaction = nil
        }
    }

    @MainActor
    func testSharedTouchAreaEditorSavesOnlyWhenRemovedAndOnlyOnce() async throws {
        var saves: [ReaderSettings] = []
        let state = LibraryDrawerNavigationTestState()
        state.isActive = true
        let expected = ReaderSettings(touchAreaMap: [.nextPage, .none, .previousPage, .menu, .nextPage, .none, .previousPage, .menu, .nextPage])
        let root = UIHostingController(rootView: TouchAreaEditorLifetimeTestPage(state: state, settings: expected, onSave: { saves.append($0) }))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func descendants(_ controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap { descendants($0) }
        }
        try await waitForImportUI { descendants(root).contains { $0 is ReaderPageTouchAreasViewController } }
        let editor = try XCTUnwrap(descendants(root).compactMap { $0 as? ReaderPageTouchAreasViewController }.first)
        // 子控制器会经历可取消的离场，只有真正移出 SwiftUI 视图树才提交。
        editor.beginAppearanceTransition(false, animated: false)
        editor.endAppearanceTransition()
        editor.beginAppearanceTransition(true, animated: false)
        editor.endAppearanceTransition()
        XCTAssertTrue(saves.isEmpty)
        state.isActive = false
        try await waitForImportUI { saves.count == 1 }
        XCTAssertEqual(saves.first?.touchAreaMap, expected.touchAreaMap)
        editor.saveSettingsIfNeeded()
        XCTAssertEqual(saves.count, 1, "显式退出与拆卸不能重复提交")
    }

    @MainActor
    func testBookSearchDebouncesInputAndRejectsStaleResultAfterNewQuery() async throws {
        let requests = BookSearchRequests()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: PreviewLibraryRepository(), searchRequests: requests,
            delayedSearchKeyword: "旧查询", bookSearchGate: gate)
        let model = GlobalBookSearchModel(repository: repository, sortOrder: .lastReadAt)
        model.changeKeyword("d")
        model.changeKeyword("do")
        model.changeKeyword("douluo")
        XCTAssertTrue(model.isSearching)
        XCTAssertNil(model.settledKeyword, "查询完成前不能显示未找到")
        try await waitForImportUI { model.settledKeyword == "douluo" }
        let firstRequests = await requests.values
        XCTAssertEqual(firstRequests, ["douluo"])
        model.submit()
        await model.waitForPendingHistory()
        let sameRequests = await requests.values
        XCTAssertEqual(sameRequests, firstRequests)
        XCTAssertEqual(model.settledKeyword, "douluo")
        model.changeKeyword("旧查询")
        model.submit()
        try await waitForReviewGate(gate)
        model.changeKeyword("新查询")
        try await waitForImportUI { model.settledKeyword == "新查询" }
        await gate.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.settledKeyword, "新查询")
        XCTAssertFalse(model.isSearching)
        model.changeKeyword("离场前的输入")
        model.stopSearching()
        try await Task.sleep(nanoseconds: 180_000_000)
        let finalRequests = await requests.values
        XCTAssertFalse(finalRequests.contains("离场前的输入"))
        model.changeKeyword("")
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertNil(model.settledKeyword)
    }

    @MainActor
    func testSearchHistoryClearOrdersWritesFromPreviousScreen() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let old = GlobalBookSearchModel(repository: ModuleReviewRepository(base: base, searchHistoryGate: gate),
                                        sortOrder: .lastReadAt)
        old.selectHistory("先前搜索")
        try await waitForReviewGate(gate)
        old.stopSearching()
        let next = GlobalBookSearchModel(repository: GRDBLibraryRepository(database: base.database),
                                         sortOrder: .lastReadAt)
        next.clearHistory()
        await gate.release()
        await next.waitForPendingHistory()
        let rows = try await base.fetchSearchHistory()
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(next.historyItems.isEmpty)
    }

    @MainActor
    func testSearchHistoryFailureOrDelayedWriteDoesNotBlockBookSearch() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, searchHistoryGate: gate, failsSearchHistorySave: true)
        let model = GlobalBookSearchModel(repository: delayed, sortOrder: .lastReadAt)
        model.changeKeyword(book.title)
        model.submit()
        try await waitForReviewGate(gate)
        try await waitForImportUI { model.hasCurrentResults }
        XCTAssertEqual(model.results.map(\.id), [book.id])
        XCTAssertNil(model.errorMessage)
        await gate.release()
        await model.waitForPendingHistory()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.results.map(\.id), [book.id])
    }

    @MainActor
    func testOpeningLiveSearchResultSavesSelectedTitleAfterLeavingAndClearIsOrdered() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id),
                metadata: ImportBookMetadata(title: "斗罗大陆", author: nil, intro: nil))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, searchHistoryGate: gate)
        let model = GlobalBookSearchModel(repository: repository, sortOrder: .lastReadAt)
        let query = "dldl"
        model.changeKeyword(query)
        try await waitForImportUI { model.hasCurrentResults }
        model.recordResultOpening(book)
        try await waitForReviewGate(gate)
        model.stopSearching()
        await gate.release()
        await model.waitForPendingHistory()
        let saved = try await base.fetchSearchHistory()
        XCTAssertEqual(saved.map(\.keyword), [book.title])
        XCTAssertFalse(saved.contains { $0.keyword == query })
        model.changeKeyword("另一个关键词")
        model.recordResultOpening(book)
        await model.waitForPendingHistory()
        let unchanged = try await base.fetchSearchHistory()
        let historySaves = await gate.entries
        XCTAssertEqual(historySaves, 1, "旧结果失效后不能再写入一次相同书名")
        XCTAssertEqual(unchanged.map(\.keyword), [book.title])
        model.submit()
        model.clearHistory()
        await model.waitForPendingHistory()
        let cleared = try await base.fetchSearchHistory()
        XCTAssertTrue(cleared.isEmpty)
    }

    @MainActor
    func testBookSearchTextFieldPreservesMarkedTextAndCancelsPendingFocus() async throws {
        var draft = ""
        var submittedKeywords: [String] = []
        let controller = UIHostingController(rootView: BookSearchBar(
            text: Binding(get: { draft }, set: { draft = $0 }), focusToken: 0,
            isActive: true, cancelFocus: {}, onSubmit: { submittedKeywords.append(draft) })
            .fixedSize(horizontal: false, vertical: true))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { controller.view.endEditing(true); window.isHidden = true; window.rootViewController = nil }
        func fields(_ view: UIView) -> [ReaderSearchBar] {
            (view as? ReaderSearchBar).map { [$0] } ?? view.subviews.flatMap { fields($0) }
        }
        try await waitForImportUI { !fields(controller.view).isEmpty }
        let bar = try XCTUnwrap(fields(controller.view).first)
        let field = bar.searchTextField
        let coordinator = try XCTUnwrap(bar.delegate as? BookSearchBar.Coordinator)
        XCTAssertEqual(field.clearButtonMode, .whileEditing)
        XCTAssertEqual(bar.searchFieldBackgroundImage(for: .normal)?.size.height, SearchFieldStyle.height)
        XCTAssertTrue(field.adjustsFontForContentSizeCategory)
        XCTAssertEqual(field.tintColor, UIColor(named: "AccentColor"))
        controller.view.layoutIfNeeded()
        bar.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(field.bounds.height, SearchFieldStyle.height - 1)
        coordinator.requestFocus(bar)
        try await waitForImportUI { field.isFirstResponder }
        field.setMarkedText("nvdi", selectedRange: NSRange(location: 4, length: 0))
        XCTAssertNotNil(field.markedTextRange)
        coordinator.searchBar(bar, textDidChange: field.text ?? "")
        coordinator.synchronize("历史加载导致重绘", into: bar)
        XCTAssertEqual(field.text, "nvdi")
        XCTAssertEqual(draft, "")
        coordinator.searchBarSearchButtonClicked(bar)
        XCTAssertNil(field.markedTextRange)
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertEqual(draft, "nvdi")
        XCTAssertEqual(submittedKeywords, ["nvdi"], "组字中直接按搜索也必须先同步关键词再提交")
        XCTAssertTrue(field.becomeFirstResponder())
        field.text = "女帝"
        coordinator.searchBar(bar, textDidChange: field.text ?? "")
        XCTAssertEqual(draft, "女帝")
        coordinator.searchBarSearchButtonClicked(bar)
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertEqual(submittedKeywords, ["nvdi", "女帝"])
        XCTAssertTrue(field.becomeFirstResponder())
        coordinator.searchBarTextDidBeginEditing(bar)
        XCTAssertTrue(bar.showsCancelButton)
        bar.text = ""
        coordinator.searchBar(bar, textDidChange: "")
        XCTAssertEqual(draft, "")
        XCTAssertTrue(field.isFirstResponder)
        XCTAssertFalse(bar.showsCancelButton)
        bar.text = "不记录"
        coordinator.searchBar(bar, textDidChange: "不记录")
        coordinator.searchBarCancelButtonClicked(bar)
        XCTAssertEqual(draft, "")
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertFalse(bar.showsCancelButton)
        XCTAssertEqual(submittedKeywords, ["nvdi", "女帝"])
        coordinator.requestFocus(bar)
        coordinator.stopEditing(bar)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(field.isFirstResponder, "离场后不得被队列内的聚焦回调唤起")
    }

    @MainActor
    func testNativeGroupLongPressDropPreservesRowsAndAutomaticallySavesOrder() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        for name in ["A", "B", "C"] { _ = try await repository.createGroup(name: name) }
        let events = GroupWriteEvents()
        let model = LibraryGroupsModel(repository: ModuleReviewRepository(base: repository, groupWriteEvents: events), onGroupsChanged: { _ in })
        await model.load()
        let original = model.groups
        let controller = LibraryGroupsTableController(model: model)
        var requestedDeletion: BookGroup?
        func render() {
            UIView.performWithoutAnimation {
                controller.render(onRename: { _ in }, onDelete: { requestedDeletion = $0 })
                controller.tableView.layoutIfNeeded()
            }
        }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        render()
        let table = try XCTUnwrap(controller.tableView)
        let firstPath = IndexPath(row: 0, section: 1)
        let lastPath = IndexPath(row: 2, section: 1)
        let firstCell = try XCTUnwrap(table.cellForRow(at: firstPath))
        let ungrouped = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 0, section: 0)))
        XCTAssertTrue(table.dragInteractionEnabled)
        XCTAssertTrue(table.dragDelegate === controller)
        XCTAssertTrue(table.dropDelegate === controller)
        XCTAssertFalse(table.isEditing)
        XCTAssertFalse(firstCell.showsReorderControl, "不再显示编辑态手柄")
        XCTAssertNil(controller.draggableGroup(at: IndexPath(row: 0, section: 0)))
        XCTAssertEqual(controller.draggableGroup(at: firstPath)?.id, original[0].id)
        XCTAssertEqual(controller.tableView(table, titleForFooterInSection: 1), NSLocalizedString("groups.reorder.hint", comment: ""))
        XCTAssertNil(controller.tableView(table, titleForFooterInSection: 0))
        XCTAssertFalse(controller.moveGroup(id: original[0].id, to: IndexPath(row: 0, section: 0)))
        let actions = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: firstPath))
        let delete = try XCTUnwrap(actions.actions.first)
        XCTAssertEqual(delete.style, .normal)
        XCTAssertEqual(delete.backgroundColor, .systemRed)
        XCTAssertFalse(actions.performsFirstActionWithFullSwipe)
        let beforeDrop = await events.values
        XCTAssertTrue(beforeDrop.isEmpty, "开始拖动或拒绝非法落点不能提交排序")
        UIView.performWithoutAnimation {
            XCTAssertTrue(controller.moveGroup(id: original[0].id, to: lastPath))
            table.layoutIfNeeded()
        }
        XCTAssertEqual(model.groups.map(\.id), [original[1].id, original[2].id, original[0].id])
        render()
        XCTAssertTrue(table.cellForRow(at: lastPath) === firstCell, "放下后同步更新不能刷新可见行")
        XCTAssertTrue(table.cellForRow(at: IndexPath(row: 0, section: 0)) === ungrouped)
        await model.waitForPendingWrites()
        render()
        let persisted = try await repository.fetchGroups()
        XCTAssertEqual(persisted.map(\.id), model.groups.map(\.id), "放下后无需完成按钮即可保存")
        XCTAssertTrue(table.cellForRow(at: lastPath) === firstCell, "排序落盘不应重新加载行")
        XCTAssertTrue(controller.moveGroup(id: original[0].id, to: lastPath))
        await model.waitForPendingWrites()
        let afterNoOp = await events.values
        XCTAssertEqual(afterNoOp, ["reorder"], "原位放下不重复写库")
        // 动作捕获的是拖动前的 A，即使行号变化也不能误删现在位于首行的 B。
        delete.handler(delete, UIView()) { XCTAssertTrue($0) }
        XCTAssertEqual(requestedDeletion?.id, original[0].id)
        XCTAssertEqual(model.groups.count, 3, "弹确认前不删除数据或可见行")
        XCTAssertEqual(table.numberOfRows(inSection: 1), 3)
        UIView.performWithoutAnimation {
            XCTAssertTrue(controller.moveGroup(id: original[0].id, to: firstPath))
            table.layoutIfNeeded()
        }
        await model.waitForPendingWrites()
        render()
        let reversed = try await repository.fetchGroups()
        XCTAssertEqual(reversed.map(\.id), original.map(\.id), "向上拖回也按目标行保存")
        XCTAssertTrue(table.cellForRow(at: firstPath) === firstCell)
    }

    @MainActor
    func testFirstAndLastGroupUseFadeInsteadOfHorizontalAutomaticAnimation() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let model = LibraryGroupsModel(repository: repository, initialSnapshot: ([], LibraryCounts()), onGroupsChanged: { _ in })
        let controller = GroupAnimationTestController(model: model)
        controller.loadViewIfNeeded()
        let table = try XCTUnwrap(controller.tableView as? GroupAnimationTestTable)
        controller.render(onRename: { _ in }, onDelete: { _ in })
        model.saveName("首个分组", groupID: nil)
        await model.waitForPendingWrites()
        UIView.performWithoutAnimation { controller.render(onRename: { _ in }, onDelete: { _ in }) }
        let expected: UITableView.RowAnimation = UIAccessibility.isReduceMotionEnabled ? .none : .fade
        XCTAssertEqual(table.insertAnimations, [expected])
        XCTAssertEqual(table.deleteAnimations, [expected])
        let group = try XCTUnwrap(model.groups.first)
        model.delete(group)
        await model.waitForPendingWrites()
        UIView.performWithoutAnimation { controller.render(onRename: { _ in }, onDelete: { _ in }) }
        XCTAssertEqual(table.insertAnimations, [expected, expected])
        XCTAssertEqual(table.deleteAnimations, [expected, expected])
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
    }

    @MainActor
    func testDeletingFirstOfSeveralGroupsNeverUsesUpwardRowAnimation() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let first = try await repository.createGroup(name: "第一行")
        _ = try await repository.createGroup(name: "第二行")
        let model = LibraryGroupsModel(repository: repository, onGroupsChanged: { _ in })
        await model.load()
        let controller = GroupAnimationTestController(model: model)
        controller.loadViewIfNeeded()
        let table = try XCTUnwrap(controller.tableView as? GroupAnimationTestTable)
        controller.render(onRename: { _ in }, onDelete: { _ in })
        model.delete(first)
        await model.waitForPendingWrites()
        UIView.performWithoutAnimation { controller.render(onRename: { _ in }, onDelete: { _ in }) }
        let expected: UITableView.RowAnimation = UIAccessibility.isReduceMotionEnabled ? .none : .fade
        XCTAssertEqual(table.deleteAnimations.last, expected)
        XCTAssertFalse(table.deleteAnimations.contains(.top))
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
    }

    @MainActor
    func testNativeGroupInsertRenameAndDeleteKeepOtherRowsAndHandleEmptyPlaceholder() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let model = LibraryGroupsModel(repository: repository, onGroupsChanged: { _ in })
        await model.load()
        let controller = LibraryGroupsTableController(model: model)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func render() {
            UIView.performWithoutAnimation {
                controller.render(onRename: { _ in }, onDelete: { _ in })
                controller.tableView.layoutIfNeeded()
            }
        }
        render()
        let table = try XCTUnwrap(controller.tableView)
        let firstPath = IndexPath(row: 0, section: 1)
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
        XCTAssertEqual(table.cellForRow(at: firstPath)?.textLabel?.text, NSLocalizedString("groups.empty.message", comment: ""))
        model.saveName("A", groupID: nil)
        await model.waitForPendingWrites()
        render()
        let first = try XCTUnwrap(table.cellForRow(at: firstPath))
        XCTAssertEqual(first.textLabel?.text, "A")
        let firstGroup = try XCTUnwrap(model.groups.first)
        XCTAssertNotNil(first.backgroundConfiguration, "分组背景由系统状态配置负责，不能用整块 cell 底色覆盖")
        model.saveName("B", groupID: nil)
        await model.waitForPendingWrites()
        render()
        XCTAssertEqual(table.numberOfRows(inSection: 1), 2)
        XCTAssertTrue(table.cellForRow(at: firstPath) === first, "新增只插入新行，已有行不重建")
        let secondPath = IndexPath(row: 1, section: 1)
        let second = try XCTUnwrap(table.cellForRow(at: secondPath))
        model.saveName("改名后的 A", groupID: firstGroup.id)
        await model.waitForPendingWrites()
        render()
        XCTAssertEqual(first.textLabel?.text, "改名后的 A")
        XCTAssertTrue(table.cellForRow(at: secondPath) === second, "改名不刷新其他行")
        let secondGroup = try XCTUnwrap(model.groups.last)
        model.delete(secondGroup)
        await model.waitForPendingWrites()
        render()
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
        XCTAssertTrue(table.cellForRow(at: firstPath) === first, "删除只移除目标行")
        model.delete(firstGroup)
        await model.waitForPendingWrites()
        render()
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
        XCTAssertEqual(table.cellForRow(at: firstPath)?.textLabel?.text, NSLocalizedString("groups.empty.message", comment: ""))
    }

    @MainActor
    func testGroupPageStartsWithLibrarySnapshotAndRetainsItDuringFailedRefresh() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let first = try await base.createGroup(name: "A")
        let second = try await base.createGroup(name: "B")
        let counts = LibraryCounts(groups: [first.id: 1], ungrouped: 1)
        let attempts = StartupSettingsReads(failsFirst: true)
        let delayed = ModuleReviewRepository(base: base, groupReadAttempts: attempts)
        let model = LibraryGroupsModel(repository: delayed, initialSnapshot: ([first, second], counts),
            onGroupsChanged: { _ in })
        XCTAssertTrue(model.hasLoadedData, "入场前已有完整快照，加号和列表无需等待重查")
        XCTAssertEqual(model.groups.map(\.id), [first.id, second.id])
        XCTAssertEqual(model.groupCounts[first.id], 1)
        XCTAssertEqual(model.ungroupedCount, 1)
        await model.load()
        XCTAssertTrue(model.hasLoadedData)
        XCTAssertNotNil(model.loadError)
        XCTAssertEqual(model.groups.map(\.id), [first.id, second.id])
        XCTAssertEqual(model.groupCounts[first.id], 1, "刷新失败保留入场快照和数量")
        await model.load()
        XCTAssertNil(model.loadError)
        XCTAssertEqual(model.groups.map(\.id), [first.id, second.id])
        XCTAssertTrue(model.groupCounts.isEmpty)
        XCTAssertEqual(model.ungroupedCount, 0, "后台刷新仍应反映数据库最新数据")
    }

    @MainActor
    func testGroupsInitialLoadFailureCanRetryWithoutPublishingPartialCounts() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        _ = try await repository.createGroup(name: "A")
        _ = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let delayed = ModuleReviewRepository(base: repository, groupReadAttempts: StartupSettingsReads(failsFirst: true))
        let model = LibraryGroupsModel(repository: delayed, onGroupsChanged: { _ in })
        await model.load()
        XCTAssertFalse(model.hasLoadedData)
        XCTAssertNotNil(model.loadError)
        XCTAssertTrue(model.groups.isEmpty)
        await model.load()
        XCTAssertTrue(model.hasLoadedData)
        XCTAssertNil(model.loadError)
        XCTAssertEqual(model.groups.map(\.name), ["A"])
        XCTAssertEqual(model.ungroupedCount, 1)
    }

    @MainActor
    func testGroupWritesSerializeSortingCreationRenameAndDeletion() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let a = try await repository.createGroup(name: "A")
        let b = try await repository.createGroup(name: "B")
        _ = try await repository.createGroup(name: "C")
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let events = GroupWriteEvents()
        let delayed = ModuleReviewRepository(base: repository, groupOrderGate: gate, groupWriteEvents: events)
        var changes: [UUID?] = []
        let model = LibraryGroupsModel(repository: delayed, onGroupsChanged: { changes.append($0) })
        await model.load()
        model.move(from: IndexSet(integer: 0), to: 3)
        try await waitForReviewGate(gate)
        model.move(from: IndexSet(integer: 1), to: 0)
        model.saveName("D", groupID: nil)
        model.saveName("重复提交应被忽略", groupID: nil)
        XCTAssertTrue(model.isSaving)
        let blockedEvents = await events.values
        XCTAssertEqual(blockedEvents, ["reorder"], "新建必须等前面的排序写入结束")
        await gate.release()
        await model.waitForPendingWrites()
        XCTAssertEqual(model.groups.map(\.name), ["C", "B", "A", "D"])
        let firstEvents = await events.values
        XCTAssertEqual(firstEvents, ["reorder", "reorder", "create"])
        model.move(from: IndexSet(integer: 0), to: 4)
        model.saveName("改名A", groupID: a.id)
        await model.waitForPendingWrites()
        XCTAssertEqual(model.groups.map(\.name), ["B", "改名A", "D", "C"])
        model.move(from: IndexSet(integer: 0), to: 4)
        model.delete(b)
        await model.waitForPendingWrites()
        XCTAssertEqual(model.groups.map(\.name), ["改名A", "D", "C"])
        XCTAssertEqual(changes.compactMap { $0 }, [b.id])
        XCTAssertFalse(model.isSaving)
        let persisted = try await repository.fetchGroups()
        XCTAssertEqual(persisted.map(\.id), model.groups.map(\.id))
    }

    @MainActor
    func testOlderGroupOrderFailureDoesNotOverwriteLaterQueuedOrder() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        for name in ["A", "B", "C"] { _ = try await repository.createGroup(name: name) }
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, groupOrderGate: gate, groupOrderAttempts: StartupSettingsReads(failsFirst: true))
        let model = LibraryGroupsModel(repository: delayed, onGroupsChanged: { _ in })
        await model.load()
        model.move(from: IndexSet(integer: 0), to: 3)
        try await waitForReviewGate(gate)
        model.move(from: IndexSet(integer: 1), to: 0)
        await gate.release()
        await model.waitForPendingWrites()
        XCTAssertEqual(model.groups.map(\.name), ["C", "B", "A"])
        XCTAssertNotNil(model.errorMessage)
        let persisted = try await repository.fetchGroups()
        XCTAssertEqual(persisted.map(\.id), model.groups.map(\.id))
    }

    @MainActor
    func testSettingsStorageRescansWhenPageAppearsAgain() async throws {
        let fixture = try makeFileBackedBookFixture()
        let reads = LibraryBookReads()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let repository = ModuleReviewRepository(base: base, bookReads: reads)
        let state = LibraryDrawerNavigationTestState()
        state.isActive = true
        let loader = StorageUsageLoader(repository: repository, fileStore: fixture.fileStore)
        let host = UIHostingController(rootView: SettingsStorageLifetimeTestPage(state: state, repository: repository,
            fileStore: fixture.fileStore, loader: loader))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<500 {
            let count = await reads.sorts.count
            if count >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let firstCount = await reads.sorts.count
        XCTAssertEqual(firstCount, 1)
        try await waitForImportUI { loader.totalText != nil }
        let firstText = loader.totalText
        state.isActive = false
        try await waitForImportUI {
            func containsList(_ view: UIView) -> Bool {
                view is UITableView || view is UICollectionView || view.subviews.contains(where: containsList)
            }
            return !containsList(host.view) && loader.cached == nil
        }
        XCTAssertEqual(loader.totalText, firstText)
        state.isActive = true
        XCTAssertEqual(loader.totalText, firstText)
        for _ in 0..<500 {
            let count = await reads.sorts.count
            if count >= 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let secondCount = await reads.sorts.count
        XCTAssertEqual(secondCount, 2)
    }

    @MainActor
    func testGlobalReaderSettingsLoadErrorIsSeparateAndRetryClearsIt() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let reads = StartupSettingsReads(failsFirst: true)
        let repository = ModuleReviewRepository(base: base, readerSettingsReads: reads)
        let model = GlobalReaderSettingsModel(repository: repository)
        await model.load()
        XCTAssertFalse(model.isLoaded)
        XCTAssertFalse(model.isLoading)
        XCTAssertNotNil(model.loadError)
        XCTAssertNil(model.saveError, "加载失败不应触发保存失败弹窗")
        await model.load()
        XCTAssertTrue(model.isLoaded)
        XCTAssertNil(model.loadError)
        XCTAssertNil(model.saveError)
        var next = model.settings
        next.fontSize = 24
        model.change(next)
        await model.waitForPendingSaves()
        let persisted = try await base.fetchReaderSettings()
        XCTAssertEqual(persisted.fontSize, 24)
    }

    @MainActor
    func testLayoutAdjustmentsUseNormalizedBoundsAndExplicitGroups() {
        typealias Adjustment = ReaderV2SettingsPanelView.LayoutAdjustment
        XCTAssertEqual(Set(Adjustment.allCases.filter { $0.group == .body }), Set([
            .bodyKern, .bodyLineSpacing, .bodyParagraphSpacing, .bodyTopMargin, .bodyBottomMargin,
            .bodyLeftMargin, .bodyRightMargin, .bodyFontWeight, .firstLineIndent
        ]))
        XCTAssertEqual(Set(Adjustment.allCases.filter { $0.group == .title }), Set([
            .titleKern, .titleLineSpacing, .titleParagraphSpacing, .titleFontWeight, .titleFontSizeDelta
        ]))
        XCTAssertEqual(Set(Adjustment.allCases.filter { $0.group == .widget }), Set([
            .widgetHorizontalMargin, .widgetBottomMargin, .widgetTitleTopMargin, .widgetTitleLeftMargin
        ]))
        for adjustment in Adjustment.allCases {
            var values = ReaderSettings.LayoutValues.standard
            adjustment.apply(delta: -10_000, to: &values)
            XCTAssertEqual(adjustment.value(in: values), adjustment.range.lowerBound)
            adjustment.apply(delta: -adjustment.step, to: &values)
            XCTAssertEqual(adjustment.value(in: values), adjustment.range.lowerBound)
            adjustment.apply(delta: 10_000, to: &values)
            XCTAssertEqual(adjustment.value(in: values), adjustment.range.upperBound)
            adjustment.apply(delta: adjustment.step, to: &values)
            XCTAssertEqual(adjustment.value(in: values), adjustment.range.upperBound)
        }
    }

    @MainActor
    func testSettingsTouchAreasStatusBarStaysHiddenWhenReturnIsCancelled() async throws {
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        let driver = ReaderAuxiliaryReturnTestDriver()
        navigation.delegate = driver
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { navigation.delegate = nil; window.isHidden = true; window.rootViewController = nil }
        var hidden = false
        let editor = ReaderPageTouchAreasViewController(settings: .default, onClose: {},
            onStatusBarHiddenChange: { hidden = $0 }, onSave: { _ in })
        navigation.pushViewController(editor, animated: false)
        try await waitForImportUI { navigation.topViewController === editor && editor.viewIfLoaded?.window != nil }
        XCTAssertTrue(hidden)
        for cancels in [true, false] {
            driver.interaction = UIPercentDrivenInteractiveTransition()
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
            driver.interaction?.update(0.3)
            XCTAssertTrue(hidden, "侧滑途中不能提前显示状态栏")
            if cancels { driver.interaction?.cancel() } else { driver.interaction?.finish() }
            try await waitForImportUI { navigation.transitionCoordinator == nil }
            XCTAssertEqual(hidden, cancels)
            XCTAssertTrue(navigation.topViewController === (cancels ? editor : root))
            driver.interaction = nil
        }
    }

    @MainActor
    func testReaderTouchAreasHidesOuterStatusBarAndKeepsItHiddenOnCancelledReturn() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        var settings = ReaderSettings.default
        settings.autoHideStatusBar = false
        try await repository.saveReaderSettings(settings)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        var hidden = false
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { hidden = $0 })
        let navigation = UINavigationController(rootViewController: reader)
        let driver = ReaderAuxiliaryReturnTestDriver()
        navigation.delegate = driver
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        let idleTimer = UIApplication.shared.isIdleTimerDisabled
        window.makeKeyAndVisible()
        defer {
            navigation.delegate = nil
            window.isHidden = true
            window.rootViewController = nil
            UIApplication.shared.isIdleTimerDisabled = idleTimer
        }
        try await waitForImportUI {
            reader.view.layoutIfNeeded()
            return reader.children.contains { ($0 as? any ReaderContainerProtocol)?.currentPageModel != nil }
        }
        XCTAssertFalse(hidden)
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        menu.morePageTouchAreasButton.sendActions(for: .touchUpInside)
        try await waitForImportUI {
            navigation.topViewController is ReaderPageTouchAreasViewController && navigation.transitionCoordinator == nil
        }
        let editor = try XCTUnwrap(navigation.topViewController as? ReaderPageTouchAreasViewController)
        XCTAssertTrue(hidden, "阅读页入口也必须通知外层隐藏状态栏")
        XCTAssertTrue(reader.prefersStatusBarHidden)
        XCTAssertTrue(editor.prefersStatusBarHidden)
        for cancels in [true, false] {
            driver.interaction = UIPercentDrivenInteractiveTransition()
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
            driver.interaction?.update(0.3)
            XCTAssertTrue(hidden)
            if cancels { driver.interaction?.cancel() } else { driver.interaction?.finish() }
            try await waitForImportUI { navigation.transitionCoordinator == nil }
            XCTAssertEqual(hidden, cancels, "取消返回继续全屏；完成返回后恢复阅读设置")
            XCTAssertTrue(navigation.topViewController === (cancels ? editor : reader))
            driver.interaction = nil
        }
    }

    @MainActor
    func testDisplayOnlySettingsAvoidBookReloadAndQueuedSortStillReloads() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        func insertBook(_ time: TimeInterval) async throws -> Book {
            let id = UUID()
            return try await base.insertImportedBook(ImportedBookDraft(
                id: id, title: "排序 \(time)", author: nil, intro: nil, fileName: "\(id).txt",
                fileSize: 10, encoding: "utf-8", wordCount: 10, contentHash: id.uuidString, chapters: [],
                importedAt: Date(timeIntervalSince1970: time), sourcePath: "Books/\(id)/content.txt"
            ))
        }
        let first = try await insertBook(100)
        let second = try await insertBook(200)
        try await base.markBookOpened(id: first.id, at: second.importedAt.addingTimeInterval(1))
        let reads = LibraryBookReads()
        let writes = LibrarySettingsWrites()
        let repository = ModuleReviewRepository(base: base, bookReads: reads, librarySettingsWrites: writes)
        let model = LibraryViewModel()
        await model.loadBooks(repository: repository, scope: .all)
        let initialReads = await reads.sorts.count
        XCTAssertEqual(initialReads, 1)
        XCTAssertEqual(model.books.map(\.id), [first.id, second.id])
        var preferences = model.settings
        preferences.appearance = .dark
        preferences.viewMode = .list
        preferences.resumesLastBookOnLaunch.toggle()
        model.updateLibrarySettings(preferences, repository: repository)
        for _ in 0..<500 {
            let count = await writes.count
            if count == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let displayReads = await reads.sorts.count
        XCTAssertEqual(displayReads, initialReads)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, settingsSaveGate: gate, bookReads: reads, librarySettingsWrites: writes)
        preferences.sortOrder = .importedAt
        model.updateLibrarySettings(preferences, repository: delayed)
        try await waitForReviewGate(gate)
        preferences.appearance = .light
        model.updateLibrarySettings(preferences, repository: delayed)
        await gate.release()
        for _ in 0..<500 {
            let sorts = await reads.sorts
            let count = await writes.count
            if count == 3, sorts.count == initialReads + 1, model.snapshot?.sortOrder == .importedAt { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let sorts = await reads.sorts
        XCTAssertEqual(sorts.count, initialReads + 1, "排序只刷新一次当前范围，后续外观修改不能漏掉它")
        XCTAssertEqual(sorts.last, .importedAt)
        XCTAssertEqual(model.books.map(\.id), [second.id, first.id])
        let stored = try await base.fetchLibrarySettings()
        XCTAssertEqual(stored, preferences)
    }

    @MainActor
    func testScopeReadRechecksSortAfterRollbackAndQuickToggleBack() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let group = try await base.createGroup(name: "正在切换的分组")
        func insert(_ time: TimeInterval) async throws -> Book {
            let id = UUID()
            return try await base.insertImportedBook(ImportedBookDraft(
                id: id, title: "分组排序 \(time)", author: nil, intro: nil, fileName: "\(id).txt",
                fileSize: 10, encoding: "utf-8", wordCount: 10, contentHash: id.uuidString, chapters: [],
                importedAt: Date(timeIntervalSince1970: time), sourcePath: "Books/\(id)/content.txt"
            ))
        }
        let first = try await insert(100)
        let second = try await insert(200)
        try await base.moveBooks(ids: [first.id, second.id], to: group.id)
        try await base.markBookOpened(id: first.id, at: Date(timeIntervalSince1970: 300))
        for failSave in [true, false] {
            let model = LibraryViewModel()
            await model.loadBooks(repository: base, scope: .ungrouped)
            let saveGate = ModuleReviewGate()
            let readGate = ModuleReviewGate()
            addTeardownBlock { await saveGate.release(); await readGate.release() }
            let reads = LibraryBookReads()
            let writes = LibrarySettingsWrites()
            let repository = ModuleReviewRepository(base: base, settingsSaveGate: saveGate, bookReads: reads,
                storageReadGate: readGate, librarySettingsWrites: writes, failedLibraryAppearance: failSave ? .system : nil)
            model.updateLibrarySettings(LibrarySettings(sortOrder: .importedAt), repository: repository)
            try await waitForReviewGate(saveGate)
            model.selectScope(.group(group.id), repository: repository)
            try await waitForReviewGate(readGate)
            if !failSave { model.updateLibrarySettings(.default, repository: repository) }
            await saveGate.release()
            if failSave {
                try await waitForImportUI { model.importErrorMessage != nil }
            } else {
                for _ in 0..<500 {
                    let count = await writes.count
                    if count == 2 { break }
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                let count = await writes.count
                XCTAssertEqual(count, 2)
            }
            XCTAssertEqual(model.settings.sortOrder, .lastReadAt)
            await readGate.release()
            try await waitForImportUI { !model.isChangingScope }
            XCTAssertEqual(model.currentScope, .group(group.id))
            XCTAssertEqual(model.snapshot?.sortOrder, model.settings.sortOrder)
            XCTAssertEqual(model.books.map(\.id), [first.id, second.id])
            let orders = await reads.sorts
            XCTAssertEqual(orders, [.importedAt, .lastReadAt])
        }
    }

    @MainActor
    func testLastSettingsFailureStillAppliesEarlierSavedSort() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let reads = LibraryBookReads()
        let initialRepository = ModuleReviewRepository(base: base, bookReads: reads)
        let model = LibraryViewModel()
        await model.loadBooks(repository: initialRepository, scope: .all)
        let initialReads = await reads.sorts.count
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, settingsSaveGate: gate, bookReads: reads, failedLibraryAppearance: .dark)
        var preferences = model.settings
        preferences.sortOrder = .importedAt
        model.updateLibrarySettings(preferences, repository: delayed)
        try await waitForReviewGate(gate)
        preferences.appearance = .dark
        model.updateLibrarySettings(preferences, repository: delayed)
        await gate.release()
        try await waitForImportUI { model.importErrorMessage != nil }
        XCTAssertEqual(model.settings.sortOrder, .importedAt)
        XCTAssertEqual(model.settings.appearance, .system)
        let sorts = await reads.sorts
        XCTAssertEqual(sorts.count, initialReads + 1)
        XCTAssertEqual(sorts.last, .importedAt)
        let stored = try await base.fetchLibrarySettings()
        XCTAssertEqual(stored, model.settings)
    }

    @MainActor
    func testGlobalReaderSettingsSaveInOrderAndResetWithoutTouchingBooks() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let preferences = LibrarySettings(viewMode: .grid, appearance: .dark, resumesLastBookOnLaunch: true)
        try await repository.saveLibrarySettings(preferences)
        let model = GlobalReaderSettingsModel(repository: repository)
        await model.load()
        XCTAssertTrue(model.isLoaded)
        for size in [20.0, 22, 24] {
            var next = model.settings
            next.fontSize = size
            next.keepScreenAwake = true
            next.theme = .paper
            model.change(next)
        }
        await model.waitForPendingSaves()
        let saved = try await repository.fetchReaderSettings()
        XCTAssertEqual(saved.fontSize, 24)
        XCTAssertTrue(saved.keepScreenAwake)
        XCTAssertEqual(saved.theme, .paper)
        model.change(.default)
        await model.waitForPendingSaves()
        let reset = try await repository.fetchReaderSettings()
        let shelf = try await repository.fetchLibrarySettings()
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertEqual(reset, .default)
        XCTAssertEqual(shelf, preferences, "恢复阅读默认不应改变 App 外观、启动或书架偏好")
        XCTAssertEqual(books.map(\.id), [book.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.fileStore.contentURL(for: book.id).path))
    }

    @MainActor
    func testGlobalReaderSettingsFailedWriteRestoresPersistedValues() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let model = GlobalReaderSettingsModel(repository: repository)
        await model.load()
        var initial = model.settings
        initial.fontSize = 20
        model.change(initial)
        await model.waitForPendingSaves()
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_reader_setting BEFORE UPDATE ON app_settings WHEN NEW.key = 'reader.settings' BEGIN SELECT RAISE(ABORT, '测试设置保存失败'); END")
        }
        var next = model.settings
        next.fontSize = 26
        model.change(next)
        await model.waitForPendingSaves()
        XCTAssertEqual(model.settings.fontSize, 20)
        XCTAssertNotNil(model.saveError)
        XCTAssertNil(model.loadError)
        let persisted = try await repository.fetchReaderSettings()
        XCTAssertEqual(persisted.fontSize, 20)
    }

    @MainActor
    func testAppAppearanceUsesWindowOverrideAndPreservesReadingTheme() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        try await repository.saveLibrarySettings(LibrarySettings(appearance: .dark))
        var reading = ReaderSettings.default
        reading.theme = .paper
        try await repository.saveReaderSettings(reading)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository,
                                   importService: ImportService(fileStore: fixture.fileStore, libraryRepository: repository))
        _ = try await services.importService.importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let environment = AppEnvironment(bootstrapState: .bootstrapping, makeServices: { services })
        let delegate = AppDelegate(environment: environment)
        XCTAssertTrue(delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: nil))
        let window = try XCTUnwrap(delegate.window)
        defer { window.isHidden = true; window.rootViewController = nil }
        environment.retryBootstrap()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        // 启动设置已随服务注入，等待书架与窗口同时就绪后再切换外观。
        try await waitForImportUI {
            if case .ready = environment.bootstrapState {
                return window.overrideUserInterfaceStyle == .dark
                    && views(window.rootViewController!.view).contains { $0 is UITableView || $0 is UICollectionView }
            }
            return false
        }
        XCTAssertEqual(environment.appearance, .dark)
        var changes: [LibrarySettings.Appearance] = []
        let observation = environment.$appearance.dropFirst().sink { changes.append($0) }
        defer { observation.cancel() }
        environment.setAppearance(.dark)
        XCTAssertTrue(changes.isEmpty)
        for (appearance, style) in [(LibrarySettings.Appearance.light, UIUserInterfaceStyle.light), (.system, .unspecified)] {
            environment.setAppearance(appearance)
            try await waitForImportUI { window.overrideUserInterfaceStyle == style }
            environment.setAppearance(appearance)
        }
        XCTAssertEqual(changes, [.light, .system])
        let readerSettings = try await repository.fetchReaderSettings()
        XCTAssertEqual(readerSettings.theme, .paper)
    }

    @MainActor
    func testDrawerPagePushUsesSingleNavigationAndPreservesBarOnReturn() async throws {
        let widths: [CGFloat] = [375, 812]
        let sides: [CGFloat] = [-1, 1]
        for width in widths {
            for side in sides {
                let state = LibraryDrawerNavigationTestState()
                let root = UIHostingController(rootView: LibraryDrawerNavigationTestPage(state: state, offset: side * 280))
                let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 812))
                window.rootViewController = root
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                func descendants(_ controller: UIViewController) -> [UIViewController] {
                    [controller] + controller.children.flatMap { descendants($0) }
                }
                try await waitForImportUI {
                    let controllers = descendants(root).compactMap { $0 as? UINavigationController }
                    return controllers.count == 1 && controllers.first?.isNavigationBarHidden == false
                        && abs((controllers.first?.navigationBar.transform.tx ?? 0) - side * 280) < 1
                        && state.navigationBarHeight > 0
                }
                let navigations = descendants(root).compactMap { $0 as? UINavigationController }
                let outer = try XCTUnwrap(navigations.first)
                XCTAssertFalse(outer.isNavigationBarHidden, "侧栏不能通过切换导航栏显隐实现")
                XCTAssertEqual(outer.navigationBar.transform.tx, side * 280, accuracy: 1)
                XCTAssertEqual(state.navigationBarHeight, outer.navigationBar.bounds.height, accuracy: 0.5,
                               "菜单顶部留白必须获取实际导航栏高度")
                XCTAssertTrue(state.drawerIsOpen)
                XCTAssertEqual(state.coveredCount, 0)
                state.isActive = true
                XCTAssertTrue(state.drawerIsOpen, "点击跳转不能先收回侧栏露出书架")
                try await waitForImportUI {
                    outer.viewControllers.count == 2 && outer.transitionCoordinator == nil && state.coveredCount == 1
                }
                XCTAssertEqual(descendants(root).compactMap { $0 as? UINavigationController }.count, 1,
                               "书架与子页面必须共用同一条原生导航栏")
                XCTAssertFalse(state.drawerIsOpen)
                XCTAssertFalse(outer.isNavigationBarHidden)
                XCTAssertLessThan(outer.navigationBar.bounds.height, CGFloat(80), "导航栏实际布局应保持小标题高度")
                let page = try XCTUnwrap(outer.topViewController)
                page.view.layoutIfNeeded()
                let frame = page.view.convert(page.view.bounds, to: window)
                XCTAssertEqual(frame.minX, window.bounds.minX, accuracy: 1)
                XCTAssertEqual(frame.width, window.bounds.width, accuracy: 1, "目标页应覆盖完整窗口，不受侧栏偏移影响")
                let barFrame = outer.navigationBar.convert(outer.navigationBar.bounds, to: window)
                let transitions = try XCTUnwrap(outer.delegate as? LibraryNavigationTransitions)
                XCTAssertFalse(transitions.navigationController(outer, animationControllerFor: .pop,
                                                                from: page, to: outer.viewControllers[0]) is LibraryDrawerPagePushAnimator,
                               "左右菜单进入的页面都不能接管系统返回转场")
                XCTAssertTrue(outer.interactivePopGestureRecognizer?.isEnabled == true)
                let gesture = try XCTUnwrap(outer.interactivePopGestureRecognizer)
                XCTAssertTrue(gesture.delegate?.gestureRecognizerShouldBegin?(gesture) == true,
                              "左右菜单进入后不仅要启用手势，还必须允许系统边缘返回启动")
                let extraRightEdges = outer.view.gestureRecognizers?.compactMap { $0 as? UIScreenEdgePanGestureRecognizer }
                    .filter { $0.edges == .right } ?? []
                XCTAssertTrue(extraRightEdges.isEmpty, "不能给右菜单增加右侧返回手势")
                outer.popViewController(animated: true)
                try await waitForImportUI { outer.viewControllers.count == 1 && outer.transitionCoordinator == nil && !state.isActive }
                XCTAssertEqual(outer.navigationBar.convert(outer.navigationBar.bounds, to: window), barFrame,
                               "返回时导航栏保持原位，由 UIKit 处理标题淡入淡出")
                XCTAssertFalse(outer.isNavigationBarHidden)
                XCTAssertFalse(state.drawerIsOpen, "返回书架不能重新弹出原侧栏")
                XCTAssertFalse(state.isActive)
            }
        }
    }

    @MainActor
    func testDrawerNavigationBarAndContentShareEveryAnimationSample() async throws {
        let state = LibraryDrawerNavigationTestState()
        state.drawerIsOpen = false
        let root = UIHostingController(rootView: LibraryDrawerNavigationTestPage(state: state, offset: 280))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func descendants(_ controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap { descendants($0) }
        }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        try await waitForImportUI { state.navigationBarHeight > 0 }
        let navigation = try XCTUnwrap(descendants(root).compactMap { $0 as? UINavigationController }.first)
        let marker = try XCTUnwrap(views(root.view).first { $0.accessibilityIdentifier == "drawer-frame-marker" })
        let baseX = marker.convert(marker.bounds, to: window).minX
        var intermediateSamples = 0
        for opens in [true, false] {
            withAnimation(.linear(duration: 0.4)) { state.drawerIsOpen = opens }
            for _ in 0..<50 {
                try await Task.sleep(nanoseconds: 10_000_000)
                root.view.layoutIfNeeded()
                let bodyOffset = marker.convert(marker.bounds, to: window).minX - baseX
                let barOffset = navigation.navigationBar.transform.tx
                XCTAssertEqual(bodyOffset, barOffset, accuracy: 2, "正文与导航栏必须使用同一帧的位移，不能各自计算弹簧")
                if bodyOffset > 5 && bodyOffset < 275 { intermediateSamples += 1 }
            }
        }
        XCTAssertGreaterThan(intermediateSamples, 0, "必须检查动画中间帧，不能只比较终点")
    }

    @MainActor
    func testMenuPagePushMovesSourceNavigationBarWithShelfOnBothSides() async throws {
        let sides: [CGFloat] = [1, -1]
        for side in sides {
            let state = LibraryDrawerNavigationTestState()
            let root = UIHostingController(rootView: LibraryDrawerNavigationTestPage(state: state, offset: side * 280))
            let window = makeTestWindow(frame: UIScreen.main.bounds)
            window.rootViewController = root
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            func descendants(_ controller: UIViewController) -> [UIViewController] {
                [controller] + controller.children.flatMap { descendants($0) }
            }
            func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
            try await waitForImportUI { state.navigationBarHeight > 0 }
            let navigation = try XCTUnwrap(descendants(root).compactMap { $0 as? UINavigationController }.first)
            let source = try XCTUnwrap(navigation.topViewController)
            let marker = try XCTUnwrap(views(source.view).first { $0.accessibilityIdentifier == "drawer-frame-marker" })
            let markerStart = marker.convert(marker.bounds, to: source.view).minX
            state.isActive = true
            try await waitForImportUI {
                navigation.view.subviews.contains { $0.accessibilityIdentifier == "drawer-push-source-bar" }
            }
            let sourceBar = try XCTUnwrap(navigation.view.subviews.first { $0.accessibilityIdentifier == "drawer-push-source-bar" })
            var samples = 0
            // 直接比较同一转场内两层的呈现变换，覆盖进入页面的中间帧，而非侧栏开合。
            for _ in 0..<40 {
                try await Task.sleep(nanoseconds: 5_000_000)
                if navigation.transitionCoordinator == nil { break }
                guard let bodyLayer = source.view.layer.presentation(), let barLayer = sourceBar.layer.presentation() else { continue }
                XCTAssertEqual(bodyLayer.transform.m41, barLayer.transform.m41, accuracy: 2,
                               "离场书架和离场导航栏必须同方向、同速度")
                XCTAssertEqual(navigation.navigationBar.transform.tx, 0, accuracy: 0.5,
                               "目标栏应留在原位淡入，不能继续单独回中")
                XCTAssertEqual(marker.convert(marker.bounds, to: source.view).minX, markerStart, accuracy: 1,
                               "push 期间不能先复位底层侧栏")
                if abs(bodyLayer.transform.m41) > 2 { samples += 1 }
            }
            try await waitForImportUI { navigation.transitionCoordinator == nil && !state.drawerIsOpen }
            if !UIAccessibility.isReduceMotionEnabled { XCTAssertGreaterThan(samples, 0) }
            XCTAssertNil(sourceBar.superview, "完成后必须移除转场快照")
            XCTAssertEqual(navigation.navigationBar.alpha, 1, accuracy: 0.01)
            XCTAssertTrue(navigation.interactivePopGestureRecognizer?.isEnabled == true)
        }
    }

    @MainActor
    func testSidebarTitlesDescribeTheNextSortAndViewMode() {
        let settings = LibrarySettings.default
        let byDate = settings.sortOrder.toggleTarget
        XCTAssertEqual(byDate, .importedAt)
        XCTAssertEqual(byDate.sidebarTitle(for: .ungrouped), "library.sort.importedAt")
        XCTAssertEqual(byDate.sidebarTitle(for: .group(UUID())), "library.sort.importedAt")
        XCTAssertEqual(byDate.sidebarTitle(for: .favorites), "library.sort.favoriteAt")
        XCTAssertEqual(byDate.toggleTarget, .lastReadAt)
        XCTAssertEqual(byDate.toggleTarget.sidebarTitle(for: .favorites), "library.sort.lastReadAt")
        XCTAssertEqual(byDate.toggleTarget.sidebarTitle(for: .ungrouped), "library.sort.lastReadAt")
        XCTAssertEqual(settings.viewMode.toggleTarget.modeTitle, "settings.viewMode.listMode")
        XCTAssertEqual(LibrarySettings.ViewMode.list.toggleTarget.modeTitle, "settings.viewMode.gridMode")
    }

    @MainActor
    func testLeftSidebarButtonBackgroundDoesNotPaintTopSafeArea() async throws {
        let root = UIHostingController(rootView: LibrarySidebarView(
            groups: [], counts: LibraryCounts(), selectedScope: .ungrouped, settings: .default,
            onSelectScope: { _ in }, onSettingsChanged: { _ in }, onOpenGroupsPage: {}, onOpenSettingsPage: {}
        ))
        root.additionalSafeAreaInsets.top = 44
        root.view.backgroundColor = .black
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        root.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        root.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: root.view.bounds).image { context in
            root.view.layer.render(in: context.cgContext)
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        // 取排序按钮上方的安全区像素，旧背景会将这里涂成按钮的深灰色。
        let point = CGPoint(x: root.view.bounds.midX, y: root.view.safeAreaInsets.top - 12)
        let pixel = try XCTUnwrap(cgImage.cropping(to: CGRect(x: point.x * image.scale, y: point.y * image.scale, width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                 bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertLessThan(rgba[0], 5)
        XCTAssertLessThan(rgba[1], 5)
        XCTAssertLessThan(rgba[2], 5)
    }

    @MainActor
    func testRightMenuChangesPushOnlyAndPreservesSystemPop() async throws {
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        let transitions = LibraryNavigationTransitions()
        transitions.install(on: navigation, root: root)
        transitions.opensFromLeft = true
        transitions.rootDrawerOffset = -280
        navigation.navigationBar.transform = CGAffineTransform(translationX: -280, y: 0)
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { navigation.delegate = nil; window.isHidden = true; window.rootViewController = nil }
        let first = UIViewController()
        let animator = try XCTUnwrap(transitions.navigationController(navigation, animationControllerFor: .push, from: root, to: first) as? LibraryDrawerPagePushAnimator)
        XCTAssertTrue(animator.opensFromLeft)
        // 方向由转场对象核对；等待可靠的落地状态，不能把短暂的呈现层帧当作导航完成条件。
        // 同文件的双侧 push 中间帧用例单独验证导航栏与正文的运动一致性。
        navigation.pushViewController(first, animated: true)
        try await waitForImportUI { navigation.topViewController === first && navigation.transitionCoordinator == nil }
        transitions.rootDrawerOffset = 0
        let systemPopGesture = try XCTUnwrap(navigation.interactivePopGestureRecognizer)
        XCTAssertTrue(systemPopGesture.isEnabled)
        XCTAssertNil(transitions.navigationController(navigation, animationControllerFor: .pop, from: first, to: root),
                     "从左侧进入只改变 push，pop 必须继续交给系统")
        let nested = UIViewController()
        XCTAssertNil(transitions.navigationController(navigation, animationControllerFor: .push, from: first, to: nested),
                     "右侧首层页面的二级页面应继续使用系统转场")
        navigation.pushViewController(nested, animated: true)
        try await waitForImportUI { navigation.topViewController === nested && navigation.transitionCoordinator == nil }
        XCTAssertTrue(navigation.interactivePopGestureRecognizer?.isEnabled == true)
        navigation.popViewController(animated: true)
        try await waitForImportUI { navigation.topViewController === first && navigation.transitionCoordinator == nil }
        XCTAssertTrue(navigation.interactivePopGestureRecognizer === systemPopGesture)
        XCTAssertTrue(systemPopGesture.isEnabled)
        XCTAssertNil(transitions.navigationController(navigation, animationControllerFor: .pop, from: first, to: root))
    }

    @MainActor
    func testLibraryEdgeSwipeGateRecoversAfterCancelledReturn() async throws {
        final class AppearanceTrackingViewController: UIViewController {
            var hasAppeared = false

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                hasAppeared = true
            }
        }
        let root = AppearanceTrackingViewController()
        let navigation = UINavigationController(rootViewController: root)
        let driver = ReaderAuxiliaryReturnTestDriver()
        navigation.delegate = driver
        let transitions = LibraryNavigationTransitions()
        transitions.install(on: navigation, root: root)
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { navigation.delegate = nil; window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { root.hasAppeared }
        let page = UIViewController()
        navigation.pushViewController(page, animated: true)
        try await waitForImportUI { navigation.topViewController === page && navigation.transitionCoordinator == nil }
        let gesture = try XCTUnwrap(navigation.interactivePopGestureRecognizer)
        XCTAssertTrue(gesture.delegate?.gestureRecognizerShouldBegin?(gesture) == true)
        for cancelled in [true, false] {
            driver.interaction = UIPercentDrivenInteractiveTransition()
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
            XCTAssertFalse(transitions.gestureRecognizerShouldBegin(gesture), "转场中不能重复启动返回")
            driver.interaction?.update(0.3)
            if cancelled { driver.interaction?.cancel() }
            else { driver.interaction?.finish() }
            try await waitForImportUI { navigation.transitionCoordinator == nil }
            driver.interaction = nil
            XCTAssertTrue(navigation.topViewController === (cancelled ? page : root))
            XCTAssertEqual(transitions.gestureRecognizerShouldBegin(gesture), cancelled)
            if cancelled {
                XCTAssertTrue(gesture.delegate === transitions, "取消返回后必须能重新侧滑")
            }
        }
    }

    @MainActor
    func testGroupedLibraryScreensRenderWithoutEstimatedHeightClipping() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let snapshot = StorageUsageSnapshot(
            categories: [
                StorageUsageCategory(kind: .txt, bytes: 0),
                StorageUsageCategory(kind: .database, bytes: 705 * 1024),
                StorageUsageCategory(kind: .temporaryExport, bytes: 0),
                StorageUsageCategory(kind: .indexCache, bytes: 0),
                StorageUsageCategory(kind: .other, bytes: 0)
            ], books: [], groups: []
        )
        let rankedBooks = ["剑来", "诡秘之主", "凡人修仙传", "雪中悍刀行"].map { title in
            var book = makeBookFixture().book
            book.title = title
            return book
        }
        let rankedState = RandomPickerState(drawCounts: Dictionary(uniqueKeysWithValues:
            zip(rankedBooks, [28, 21, 16, 12]).map { ($0.0.id, $0.1) }
        ))
        let readerModel = GlobalReaderSettingsModel(repository: repository)
        await readerModel.load()
        let customReaderModel = GlobalReaderSettingsModel(repository: repository)
        await customReaderModel.load()
        var customSettings = customReaderModel.settings
        customSettings.layoutPreset = .custom
        customReaderModel.change(customSettings)
        await customReaderModel.waitForPendingSaves()
        let statisticsStore = ReadingStatisticsStore(repository: repository)
        let sample = try await service.importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let calendar = ReadingDay.calendar
        let now = Date()
        statisticsStore.record([5520, 1800, 0, 3000, 3900, 960, 2700].enumerated().compactMap { offset, seconds in
            guard seconds > 0, let date = calendar.date(byAdding: .day, value: -offset, to: now) else { return nil }
            return ReadingTimeEntry(bookID: sample.id, day: ReadingDay.key(date, in: calendar), seconds: Double(seconds))
        })
        let screens: [(String, AnyView)] = [
            ("cover_styles", AnyView(BookCoverSettingsPage(selection: .constant(.landscape)))),
            ("reading_statistics", AnyView(ReadingStatisticsPage(store: statisticsStore))),
            ("statistics_settings", AnyView(ReadingStatisticsSettingsPage(store: statisticsStore, isEnabled: .constant(true)))),
            ("global_reader_settings", AnyView(GlobalReaderSettingsPage(repository: repository))),
            ("reader_page_mode", AnyView(ReaderSettingsChoicePage(title: "reader.settings.pageTurn", selection: .constant(ReaderSettings.PageMode.paged), titleForValue: { $0.readerV2Title }))),
            ("reader_theme", AnyView(ReaderSettingsChoicePage(title: "reader.settings.theme", selection: .constant(ReaderSettings.Theme.paper), titleForValue: { $0.readerV2Title }))),
            ("reader_layout_presets", AnyView(GlobalReaderLayoutPage(model: readerModel))),
            ("reader_layout_custom", AnyView(GlobalReaderLayoutPage(model: customReaderModel))),
            ("view_mode_list", AnyView(SettingsViewModePage(selection: .constant(.list)))),
            ("view_mode_grid", AnyView(SettingsViewModePage(selection: .constant(.grid)))),
            ("about", AnyView(SettingsAboutPage())),
            ("random_picker_stats", AnyView(RandomPickerStatsPage(
                books: rankedBooks, pickerState: rankedState, onOpenBook: { _ in }
            ))),
            ("settings", AnyView(LibrarySettingsPage(
                repository: repository, statisticsStore: statisticsStore, fileStore: fixture.fileStore,
                storageLoader: StorageUsageLoader(repository: repository, fileStore: fixture.fileStore), settings: .constant(.default),
                onOpenBook: { _ in }, onLibraryChanged: {}
            ))),
            ("tag_picker_empty", AnyView(BookTagPickerPage(repository: repository, selection: BookTagSelection()))),
            ("storage_empty", AnyView(StorageBookManagementCard(
                repository: repository, fileStore: fixture.fileStore, snapshot: snapshot, visibleBooks: snapshot.books, sort: .constant(.size), filter: .constant(.all),
                onOpenBook: { _ in }, onDeleteBook: { _ in }
            ).navigationTitle("storage.title"))),
            ("import", AnyView(ImportBookEditPage(
                preview: ImportBookPreview(sourceURL: fixture.fileStore.contentURL(for: fixture.book.id),
                                           fileName: "测试书籍.txt", title: "测试书籍"),
                importService: service, repository: repository, onCommitted: {}, onImported: {}, onOpenExistingBook: { _ in }
            ))),
            ("sort_options", AnyView(LibraryGroupedList {
                Section {
                    Button {} label: {
                        HStack { Text("导入时间"); Spacer() }.foregroundColor(.primary)
                    }.libraryGroupedRow()
                    Button {} label: {
                        HStack { Text("最近阅读").foregroundColor(.primary); Spacer(); Image(systemName: "checkmark") }
                    }.libraryGroupedRow()
                }
            }.navigationTitle("书架排序")))
        ]
        let variants: [(String, CGSize, UIUserInterfaceStyle, ContentSizeCategory)] = [
            ("portrait", CGSize(width: 390, height: 844), .light, .large),
            ("small_dark_large_text", CGSize(width: 375, height: 667), .dark, .accessibilityExtraExtraExtraLarge),
            ("landscape", CGSize(width: 667, height: 375), .light, .large)
        ]
        func descendants(of view: UIView) -> [UIView] {
            [view] + view.subviews.flatMap { descendants(of: $0) }
        }
        for (name, content) in screens {
            for (variant, size, style, textSize) in variants {
                let root = NavigationView { content.navigationBarTitleDisplayMode(.inline) }.navigationViewStyle(.stack)
                    .environment(\.sizeCategory, textSize)
                    .environment(\.locale, Locale(identifier: "zh_Hans"))
                let controller = UIHostingController(rootView: root)
                controller.overrideUserInterfaceStyle = style
                let window = makeTestWindow(frame: CGRect(origin: .zero, size: size))
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.frame = window.bounds
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                try await Task.sleep(nanoseconds: 350_000_000)
                controller.view.layoutIfNeeded()
                let scrolls = descendants(of: controller.view).compactMap { $0 as? UIScrollView }
                XCTAssertTrue(scrolls.contains { $0.bounds.height > 0 && $0.contentSize.height > 0 }, "\(name)-\(variant)没有列表内容")
                if name == "reading_statistics" {
                    XCTAssertTrue(scrolls.allSatisfy { $0.refreshControl == nil }, "阅读统计页不应提供下拉刷新")
                }
                let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
                let screenshot = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                let attachment = XCTAttachment(image: screenshot)
                attachment.name = "library_\(name)_\(variant)"
                attachment.lifetime = .keepAlways
                add(attachment)
                if let scroll = scrolls.max(by: { $0.contentSize.height < $1.contentSize.height }) {
                    // 竖屏下月历在滚动前后都可见，列表不能因可见区域变化而重新估算整月高度。
                    let recordsList = name == "reading_statistics" && variant == "portrait" ? scroll as? UICollectionView : nil
                    let recordsRow = IndexPath(item: 0, section: 1)
                    let recordsHeight = recordsList?.cellForItem(at: recordsRow)?.bounds.height
                    if recordsList != nil { XCTAssertNotNil(recordsHeight, "阅读记录应在竖屏首屏可见") }
                    // 系统列表滚动后会修正预估行高，重复定位末行以覆盖真实底部。
                    for _ in 0..<4 {
                        if let collection = scroll as? UICollectionView,
                           let section = (0..<collection.numberOfSections).last(where: { collection.numberOfItems(inSection: $0) > 0 }) {
                            collection.scrollToItem(at: IndexPath(item: collection.numberOfItems(inSection: section) - 1, section: section),
                                                    at: .bottom, animated: false)
                        } else if let table = scroll as? UITableView,
                                  let section = (0..<table.numberOfSections).last(where: { table.numberOfRows(inSection: $0) > 0 }) {
                            table.scrollToRow(at: IndexPath(row: table.numberOfRows(inSection: section) - 1, section: section),
                                              at: .bottom, animated: false)
                        }
                        try await Task.sleep(nanoseconds: 100_000_000)
                        window.layoutIfNeeded()
                        if let recordsList, let recordsHeight {
                            let cell = try XCTUnwrap(recordsList.cellForItem(at: recordsRow))
                            XCTAssertEqual(cell.bounds.height, recordsHeight, accuracy: 0.5, "月历滚动时不应改变行高")
                        }
                    }
                    if let collection = scroll as? UICollectionView,
                       let section = (0..<collection.numberOfSections).last(where: { collection.numberOfItems(inSection: $0) > 0 }) {
                        let last = IndexPath(item: collection.numberOfItems(inSection: section) - 1, section: section)
                        XCTAssertTrue(collection.indexPathsForVisibleItems.contains(last), "\(name)-\(variant)末行不可见")
                    } else if let table = scroll as? UITableView,
                              let section = (0..<table.numberOfSections).last(where: { table.numberOfRows(inSection: $0) > 0 }) {
                        let last = IndexPath(row: table.numberOfRows(inSection: section) - 1, section: section)
                        XCTAssertTrue(table.indexPathsForVisibleRows?.contains(last) == true, "\(name)-\(variant)末行不可见")
                    }
                    let bottom = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                    let bottomAttachment = XCTAttachment(image: bottom)
                    bottomAttachment.name = "library_\(name)_\(variant)_bottom"
                    bottomAttachment.lifetime = .keepAlways
                    add(bottomAttachment)
                }
                window.isHidden = true
                window.rootViewController = nil
            }
        }
    }

    @MainActor
    func testStatisticsCoalesceTimeChangesWhileFirstReadIsPending() async throws {
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let store = ReadingStatisticsStore(repository: DelayedStatisticsReads(gate: gate))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = UIHostingController(rootView: ReadingStatisticsPage(store: store))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForReviewGate(gate)
        for _ in 0..<5 {
            NotificationCenter.default.post(name: UIApplication.significantTimeChangeNotification, object: nil)
        }
        await gate.release()
        for _ in 0..<500 {
            let count = await gate.entries
            if count > 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await store.waitForPendingWrites()
        let reads = await gate.entries
        XCTAssertEqual(reads, 2)
    }

    @MainActor
    func testNativeTextPromptValidatesInputAndUpdatesDraft() async throws {
        var draft = ""
        let prompt = LibraryTextPrompt(
            titleKey: "tags.new", messageKey: "tags.name.message",
            text: Binding(get: { draft }, set: { draft = $0 }), placeholder: "标签名",
            confirmAction: {}, cancelAction: {}
        )
        let coordinator = LibraryTextPrompt.Coordinator(parent: prompt)
        let controller = LibraryTextPrompt.Controller()
        coordinator.present(from: controller)
        XCTAssertNil(controller.presentedViewController)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { controller.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { controller.presentedViewController != nil }
        let alert = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.preferredStyle, .alert)
        let save = try XCTUnwrap(alert.actions.last)
        XCTAssertFalse(save.isEnabled)
        let field = try XCTUnwrap(alert.textFields?.first)
        field.text = "   "
        field.sendActions(for: .editingChanged)
        XCTAssertFalse(save.isEnabled)
        field.text = "新标签"
        field.sendActions(for: .editingChanged)
        XCTAssertTrue(save.isEnabled)
        XCTAssertEqual(draft, "新标签")
        coordinator.present(from: controller)
        XCTAssertTrue(controller.presentedViewController === alert)
    }

    @MainActor
    func testDismantledTextPromptDoesNotAppearWhenWindowAttaches() async {
        let prompt = LibraryTextPrompt(
            titleKey: "tags.new", messageKey: "tags.name.message",
            text: .constant("已经取消"), placeholder: "标签名",
            confirmAction: {}, cancelAction: {}
        )
        let coordinator = LibraryTextPrompt.Coordinator(parent: prompt)
        let controller = LibraryTextPrompt.Controller()
        coordinator.present(from: controller)
        coordinator.tearDown()
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        coordinator.present(from: controller)
        await Task.yield()
        XCTAssertNil(controller.presentedViewController)
    }

    @MainActor
    func testNativeTextPromptConfirmsThenClearsWithoutPresentedAlert() async {
        var draft = "新标签"
        var events: [String] = []
        let completed = expectation(description: "保存并清理名称输入状态")
        let prompt = LibraryTextPrompt(
            titleKey: "tags.new", messageKey: "tags.name.message",
            text: Binding(get: { draft }, set: { draft = $0 }), placeholder: "标签名",
            confirmAction: { events.append("保存:" + draft) },
            cancelAction: { draft = ""; events.append("清理"); completed.fulfill() }
        )
        let coordinator = LibraryTextPrompt.Coordinator(parent: prompt)
        // 没有任何弹窗可供 dismiss 时，也必须执行保存，再清理草稿。
        coordinator.confirm()
        XCTAssertTrue(events.isEmpty)
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(events, ["保存:新标签", "清理"])
        XCTAssertEqual(draft, "")
    }

    @MainActor
    func testEmptyTagsPageKeepsWordCloudCardInsteadOfReplacingEntirePage() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let host = UIHostingController(rootView: LibraryTagsPage(repository: repository, sortOrder: .importedAt, onOpenBook: { _ in }))
        let navigation = UINavigationController(rootViewController: host)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        @MainActor func clouds(_ view: UIView) -> [TagWordCloudUIKitView] {
            (view as? TagWordCloudUIKitView).map { [$0] } ?? view.subviews.flatMap { clouds($0) }
        }
        try await waitForImportUI {
            navigation.view.layoutIfNeeded()
            host.view.layoutIfNeeded()
            guard let cloud = clouds(host.view).first else { return false }
            return abs(cloud.bounds.height - 200) < 0.5 && cloud.bounds.width > 0
        }
        let cloud = try XCTUnwrap(clouds(host.view).first)
        @MainActor func descendantsForTags(_ view: UIView) -> [UIView] {
            [view] + view.subviews.flatMap { descendantsForTags($0) }
        }
        let table = try XCTUnwrap(descendantsForTags(host.view).compactMap { $0 as? UITableView }.first)
        XCTAssertGreaterThan(table.rectForRow(at: IndexPath(row: 0, section: 0)).minY, 1,
            "词云卡片上方保留系统分组列表的默认留白")
        XCTAssertTrue(cloud.subviews.compactMap { $0 as? UILabel }.isEmpty, "空标签提示保留在词云内部，空态不创建文字标签")
        XCTAssertEqual(navigation.viewControllers.count, 1)
        let frame = cloud.frame
        let tag = BookTag(id: UUID(), name: "第一个标签", createdAt: Date())
        cloud.configure(tagUsages: [BookTagUsage(tag: tag, bookCount: 0)], onSelect: { _ in })
        cloud.layoutIfNeeded()
        XCTAssertEqual(cloud.frame, frame, "词云增删只更新内部文字，不移动卡片")
        cloud.configure(tagUsages: [], onSelect: { _ in })
        cloud.layoutIfNeeded()
        XCTAssertEqual(cloud.frame, frame)
        XCTAssertTrue(cloud.subviews.compactMap { $0 as? UILabel }.isEmpty)
    }

    @MainActor
    func testTagInitialLoadingOnlyShowsSpinnerAndKeepsErrorAndEmptyStatesSeparate() async throws {
        let controller = LibraryTagsTableController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        @MainActor func render(loaded: Bool, loading: Bool, error: String? = nil) {
            controller.render(LibraryTagsTable(tagUsages: [], hasLoadedData: loaded, isLoading: loading,
                isSaving: false, loadError: error, onSelect: { _ in }, onCreate: {}, onRename: { _ in },
                onDelete: { _ in }, onRetry: {}))
            controller.tableView.layoutIfNeeded()
        }
        @MainActor func descendants(_ view: UIView) -> [UIView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        render(loaded: false, loading: true)
        try await waitForImportUI { controller.tableView.cellForRow(at: IndexPath(row: 0, section: 0)) != nil }
        let stack = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? UIStackView }.first)
        let visible = stack.arrangedSubviews.filter { !$0.isHidden }
        let spinner = try XCTUnwrap(visible.first as? UIActivityIndicatorView)
        XCTAssertEqual(visible.count, 1)
        XCTAssertTrue(spinner.isAnimating)
        let label = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UILabel }.first)
        XCTAssertNotEqual(label.text, NSLocalizedString("import.progress.message", comment: ""))
        render(loaded: false, loading: false, error: "无法读取标签")
        XCTAssertFalse(label.isHidden)
        XCTAssertEqual(label.text, "无法读取标签")
        XCTAssertFalse(spinner.isAnimating)
        XCTAssertTrue(stack.arrangedSubviews.compactMap { $0 as? UIImageView }.allSatisfy(\.isHidden))
        render(loaded: false, loading: true, error: "无法读取标签")
        XCTAssertEqual(stack.arrangedSubviews.filter { !$0.isHidden }, [spinner], "重试期间只显示转圈")
        XCTAssertTrue(spinner.isAnimating)
        render(loaded: true, loading: false)
        XCTAssertEqual(label.text, NSLocalizedString("tags.empty.message", comment: ""))
        XCTAssertFalse(label.isHidden)
        XCTAssertFalse(spinner.isAnimating)
    }

    @MainActor
    func testNativeTagRowsAndCloudKeepCardInPlaceAcrossFirstInsertAndLastDelete() async throws {
        let controller = LibraryTagsTableController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        @MainActor func render(_ usages: [BookTagUsage]) {
            controller.render(LibraryTagsTable(tagUsages: usages, hasLoadedData: true, isLoading: false,
                isSaving: false, loadError: nil, onSelect: { _ in }, onCreate: {}, onRename: { _ in },
                onDelete: { _ in }, onRetry: {}))
        }
        render([])
        let table = try XCTUnwrap(controller.tableView)
        try await waitForImportUI { table.numberOfSections == 2 }
        table.layoutIfNeeded()
        let cloudCell = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 0, section: 0)))
        let cloud = try XCTUnwrap(cloudCell.contentView.subviews.compactMap { $0 as? TagWordCloudUIKitView }.first)
        let frame = cloud.frame
        let usage = BookTagUsage(tag: BookTag(id: UUID(), name: "第一个标签", createdAt: Date()), bookCount: 0)
        render([usage])
        let label = try XCTUnwrap(cloud.subviews.compactMap { $0 as? UILabel }.first)
        XCTAssertEqual(label.frame.midX, cloud.bounds.midX, accuracy: 1)
        XCTAssertEqual(label.frame.midY, cloud.bounds.midY, accuracy: 1)
        XCTAssertFalse(label.layer.animationKeys()?.contains { $0.contains("position") || $0.contains("bounds") } == true,
            "新文字不能从左上角做frame插值")
        try await waitForImportUI { table.numberOfRows(inSection: 1) == 1 }
        let settled = expectation(description: "等待标签行淡入完成")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settled.fulfill() }
        await fulfillment(of: [settled], timeout: 2)
        let header = try XCTUnwrap(table.headerView(forSection: 1) as? LibraryTagsSectionHeader)
        XCTAssertEqual(header.titleLabel.alpha, 1)
        XCTAssertFalse(header.accessibilityElementsHidden)
        render([])
        XCTAssertEqual(header.titleLabel.alpha, 0, "标题须在删除开始时淡出，不能等行删除完成后再开始")
        XCTAssertTrue(header.accessibilityElementsHidden)
        try await waitForImportUI { table.numberOfRows(inSection: 1) == 0 }
        let faded = expectation(description: "检查系统删行结束后标题保持隐藏")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { faded.fulfill() }
        await fulfillment(of: [faded], timeout: 2)
        table.layoutIfNeeded()
        let emptyHeader = try XCTUnwrap(table.headerView(forSection: 1) as? LibraryTagsSectionHeader)
        XCTAssertEqual(emptyHeader.titleLabel.alpha, 0, "不能仅在删除开始时短暂写入 alpha")
        XCTAssertTrue(emptyHeader.accessibilityElementsHidden)
        render([usage])
        try await waitForImportUI { table.numberOfRows(inSection: 1) == 1 }
        XCTAssertEqual(header.titleLabel.alpha, 1)
        XCTAssertFalse(header.accessibilityElementsHidden)
        render([])
        try await waitForImportUI { table.numberOfRows(inSection: 1) == 0 }
        XCTAssertTrue(table.cellForRow(at: IndexPath(row: 0, section: 0)) === cloudCell)
        XCTAssertEqual(cloud.frame, frame)
        XCTAssertFalse(cloud.emptyContentView?.isHidden ?? true)
    }

    @MainActor
    private func tagNameAlert(in controller: UIViewController) -> UIAlertController? {
        if let alert = controller.presentedViewController as? UIAlertController { return alert }
        for child in controller.children {
            if let alert = tagNameAlert(in: child) { return alert }
        }
        return nil
    }

    @MainActor
    @discardableResult
    private func confirmTagCreation(in host: UIViewController, name: String) async throws -> UIAlertController {
        try await waitForImportUI { self.tagNameAlert(in: host)?.isBeingPresented == false }
        let alert = try XCTUnwrap(tagNameAlert(in: host))
        let field = try XCTUnwrap(alert.textFields?.first)
        field.text = name
        field.sendActions(for: .editingChanged)
        let prompt = try XCTUnwrap(field.allTargets.compactMap { $0.base as? LibraryTextPrompt.Coordinator }.first)
        // 直接调用协调器不包含 UIKit 点击 UIAlertAction 时的自动关闭，显式模拟该生命周期。
        alert.dismiss(animated: false)
        prompt.confirm()
        return alert
    }

    @MainActor
    func testEditorTagNavigationKeepsDirtyDraftAndWaitsForCreatedTagBeforeSaving() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, tagCreateGate: gate)
        let navigation = UINavigationController(rootViewController: UIViewController())
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { navigation.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        var saved: Book?
        let editor = ReaderBookDetailEditViewController(book: book, repository: repository) { saved = $0 }
        navigation.pushViewController(editor, animated: false)
        try await waitForImportUI { editor.navigationItem.rightBarButtonItem?.isEnabled == true }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let title = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextField }.first)
        title.text = "等待标签的草稿"
        title.sendActions(for: .editingChanged)
        let tags = try XCTUnwrap(views(editor.view).compactMap { $0 as? UIButton }.first {
            $0.configuration?.title == NSLocalizedString("tags.none", comment: "")
        })
        tags.sendActions(for: .touchUpInside)
        try await waitForImportUI { navigation.presentedViewController?.isBeingPresented == false }
        let picker = try XCTUnwrap(navigation.presentedViewController as? UINavigationController)
        XCTAssertTrue(navigation.topViewController === editor)
        XCTAssertEqual(picker.viewControllers.count, 1, "标签页不能通过系统返回历史跨过有修改的编辑页")
        let page = try XCTUnwrap(picker.topViewController)
        let done = try XCTUnwrap(page.navigationItem.leftBarButtonItem)
        let actions = try XCTUnwrap(page.navigationItem.rightBarButtonItem?.target as? BookTagPickerNavigationActions)
        try await waitForImportUI { actions.beginCreatingTag != nil }
        actions.createTagButtonTapped()
        try await confirmTagCreation(in: picker, name: "详情表单标签")
        try await waitForReviewGate(gate)
        XCTAssertFalse(done.isEnabled)
        let save = try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action)
        _ = editor.perform(save)
        await gate.release()
        try await waitForImportUI { done.isEnabled }
        XCTAssertNil(saved)
        _ = editor.perform(try XCTUnwrap(done.action))
        try await waitForImportUI { navigation.presentedViewController == nil && navigation.delegate === editor }
        XCTAssertTrue(editor.hasUnsavedChanges)
        XCTAssertEqual(title.text, "等待标签的草稿")
        _ = editor.perform(save)
        try await waitForImportUI { saved != nil }
        let savedTags = try await base.fetchTags(bookID: book.id)
        XCTAssertEqual(savedTags.map(\.name), ["详情表单标签"])
    }

    @MainActor
    func testImportKeepsCreatedTagAfterLeavingPickerDuringSave() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, tagCreateGate: gate)
        let selection = BookTagSelection()
        let actions = BookTagPickerNavigationActions()
        let navigation = UINavigationController(rootViewController: UIViewController())
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        navigation.pushViewController(UIHostingController(rootView: BookTagPickerPage(
            repository: repository, selection: selection, navigationActions: actions)), animated: false)
        try await waitForImportUI { actions.beginCreatingTag != nil }
        actions.createTagButtonTapped()
        try await confirmTagCreation(in: navigation, name: "导入表单标签")
        try await waitForReviewGate(gate)
        navigation.popViewController(animated: false)
        XCTAssertNil(selection.submissionIDs, "标签创建未完成时不能提交空集合")
        await gate.release()
        try await waitForImportUI { !selection.isSaving }
        let tagIDs = try XCTUnwrap(selection.submissionIDs)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id), tagIDs: tagIDs)
        let result = try await base.fetchTags(bookID: book.id)
        XCTAssertEqual(result.map(\.name), ["导入表单标签"])
    }

    @MainActor
    func testTagCreationDuringOldSnapshotLoadQueuesRefreshAndBlocksDuplicateCreation() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let snapshotGate = ModuleReviewGate()
        let createGate = ModuleReviewGate()
        addTeardownBlock { await snapshotGate.release(); await createGate.release() }
        let repository = ModuleReviewRepository(base: base, tagCatalogSnapshotGate: snapshotGate, tagCreateGate: createGate)
        let actions = BookTagPickerNavigationActions()
        let selection = BookTagSelection()
        var changed = 0
        let host = UIHostingController(rootView: BookTagPickerPage(repository: repository, selection: selection,
            onCatalogChanged: { _ in changed += 1 }, navigationChrome: .system, navigationActions: actions))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        try await waitForReviewGate(snapshotGate)
        try await waitForImportUI { actions.beginCreatingTag != nil }
        actions.createTagButtonTapped()
        let alert = try await confirmTagCreation(in: host, name: "并发创建标签")
        try await waitForReviewGate(createGate)
        XCTAssertTrue(selection.isSaving, "返回表单后仍须阻止提交尚未包含新标签的快照")
        XCTAssertTrue(actions.isSaving)
        actions.createTagButtonTapped()
        let attempts = await createGate.entries
        XCTAssertEqual(attempts, 1)
        await createGate.release()
        try await waitForImportUI { !selection.ids.isEmpty }
        XCTAssertEqual(changed, 0, "旧读取尚未返回时不能提前报告目录已刷新")
        XCTAssertTrue(actions.isSaving)
        await snapshotGate.release()
        try await waitForImportUI { changed == 1 && !actions.isSaving }
        XCTAssertFalse(selection.isSaving)
        let reads = await snapshotGate.entries
        XCTAssertEqual(reads, 2, "旧快照完成后必须补刷一次")
        let tags = try await base.fetchTagsWithUsage()
        XCTAssertEqual(tags.map { $0.tag.name }, ["并发创建标签"])
        XCTAssertEqual(selection.ids, Set(tags.map(\.id)))
        try await waitForImportUI { actions.beginCreatingTag != nil }
        actions.createTagButtonTapped()
        try await waitForImportUI { self.tagNameAlert(in: host) != nil && self.tagNameAlert(in: host) !== alert }
        XCTAssertEqual(tagNameAlert(in: host)?.textFields?.first?.text, "")
    }

    @MainActor
    func testScopeSheetReopensAfterDismissalAndIgnoresOldDismissalOrOwnerRemoval() async throws {
        var presented = true
        let sheet = LibrarySelectionSheet(isPresented: Binding(get: { presented }, set: { presented = $0 })) { Text("范围") }
        let coordinator = LibrarySelectionSheet<Text>.Coordinator(parent: sheet)
        let controller = LibraryTextPrompt.Controller()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { coordinator.stop(from: controller); window.isHidden = true; window.rootViewController = nil }
        coordinator.update(from: controller)
        try await waitForImportUI { controller.presentedViewController != nil && controller.presentedViewController?.isBeingPresented == false }
        let first = try XCTUnwrap(controller.presentedViewController)
        let oldPresentation = try XCTUnwrap(first.presentationController)
        presented = false
        coordinator.update(from: controller)
        presented = true
        coordinator.update(from: controller)
        try await waitForImportUI {
            controller.presentedViewController != nil && controller.presentedViewController !== first
                && controller.presentedViewController?.isBeingPresented == false
        }
        let reopened = try XCTUnwrap(controller.presentedViewController)
        coordinator.presentationControllerDidDismiss(oldPresentation)
        XCTAssertTrue(presented)
        XCTAssertTrue(controller.presentedViewController === reopened)
        presented = false
        coordinator.update(from: controller)
        presented = true
        coordinator.update(from: controller)
        coordinator.stop(from: controller)
        try await waitForImportUI { controller.presentedViewController == nil }
        XCTAssertNil(controller.presentedViewController, "所有者离场后不能补弹")
    }

    @MainActor
    func testNativeScopeSheetUsesSystemDetentsAndUpdatesDismissal() throws {
        var isPresented = true
        let sheet = LibrarySelectionSheet(
            isPresented: Binding(get: { isPresented }, set: { isPresented = $0 })
        ) { Text("范围") }
        let coordinator = LibrarySelectionSheet<Text>.Coordinator(parent: sheet)
        let controller = LibraryTextPrompt.Controller()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { controller.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        coordinator.update(from: controller)
        let presented = try XCTUnwrap(controller.presentedViewController)
        let presentation = try XCTUnwrap(presented.sheetPresentationController)
        XCTAssertEqual(presentation.detents.count, 2)
        XCTAssertTrue(presentation.prefersGrabberVisible)
        coordinator.presentationControllerDidDismiss(presentation)
        XCTAssertFalse(isPresented)
    }

    @MainActor
    func testCloudUsesTopFortyTagsAndAdaptsPaletteWithoutRebuilding() throws {
        let cloud = TagWordCloudUIKitView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        let tags = (0..<100).map { index in
            BookTagUsage(tag: BookTag(id: UUID(), name: "标签\(index)", createdAt: Date()), bookCount: index)
        }
        cloud.configure(tagUsages: tags, onSelect: { _ in })
        cloud.layoutIfNeeded()
        let labels = cloud.subviews.compactMap { $0 as? UILabel }
        XCTAssertEqual(labels.count, 40)
        XCTAssertEqual(Set(labels.compactMap(\.text)), Set((60..<100).map { "标签\($0)" }))
        let frames = labels.map(\.frame)
        let identities = labels.map(ObjectIdentifier.init)
        cloud.configure(tagUsages: Array(tags.reversed()), onSelect: { _ in })
        cloud.layoutIfNeeded()
        XCTAssertEqual(cloud.subviews.map(ObjectIdentifier.init), identities)
        XCTAssertEqual(labels.map(\.frame), frames)
        for label in labels {
            var lightR: CGFloat = 0, lightG: CGFloat = 0, lightB: CGFloat = 0, lightA: CGFloat = 0
            var darkR: CGFloat = 0, darkG: CGFloat = 0, darkB: CGFloat = 0, darkA: CGFloat = 0
            label.textColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
                .getRed(&lightR, green: &lightG, blue: &lightB, alpha: &lightA)
            label.textColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
                .getRed(&darkR, green: &darkG, blue: &darkB, alpha: &darkA)
            XCTAssertGreaterThan(darkR + darkG + darkB, lightR + lightG + lightB)
        }
    }

    @MainActor
    func testCloudSmallTagCanBeSelectedOutsideTextAndUsesNearestLabel() throws {
        let cloud = TagWordCloudUIKitView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        let tag = BookTagUsage(tag: BookTag(id: UUID(), name: "书", createdAt: Date()), bookCount: 1)
        var activated: UUID?
        cloud.configure(tagUsages: [tag], onSelect: { activated = $0.id })
        cloud.layoutIfNeeded()
        let label = try XCTUnwrap(cloud.subviews.compactMap { $0 as? UILabel }.first)
        let point = CGPoint(x: label.frame.minX - 6, y: label.frame.midY)
        XCTAssertFalse(label.frame.contains(point))
        XCTAssertEqual(cloud.usage(at: point)?.id, tag.id)
        XCTAssertNil(cloud.usage(at: CGPoint(x: 0, y: 0)))
        XCTAssertTrue(label.accessibilityActivate())
        XCTAssertEqual(activated, tag.id)
    }

    @MainActor
    func testTaggedBooksUsesSeparatePersistedGridPreferenceAndExistingShelfViews() async throws {
        let suite = "TagViewMode-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for grid in [false, true] {
            defaults.set(grid, forKey: "tags.books.grid")
            let tag = BookTag(id: PreviewLibraryRepository.sampleTagID, name: "标签书单", createdAt: Date())
            let page = TaggedBooksPage(tag: tag, repository: PreviewLibraryRepository(), sortOrder: .lastReadAt, onOpenBook: { _ in })
            let host = UIHostingController(rootView: page.defaultAppStorage(defaults))
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = host
            window.makeKeyAndVisible()
            func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
            try await waitForImportUI {
                host.view.layoutIfNeeded()
                let list = views(host.view).contains { $0 is UITableView || $0 is UICollectionView }
                let scroll = views(host.view).contains { $0 is UIScrollView }
                return grid ? (scroll && !list) : list
            }
            let listViews = views(host.view).filter { $0 is UITableView || $0 is UICollectionView }
            if grid { XCTAssertTrue(listViews.isEmpty) } else { XCTAssertFalse(listViews.isEmpty) }
            XCTAssertEqual(defaults.bool(forKey: "tags.books.grid"), grid)
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    @MainActor
    func testTagCloudOverflowKeepsVisibleLabelsSeparated() {
        let cloud = TagWordCloudUIKitView()
        cloud.frame = CGRect(x: 0, y: 0, width: 240, height: 160)
        let tags = (0..<200).map { index in
            BookTagUsage(tag: BookTag(id: UUID(), name: "标签\(index)", createdAt: Date()), bookCount: index)
        }
        cloud.configure(tagUsages: tags, onSelect: { _ in })
        cloud.layoutIfNeeded()
        let labels = cloud.subviews.compactMap { $0 as? UILabel }
        let visible = labels.filter { !$0.isHidden }
        XCTAssertEqual(labels.count, 40)
        XCTAssertGreaterThan(visible.count, 0)
        XCTAssertLessThan(visible.count, tags.count)
        for (index, label) in visible.enumerated() {
            XCTAssertTrue(cloud.bounds.contains(label.frame))
            for other in visible.dropFirst(index + 1) {
                XCTAssertFalse(label.frame.intersects(other.frame))
            }
        }
    }

    @MainActor
    func testInitialLibraryFailureRetriesOnlyTheShelfRead() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let settings = LibrarySettings(viewMode: .grid, sortOrder: .importedAt)
        try await repository.saveLibrarySettings(settings)
        let reads = StartupSettingsReads(failsFirst: true)
        let delayed = ModuleReviewRepository(base: repository, groupReadAttempts: reads)
        let model = LibraryViewModel()
        model.applyInitialSettings(settings)
        await model.loadBooks(repository: delayed, scope: .ungrouped)
        XCTAssertFalse(model.hasLoadedInitialData)
        XCTAssertNotNil(model.initialLoadError)
        await model.loadBooks(repository: delayed, scope: .ungrouped)
        XCTAssertTrue(model.hasLoadedInitialData)
        XCTAssertNil(model.initialLoadError)
        XCTAssertEqual(model.settings, settings)
        let readCount = await reads.count
        XCTAssertEqual(readCount, 2)
    }

    @MainActor
    func testScopeRefreshDoesNotReinitializeLibrarySettings() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let group = try await repository.createGroup(name: "目标分组")
        let reads = StartupSettingsReads()
        let delayed = ModuleReviewRepository(base: repository, settingsReads: reads)
        let fixture = try makeFileBackedBookFixture()
        let settings = LibrarySettings(viewMode: .list, sortOrder: .importedAt, appearance: .dark)
        try await repository.saveLibrarySettings(settings)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: delayed,
                                   importService: ImportService(fileStore: fixture.fileStore, libraryRepository: delayed))
        let environment = AppEnvironment(bootstrapState: .bootstrapping, makeServices: { services })
        environment.retryBootstrap()
        try await waitForImportUI { if case .ready = environment.bootstrapState { return true }; return false }
        let model = LibraryViewModel()
        model.applyInitialSettings(environment.initialLibrarySettings)
        XCTAssertEqual(model.settings, settings)
        await model.loadBooks(repository: delayed, scope: .ungrouped)
        await model.loadBooks(repository: delayed, scope: .group(group.id))
        await model.loadBooks(repository: delayed, scope: .all)
        let readCount = await reads.count
        XCTAssertEqual(readCount, 1)
        XCTAssertEqual(model.currentScope, .all)
    }

    @MainActor
    func testInitialLibrarySnapshotCannotOverrideNewDisplaySettings() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let readGate = ModuleReviewGate()
        let saveGate = ModuleReviewGate()
        addTeardownBlock { await readGate.release(); await saveGate.release() }
        let writes = LibrarySettingsWrites()
        let delayed = ModuleReviewRepository(base: repository, settingsSaveGate: saveGate, storageReadGate: readGate,
                                             librarySettingsWrites: writes)
        let model = LibraryViewModel()
        let loading = Task { await model.loadBooks(repository: delayed, scope: .ungrouped) }
        try await waitForReviewGate(readGate)
        let settings = LibrarySettings(viewMode: .grid, sortOrder: .importedAt)
        model.updateLibrarySettings(settings, repository: delayed)
        await readGate.release()
        await loading.value
        XCTAssertEqual(model.settings, settings)
        XCTAssertEqual(model.snapshot?.sortOrder, settings.sortOrder)
        await saveGate.release()
        for _ in 0..<500 {
            let count = await writes.count
            if count == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let saved = try await repository.fetchLibrarySettings()
        XCTAssertEqual(saved, settings)
        XCTAssertEqual(model.settings, settings)
    }

    @MainActor
    func testTagCloudKeepsLabelsAndFramesWhenDataIsUnchanged() {
        let cloud = TagWordCloudUIKitView()
        cloud.frame = CGRect(x: 0, y: 0, width: 320, height: 260)
        let tags = (0..<20).map { index in
            BookTagUsage(tag: BookTag(id: UUID(), name: "标签\(index)", createdAt: Date()), bookCount: index)
        }
        cloud.configure(tagUsages: tags, onSelect: { _ in })
        cloud.layoutIfNeeded()
        let labels = cloud.subviews.compactMap { $0 as? UILabel }
        let frames = labels.map(\.frame)
        cloud.configure(tagUsages: tags, onSelect: { _ in })
        cloud.setNeedsLayout()
        cloud.layoutIfNeeded()
        XCTAssertEqual(cloud.subviews.map(ObjectIdentifier.init), labels.map(ObjectIdentifier.init))
        XCTAssertEqual(labels.map(\.frame), frames)
        cloud.frame.size.width = 240
        cloud.layoutIfNeeded()
        XCTAssertEqual(cloud.subviews.count, tags.count)
        XCTAssertTrue(labels.allSatisfy { cloud.bounds.contains($0.frame) })
    }

    func testBookDeletionServiceRestoresContentWhenDatabaseRejectsDeletion() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let contentURL = fixture.fileStore.contentURL(for: book.id)
        let original = try Data(contentsOf: contentURL)
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_book_deletion BEFORE DELETE ON books BEGIN SELECT RAISE(ABORT, '测试删除失败'); END")
        }
        do {
            try await BookDeletionService.deleteBooks(ids: [book.id], scope: .all, fileStore: fixture.fileStore, repository: repository)
            XCTFail("数据库拒绝时应报告删除失败")
        } catch {
            XCTAssertEqual(try Data(contentsOf: contentURL), original)
            let remaining = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
            XCTAssertEqual(remaining.map(\.id), [book.id])
        }
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER reject_book_deletion") }
        try await BookDeletionService.deleteBooks(ids: [book.id], scope: .all, fileStore: fixture.fileStore, repository: repository)
        let remaining = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: contentURL.path))
    }

    func testBookDeletionServiceCancellationRestoresStagedContent() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, deletionGate: gate)
        let deletion = Task {
            try await BookDeletionService.deleteBooks(ids: [book.id], scope: .all, fileStore: fixture.fileStore, repository: delayed)
        }
        for _ in 0..<200 {
            let entered = await gate.entered
            if entered { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.fileStore.contentURL(for: book.id).path))
        deletion.cancel()
        await gate.release()
        do {
            try await deletion.value
            XCTFail("取消的删除任务不能提交")
        } catch is CancellationError {
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.fileStore.contentURL(for: book.id).path))
        let remaining = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertEqual(remaining.map(\.id), [book.id])
    }

    @MainActor
    func testRandomPickerCancellationReturnsToIdleWithoutRecordingDraw() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        _ = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        model.startDraw()
        XCTAssertTrue(model.isDrawing)
        model.cancelDraw()
        model.skipAnimation()
        await model.loadPickerData()
        XCTAssertFalse(model.isDrawing)
        XCTAssertNil(model.resultBook)
        XCTAssertTrue(model.pickerState.drawCounts.isEmpty)
        model.toggleScope(.ungrouped)
        XCTAssertTrue(model.selectedScopes.isEmpty)
        await model.loadPickerData()
        XCTAssertTrue(model.selectedScopes.isEmpty)
    }

    @MainActor
    func testRandomPickerSkipRecordsOriginalWinnerOnlyOnce() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        model.startDraw()
        let winner = try XCTUnwrap(model.pendingWinner)
        model.skipAnimation()
        model.skipAnimation()
        await model.loadPickerData()
        XCTAssertEqual(model.resultBook?.id, winner.id)
        XCTAssertEqual(model.pickerState.drawCounts[book.id], 1)
        XCTAssertEqual(model.pickerState.recentBookIDs, [book.id])
        model.startDraw()
        model.skipAnimation()
        await model.loadPickerData()
        XCTAssertEqual(model.pickerState.drawCounts[book.id], 2)
        XCTAssertEqual(model.pickerState.recentBookIDs, [book.id])
        model.cancelDraw()
    }

    @MainActor
    func testRandomPickerCooldownResetPreservesHistoryAndScopeShortcutsPersist() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        var books: [Book] = []
        for index in 0..<3 {
            let url = fixture.fileStore.contentURL(for: fixture.book.id).deletingLastPathComponent().appendingPathComponent("抽取\(index).txt")
            try "第一章\n第\(index)本不同正文。".write(to: url, atomically: true, encoding: .utf8)
            books.append(try await service.importFixture(from: url))
        }
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        var winners: [UUID] = []
        for _ in 0..<3 {
            model.startDraw()
            let winner = try XCTUnwrap(model.pendingWinner)
            XCTAssertFalse(winners.contains(winner.id))
            model.skipAnimation()
            winners.append(winner.id)
        }
        XCTAssertEqual(Set(model.pickerState.recentBookIDs), Set(books.map(\.id)))
        model.startDraw()
        XCTAssertEqual(model.recentBooks.count, 3, "重置冷却不能清掉抽取记录")
        model.skipAnimation()
        let fourth = try XCTUnwrap(model.resultBook)
        XCTAssertEqual(model.pickerState.recentBookIDs.count, 3)
        XCTAssertEqual(model.pickerState.cooldownBookIDs, [fourth.id])
        XCTAssertEqual(model.pickerState.drawCounts.values.reduce(0, +), 4)
        await model.loadPickerData()
        XCTAssertEqual(model.pickerState.cooldownBookIDs, [fourth.id], "冷却独立持久化")
        XCTAssertTrue(model.allScopesSelected)
        model.toggleAllScopes()
        XCTAssertTrue(model.selectedScopes.isEmpty)
        await model.loadPickerData()
        XCTAssertTrue(model.selectedScopes.isEmpty)
        model.toggleAllScopes()
        XCTAssertEqual(model.selectedScopes, Set(model.scopeOptions))
        await model.loadPickerData()
        XCTAssertTrue(model.allScopesSelected)
        model.cancelDraw()
    }

    @MainActor
    func testRandomPickerSequenceAndCenteringForOneTwoAndManyCards() {
        let books = (0..<5).map { _ in makeBookFixture().book }
        for count in 1...5 {
            let candidates = Array(books.prefix(count))
            let winner = candidates[0]
            for _ in 0..<20 {
                let sequence = RandomBookPickerModel.animationSequence(candidates: candidates, winner: winner)
                XCTAssertEqual(sequence.last?.id, winner.id)
                if count == 1 { XCTAssertEqual(sequence.map(\.id), [winner.id]) }
                else {
                    XCTAssertFalse(zip(sequence, sequence.dropFirst()).contains { pair in pair.0.id == pair.1.id })
                }
            }
        }
        for width in [CGFloat(288), 343, 700] {
            for count in [1, 2, 31] {
                let last = count - 1
                let offset = -CGFloat(last) * 138
                XCTAssertEqual(RandomPickerCarousel.cardCenterX(index: 0, offset: 0, viewportWidth: width, cardWidth: 126, spacing: 12), width / 2)
                XCTAssertEqual(RandomPickerCarousel.cardCenterX(index: last, offset: offset, viewportWidth: width, cardWidth: 126, spacing: 12), width / 2)
            }
        }
    }

    @MainActor
    func testRandomPickerLoadCanRetryAndCancelledLoadDoesNotPublish() async throws {
        let attempts = StartupSettingsReads(failsFirst: true)
        let model = RandomBookPickerModel(repository: ModuleReviewRepository(base: PreviewLibraryRepository(), pickerReadAttempts: attempts))
        model.startDraw()
        XCTAssertFalse(model.isDrawing, "首次数据未就绪不能抽取")
        await model.loadPickerData()
        XCTAssertFalse(model.hasLoadedData)
        XCTAssertFalse(model.isLoading)
        XCTAssertNotNil(model.loadError)
        XCTAssertNil(model.errorMessage)
        await model.loadPickerData()
        XCTAssertTrue(model.hasLoadedData)
        XCTAssertNil(model.loadError)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let suspended = RandomBookPickerModel(repository: ModuleReviewRepository(base: PreviewLibraryRepository(), pickerReadGate: gate))
        let load = Task { await suspended.loadPickerData() }
        try await waitForReviewGate(gate)
        XCTAssertTrue(suspended.isLoading)
        load.cancel()
        await gate.release()
        await load.value
        XCTAssertFalse(suspended.hasLoadedData)
        XCTAssertNil(suspended.loadError)
        XCTAssertFalse(suspended.isLoading)
    }

    @MainActor
    func testRandomPickerSkippedAnimationCannotFinishAgainAfterItsOriginalDeadline() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        model.startDraw(reduceMotion: true)
        let skipped = try XCTUnwrap(model.drawTask)
        // 让旧任务开始执行即可，不依赖某个短暂的动画帧。
        await Task.yield()
        model.skipAnimation()
        model.startDraw(reduceMotion: true)
        let cancelled = try XCTUnwrap(model.drawTask)
        model.cancelDraw()
        // 等两次动画任务真正结束，避免在旧动画原定的完成时间之前误判。
        await skipped.value
        await cancelled.value
        await model.loadPickerData()
        XCTAssertEqual(model.pickerState.drawCounts[book.id], 1, "跳过只登记一次，新一轮取消也不登记")
        XCTAssertNil(model.resultBook)
        XCTAssertFalse(model.isDrawing)
    }

    @MainActor
    func testRandomPickerSpinPublishesAnimationPhasesInsteadOfEveryFrame() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        _ = try await service.importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let secondURL = fixture.fileStore.contentURL(for: fixture.book.id).deletingLastPathComponent().appendingPathComponent("动画第二本.txt")
        try "第一章\n不同的第二本正文。".write(to: secondURL, atomically: true, encoding: .utf8)
        _ = try await service.importFixture(from: secondURL)
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        var offsets: [CGFloat] = []
        let subscription = model.$carouselOffset.sink { offsets.append($0) }
        model.startDraw()
        try await waitForImportUI { model.carouselOffset < 0 }
        let afterStart = offsets.count
        let stride = model.cardWidth + model.cardSpacing
        let stopIndex = Int((-model.carouselOffset / stride).rounded())
        XCTAssertEqual(model.carouselOffset, -CGFloat(stopIndex) * stride, "动画目标必须精确在中线，不能先设置过冲位置")
        XCTAssertEqual(model.carouselBooks[stopIndex].id, model.pendingWinner?.id)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(offsets.count, afterStart, "滚动插值不得继续逐帧发布到整页模型")
        XCTAssertTrue(model.isDrawing)
        model.cancelDraw()
        await model.loadPickerData()
        XCTAssertTrue(model.pickerState.drawCounts.isEmpty)
        subscription.cancel()
    }

    @MainActor
    func testRandomPickerStartsFromPersistedCenterAndKeepsVisibleNeighborsWhenRedrawing() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        var books: [Book] = []
        for index in 0..<3 {
            let url = fixture.fileStore.contentURL(for: fixture.book.id).deletingLastPathComponent().appendingPathComponent("连续抽取\(index).txt")
            try "第一章\n连续抽取\(index)的正文。".write(to: url, atomically: true, encoding: .utf8)
            books.append(try await service.importFixture(from: url))
        }
        try await repository.saveRandomPickerState(RandomPickerState(recentBookIDs: [books[1].id]))
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        XCTAssertEqual(model.carouselBooks.first?.id, books[1].id, "打开页面以上次抽中的书作为中心")
        let stride = model.cardWidth + model.cardSpacing
        var finalWinner: UUID?
        for _ in 0..<8 {
            let previous = model.carouselBooks
            let oldCenter = Int((-model.carouselOffset / stride).rounded())
            let visible = max(0, oldCenter - 3)...min(previous.count - 1, oldCenter + 3)
            model.startDraw()
            XCTAssertTrue(model.isDrawing)
            let newCenter = Int((-model.carouselOffset / stride).rounded())
            for index in visible {
                let nextIndex = newCenter + index - oldCenter
                XCTAssertEqual(model.carouselBooks[nextIndex].id, previous[index].id, "起步时不能替换可见书籍")
                XCTAssertEqual(CGFloat(index) * stride - CGFloat(oldCenter) * stride,
                    CGFloat(nextIndex) * stride + model.carouselOffset, "裁去屏幕外旧序列时必须保持屏幕位置")
            }
            finalWinner = try XCTUnwrap(model.pendingWinner).id
            model.skipAnimation()
            let resultCenter = Int((-model.carouselOffset / stride).rounded())
            XCTAssertEqual(model.carouselBooks[resultCenter].id, finalWinner)
            XCTAssertEqual(RandomPickerCarousel.cardCenterX(index: resultCenter, offset: model.carouselOffset,
                viewportWidth: 343, cardWidth: model.cardWidth, spacing: model.cardSpacing), 171.5)
            XCTAssertGreaterThan(model.carouselBooks.count, resultCenter + 3, "中奖位右侧提前准备邻卡")
        }
        await model.loadPickerData()
        let reopened = RandomBookPickerModel(repository: repository)
        await reopened.loadPickerData()
        XCTAssertEqual(reopened.carouselBooks.first?.id, finalWinner)
        XCTAssertEqual(reopened.carouselOffset, 0)
        XCTAssertTrue(reopened.allScopesSelected)
        reopened.toggleAllScopes()
        XCTAssertTrue(reopened.selectedScopes.isEmpty)
        let group = try await repository.createGroup(name: "三态测试")
        await reopened.loadPickerData()
        reopened.toggleScope(.ungrouped)
        XCTAssertFalse(reopened.allScopesSelected)
        reopened.toggleAllScopes()
        XCTAssertTrue(reopened.allScopesSelected, "半选点击必须变为全选")
        XCTAssertTrue(reopened.selectedScopes.contains(.group(group.id)))
        await reopened.loadPickerData()
    }

    @MainActor
    func testRandomPickerBoundsHistoryBeforeSavingWhileRetainingAllCounts() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let count = max(RandomPickerState.historyLimit, RandomPickerState.cooldownLimit) + 1
        for index in 0..<count {
            let id = UUID()
            _ = try await repository.insertImportedBook(ImportedBookDraft(
                id: id, title: "抽取\(index)", author: nil, intro: nil, fileName: "\(id).txt",
                fileSize: 10, encoding: "utf-8", wordCount: 10, contentHash: id.uuidString, chapters: [],
                importedAt: Date(), sourcePath: "Books/\(id)/content.txt"
            ))
        }
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        var winners: [UUID] = []
        for _ in 0..<count {
            model.startDraw()
            model.skipAnimation()
            winners.insert(try XCTUnwrap(model.resultBook?.id), at: 0)
        }
        XCTAssertEqual(model.pickerState.recentBookIDs, Array(winners.prefix(RandomPickerState.historyLimit)))
        XCTAssertEqual(model.pickerState.cooldownBookIDs, Array(winners.prefix(RandomPickerState.cooldownLimit)))
        XCTAssertEqual(model.pickerState.drawCounts.values.reduce(0, +), count)
        await repository.pickerWrites.pending?.value
        let saved = try await repository.fetchRandomPickerState()
        XCTAssertEqual(saved, model.pickerState)
    }

    @MainActor
    func testReopenedRandomPickerWaitsForPreviousPageSave() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let base = GRDBLibraryRepository(database: database)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        do {
            let first = RandomBookPickerModel(repository: ModuleReviewRepository(base: base, pickerSaveGate: gate))
            await first.loadPickerData()
            first.startDraw()
            first.skipAnimation()
            try await waitForReviewGate(gate)
            // 第一次保存已经开始，后续连续抽取只需落最后一份包含完整次数的快照。
            for _ in 0..<5 {
                first.startDraw()
                first.skipAnimation()
            }
        }
        let repository = GRDBLibraryRepository(database: database)
        XCTAssertNotNil(repository.pickerWrites.pending)
        let reopened = RandomBookPickerModel(repository: repository)
        let loading = Task { await reopened.loadPickerData() }
        try await waitForImportUI { reopened.isLoading || reopened.hasLoadedData }
        XCTAssertFalse(reopened.hasLoadedData)
        await gate.release()
        await loading.value
        let completedSaves = await gate.entries
        XCTAssertEqual(completedSaves, 2)
        XCTAssertEqual(reopened.pickerState.drawCounts[book.id], 6)
        reopened.startDraw()
        reopened.skipAnimation()
        await repository.pickerWrites.pending?.value
        let saved = try await base.fetchRandomPickerState()
        XCTAssertEqual(saved.drawCounts[book.id], 7)
        XCTAssertEqual(saved.recentBookIDs, [book.id])
        XCTAssertEqual(saved.cooldownBookIDs, [book.id])
    }

    @MainActor
    func testFailedPickerSaveLeavesLastPersistedScopeAndAllowsNextWrite() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let saves = StartupSettingsReads(failsFirst: true)
        let repository = ModuleReviewRepository(base: base, pickerSaveAttempts: saves)
        let first = RandomBookPickerModel(repository: repository)
        await first.loadPickerData()
        first.toggleScope(.ungrouped)
        await base.pickerWrites.pending?.value
        XCTAssertNotNil(first.errorMessage)
        let reopened = RandomBookPickerModel(repository: repository)
        await reopened.loadPickerData()
        XCTAssertEqual(reopened.selectedScopes, [.ungrouped], "重新打开只能读取已成功保存的状态")
        reopened.toggleScope(.ungrouped)
        await base.pickerWrites.pending?.value
        let saved = try await base.fetchRandomPickerState()
        XCTAssertEqual(saved.selectedScopes, [])
        XCTAssertNil(reopened.errorMessage)
        let attempts = await saves.count
        XCTAssertEqual(attempts, 2)
    }

    @MainActor
    func testRandomPickerPersistsScopeChangesInOrder() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, pickerSaveGate: gate)
        let model = RandomBookPickerModel(repository: delayed)
        await model.loadPickerData()
        model.toggleScope(.ungrouped)
        model.toggleScope(.ungrouped)
        for _ in 0..<200 {
            let entered = await gate.entered
            if entered { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        for _ in 0..<20 { await Task.yield() }
        let pendingSaves = await gate.entries
        XCTAssertEqual(pendingSaves, 1)
        await gate.release()
        await model.loadPickerData()
        let completedSaves = await gate.entries
        XCTAssertEqual(completedSaves, 1, "尚未启动的中间快照无需重复落盘")
        let persisted = try await repository.fetchRandomPickerState()
        XCTAssertEqual(persisted.selectedScopes, [.ungrouped])
        XCTAssertEqual(model.selectedScopes, [.ungrouped])
    }
}

private struct DelayedStatisticsReads: ReadingStatisticsRepository {
    let gate: ModuleReviewGate
    func addReadingTime(_ entries: [ReadingTimeEntry]) async throws {}
    func clearReadingStatistics() async throws {}
    func fetchReadingStatistics() async throws -> ReadingStatistics {
        await gate.wait()
        return ReadingStatistics(daily: [:], ranking: [])
    }
}

private struct SettingsNavigationReturnTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let repository: any LibraryRepository
    let fileStore: AppFileStore
    let loader: StorageUsageLoader

    var body: some View {
        NavigationView {
            Text("书架").navigationTitle("Yomink")
                .background {
                    NavigationLink(isActive: $state.isActive) {
                        LibrarySettingsPage(repository: repository, statisticsStore: ReadingStatisticsStore(repository: repository),
                                            fileStore: fileStore, storageLoader: loader, settings: .constant(.default),
                                            onOpenBook: { _ in }, onLibraryChanged: {})
                    } label: { EmptyView() }
                    .hidden().frame(width: 0, height: 0)
                }
        }.navigationViewStyle(.stack)
    }
}

private struct TouchAreaEditorLifetimeTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let settings: ReaderSettings
    let onSave: (ReaderSettings) -> Void

    var body: some View {
        if state.isActive {
            ReaderTouchAreasEditor(settings: settings, onSave: onSave, onClose: { state.isActive = false })
        } else {
            Text("阅读设置")
        }
    }
}

private struct LibraryDrawerNavigationTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let offset: CGFloat

    var body: some View {
        LibraryNavigationContainer(drawerOffset: state.drawerIsOpen ? offset : 0, opensFromLeft: offset < 0 && state.drawerIsOpen, onRootCovered: {
            state.coveredCount += 1
            state.drawerIsOpen = false
        }, onNavigationBarHeightChange: { state.navigationBarHeight = $0 }) { frameOffset in
            ZStack {
                Color.gray
                Color.white
                    .overlay(alignment: .topLeading) { LibraryDrawerFrameMarker().frame(width: 8, height: 8) }
                    .offset(x: frameOffset)
                    .animation(nil, value: frameOffset)
            }
            .navigationTitle("书架")
        } destinations: {
            NavigationLink(isActive: $state.isActive) {
                Text("目标页")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle("目标页")
                    .navigationBarHidden(false)
            } label: { EmptyView() }
            .hidden()
            .frame(width: 0, height: 0)
        }
    }
}

private struct LibraryDrawerFrameMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.accessibilityIdentifier = "drawer-frame-marker"
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

private struct SettingsStorageLifetimeTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let repository: any LibraryRepository
    let fileStore: AppFileStore
    let loader: StorageUsageLoader
    var body: some View {
        Group {
            if state.isActive {
                LibrarySettingsPage(repository: repository, statisticsStore: ReadingStatisticsStore(repository: repository),
                    fileStore: fileStore, storageLoader: loader, settings: .constant(.default),
                    onOpenBook: { _ in }, onLibraryChanged: {})
            } else {
                Text("设置之外")
            }
        }
        .onChange(of: state.isActive) { active in
            if !active { loader.endSettingsAccess() }
        }
    }
}

@MainActor
private final class GroupAnimationTestController: LibraryGroupsTableController {
    override func loadView() {
        super.loadView()
        tableView = GroupAnimationTestTable(frame: .zero, style: .insetGrouped)
    }
}

@MainActor
private final class GroupAnimationTestTable: UITableView {
    var insertAnimations: [UITableView.RowAnimation] = []
    var deleteAnimations: [UITableView.RowAnimation] = []
    override func insertRows(at indexPaths: [IndexPath], with animation: UITableView.RowAnimation) {
        insertAnimations.append(animation)
        super.insertRows(at: indexPaths, with: animation)
    }
    override func deleteRows(at indexPaths: [IndexPath], with animation: UITableView.RowAnimation) {
        deleteAnimations.append(animation)
        super.deleteRows(at: indexPaths, with: animation)
    }
}
