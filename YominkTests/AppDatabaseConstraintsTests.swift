import Foundation
import GRDB
import XCTest
@testable import Yomink

final class AppDatabaseConstraintsTests: XCTestCase {
    func testDatabaseDateFormatterIsStableAcrossConcurrentReadsAndWrites() {
        XCTAssertEqual(DatabaseDateFormatter.string(from: Date(timeIntervalSince1970: 0)), "1970-01-01T00:00:00.000Z")
        DispatchQueue.concurrentPerform(iterations: 800) { index in
            let date = Date(timeIntervalSince1970: 1_700_000_000 + Double(index) * 1.001)
            let encoded = DatabaseDateFormatter.string(from: date)
            guard let decoded = DatabaseDateFormatter.date(from: encoded) else { return XCTFail("并发解析不能串值或失败") }
            XCTAssertEqual(decoded.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.0011)
            XCTAssertNil(DatabaseDateFormatter.date(from: "不是日期"))
        }
    }

    func testImportDropsDeletedReferencesAndMoveRejectsMissingTargetAtomically() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let deletedGroup = try await repository.createGroup(name: "即将删除")
        let deletedTag = try await repository.createTag(name: "旧标签").tag
        let keptTag = try await repository.createTag(name: "保留标签").tag
        try await repository.deleteGroup(id: deletedGroup.id)
        try await repository.deleteTag(id: deletedTag.id)
        let id = UUID()
        let draft = ImportedBookDraft(id: id, title: "失效引用导入", author: nil, intro: nil,
            fileName: "source.txt", fileSize: 10, encoding: "utf-8", wordCount: 4,
            contentHash: UUID().uuidString, chapters: [], importedAt: Date(),
            sourcePath: "Books/\(id.uuidString.lowercased())/content.txt", groupID: deletedGroup.id,
            tagIDs: [deletedTag.id, keptTag.id])
        let book = try await repository.insertImportedBook(draft)
        XCTAssertNil(book.groupID, "返回对象也必须反映事务内实际写入的分组")
        let books = try await repository.fetchBooks(scope: .ungrouped, sortOrder: .importedAt)
        XCTAssertEqual(books.map(\.id), [id])
        let tags = try await repository.fetchTags(bookID: id)
        XCTAssertEqual(tags.map(\.id), [keptTag.id])
        let originalGroup = try await repository.createGroup(name: "原分组")
        try await repository.moveBooks(ids: [id], to: originalGroup.id)
        do {
            try await repository.moveBooks(ids: [id], to: deletedGroup.id)
            XCTFail("失效目标分组不能静默移入默认书架")
        } catch LibraryRepositoryError.groupNotFound { }
        let unchanged = try await repository.fetchBooks(scope: .group(originalGroup.id), sortOrder: .importedAt)
        XCTAssertEqual(unchanged.map(\.id), [id])
        let timeout = try await database.writer.write { db in try Int.fetchOne(db, sql: "PRAGMA busy_timeout") }
        XCTAssertEqual(timeout, 5_000)
        try await repository.deleteBooks(ids: [id], scope: .all)
        do {
            try await repository.markBookOpened(id: id, at: Date())
            XCTFail("不存在的书籍不能写足迹")
        } catch {
            XCTAssertTrue(error is DatabaseError)
        }
        let count = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM reading_history") }
        XCTAssertEqual(count, 0)
    }

    func testBatchMoveRollsBackEarlierChunksAndAllowsMovingBackToUngrouped() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let group = try await repository.createGroup(name: "批量移动")
        let ids = Set((0..<1_001).map { _ in UUID() })
        try await database.writer.write { db in
            let statement = try db.makeStatement(sql: """
                INSERT INTO books(id, title, fileName, fileSize, importedAt, sourcePath)
                VALUES (?, '书', 'book.txt', 0, '2026-01-01T00:00:00.000Z', ?)
                """)
            for id in ids {
                try statement.execute(arguments: [id.uuidString, "Books/\(id.uuidString)/content.txt"])
            }
            // 第一批完成后让下一条更新失败，验证跨批次的事务边界。
            try db.execute(sql: """
                CREATE TRIGGER fail_next_chunk BEFORE UPDATE OF groupId ON books
                WHEN (SELECT COUNT(*) FROM books WHERE groupId IS NOT NULL) = 500
                BEGIN SELECT RAISE(ABORT, 'second chunk'); END
                """)
        }
        do {
            try await repository.moveBooks(ids: ids, to: group.id)
            XCTFail("第二批写入应失败")
        } catch let error as DatabaseError {
            XCTAssertEqual(error.message, "second chunk")
        }
        let unchanged = try await database.writer.write { db in
            try db.execute(sql: "DROP TRIGGER fail_next_chunk")
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM books WHERE groupId IS NULL")
        }
        XCTAssertEqual(unchanged, ids.count)
        try await repository.moveBooks(ids: ids, to: group.id)
        let moved = try await repository.fetchBooks(scope: .group(group.id), sortOrder: .importedAt)
        XCTAssertEqual(Set(moved.map(\.id)), ids)
        try await repository.moveBooks(ids: ids, to: nil)
        let ungrouped = try await repository.fetchBooks(scope: .ungrouped, sortOrder: .importedAt)
        XCTAssertEqual(Set(ungrouped.map(\.id)), ids)
    }

    func testHistoryCleanupMigrationKeepsLatestTimestampAndIDAndCreatesGroupIndex() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try AppFileStore.preview(rootURL: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try DatabaseQueue(path: store.databaseURL.path)
        try AppDatabase.makeMigrator().migrate(writer, upTo: "v9_add_book_pins")
        let first = UUID()
        let second = UUID()
        try await writer.write { db in
            for id in [first, second] {
                try db.execute(sql: """
                    INSERT INTO books (id, title, fileName, fileSize, importedAt, sourcePath)
                    VALUES (?, '迁移', 'test.txt', 0, '2026-01-01T00:00:00.000Z', 'test.txt')
                    """, arguments: [id.uuidString])
            }
            for (id, bookID, date, offset) in [
                ("old", first, "2026-01-01T00:00:00.000Z", 1),
                ("a", first, "2026-02-01T00:00:00.000Z", 2),
                ("z", first, "2026-02-01T00:00:00.000Z", 3),
                ("single", second, "2026-01-01T00:00:00.000Z", 4)
            ] {
                try db.execute(sql: "INSERT INTO reading_history (id, bookId, offset, readAt) VALUES (?, ?, ?, ?)",
                    arguments: [id, bookID.uuidString, offset, date])
            }
        }
        try writer.close()
        let upgraded = try AppDatabase(fileStore: store)
        let ids = try await upgraded.writer.read { db in try String.fetchAll(db, sql: "SELECT id FROM reading_history ORDER BY id") }
        XCTAssertEqual(ids, ["single", "z"])
        let offset = try await upgraded.writer.read { db in try Int.fetchOne(db, sql: "SELECT offset FROM reading_history WHERE id = 'z'") }
        XCTAssertEqual(offset, 3)
        let index = try await upgraded.writer.read { db in try String.fetchOne(db, sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND name = 'books_groupId_index'") }
        XCTAssertEqual(index, "books_groupId_index")
        try upgraded.writer.close()
        let reopened = try AppDatabase(fileStore: store)
        let retained = try await reopened.writer.read { db in try String.fetchAll(db, sql: "SELECT id FROM reading_history ORDER BY id") }
        XCTAssertEqual(retained, ids)
    }


    func testHistoryUniqueIndexHandlesRowsWrittenAfterV10Cleanup() async throws {
        let writer = try DatabaseQueue()
        let migrator = AppDatabase.makeMigrator()
        try migrator.migrate(writer, upTo: "v10_library_indexes_and_history_cleanup")
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO books (id, title, fileName, fileSize, importedAt, sourcePath)
                VALUES ('bk', '迁移', 'book.txt', 8, '2026-01-01T00:00:00.000Z', 'book.txt');
                INSERT INTO reading_history (id, bookId, offset, readAt) VALUES
                    ('z', 'bk', 1, '2026-01-01T00:00:00.000Z'),
                    ('a', 'bk', 2, '2026-02-01T00:00:00.000Z'),
                    ('b', 'bk', 3, '2026-02-01T00:00:00.000Z');
                """)
        }
        try migrator.migrate(writer)
        try await writer.read { db in
            XCTAssertEqual(try String.fetchAll(db, sql: "SELECT id FROM reading_history"), ["b"])
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
            XCTAssertEqual(try String.fetchOne(db, sql: "PRAGMA integrity_check"), "ok")
        }
    }

    @MainActor
    func testReopeningWaitsForFinalProgressAndRejectsOldSessionWrites() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await insertBook(title: "快速重开", contentHash: "open", repository: repository)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let old = ReaderProgressWriter(repository: ModuleReviewRepository(base: repository, progressSaveGate: gate),
                                       openedAt: Date(timeIntervalSince1970: 100))
        let earlier = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 1, globalProgress: 0.1)
        let final = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 7, globalProgress: 0.7)
        old.save(earlier)
        try await waitForReviewGate(gate)
        old.save(final)
        let reopening = Task {
            await ReaderProgressWriter.waitForPendingSave(repository: repository, bookID: book.id)
            return try await repository.fetchReadingProgress(bookID: book.id)
        }
        await gate.release()
        let restored = try await reopening.value
        XCTAssertEqual(restored, final)
        let latest = ReaderProgressWriter(repository: repository, openedAt: Date(timeIntervalSince1970: 200))
        try await latest.save(earlier).value
        try await old.save(final).value
        let saved = try await repository.fetchReadingProgress(bookID: book.id)
        let history = try await repository.fetchReadingHistory(limit: 10)
        XCTAssertEqual(saved, earlier)
        XCTAssertEqual(history.map(\.readAt), [Date(timeIntervalSince1970: 200)])
    }

    func testShelfCountsAndStartupLatestAreIndependentOfCurrentGroup() async throws {
        let repo = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let group = try await repo.createGroup(name: "书架分组")
        let a = try await insertBook(title: "组内", contentHash: "a", repository: repo)
        let b = try await insertBook(title: "组外", contentHash: "b", repository: repo)
        try await repo.moveBooks(ids: [a.id], to: group.id)
        _ = try await repo.setBookFavorite(id: a.id, isFavorite: true)
        try await repo.markBookOpened(id: b.id, at: Date())
        let snapshot = try await repo.fetchShelf(scope: .group(group.id), sortOrder: .importedAt, includeLatest: true)
        XCTAssertEqual(snapshot.books.map(\.id), [a.id])
        XCTAssertEqual(snapshot.latestBook?.id, b.id)
        XCTAssertEqual(snapshot.counts, LibraryCounts(groups: [group.id: 1], ungrouped: 1, favorites: 1))
        try await repo.deleteGroup(id: group.id)
        let after = try await repo.fetchShelf(scope: .ungrouped, sortOrder: .lastReadAt, includeLatest: false)
        XCTAssertEqual(after.counts.ungrouped, 2)
        XCTAssertEqual(after.books.count, 2)
        XCTAssertNil(after.latestBook)
    }

    func testReplacementOffsetsMigrateExistingRowsAndRejectNegativeValues() async throws {
        let writer = try DatabaseQueue()
        let migrator = AppDatabase.makeMigrator()
        try migrator.migrate(writer, upTo: "v11_chapter_references_and_latest_history")
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO books (id, title, fileName, fileSize, importedAt, sourcePath)
                    VALUES ('book', '原书', 'a.txt', 10, '2026', 'a.txt');
                INSERT INTO reading_progress (bookId, chapterOffset, updatedAt) VALUES ('book', 2, '2026');
                INSERT INTO bookmarks (id, bookId, offset, preview, createdAt) VALUES ('mark', 'book', 3, '正文', '2026');
                """)
        }
        try migrator.migrate(writer)
        try await writer.write { db in
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT chapterOffset FROM reading_progress"), 2)
            XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT offset FROM bookmarks"), 3)
            for table in ["reading_progress", "bookmarks"] {
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT replacementOffset FROM \(table)"), 0)
                try db.execute(sql: "UPDATE \(table) SET replacementOffset = 17")
                XCTAssertThrowsError(try db.execute(sql: "UPDATE \(table) SET replacementOffset = -1"))
                XCTAssertEqual(try Int.fetchOne(db, sql: "SELECT replacementOffset FROM \(table)"), 17)
            }
            try db.execute(sql: "DELETE FROM reading_progress")
            XCTAssertThrowsError(try db.execute(sql: """
                INSERT INTO reading_progress (bookId, replacementOffset, updatedAt) VALUES ('book', -1, '2026')
                """))
            XCTAssertThrowsError(try db.execute(sql: """
                INSERT INTO bookmarks (id, bookId, offset, replacementOffset, preview, createdAt)
                    VALUES ('other', 'book', 0, -1, '另一处', '2026')
                """))
        }
    }

    func testUnicodeNameMigrationKeepsExistingIDsAndBookRelations() async throws {
        let writer = try DatabaseQueue()
        let migrator = AppDatabase.makeMigrator()
        try migrator.migrate(writer, upTo: "v12_reader_replacement_offsets")
        try await writer.write { db in
            try db.execute(sql: """
                INSERT INTO book_groups (id, name, sortOrder, createdAt) VALUES
                    ('a', 'Été', 0, '2026'), ('b', 'été', 1, '2026'), ('c', 'Été (2)', 2, '2026');
                INSERT INTO tags (id, name, createdAt) SELECT id, name, createdAt FROM book_groups ORDER BY sortOrder;
                INSERT INTO books (id, title, fileName, fileSize, importedAt, groupId, sourcePath)
                    VALUES ('book', '书', 'a.txt', 1, '2026', 'b', 'a.txt');
                INSERT INTO book_tags (bookId, tagId, createdAt) VALUES ('book', 'b', '2026');
                """)
        }
        try migrator.migrate(writer)
        try await writer.write { db in
            for table in ["tags", "book_groups"] {
                XCTAssertEqual(try String.fetchAll(db, sql: "SELECT name FROM \(table) ORDER BY id"),
                               ["Été", "été (3)", "Été (2)"])
                XCTAssertThrowsError(try db.execute(sql: "UPDATE \(table) SET name = ? WHERE id = 'b'",
                                                    arguments: ["E\u{301}te\u{301}"]))
            }
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT groupId FROM books WHERE id = 'book'"), "b")
            XCTAssertEqual(try String.fetchOne(db, sql: "SELECT tagId FROM book_tags WHERE bookId = 'book'"), "b")
            XCTAssertTrue(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
        }
    }

    func testTagsAndGroupsCompareCanonicalUnicodeWithoutIgnoringAccents() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let tag = try await repository.createTag(name: "Été").tag
        let group = try await repository.createGroup(name: "Été")
        let otherTag = try await repository.createTag(name: "Ete").tag
        let otherGroup = try await repository.createGroup(name: "Ete")
        for name in ["été", "E\u{301}te\u{301}"] {
            let duplicate = try await repository.createTag(name: name)
            XCTAssertFalse(duplicate.created)
            XCTAssertEqual(duplicate.tag.id, tag.id)
            XCTAssertEqual(duplicate.tag.name, "Été")
            do {
                _ = try await repository.createGroup(name: name)
                XCTFail("分组不能重复创建")
            } catch LibraryRepositoryError.duplicateGroupName {}
            do {
                try await repository.renameGroup(id: otherGroup.id, name: name)
                XCTFail("分组不能改为同名")
            } catch LibraryRepositoryError.duplicateGroupName {}
            do {
                try await repository.renameTag(id: otherTag.id, name: name)
                XCTFail("标签不能改为同名")
            } catch LibraryRepositoryError.duplicateTagName {}
        }
        try await repository.renameTag(id: tag.id, name: "été")
        try await repository.renameGroup(id: group.id, name: "été")
    }

    func testUnchangedTagsDoNotRewriteAndOnlyNameConflictsAreHandled() async throws {
        let database = try AppDatabase.inMemory()
        let repo = GRDBLibraryRepository(database: database)
        let book = try await insertBook(title: "标签", contentHash: "tag", repository: repo)
        let first = try await repo.createTag(name: "Name")
        let second = try await repo.createTag(name: "name")
        XCTAssertTrue(first.created)
        XCTAssertFalse(second.created)
        XCTAssertEqual(first.tag.id, second.tag.id)
        _ = try await repo.updateBookDetails(id: book.id, title: book.title, author: nil, intro: nil, tagIDs: [first.tag.id])
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_delete BEFORE DELETE ON book_tags BEGIN SELECT RAISE(ABORT, '不应重写'); END")
            try db.execute(sql: "CREATE TRIGGER reject_tag BEFORE INSERT ON tags BEGIN SELECT RAISE(ABORT, '其他错误'); END")
        }
        _ = try await repo.updateBookDetails(id: book.id, title: "已改名", author: nil, intro: nil, tagIDs: [first.tag.id])
        do {
            _ = try await repo.createTag(name: "Name")
            XCTFail("已有同名标签不能吞掉其他错误")
        } catch is DatabaseError {}
    }

    func testBookPinsPersistLeadBothSortOrdersAndRespectScope() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let first = try await insertBook(title: "较早的书", contentHash: UUID().uuidString, repository: repository)
        let second = try await insertBook(title: "较新的书", contentHash: UUID().uuidString, repository: repository)
        let group = try await repository.createGroup(name: "独立分组")
        let outside = try await insertBook(title: "另一组的书", contentHash: UUID().uuidString, repository: repository)
        try await repository.moveBooks(ids: [outside.id], to: group.id)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET importedAt = ?, lastReadAt = ? WHERE id = ?",
                arguments: ["2026-01-01T00:00:00.000Z", "2026-01-01T00:00:00.000Z", first.id.uuidString])
            try db.execute(sql: "UPDATE books SET importedAt = ?, lastReadAt = ? WHERE id = ?",
                arguments: ["2026-02-01T00:00:00.000Z", "2026-02-01T00:00:00.000Z", second.id.uuidString])
        }
        try await repository.setBookPinned(id: first.id, isPinned: true)
        try await repository.setBookPinned(id: outside.id, isPinned: true)
        let fresh = GRDBLibraryRepository(database: database)
        for order in [LibrarySettings.SortOrder.importedAt, .lastReadAt] {
            let pinned = try await fresh.fetchBooks(scope: .ungrouped, sortOrder: order)
            XCTAssertEqual(pinned.map(\.id), [first.id, second.id])
            XCTAssertNotNil(pinned.first?.pinnedAt)
            XCTAssertNil(pinned.first?.favoriteAt)
            XCTAssertEqual(pinned.first?.lastReadAt, Date(timeIntervalSince1970: 1767225600))
        }
        try await repository.setBookPinned(id: first.id, isPinned: false)
        let unpinned = try await fresh.fetchBooks(scope: .ungrouped, sortOrder: .lastReadAt)
        XCTAssertEqual(unpinned.map(\.id), [second.id, first.id])
        XCTAssertTrue(unpinned.allSatisfy { $0.pinnedAt == nil })
        let grouped = try await fresh.fetchBooks(scope: .group(group.id), sortOrder: .importedAt)
        XCTAssertEqual(grouped.map(\.id), [outside.id])
    }

    func testNewImportsLeadPreviouslyReadBooksWithoutCreatingReadingHistoryAndPinsStayFirst() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let pinned = try await insertBook(title: "排序置顶", contentHash: "sort-pin", repository: repository)
        let unread = try await insertBook(title: "排序旧未读", contentHash: "sort-unread",
            importedAt: Date(timeIntervalSince1970: 50), repository: repository)
        let read = try await insertBook(title: "排序读过", contentHash: "sort-read",
            importedAt: Date(timeIntervalSince1970: 100), repository: repository)
        try await repository.markBookOpened(id: read.id, at: Date(timeIntervalSince1970: 200))
        try await repository.setBookPinned(id: pinned.id, isPinned: true)
        let imported = try await insertBook(title: "排序新导入", contentHash: "sort-new",
            importedAt: Date(timeIntervalSince1970: 300), repository: repository)
        let fresh = GRDBLibraryRepository(database: database)
        for order in [LibrarySettings.SortOrder.importedAt, .lastReadAt] {
            let books = try await fresh.fetchBooks(scope: .all, sortOrder: order)
            XCTAssertEqual(books.map(\.id), [pinned.id, imported.id, read.id, unread.id])
            XCTAssertNil(books.first { $0.id == imported.id }?.lastReadAt, "新书提前不能伪造阅读时间")
        }
        try await repository.markBookOpened(id: read.id, at: Date(timeIntervalSince1970: 400))
        let recentRead = try await fresh.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertEqual(recentRead.map(\.id), [pinned.id, read.id, imported.id, unread.id], "后续阅读仍能回到未置顶区域最前面")
        let recentImport = try await fresh.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertEqual(recentImport.map(\.id), [pinned.id, imported.id, read.id, unread.id])
        let searched = try await fresh.searchBooks(keyword: "排序", sortOrder: .lastReadAt)
        XCTAssertEqual(searched.map(\.id), recentRead.map(\.id), "搜索结果与书架使用同一排序")
        let history = try await fresh.fetchReadingHistory(limit: 20)
        XCTAssertTrue(history.allSatisfy { $0.book.id == read.id }, "导入不能产生新书的阅读足迹")
        let later = try await insertBook(title: "排序再次导入", contentHash: "sort-later",
            importedAt: Date(timeIntervalSince1970: 500), repository: repository)
        let refreshed = try await fresh.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertEqual(refreshed.map(\.id), [pinned.id, later.id, read.id, imported.id, unread.id])
    }

    func testGroupNamesRejectDuplicatesReservedAndEmptyWithoutChangingRelations() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let first = try await repository.createGroup(name: "  Fantasy  ")
        let second = try await repository.createGroup(name: "第二组")
        let book = try await insertBook(title: "保留关联的书", contentHash: UUID().uuidString, repository: repository)
        try await repository.moveBooks(ids: [book.id], to: first.id)
        for name in ["fantasy", " FANTASY "] {
            do { _ = try await repository.createGroup(name: name); XCTFail("不得新建大小写重复名称") }
            catch LibraryRepositoryError.duplicateGroupName { }
            do { try await repository.renameGroup(id: second.id, name: name); XCTFail("不得重命名为已有分组") }
            catch LibraryRepositoryError.duplicateGroupName { }
        }
        for name in ["", "　 \n", NSLocalizedString("sidebar.ungrouped", comment: "")] {
            let expected = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? LibraryRepositoryError.emptyGroupName : LibraryRepositoryError.reservedGroupName
            do { _ = try await repository.createGroup(name: name); XCTFail("应拒绝空名和保留名称") }
            catch { XCTAssertEqual(error.localizedDescription, expected.localizedDescription) }
            do { try await repository.renameGroup(id: first.id, name: name); XCTFail("重命名也应校验名称") }
            catch { XCTAssertEqual(error.localizedDescription, expected.localizedDescription) }
        }
        try await repository.renameGroup(id: first.id, name: "FANTASY")
        let groups = try await repository.fetchGroups()
        XCTAssertEqual(groups.map(\.id), [first.id, second.id])
        XCTAssertEqual(groups.map(\.name), ["FANTASY", "第二组"])
        XCTAssertEqual(groups.map(\.sortOrder), [first.sortOrder, second.sortOrder])
        let groupedBooks = try await repository.fetchBooks(scope: .group(first.id), sortOrder: .lastReadAt)
        XCTAssertEqual(groupedBooks.map(\.id), [book.id])
    }

    func testConcurrentGroupCreationChecksNameWithinWriteTransaction() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let first = Task { try await repository.createGroup(name: "SciFi") }
        let second = Task { try await repository.createGroup(name: "scifi") }
        let firstResult = await first.result
        let secondResult = await second.result
        var successes = 0
        var conflicts = 0
        for result in [firstResult, secondResult] {
            switch result {
            case .success: successes += 1
            case .failure(let error):
                if case .duplicateGroupName? = error as? LibraryRepositoryError { conflicts += 1 }
                else { XCTFail("意外错误：\(error)") }
            }
        }
        XCTAssertEqual(successes, 1)
        XCTAssertEqual(conflicts, 1)
        let groups = try await repository.fetchGroups()
        XCTAssertEqual(groups.count, 1)
    }

    func testRandomPickerCooldownAndRecentHistoryNormalizeAndPersistIndependently() async throws {
        let ids = (0..<14).map { _ in UUID() }
        let state = RandomPickerState(recentBookIDs: ids + [ids[0]], cooldownBookIDs: [ids[13], ids[12], ids[13]],
            drawCounts: [ids[0]: 3, ids[1]: -1]).normalized
        XCTAssertEqual(state.recentBookIDs, Array(ids.prefix(RandomPickerState.historyLimit)))
        XCTAssertEqual(state.cooldownBookIDs, [ids[13], ids[12]])
        XCTAssertEqual(state.drawCounts, [ids[0]: 3])
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        try await repository.saveRandomPickerState(state)
        let saved = try await repository.fetchRandomPickerState()
        XCTAssertEqual(saved, state)
        var reset = saved
        reset.cooldownBookIDs = []
        try await repository.saveRandomPickerState(reset)
        let refreshed = try await repository.fetchRandomPickerState()
        XCTAssertEqual(refreshed.recentBookIDs, state.recentBookIDs)
        XCTAssertTrue(refreshed.cooldownBookIDs.isEmpty)
        XCTAssertEqual(refreshed.drawCounts, state.drawCounts)
    }

    func testReaderWidgetDefaultsAndSavedChoicesRemainIndependent() async throws {
        let defaults = ReaderSettings.WidgetVisibility.default
        XCTAssertTrue(defaults.chapterTitle)
        XCTAssertTrue(defaults.batteryPercentage)
        XCTAssertTrue(defaults.batteryIcon)
        XCTAssertTrue(defaults.time)
        XCTAssertTrue(defaults.chapterPageProgress)
        XCTAssertFalse(defaults.globalProgress)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        var saved = ReaderSettings.default
        saved.widgetVisibility = .hidden
        try await repository.saveReaderSettings(saved)
        let fetched = try await repository.fetchReaderSettings()
        XCTAssertEqual(fetched.widgetVisibility, .hidden, "新的默认值不改写用户已保存的选择")
        try await repository.saveReaderSettings(.default)
        let reset = try await repository.fetchReaderSettings()
        XCTAssertEqual(reset.widgetVisibility, defaults)
    }

    func testLibraryDefaultsToGridWithoutOverwritingSavedListPreference() async throws {
        XCTAssertEqual(LibrarySettings.default.viewMode, .grid)
        XCTAssertEqual(LibrarySettings().viewMode, .grid)
        XCTAssertEqual(try JSONDecoder().decode(LibrarySettings.self, from: Data("{}".utf8)).viewMode, .grid)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let initial = try await repository.fetchLibrarySettings()
        XCTAssertEqual(initial.viewMode, .grid)
        try await repository.saveLibrarySettings(LibrarySettings(viewMode: .list))
        let saved = try await repository.fetchLibrarySettings()
        XCTAssertEqual(saved.viewMode, .list)
    }

    func testLibraryPreferencesRoundTripAndExistingSettingsUseNewDefaults() async throws {
        let original = try JSONDecoder().decode(LibrarySettings.self, from: Data(#"{"viewMode":"grid","sortOrder":"importedAt"}"#.utf8))
        XCTAssertEqual(original.viewMode, .grid)
        XCTAssertEqual(original.sortOrder, .importedAt)
        XCTAssertEqual(original.appearance, .system)
        XCTAssertFalse(original.resumesLastBookOnLaunch)
        let damaged = Data(#"{"appearance":"unknown","recordsReadingTime":false,"resumesLastBookOnLaunch":true}"#.utf8)
        let recovered = try JSONDecoder().decode(LibrarySettings.self, from: damaged)
        XCTAssertEqual(recovered.appearance, .system)
        XCTAssertFalse(recovered.recordsReadingTime)
        XCTAssertTrue(recovered.resumesLastBookOnLaunch)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let preferences = LibrarySettings(viewMode: .grid, sortOrder: .lastReadAt, appearance: .light, resumesLastBookOnLaunch: true)
        try await repository.saveLibrarySettings(preferences)
        let saved = try await repository.fetchLibrarySettings()
        XCTAssertEqual(saved, preferences)
        XCTAssertEqual(try JSONDecoder().decode(LibrarySettings.self, from: JSONEncoder().encode(preferences)), preferences)
    }

    func testAppSettingsRoundTripUpdatesAndMalformedValuesStayIsolated() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        var reader = ReaderSettings.default
        reader.fontSize = 24
        let id = UUID()
        let picker = RandomPickerState(selectedScopes: [.ungrouped], recentBookIDs: [id], drawCounts: [id: 3])
        try await repository.saveLibrarySettings(LibrarySettings(viewMode: .grid, sortOrder: .importedAt))
        try await repository.saveReaderSettings(reader)
        try await repository.saveRandomPickerState(picker)
        let savedReader = try await repository.fetchReaderSettings()
        let savedPicker = try await repository.fetchRandomPickerState()
        XCTAssertEqual(savedReader, reader.normalized)
        XCTAssertEqual(savedPicker, picker.normalized)
        try await repository.saveLibrarySettings(LibrarySettings(viewMode: .list, sortOrder: .importedAt))
        let updated = try await repository.fetchLibrarySettings()
        XCTAssertEqual(updated, LibrarySettings(viewMode: .list, sortOrder: .importedAt))
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE app_settings SET value = ? WHERE key = ?", arguments: ["invalid JSON", ReaderSettings.storageKey])
        }
        let resetReader = try await repository.fetchReaderSettings()
        let preservedPicker = try await repository.fetchRandomPickerState()
        let preservedLibrary = try await repository.fetchLibrarySettings()
        XCTAssertEqual(resetReader, ReaderSettings.default)
        XCTAssertEqual(preservedPicker, picker.normalized)
        XCTAssertEqual(preservedLibrary, updated)
    }

    func testImportedBookDraftBoundsAreNormalizedBeforePersisting() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let bookID = UUID()
        let chapterID = UUID()

        let book = try await repository.insertImportedBook(
            ImportedBookDraft(
                id: bookID,
                title: "Bounds",
                author: nil,
                intro: nil,
                fileName: "bounds.txt",
                fileSize: -1,
                encoding: "utf-8",
                wordCount: -10,
                contentHash: "hash-\(UUID().uuidString)",
                chapters: [
                    ImportedChapterDraft(
                        id: chapterID,
                        title: "Chapter",
                        startOffset: -20,
                        endOffset: -30,
                        sortOrder: -1,
                        source: .regex
                    )
                ],
                importedAt: Date(timeIntervalSince1970: 0),
                sourcePath: "Books/\(bookID.uuidString.lowercased())/content.txt"
            )
        )
        let chapters = try await repository.fetchChapters(bookID: bookID)

        XCTAssertEqual(book.fileSize, 0)
        XCTAssertEqual(book.wordCount, 0)
        XCTAssertEqual(chapters.first?.startOffset, 0)
        XCTAssertEqual(chapters.first?.endOffset, 0)
        XCTAssertEqual(chapters.first?.sortOrder, 0)
    }

    func testChapterSourceTriggerRejectsInvalidValuesAfterMigration() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let bookID = UUID()
        let chapterID = UUID()

        _ = try await repository.insertImportedBook(
            ImportedBookDraft(
                id: bookID,
                title: "Source",
                author: nil,
                intro: nil,
                fileName: "source.txt",
                fileSize: 10,
                encoding: "utf-8",
                wordCount: 2,
                contentHash: "hash-\(UUID().uuidString)",
                chapters: [
                    ImportedChapterDraft(
                        id: chapterID,
                        title: "Chapter",
                        startOffset: 0,
                        endOffset: 10,
                        sortOrder: 0,
                        source: .pseudo
                    )
                ],
                importedAt: Date(timeIntervalSince1970: 0),
                sourcePath: "Books/\(bookID.uuidString.lowercased())/content.txt"
            )
        )

        do {
            try await database.writer.write { db in
                try db.execute(
                    sql: "UPDATE chapters SET source = 'invalid' WHERE id = ?",
                    arguments: [chapterID.uuidString]
                )
            }
            XCTFail("Invalid chapter source should fail")
        } catch {
            let chapters = try await repository.fetchChapters(bookID: bookID)
            XCTAssertEqual(chapters.first?.source, .pseudo)
        }
    }

    func testImportedBookContentHashIsUnique() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let contentHash = "hash-\(UUID().uuidString)"
        let firstID = UUID()
        let secondID = UUID()

        let firstBook = try await repository.insertImportedBook(
            ImportedBookDraft(
                id: firstID,
                title: "First",
                author: nil,
                intro: nil,
                fileName: "first.txt",
                fileSize: 1,
                encoding: "utf-8",
                wordCount: 1,
                contentHash: contentHash,
                chapters: [],
                importedAt: Date(timeIntervalSince1970: 0),
                sourcePath: "Books/\(firstID.uuidString.lowercased())/content.txt"
            )
        )

        do {
            _ = try await repository.insertImportedBook(
                ImportedBookDraft(
                    id: secondID,
                    title: "Second",
                    author: nil,
                    intro: nil,
                    fileName: "second.txt",
                    fileSize: 1,
                    encoding: "utf-8",
                    wordCount: 1,
                    contentHash: contentHash,
                    chapters: [],
                    importedAt: Date(timeIntervalSince1970: 1),
                    sourcePath: "Books/\(secondID.uuidString.lowercased())/content.txt"
                )
            )
            XCTFail("Duplicate content hash should fail")
        } catch let error as LibraryRepositoryError {
            switch error {
            case .duplicateBookContent(let existingBook):
                XCTAssertEqual(existingBook.id, firstBook.id)
            default:
                XCTFail("Unexpected repository error: \(error)")
            }
        }

        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertEqual(books.count, 1)
    }

    func testReadingProgressBoundsAreNormalizedBeforePersisting() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let bookID = UUID()
        let chapterID = UUID()

        _ = try await repository.insertImportedBook(
            ImportedBookDraft(
                id: bookID,
                title: "Progress",
                author: nil,
                intro: nil,
                fileName: "progress.txt",
                fileSize: 10,
                encoding: "utf-8",
                wordCount: 2,
                contentHash: "hash-\(UUID().uuidString)",
                chapters: [
                    ImportedChapterDraft(
                        id: chapterID,
                        title: "Chapter",
                        startOffset: 0,
                        endOffset: 10,
                        sortOrder: 0,
                        source: .pseudo
                    )
                ],
                importedAt: Date(timeIntervalSince1970: 0),
                sourcePath: "Books/\(bookID.uuidString.lowercased())/content.txt"
            )
        )

        try await repository.saveReadingProgress(
            ReadingProgress(
                bookID: bookID,
                chapterID: chapterID,
                chapterOffset: -5,
                globalProgress: 1.5
            )
        )

        let progress = try await repository.fetchReadingProgress(bookID: bookID)
        XCTAssertEqual(progress?.chapterOffset, 0)
        XCTAssertEqual(progress?.globalProgress, 1)
    }

    func testReadingProgressRestoresOriginalByteAnchorWithoutLayoutSnapshot() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let bookID = UUID()
        let chapterID = UUID()

        _ = try await repository.insertImportedBook(
            ImportedBookDraft(
                id: bookID,
                title: "Progress Snapshot",
                author: nil,
                intro: nil,
                fileName: "progress-snapshot.txt",
                fileSize: 10,
                encoding: "utf-8",
                wordCount: 2,
                contentHash: "hash-\(UUID().uuidString)",
                chapters: [
                    ImportedChapterDraft(
                        id: chapterID,
                        title: "Chapter",
                        startOffset: 0,
                        endOffset: 10,
                        sortOrder: 0,
                        source: .pseudo
                    )
                ],
                importedAt: Date(timeIntervalSince1970: 0),
                sourcePath: "Books/\(bookID.uuidString.lowercased())/content.txt"
            )
        )

        try await repository.saveReadingProgress(
            ReadingProgress(
                bookID: bookID,
                chapterID: chapterID,
                chapterOffset: 6,
                globalProgress: 0.6
            )
        )

        let progress = try await repository.fetchReadingProgress(bookID: bookID)
        XCTAssertEqual(progress?.chapterOffset, 6)
        XCTAssertEqual(progress?.globalProgress, 0.6)
        XCTAssertEqual(progress?.chapterID, chapterID)
    }

    func testReadingProgressPageSnapshotTriggerRejectsInvalidValuesAfterMigration() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let bookID = UUID()
        let chapterID = UUID()

        _ = try await repository.insertImportedBook(
            ImportedBookDraft(
                id: bookID,
                title: "Progress Snapshot Trigger",
                author: nil,
                intro: nil,
                fileName: "progress-snapshot-trigger.txt",
                fileSize: 10,
                encoding: "utf-8",
                wordCount: 2,
                contentHash: "hash-\(UUID().uuidString)",
                chapters: [
                    ImportedChapterDraft(
                        id: chapterID,
                        title: "Chapter",
                        startOffset: 0,
                        endOffset: 10,
                        sortOrder: 0,
                        source: .pseudo
                    )
                ],
                importedAt: Date(timeIntervalSince1970: 0),
                sourcePath: "Books/\(bookID.uuidString.lowercased())/content.txt"
            )
        )

        try await repository.saveReadingProgress(
            ReadingProgress(
                bookID: bookID,
                chapterID: chapterID,
                chapterOffset: 1,
                globalProgress: 0.1
            )
        )

        do {
            try await database.writer.write { db in
                try db.execute(
                    sql: """
                    UPDATE reading_progress
                    SET pageIndex = NULL, usesPageIndex = 1
                    WHERE bookId = ?
                    """,
                    arguments: [bookID.uuidString]
                )
            }
            XCTFail("Invalid reading progress page snapshot should fail")
        } catch {
            let progress = try await repository.fetchReadingProgress(bookID: bookID)
            XCTAssertEqual(progress?.chapterOffset, 1)
        }
    }
}

final class DomainModelBoundsTests: XCTestCase {
    func testBookProgressAndSizeBoundsAreNormalized() {
        let id = UUID()
        var book = Book(
            id: id,
            title: "Bounds",
            author: nil,
            intro: nil,
            fileName: "bounds.txt",
            fileSize: -10,
            encoding: "utf-8",
            wordCount: -2,
            importedAt: Date(timeIntervalSince1970: 0),
            lastReadAt: nil,
            groupID: nil,
            progressPercentage: 1.5,
            contentHash: nil,
            sourcePath: "Books/\(id.uuidString.lowercased())/content.txt"
        )

        XCTAssertEqual(book.fileSize, 0)
        XCTAssertEqual(book.wordCount, 0)
        XCTAssertEqual(book.progressPercentage, 1)

        book.fileSize = -1
        book.wordCount = -1
        book.progressPercentage = .nan

        XCTAssertEqual(book.fileSize, 0)
        XCTAssertEqual(book.wordCount, 0)
        XCTAssertEqual(book.progressPercentage, 0)
    }

    func testReaderOffsetsAndProgressBoundsAreNormalized() {
        let bookID = UUID()
        var progress = ReadingProgress(
            bookID: bookID,
            chapterID: nil,
            chapterOffset: -1,
            globalProgress: 2
        )
        var chapter = Chapter(
            id: UUID(),
            bookID: bookID,
            title: "Chapter",
            startOffset: -10,
            endOffset: -20,
            sortOrder: -1,
            source: .pseudo
        )
        var bookmark = Bookmark(
            id: UUID(),
            bookID: bookID,
            chapterID: nil,
            offset: -1,
            preview: "",
            createdAt: Date(timeIntervalSince1970: 0)
        )

        XCTAssertEqual(progress.chapterOffset, 0)
        XCTAssertEqual(progress.globalProgress, 1)
        XCTAssertEqual(chapter.startOffset, 0)
        XCTAssertEqual(chapter.endOffset, 0)
        XCTAssertEqual(chapter.sortOrder, 0)
        XCTAssertEqual(bookmark.offset, 0)

        progress = ReadingProgress(bookID: bookID, chapterID: nil, chapterOffset: -5, globalProgress: -.infinity)
        chapter.startOffset = 50
        chapter.endOffset = 10
        chapter.sortOrder = -3
        bookmark.offset = -7

        XCTAssertEqual(progress.chapterOffset, 0)
        XCTAssertEqual(progress.globalProgress, 0)
        XCTAssertEqual(chapter.startOffset, 50)
        XCTAssertEqual(chapter.endOffset, 50)
        XCTAssertEqual(chapter.sortOrder, 0)
        XCTAssertEqual(bookmark.offset, 0)
    }

    func testImportedDraftBoundsAreNormalized() {
        let bookID = UUID()
        let chapter = ImportedChapterDraft(
            id: UUID(),
            title: "Chapter",
            startOffset: -10,
            endOffset: -20,
            sortOrder: -1,
            source: .regex
        )
        let draft = ImportedBookDraft(
            id: bookID,
            title: "Draft",
            author: nil,
            intro: nil,
            fileName: "draft.txt",
            fileSize: -10,
            encoding: "utf-8",
            wordCount: -2,
            contentHash: "hash",
            chapters: [chapter],
            importedAt: Date(timeIntervalSince1970: 0),
            sourcePath: "Books/\(bookID.uuidString.lowercased())/content.txt"
        )

        XCTAssertEqual(draft.fileSize, 0)
        XCTAssertEqual(draft.wordCount, 0)
        XCTAssertEqual(draft.chapters[0].startOffset, 0)
        XCTAssertEqual(draft.chapters[0].endOffset, 0)
        XCTAssertEqual(draft.chapters[0].sortOrder, 0)
    }
}

final class AppFileStoreDeletionStagingTests: XCTestCase {
    func testMalformedStagingDirectoryDoesNotPreventDatabaseStartup() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try AppFileStore.preview(rootURL: root)
        defer { try? manager.removeItem(at: root) }
        let staging = store.booksURL.appendingPathComponent(".deleting")
        let content = Data("保留异常现场".utf8)
        // 用普通文件占据目录路径，稳定模拟目录枚举失败，不依赖系统权限行为。
        try content.write(to: staging)
        let database = try AppDatabase(fileStore: store)
        let table = try database.writer.read { db in
            try String.fetchOne(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'books'")
        }
        XCTAssertEqual(table, "books")
        XCTAssertEqual(try Data(contentsOf: staging), content)
    }

    func testStagedDeletionRecoveryRestoresFilesForExistingBook() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let bookID = UUID()
        let contentURL = fileStore.contentURL(for: bookID)
        try FileManager.default.createDirectory(
            at: fileStore.bookDirectoryURL(for: bookID),
            withIntermediateDirectories: true
        )
        try Data("body".utf8).write(to: contentURL)

        let stagedURL = try XCTUnwrap(fileStore.stageBookFilesForDeletion(id: bookID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: contentURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedURL.path))

        try fileStore.recoverStagedBook(stagedURL, id: bookID, fileSize: 4, contentHash: nil)

        XCTAssertTrue(FileManager.default.fileExists(atPath: contentURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
    }

    func testStagedDeletionRecoveryRemovesFilesForDeletedBook() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let bookID = UUID()
        try FileManager.default.createDirectory(
            at: fileStore.bookDirectoryURL(for: bookID),
            withIntermediateDirectories: true
        )
        try Data("body".utf8).write(to: fileStore.contentURL(for: bookID))

        let stagedURL = try XCTUnwrap(fileStore.stageBookFilesForDeletion(id: bookID))
        _ = try AppDatabase(fileStore: fileStore)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileStore.bookDirectoryURL(for: bookID).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedURL.path))
    }
}

final class BookExportServiceTests: XCTestCase {
    func testStartupCleanupRemovesOnlyAbandonedExportDirectories() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = try AppFileStore.preview(rootURL: root)
        defer { try? manager.removeItem(at: root) }
        let book = try makeBook(title: "分享期间保留", content: "导出正文", fileStore: store)
        let active = try BookExportService.exportURLs(for: [book], fileStore: store)
        defer { BookExportService.cleanupExportDirectory(active.directoryURL) }
        let abandoned = manager.temporaryDirectory.appendingPathComponent("YominkExports-\(UUID().uuidString)", isDirectory: true)
        defer { try? manager.removeItem(at: abandoned) }
        try manager.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try Data("旧导出".utf8).write(to: abandoned.appendingPathComponent("old.txt"))
        BookExportService.cleanupAbandonedExports()
        XCTAssertFalse(manager.fileExists(atPath: abandoned.path))
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(active.urls.first), encoding: .utf8), "导出正文")

        let unrelated = root.appendingPathComponent("YominkExports-not-a-uuid", isDirectory: true)
        let protected = root.appendingPathComponent("protected", isDirectory: true)
        let link = root.appendingPathComponent("YominkExports-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: unrelated, withIntermediateDirectories: true)
        try manager.createDirectory(at: protected, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: link, withDestinationURL: protected)
        BookExportService.cleanupAbandonedExports(in: root)
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))
        XCTAssertTrue(manager.fileExists(atPath: protected.path))
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), protected.path)
    }

    func testExportNamesIgnoreCaseNormalizeUnicodeAndNeverStartWithDot() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try AppFileStore.preview(rootURL: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let longTitle = String(repeating: "A", count: 1200)
        let titles = ["Test", "test", "Café", "Cafe\u{301}", "..", ".秘密", longTitle, longTitle.lowercased() + "尾"]
        let books = try titles.enumerated().map { try makeBook(title: $0.element, content: "正文 \($0.offset)", fileStore: store) }
        let files = try BookExportService.exportURLs(for: books, fileStore: store)
        defer { BookExportService.cleanupExportDirectory(files.directoryURL) }
        let names = files.urls.map(\.lastPathComponent)
        XCTAssertEqual(names.prefix(2), ["Test.txt", "test 2.txt"])
        XCTAssertTrue(names[3].contains(" 2.txt"))
        XCTAssertEqual(books.map(\.title), titles)
        XCTAssertTrue(names[6].hasSuffix(".txt"))
        XCTAssertTrue(names[7].hasSuffix(" 2.txt"))
        XCTAssertTrue(names.allSatisfy { $0.utf8.count <= 255 })
        XCTAssertTrue(names.allSatisfy { !$0.hasPrefix(".") })
        XCTAssertEqual(Set(names.map { $0.precomposedStringWithCanonicalMapping.lowercased() }).count, titles.count)
        for (index, url) in files.urls.enumerated() {
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "正文 \(index)")
        }
    }

    func testStorageScannerUsesSameCategoriesThroughSymbolicRootAlias() async throws {
        let manager = FileManager.default
        let container = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: container) }
        let realRoot = container.appendingPathComponent("actual", isDirectory: true)
        let realStore = try AppFileStore.preview(rootURL: realRoot)
        let aliasRoot = container.appendingPathComponent("alias", isDirectory: true)
        try manager.createSymbolicLink(at: aliasRoot, withDestinationURL: realRoot)
        let aliasStore = try AppFileStore.preview(rootURL: aliasRoot)
        let book = try makeBook(title: "软链路径", content: String(repeating: "正文", count: 4_000), fileStore: aliasStore)
        let cache = realStore.bookDirectoryURL(for: book.id).appendingPathComponent("index.cache")
        let other = realStore.applicationSupportURL.appendingPathComponent("metadata.bin")
        try Data(repeating: 1, count: 5_000).write(to: cache)
        try Data(repeating: 2, count: 6_000).write(to: other)
        for suffix in ["", "-wal", "-shm"] {
            try Data(repeating: 3, count: 7_000).write(to: URL(fileURLWithPath: realStore.databaseURL.path + suffix))
        }
        let alias = try await StorageUsageScanner.snapshot(fileStore: aliasStore, books: [book], groups: [])
        let direct = try await StorageUsageScanner.snapshot(fileStore: realStore, books: [book], groups: [])
        let aliasCategories = Dictionary(uniqueKeysWithValues: alias.categories.map { ($0.kind.rawValue, $0.bytes) })
        let directCategories = Dictionary(uniqueKeysWithValues: direct.categories.map { ($0.kind.rawValue, $0.bytes) })
        for kind in ["txt", "database", "indexCache", "other"] {
            XCTAssertGreaterThan(try XCTUnwrap(aliasCategories[kind]), 0, "软链根目录不能导致分类归零")
            XCTAssertEqual(aliasCategories[kind], directCategories[kind], "通过软链访问必须得到同一分类")
        }
        XCTAssertGreaterThan(try XCTUnwrap(alias.books.first).bytes, 0)
        XCTAssertEqual(alias.books.first?.bytes, direct.books.first?.bytes)
        XCTAssertEqual(alias.books.first?.bytes, aliasCategories["txt"])
    }

    func testStorageScannerClassifiesEachFileAndCancelsWithoutAResult() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try AppFileStore.preview(rootURL: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try makeBook(title: "正文", content: String(repeating: "中文", count: 4_000), fileStore: store)
        let index = store.bookDirectoryURL(for: book.id).appendingPathComponent("index.cache")
        let other = store.applicationSupportURL.appendingPathComponent("metadata.bin")
        try Data(repeating: 2, count: 5_000).write(to: index)
        try Data(repeating: 3, count: 6_000).write(to: other)
        try Data(repeating: 4, count: 7_000).write(to: store.databaseURL)
        func size(_ url: URL) throws -> Int64 {
            let values = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey])
            return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
        }
        let scan = try await StorageUsageScanner.snapshot(fileStore: store, books: [book], groups: [])
        let categories = Dictionary(uniqueKeysWithValues: scan.categories.map { ($0.kind.rawValue, $0.bytes) })
        XCTAssertEqual(categories["txt"], try size(store.contentURL(for: book.id)))
        XCTAssertEqual(categories["database"], try size(store.databaseURL))
        XCTAssertEqual(categories["indexCache"], try size(index))
        XCTAssertEqual(categories["other"], try size(other))
        XCTAssertEqual(scan.books.first?.bytes, categories["txt"])
        let task = Task { try await StorageUsageScanner.snapshot(fileStore: store, books: [book], groups: []) }
        task.cancel()
        do { _ = try await task.value; XCTFail("取消扫描不能返回成功快照") }
        catch is CancellationError { }
        let unread = StorageBookUsage(book: book, bytes: 0)
        XCTAssertTrue(StorageBookFilter.longUnread.includes(unread, groups: [], now: Date()))
        XCTAssertTrue(StorageBookFilter.unread.includes(unread, groups: [], now: Date()))
    }


    func testAsyncExportReturnsFilesAndCleansFailedCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("AsyncExport-\(UUID())")
        let fileStore = try AppFileStore.preview(rootURL: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try makeBook(title: "异步", content: "后台正文", fileStore: fileStore)
        let export = try await BookExportService.prepareExport(for: [book], fileStore: fileStore)
        defer { BookExportService.cleanupExportDirectory(export.directoryURL) }
        XCTAssertEqual(try String(contentsOf: export.urls[0], encoding: .utf8), "后台正文")
        let missing = try makeBook(title: "缺失", content: "正文", fileStore: fileStore)
        try FileManager.default.removeItem(at: fileStore.contentURL(for: missing.id))
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("YominkExports-") })
        do {
            _ = try await BookExportService.prepareExport(for: [book, missing], fileStore: fileStore)
            XCTFail("缺失正文必须使导出失败")
        } catch { }
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("YominkExports-") })
        XCTAssertEqual(after, before)
    }

    @MainActor
    func testCancelledAsyncExportDoesNotLeaveTemporaryDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CancelledExport-\(UUID())")
        let fileStore = try AppFileStore.preview(rootURL: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let book = try makeBook(title: "取消", content: "正文", fileStore: fileStore)
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("YominkExports-") })
        let task = Task { try await BookExportService.prepareExport(for: [book], fileStore: fileStore) }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("取消的导出不应成功返回")
        } catch is CancellationError {
        }
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
            .filter { $0.hasPrefix("YominkExports-") })
        XCTAssertEqual(after, before)
    }

    func testFailedBatchExportRemovesPartiallyCopiedFiles() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer { try? FileManager.default.removeItem(at: rootURL) }
        let first = try makeBook(title: "正常", content: "正文", fileStore: fileStore)
        let missing = try makeBook(title: "缺失", content: "正文", fileStore: fileStore)
        try FileManager.default.removeItem(at: fileStore.contentURL(for: missing.id))
        let independent = try BookExportService.exportURLs(for: [first], fileStore: fileStore)
        defer { BookExportService.cleanupExportDirectory(independent.directoryURL) }
        let temporaryURL = FileManager.default.temporaryDirectory
        let before = Set(try FileManager.default.contentsOfDirectory(atPath: temporaryURL.path)
            .filter { $0.hasPrefix("YominkExports-") })
        XCTAssertThrowsError(try BookExportService.exportURLs(for: [first, missing], fileStore: fileStore))
        let truncated = try makeBook(title: "截断的书", content: "完整正文", fileStore: fileStore)
        try Data("完整".utf8).write(to: fileStore.contentURL(for: truncated.id))
        XCTAssertThrowsError(try BookExportService.exportURLs(for: [first, truncated], fileStore: fileStore)) {
            XCTAssertTrue($0.localizedDescription.contains(truncated.title))
        }
        let after = Set(try FileManager.default.contentsOfDirectory(atPath: temporaryURL.path)
            .filter { $0.hasPrefix("YominkExports-") })
        XCTAssertEqual(after, before)
        XCTAssertEqual(try String(contentsOf: independent.urls[0], encoding: .utf8), "正文")
    }

    func testExportURLsDeduplicatesFileNamesForSameTitle() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let firstBook = try makeBook(title: "Same", content: "first", fileStore: fileStore)
        let secondBook = try makeBook(title: "Same", content: "second", fileStore: fileStore)

        let export = try BookExportService.exportURLs(
            for: [firstBook, secondBook],
            fileStore: fileStore
        )
        defer {
            BookExportService.cleanupExportDirectory(export.directoryURL)
        }
        let urls = export.urls

        XCTAssertEqual(urls.map(\.lastPathComponent), ["Same.txt", "Same 2.txt"])
        XCTAssertEqual(try String(contentsOf: urls[0], encoding: .utf8), "first")
        XCTAssertEqual(try String(contentsOf: urls[1], encoding: .utf8), "second")
    }

    func testLongExportNamesReserveWholeGraphemesAndSuffix() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try AppFileStore.preview(rootURL: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let title = String(repeating: "中文👨‍👩‍👧‍👦", count: 100)
        let book = try makeBook(title: title, content: "正文", fileStore: store)
        let files = try BookExportService.exportURLs(for: Array(repeating: book, count: 12), fileStore: store)
        defer { BookExportService.cleanupExportDirectory(files.directoryURL) }
        XCTAssertEqual(Set(files.urls).count, 12)
        for (index, url) in files.urls.enumerated() {
            let suffix = index == 0 ? ".txt" : " \(index + 1).txt"
            XCTAssertTrue(url.lastPathComponent.hasSuffix(suffix))
            XCTAssertTrue(title.hasPrefix(url.lastPathComponent.dropLast(suffix.count)))
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "正文")
        }
    }

    func testSeparateExportsUseIndependentDirectories() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let book = try makeBook(title: "Export", content: "body", fileStore: fileStore)
        let firstExport = try BookExportService.exportURLs(for: [book], fileStore: fileStore)
        let secondExport = try BookExportService.exportURLs(for: [book], fileStore: fileStore)
        defer {
            BookExportService.cleanupExportDirectory(firstExport.directoryURL)
            BookExportService.cleanupExportDirectory(secondExport.directoryURL)
        }

        XCTAssertNotEqual(firstExport.directoryURL, secondExport.directoryURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstExport.urls[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondExport.urls[0].path))

        BookExportService.cleanupExportDirectory(firstExport.directoryURL)

        XCTAssertFalse(FileManager.default.fileExists(atPath: firstExport.urls[0].path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondExport.urls[0].path))
    }

    private func makeBook(
        title: String,
        content: String,
        fileStore: AppFileStore
    ) throws -> Book {
        let bookID = UUID()
        let contentURL = fileStore.contentURL(for: bookID)
        try FileManager.default.createDirectory(
            at: fileStore.bookDirectoryURL(for: bookID),
            withIntermediateDirectories: true
        )
        try Data(content.utf8).write(to: contentURL, options: .atomic)

        return Book(
            id: bookID,
            title: title,
            author: nil,
            intro: nil,
            fileName: contentURL.lastPathComponent,
            fileSize: Int64(content.utf8.count),
            encoding: "utf-8",
            wordCount: content.count,
            importedAt: Date(timeIntervalSince1970: 0),
            lastReadAt: nil,
            groupID: nil,
            progressPercentage: 0,
            contentHash: nil,
            sourcePath: try fileStore.relativePath(for: contentURL)
        )
    }
}

final class ReadingHistoryLimitTests: XCTestCase {
    @MainActor
    func testHistoryPagesThroughTiedDatesAndClearsUnloadedRows() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let time = Date(timeIntervalSince1970: 123456.375)
        for index in 0..<108 {
            let book = try await insertBook(title: "足迹\(index)", contentHash: UUID().uuidString, repository: repository)
            try await repository.markBookOpened(id: book.id, at: time)
        }
        let all = try await repository.fetchReadingHistory(limit: 200)
        XCTAssertEqual(all.count, 108)
        let reads = StartupSettingsReads()
        let model = ReadingHistoryModel(repository: ModuleReviewRepository(base: repository, historyReads: reads))
        await model.reload()
        XCTAssertEqual(model.items, Array(all.prefix(50)))
        let boundary = try XCTUnwrap(model.items.last)
        model.delete(boundary)
        await model.waitForPendingMutations()
        let next = try await repository.fetchReadingHistory(limit: 50, before: boundary)
        XCTAssertEqual(next, Array(all[50..<100]))
        await reads.failNextRead()
        await model.loadMore()
        XCTAssertNotNil(model.loadError)
        XCTAssertEqual(model.items, Array(all.prefix(49)))
        await model.retry()
        XCTAssertNil(model.loadError)
        XCTAssertEqual(model.items.count, 99)
        XCTAssertTrue(model.canLoadMore)
        await model.loadMore()
        XCTAssertFalse(model.canLoadMore)
        XCTAssertEqual(model.items, all.filter { $0.id != boundary.id })
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let fresh = ReadingHistoryModel(repository: ModuleReviewRepository(base: repository, historyAppendGate: gate))
        await fresh.reload()
        XCTAssertTrue(fresh.canLoadMore)
        let stalePage = Task { await fresh.loadMore() }
        try await waitForReviewGate(gate)
        await fresh.loadMore()
        let requests = await gate.entries
        XCTAssertEqual(requests, 1)
        fresh.clear()
        await fresh.waitForPendingMutations()
        await gate.release()
        await stalePage.value
        XCTAssertTrue(fresh.items.isEmpty)
        XCTAssertFalse(fresh.canLoadMore)
        let remaining = try await repository.fetchReadingHistory(limit: 1)
        XCTAssertTrue(remaining.isEmpty)
    }

    func testOpeningBookReplacesAllItsOldHistoryAndInsertFailureRollsBack() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let first = try await insertBook(title: "第一本", contentHash: UUID().uuidString, repository: repository)
        let second = try await insertBook(title: "第二本", contentHash: UUID().uuidString, repository: repository)
        try await repository.markBookOpened(id: second.id, at: Date(timeIntervalSince1970: 5))
        do {
            try await database.writer.write { db in
                try db.execute(sql: "INSERT INTO reading_history (id, bookId, offset, readAt) VALUES (?, ?, 0, ?)",
                    arguments: [UUID().uuidString, second.id.uuidString, "2020-01-01T00:00:00Z"])
            }
            XCTFail("同一本书不能保存两条足迹")
        } catch let error as DatabaseError {
            XCTAssertEqual(error.extendedResultCode, .SQLITE_CONSTRAINT_UNIQUE)
        }
        for index in 10...20 { try await repository.markBookOpened(id: first.id, at: Date(timeIntervalSince1970: TimeInterval(index))) }
        let count = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM reading_history") }
        XCTAssertEqual(count, 2, "每书一行，其他书的历史不能被清理")
        let before = try await repository.fetchReadingHistory(limit: 30)
        XCTAssertEqual(before.map(\.book.id), [first.id, second.id])
        XCTAssertEqual(before.first?.readAt, Date(timeIntervalSince1970: 20))
        let openedBefore = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_history_insert BEFORE INSERT ON reading_history BEGIN SELECT RAISE(ABORT, '测试插入失败'); END")
        }
        let oldProgress = try await repository.fetchReadingProgress(bookID: first.id)
        do {
            let moved = ReadingProgress(bookID: first.id, chapterID: nil, chapterOffset: 8, globalProgress: 0.8)
            try await repository.saveReadingProgress(moved, openedAt: Date(timeIntervalSince1970: 30))
            XCTFail("应拒绝登记")
        }
        catch { }
        let after = try await repository.fetchReadingHistory(limit: 30)
        XCTAssertEqual(after, before, "插入失败必须恢复被删除的旧足迹")
        let afterFailure = try await repository.fetchReadingProgress(bookID: first.id)
        XCTAssertEqual(afterFailure, oldProgress)
        let openedAfter = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertEqual(openedAfter, openedBefore, "lastReadAt 与足迹登记共同回滚")
    }

    func testFetchReadingHistoryReturnsEmptyWhenLimitIsNotPositive() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let bookID = UUID()

        _ = try await repository.insertImportedBook(
            ImportedBookDraft(
                id: bookID,
                title: "History",
                author: nil,
                intro: nil,
                fileName: "history.txt",
                fileSize: 10,
                encoding: "utf-8",
                wordCount: 2,
                contentHash: "hash-\(UUID().uuidString)",
                chapters: [],
                importedAt: Date(timeIntervalSince1970: 0),
                sourcePath: "Books/\(bookID.uuidString.lowercased())/content.txt"
            )
        )
        try await repository.markBookOpened(id: bookID, at: Date(timeIntervalSince1970: 1))

        let positiveHistory = try await repository.fetchReadingHistory(limit: 1)
        let zeroLimitHistory = try await repository.fetchReadingHistory(limit: 0)
        let negativeLimitHistory = try await repository.fetchReadingHistory(limit: -1)

        XCTAssertEqual(positiveHistory.count, 1)
        XCTAssertTrue(zeroLimitHistory.isEmpty)
        XCTAssertTrue(negativeLimitHistory.isEmpty)
    }

    func testPreviewReadingHistoryReturnsEmptyWhenLimitIsNotPositive() async throws {
        let repository = PreviewLibraryRepository()

        let positiveHistory = try await repository.fetchReadingHistory(limit: 1)
        let zeroLimitHistory = try await repository.fetchReadingHistory(limit: 0)
        let negativeLimitHistory = try await repository.fetchReadingHistory(limit: -1)

        XCTAssertEqual(positiveHistory.count, 1)
        XCTAssertTrue(zeroLimitHistory.isEmpty)
        XCTAssertTrue(negativeLimitHistory.isEmpty)
    }
}

final class BookSearchEscapingTests: XCTestCase {
    func testSearchBooksTreatsPercentAndUnderscoreAsLiteralCharacters() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)

        _ = try await insertBook(
            title: "100% Real",
            contentHash: "hash-\(UUID().uuidString)",
            repository: repository
        )
        _ = try await insertBook(
            title: "100x Real",
            contentHash: "hash-\(UUID().uuidString)",
            repository: repository
        )
        _ = try await insertBook(
            title: "Under_score",
            contentHash: "hash-\(UUID().uuidString)",
            repository: repository
        )
        _ = try await insertBook(
            title: "UnderXscore",
            contentHash: "hash-\(UUID().uuidString)",
            repository: repository
        )

        let percentResults = try await repository.searchBooks(
            keyword: "100%",
            sortOrder: .importedAt
        )
        let underscoreResults = try await repository.searchBooks(
            keyword: "Under_",
            sortOrder: .importedAt
        )

        XCTAssertEqual(percentResults.map(\.title), ["100% Real"])
        XCTAssertEqual(underscoreResults.map(\.title), ["Under_score"])
    }

    func testPinyinKeyboardVSupportsUmlautWithoutChangingOrdinaryU() async throws {
        for (title, queries) in [
            ("绿野仙踪", ["lv", "lvye", "luye", "lǜyě", "lyxz"]),
            ("女帝", ["nvdi", "nudi", "nǚ", "nd"]),
            ("旅行日记", ["lvxing", "luxing", "lxrj"])
        ] {
            for query in queries { XCTAssertTrue(BookTitleSearch(keyword: query).matches(title), "\(title): \(query)") }
        }
        XCTAssertFalse(BookTitleSearch(keyword: "lv").matches("陆地"))
        XCTAssertTrue(BookTitleSearch(keyword: "lu").matches("陆地"))
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await insertBook(title: "女帝与绿野仙踪", contentHash: UUID().uuidString, repository: repository)
        for query in ["nvdi", "lvye", "nudi", "luye"] {
            let found = try await repository.searchBooks(keyword: query, sortOrder: .lastReadAt)
            XCTAssertEqual(found.map(\.id), [book.id])
        }
    }

    func testSearchHistoryPrunesStoredRowsAndRefreshesExistingKeyword() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        for index in 0..<25 { try await repository.saveSearchKeyword("关键词\(index)") }
        let count = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM search_history") }
        XCTAssertEqual(count, 20)
        let history = try await repository.fetchSearchHistory()
        XCTAssertEqual(history.map(\.keyword), (5..<25).reversed().map { "关键词\($0)" })
        let kept = try XCTUnwrap(history.first { $0.keyword == "关键词5" })
        try await repository.saveSearchKeyword("  关键词5  ")
        let refreshed = try await repository.fetchSearchHistory()
        XCTAssertEqual(refreshed.first?.keyword, "关键词5")
        XCTAssertEqual(refreshed.first?.id, kept.id)
        XCTAssertEqual(refreshed.count, 20)
        let afterRefreshCount = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM search_history") }
        XCTAssertEqual(afterRefreshCount, 20)
    }

    func testBookTitleSearchSupportsFullPinyinInitialsAndLiteralQueries() {
        for query in ["斗罗", "douluo", "dldl", "dl", "luo", "DOULUO", "  Dou Luo  ", "dǒu luó", "ｄｏｕｌｕｏ"] {
            XCTAssertTrue(BookTitleSearch(keyword: query).matches("斗罗大陆"), query)
        }
        for query in ["", "  ", "不存在", "xyz", "%", "_", "dou%", "d_l"] {
            XCTAssertFalse(BookTitleSearch(keyword: query).matches("斗罗大陆"), query)
        }
        XCTAssertTrue(BookTitleSearch(keyword: "100%").matches("100% Real"))
        XCTAssertFalse(BookTitleSearch(keyword: "100%").matches("100x Real"))
        XCTAssertTrue(BookTitleSearch(keyword: "under_").matches("Under_score"))
        XCTAssertFalse(BookTitleSearch(keyword: "under_").matches("UnderXscore"))
        XCTAssertTrue(BookTitleSearch(keyword: "\\").matches("A\\B"))
        XCTAssertFalse(BookTitleSearch(keyword: "\\").matches("AB"))
        XCTAssertTrue(BookTitleSearch(keyword: "vip").matches("斗罗 VIP 2"))
    }

    func testBookTitleSearchUsesPhraseReadingsAndKnownAmbiguousReadings() {
        let fixtures: [(String, [String])] = [
            ("长安十二时辰", ["changan", "ca"]),
            ("長安十二時辰", ["changan", "ca"]),
            ("重庆往事", ["chongqing", "cq"]),
            ("重慶往事", ["chongqing", "cq"]),
            ("重生之音乐人生", ["chongsheng", "yin yue", "cszyyrs"]),
            ("快乐成长", ["kuaile", "chengzhang", "klcz"]),
            ("長生傳記", ["changsheng", "zhuanji", "cszj"]),
            ("朝阳", ["zhaoyang", "chaoyang", "zy", "cy"])
        ]
        for (title, queries) in fixtures {
            for query in queries { XCTAssertTrue(BookTitleSearch(keyword: query).matches(title), "\(title): \(query)") }
        }
        XCTAssertFalse(BookTitleSearch(keyword: "zhongan").matches("长安"))
        XCTAssertFalse(BookTitleSearch(keyword: "zhongqing").matches("重庆"))
        XCTAssertFalse(BookTitleSearch(keyword: "yinle").matches("音乐"))
    }

    @MainActor
    func testSearchReusesRunningQueryAndRechecksAfterCatalogChanges() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let book = try await insertBook(title: "旧书名", contentHash: UUID().uuidString, repository: repository)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let requests = BookSearchRequests()
        let search = ModuleReviewRepository(base: repository, searchRequests: requests,
            delayedSearchKeyword: "旧书名", bookSearchGate: gate)
        let model = GlobalBookSearchModel(repository: search, sortOrder: .lastReadAt)
        model.selectHistory("旧书名")
        try await waitForReviewGate(gate)
        model.submit()
        _ = try await insertBook(title: "另一本", contentHash: UUID().uuidString, repository: repository)
        await gate.release()
        for _ in 0..<500 where model.isSearching { try await Task.sleep(nanoseconds: 10_000_000) }
        let initial = await requests.values
        XCTAssertEqual(initial, ["旧书名"])
        XCTAssertEqual(model.results.map(\.id), [book.id])
        let other = GRDBLibraryRepository(database: database)
        _ = try await other.updateBookDetails(id: book.id, title: "新书名", author: nil, intro: nil, tagIDs: nil)
        model.resumeSearching()
        for _ in 0..<500 where model.isSearching { try await Task.sleep(nanoseconds: 10_000_000) }
        model.submit()
        await model.waitForPendingHistory()
        let refreshed = await requests.values
        XCTAssertEqual(refreshed, ["旧书名", "旧书名"])
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertEqual(model.settledKeyword, "旧书名")
    }

    func testPinyinRepositorySearchPreservesOrderAndUpdatesAfterRename() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let first = try await insertBook(title: "斗罗大陆", contentHash: "pinyin-first", repository: repository)
        let second = try await insertBook(title: "斗罗外传", contentHash: "pinyin-second", repository: repository)
        _ = try await insertBook(title: "无关书名", contentHash: "pinyin-other", repository: repository)
        try await repository.markBookOpened(id: first.id, at: Date(timeIntervalSince1970: 10))
        try await repository.markBookOpened(id: second.id, at: Date(timeIntervalSince1970: 20))
        for query in ["斗罗", "douluo", "DL", "luo"] {
            let books = try await repository.searchBooks(keyword: query, sortOrder: .lastReadAt)
            XCTAssertEqual(books.map(\.id), [second.id, first.id], query)
        }
        let initialResults = try await repository.searchBooks(keyword: "dldl", sortOrder: .importedAt)
        XCTAssertEqual(initialResults.map(\.id), [first.id])
        _ = try await repository.updateBookDetails(id: first.id, title: "长安音乐", author: "斗罗大陆", intro: "douluo", tagIDs: nil)
        let oldTitle = try await repository.searchBooks(keyword: "dldl", sortOrder: .lastReadAt)
        let renamed = try await repository.searchBooks(keyword: "cayy", sortOrder: .lastReadAt)
        let authorOnly = try await repository.searchBooks(keyword: "douluo", sortOrder: .lastReadAt)
        XCTAssertTrue(oldTitle.isEmpty, "旧书名缓存不能令改名后的书继续命中")
        XCTAssertEqual(renamed.map(\.id), [first.id])
        XCTAssertEqual(authorOnly.map(\.id), [second.id], "只匹配书名，不匹配作者或简介")
        let empty = try await repository.searchBooks(keyword: "  ", sortOrder: .lastReadAt)
        XCTAssertTrue(empty.isEmpty)
    }

    func testPreviewRepositoryUsesSamePinyinSearch() async throws {
        let repository = PreviewLibraryRepository()
        let matches = try await repository.searchBooks(keyword: "slxs", sortOrder: .importedAt)
        let blank = try await repository.searchBooks(keyword: " ", sortOrder: .importedAt)
        XCTAssertEqual(matches.map(\.title), ["示例小说"])
        XCTAssertTrue(blank.isEmpty)
    }

    func testBookTagsCanBeCreatedAssignedAndQueried() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let firstBook = try await insertBook(
            title: "Tagged",
            contentHash: "hash-\(UUID().uuidString)",
            repository: repository
        )
        let secondBook = try await insertBook(
            title: "Untagged",
            contentHash: "hash-\(UUID().uuidString)",
            repository: repository
        )

        let tag = try await repository.createTag(name: "仙侠").tag
        let duplicateTag = try await repository.createTag(name: "  仙侠  ").tag
        _ = try await repository.updateBookDetails(id: firstBook.id, title: firstBook.title, author: firstBook.author, intro: firstBook.intro, tagIDs: [tag.id])

        let firstBookTags = try await repository.fetchTags(bookID: firstBook.id)
        let secondBookTags = try await repository.fetchTags(bookID: secondBook.id)
        let usages = try await repository.fetchTagsWithUsage()
        let taggedBooks = try await repository.fetchBooks(
            scope: .tag(tag.id),
            sortOrder: .importedAt
        )

        XCTAssertEqual(duplicateTag.id, tag.id)
        XCTAssertEqual(firstBookTags.map(\.id), [tag.id])
        XCTAssertTrue(secondBookTags.isEmpty)
        XCTAssertEqual(usages.first?.tag.id, tag.id)
        XCTAssertEqual(usages.first?.bookCount, 1)
        XCTAssertEqual(taggedBooks.map(\.id), [firstBook.id])

        _ = try await repository.updateBookDetails(id: firstBook.id, title: firstBook.title, author: firstBook.author, intro: firstBook.intro, tagIDs: [])
        let clearedTags = try await repository.fetchTags(bookID: firstBook.id)
        let clearedUsages = try await repository.fetchTagsWithUsage()
        let clearedUsage = clearedUsages.first { $0.id == tag.id }

        XCTAssertTrue(clearedTags.isEmpty)
        XCTAssertEqual(clearedUsage?.bookCount, 0)
    }

    func testFavoriteScopeIsVirtualAndUsesFavoriteTimeForAddedSort() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let group = try await repository.createGroup(name: "Group")
        let firstBook = try await insertBook(
            title: "First Favorite",
            contentHash: "hash-\(UUID().uuidString)",
            repository: repository
        )
        let secondBook = try await insertBook(
            title: "Second Favorite",
            contentHash: "hash-\(UUID().uuidString)",
            repository: repository
        )

        try await repository.moveBooks(ids: [firstBook.id], to: group.id)
        _ = try await repository.setBookFavorite(id: firstBook.id, isFavorite: true)
        _ = try await repository.setBookFavorite(id: secondBook.id, isFavorite: true)

        try await database.writer.write { db in
            try db.execute(
                sql: "UPDATE books SET favoriteAt = ? WHERE id = ?",
                arguments: [
                    DatabaseDateFormatter.string(from: Date(timeIntervalSince1970: 10)),
                    firstBook.id.uuidString
                ]
            )
            try db.execute(
                sql: "UPDATE books SET favoriteAt = ? WHERE id = ?",
                arguments: [
                    DatabaseDateFormatter.string(from: Date(timeIntervalSince1970: 20)),
                    secondBook.id.uuidString
                ]
            )
        }

        let favoriteBooks = try await repository.fetchBooks(
            scope: .favorites,
            sortOrder: .importedAt
        )
        let groupedBooks = try await repository.fetchBooks(
            scope: .group(group.id),
            sortOrder: .importedAt
        )

        XCTAssertEqual(favoriteBooks.map(\.id), [secondBook.id, firstBook.id])
        XCTAssertEqual(groupedBooks.map(\.id), [firstBook.id])
        XCTAssertEqual(favoriteBooks.first { $0.id == firstBook.id }?.groupID, group.id)

        let updatedFavoriteDate = try await repository.setBookFavorite(id: secondBook.id, isFavorite: false)
        let favoriteBooksAfterCancel = try await repository.fetchBooks(
            scope: .favorites,
            sortOrder: .importedAt
        )

        XCTAssertNil(updatedFavoriteDate)
        XCTAssertEqual(favoriteBooksAfterCancel.map(\.id), [firstBook.id])
    }

}

private func insertBook(
    title: String,
    contentHash: String,
    importedAt: Date = Date(timeIntervalSince1970: 0),
    repository: GRDBLibraryRepository
) async throws -> Book {
    let bookID = UUID()
    return try await repository.insertImportedBook(
        ImportedBookDraft(
            id: bookID,
            title: title,
            author: nil,
            intro: nil,
            fileName: "\(bookID.uuidString).txt",
            fileSize: 10,
            encoding: "utf-8",
            wordCount: 2,
            contentHash: contentHash,
            chapters: [],
            importedAt: importedAt,
            sourcePath: "Books/\(bookID.uuidString.lowercased())/content.txt"
        )
    )
}

final class ImportServiceDuplicateTests: XCTestCase {
    func testDuplicateImportDoesNotCreateSecondBookDirectory() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let database = try AppDatabase(fileStore: fileStore)
        let repository = GRDBLibraryRepository(database: database)
        let importService = ImportService(
            fileStore: fileStore,
            libraryRepository: repository
        )
        let sourceURL = rootURL.appendingPathComponent("source.txt", isDirectory: false)
        try Data("Chapter 1\nBody".utf8).write(to: sourceURL, options: .atomic)

        let firstResult = try await importService.importBookCheckingDuplicate(from: sourceURL)
        let importedBook: Book
        switch firstResult {
        case let .imported(book):
            importedBook = book
        case .duplicate, .restored:
            XCTFail("First import should create a book")
            return
        }

        let secondResult = try await importService.importBookCheckingDuplicate(from: sourceURL)
        switch secondResult {
        case .imported, .restored:
            XCTFail("Second import should be detected as duplicate")
        case let .duplicate(book):
            XCTAssertEqual(book.id, importedBook.id)
        }

        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        let bookDirectories = try FileManager.default.contentsOfDirectory(
            at: fileStore.booksURL,
            includingPropertiesForKeys: [.isDirectoryKey]
        ).filter { url in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            return values?.isDirectory == true && url.lastPathComponent != ".deleting"
        }

        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(bookDirectories.count, 1)
    }

    func testReimportRestoresMissingAndTruncatedContentWithoutReplacingMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase(fileStore: store))
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let folder = root.appendingPathComponent("输入", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("原书.txt")
        let content = Data("第一章 相遇\n这是原书正文。".utf8)
        try (Data([0xEF, 0xBB, 0xBF]) + content).write(to: source)
        let book = try await service.importFixture(from: source)
        let chapters = try await repository.fetchChapters(bookID: book.id)
        let chapter = try XCTUnwrap(chapters.first)
        let mark = try await repository.createBookmark(bookID: book.id, chapterID: chapter.id, offset: 3, preview: "相遇")
        let progress = ReadingProgress(bookID: book.id, chapterID: chapter.id, chapterOffset: 3, globalProgress: 0.1)
        try await repository.saveReadingProgress(progress)
        let tag = try await repository.createTag(name: "收藏").tag
        _ = try await repository.updateBookDetails(id: book.id, title: "保留的书名", author: "作者", intro: nil, tagIDs: [tag.id])

        let url = store.contentURL(for: book.id)
        try FileManager.default.removeItem(at: url)
        guard case let .restored(restored) = try await service.importBookCheckingDuplicate(from: source) else {
            return XCTFail("缺失的正文应原位恢复")
        }
        XCTAssertEqual(restored.id, book.id)
        XCTAssertEqual(restored.title, "保留的书名")
        XCTAssertEqual(try Data(contentsOf: url), content)
        try content.prefix(7).write(to: url)
        let summary = try await service.importBooks(in: folder)
        XCTAssertEqual(summary.restoredCount, 1)
        XCTAssertEqual(summary.importedCount + summary.duplicateCount + summary.failedCount, 0)
        XCTAssertEqual(try Data(contentsOf: url), content)
        try FileManager.default.removeItem(at: store.bookDirectoryURL(for: book.id))
        guard case .restored = try await service.importBookCheckingDuplicate(from: source) else {
            return XCTFail("整本目录缺失时也应恢复")
        }
        XCTAssertEqual(try Data(contentsOf: url), content)
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        let marks = try await repository.fetchBookmarks(bookID: book.id)
        let saved = try await repository.fetchReadingProgress(bookID: book.id)
        let tags = try await repository.fetchTags(bookID: book.id)
        let savedChapters = try await repository.fetchChapters(bookID: book.id)
        XCTAssertEqual(books.map(\.id), [book.id])
        XCTAssertEqual(marks.map(\.id), [mark.id])
        XCTAssertEqual(saved, progress)
        XCTAssertEqual(tags.map(\.id), [tag.id])
        XCTAssertEqual(savedChapters.map(\.id), chapters.map(\.id))
    }

    func testReimportDoesNotOverwriteUnrelatedContentOrRestoreAStagedDeletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let source = root.appendingPathComponent("原书.txt")
        try Data("第一章 原书\n旧的正文".utf8).write(to: source)
        let book = try await service.importFixture(from: source)
        let url = store.contentURL(for: book.id)
        let other = Data("不同".utf8)
        try other.write(to: url)
        do {
            _ = try await service.importBookCheckingDuplicate(from: source)
            XCTFail("不同正文不能按截断文件覆盖")
        } catch ImportService.ImportError.existingUnavailable {}
        XCTAssertEqual(try Data(contentsOf: url), other)
        let staged = try XCTUnwrap(store.stageBookFilesForDeletion(id: book.id))
        do {
            _ = try await service.importBookCheckingDuplicate(from: source)
            XCTFail("删书过程中不能新建原目录")
        } catch ImportService.ImportError.existingUnavailable {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        try store.restoreStagedBookFiles(staged, id: book.id)
        XCTAssertEqual(try Data(contentsOf: url), other)
    }

    func testImportCanTargetGroup() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let database = try AppDatabase(fileStore: fileStore)
        let repository = GRDBLibraryRepository(database: database)
        let group = try await repository.createGroup(name: "Target")
        let importService = ImportService(
            fileStore: fileStore,
            libraryRepository: repository
        )
        let sourceURL = rootURL.appendingPathComponent("grouped.txt", isDirectory: false)
        try Data("Chapter 1\nGrouped".utf8).write(to: sourceURL, options: .atomic)

        let result = try await importService.importBookCheckingDuplicate(
            from: sourceURL,
            targetGroupID: group.id
        )
        let importedBook: Book
        switch result {
        case let .imported(book):
            importedBook = book
        case .duplicate, .restored:
            XCTFail("First import should create a book")
            return
        }

        let groupedBooks = try await repository.fetchBooks(
            scope: .group(group.id),
            sortOrder: .importedAt
        )
        let ungroupedBooks = try await repository.fetchBooks(
            scope: .ungrouped,
            sortOrder: .importedAt
        )

        XCTAssertEqual(importedBook.groupID, group.id)
        XCTAssertEqual(groupedBooks.map(\.id), [importedBook.id])
        XCTAssertTrue(ungroupedBooks.isEmpty)
    }

    func testConcurrentDuplicateImportKeepsSingleBook() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let database = try AppDatabase(fileStore: fileStore)
        let repository = GRDBLibraryRepository(database: database)
        let importService = ImportService(
            fileStore: fileStore,
            libraryRepository: repository
        )
        let sourceURL = rootURL.appendingPathComponent("concurrent.txt", isDirectory: false)
        try Data("Chapter 1\nBody".utf8).write(to: sourceURL, options: .atomic)

        async let firstResult = importService.importBookCheckingDuplicate(from: sourceURL)
        async let secondResult = importService.importBookCheckingDuplicate(from: sourceURL)
        let first = try await firstResult
        let second = try await secondResult
        let results = [first, second]
        let importedIDs = results.compactMap { result -> UUID? in
            if case let .imported(book) = result { return book.id }
            return nil
        }
        let duplicateIDs = results.compactMap { result -> UUID? in
            if case let .duplicate(book) = result { return book.id }
            return nil
        }

        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        let bookDirectories = try FileManager.default.contentsOfDirectory(
            at: fileStore.booksURL,
            includingPropertiesForKeys: [.isDirectoryKey]
        ).filter { url in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            return values?.isDirectory == true && url.lastPathComponent != ".deleting"
        }

        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(importedIDs, books.map(\.id))
        XCTAssertEqual(duplicateIDs, books.map(\.id))
        XCTAssertEqual(bookDirectories.count, 1)
    }

    func testEmptyTextImportIsRejectedWithoutCreatingBookDirectory() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let database = try AppDatabase(fileStore: fileStore)
        let repository = GRDBLibraryRepository(database: database)
        let importService = ImportService(
            fileStore: fileStore,
            libraryRepository: repository
        )
        let sourceURL = rootURL.appendingPathComponent("empty.txt", isDirectory: false)
        try Data(" \n\t ".utf8).write(to: sourceURL, options: .atomic)

        do {
            _ = try await importService.importBookCheckingDuplicate(from: sourceURL)
            XCTFail("Empty text import should fail")
        } catch let error as ImportService.ImportError {
            XCTAssertEqual(error, .emptyContent)
        }

        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        let bookDirectories = try FileManager.default.contentsOfDirectory(
            at: fileStore.booksURL,
            includingPropertiesForKeys: [.isDirectoryKey]
        ).filter { url in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            return values?.isDirectory == true && url.lastPathComponent != ".deleting"
        }

        XCTAssertTrue(books.isEmpty)
        XCTAssertTrue(bookDirectories.isEmpty)
    }

    func testConflictPromotesRemainingBookAfterDeletingHashOwner() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let input = root.appendingPathComponent("原书.txt")
        try Data("第一章 原书\n两个副本都含有这份正文。".utf8).write(to: input)
        let owner = try await ImportService(fileStore: store, libraryRepository: repository).importFixture(from: input)
        let other = try await insertBook(title: "保留书", contentHash: "旧副本", repository: repository)
        try FileManager.default.createDirectory(at: store.bookDirectoryURL(for: other.id), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: store.contentURL(for: owner.id), to: store.contentURL(for: other.id))
        let tag = try await repository.createTag(name: "自定义").tag
        _ = try await repository.updateBookDetails(id: other.id, title: other.title, author: nil, intro: nil, tagIDs: [tag.id])
        let bookmark = try await repository.createBookmark(bookID: other.id, chapterID: nil, offset: 3, preview: "原书")
        let progress = ReadingProgress(bookID: other.id, chapterID: nil, chapterOffset: 3, globalProgress: 0.15)
        try await repository.saveReadingProgress(progress)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET contentHash = NULL, fileSize = ? WHERE id = ?",
                arguments: [owner.fileSize, other.id.uuidString])
        }
        let service = ImportService(fileStore: store, libraryRepository: repository)
        guard case let .duplicate(first) = try await service.importBookCheckingDuplicate(from: input) else {
            return XCTFail("哈希持有者应被识别")
        }
        XCTAssertEqual(first.id, owner.id)
        try await BookDeletionService.deleteBooks(ids: [owner.id], scope: .all, fileStore: store, repository: repository)
        guard case let .duplicate(second) = try await service.importBookCheckingDuplicate(from: input) else {
            return XCTFail("不应再次导入旧副本")
        }
        XCTAssertEqual(second.id, other.id)
        let remaining = try await repository.fetchBooks()
        XCTAssertEqual(remaining.map(\.id), [other.id])
        XCTAssertEqual(remaining.first?.contentHash, try XCTUnwrap(owner.contentHash))
        let tags = try await repository.fetchTags(bookID: other.id)
        let bookmarks = try await repository.fetchBookmarks(bookID: other.id)
        let saved = try await repository.fetchReadingProgress(bookID: other.id)
        XCTAssertEqual(tags.map(\.id), [tag.id])
        XCTAssertEqual(bookmarks.map(\.id), [bookmark.id])
        XCTAssertEqual(saved, progress)
    }

    func testMissingHashSkipsTruncatedBookUntilContentIsRestored() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let source = root.appendingPathComponent("原书.txt")
        let short = root.appendingPathComponent("短篇.txt")
        let prefix = Data("第一章 原书\n前半段正文。".utf8)
        let full = prefix + Data("后半段正文。".utf8)
        try full.write(to: source)
        try prefix.write(to: short)
        let book = try await ImportService(fileStore: store, libraryRepository: repository).importFixture(from: source)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET contentHash = NULL WHERE id = ?", arguments: [book.id.uuidString])
        }
        let content = store.contentURL(for: book.id)
        try prefix.write(to: content)
        XCTAssertThrowsError(try store.restoreBookContentIfNeeded(book, data: prefix))
        let reopened = ImportService(fileStore: store, libraryRepository: repository)
        guard case .imported = try await reopened.importBookCheckingDuplicate(from: short) else {
            return XCTFail("不能把独立短篇误认为残缺原书")
        }
        // 等长文件才会触发旧书回填，确保后面的修复确实经过不可读候选的重试路径。
        try Data(repeating: 65, count: full.count).write(to: short)
        guard case .imported = try await reopened.importBookCheckingDuplicate(from: short) else {
            return XCTFail("不能把等长异文误认为残缺原书")
        }
        let missing = try await repository.fetchBooksMissingContentHash()
        XCTAssertEqual(missing.map(\.id), [book.id])
        try full.write(to: content)
        guard case let .duplicate(existing) = try await reopened.importBookCheckingDuplicate(from: source) else {
            return XCTFail("原文修复后应重新回填哈希")
        }
        XCTAssertEqual(existing.id, book.id)
    }

    func testMissingContentHashIsSavedAndDuplicateLookupUsesTheIndex() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let source = root.appendingPathComponent("original.txt")
        try Data("第一章 原书\n保留的正文。".utf8).write(to: source)
        let book = try await service.importFixture(from: source)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET contentHash = NULL WHERE id = ?", arguments: [book.id.uuidString])
        }
        let reopened = ImportService(fileStore: store, libraryRepository: repository)
        let result = try await reopened.importBookCheckingDuplicate(from: source)
        guard case let .duplicate(existing) = result else { return XCTFail("必须找到缺失哈希的原书") }
        XCTAssertEqual(existing.id, book.id)
        let remaining = try await repository.fetchBooksMissingContentHash()
        XCTAssertTrue(remaining.isEmpty)
        let saved = try await repository.findBook(contentHash: try XCTUnwrap(book.contentHash))
        XCTAssertEqual(saved?.id, book.id)
    }

    func testPipelineProbesAheadAndDownloadsWhileFirstLocalImportIsBlocked() async throws {
        let probe = ImportPipelineProbe()
        let first = ModuleReviewGate()
        addTeardownBlock { await first.release() }
        let worker = Task {
            try await ImportBatchPipeline.run(pendingIndexes: Array(0..<40), isAvailable: { index in
                await probe.recordInspection(index)
                return !(1...3).contains(index)
            }, download: { try await probe.download($0) }, importFile: { index, failure in
                if index == 0 { await first.wait() }
                await probe.recordImport(index, failure: failure)
            }, waitingForDownload: { _ in })
        }
        defer { worker.cancel() }
        let preparing = try await waitForImportPipeline(probe) {
            $0.activeDownloads == 3 && $0.inspected.count >= 9
        }
        XCTAssertTrue(preparing.imported.isEmpty)
        XCTAssertEqual(preparing.started, [1, 2, 3])
        await probe.release([1, 2, 3])
        let ready = try await waitForImportPipeline(probe) { $0.activeDownloads == 0 }
        XCTAssertEqual(ready.inspected, Array(0...8), "前探只保留八本，下载完成不会额外释放名额")
        XCTAssertTrue(ready.imported.isEmpty)
        await first.release()
        try await worker.value
        let finished = await probe.snapshot()
        XCTAssertEqual(finished.inspected, Array(0..<40))
        XCTAssertEqual(finished.imported.filter { !(1...3).contains($0) }, [0] + Array(4..<40))
        XCTAssertEqual(Array(finished.imported.prefix(6)), [0] + Array(4...8))
        XCTAssertEqual(finished.imported.sorted(), Array(0..<40))
        XCTAssertEqual(finished.peakDownloads, 3)
    }

    func testPipelineDoesNotWaitForNextInspectionToImportLocalFile() async throws {
        let probe = ImportPipelineProbe()
        let inspection = ModuleReviewGate()
        addTeardownBlock { await inspection.release() }
        let worker = Task {
            try await ImportBatchPipeline.run(pendingIndexes: [0, 1], isAvailable: { index in
                if index == 1 { await inspection.wait() }
                return true
            }, download: { _ in XCTFail("本地文件不应下载") }, importFile: { index, failure in
                await probe.recordImport(index, failure: failure)
            }, waitingForDownload: { _ in })
        }
        defer { worker.cancel() }
        _ = try await waitForImportPipeline(probe) { $0.imported == [0] }
        await inspection.release()
        try await worker.value
    }

    func testBatchSkipsAppleDoubleFilesAndImportsLegacyTextWithControls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let folder = root.appendingPathComponent("Input", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let text = String(repeating: "第一章 正常可读的正文内容。\n", count: 20)
        try Data((text + "\0\u{001A}").utf8).write(to: folder.appendingPathComponent("Book.txt"))
        try Data([0, 5, 0x16, 7]).write(to: folder.appendingPathComponent("._Book.txt"))
        try Data([0, 5, 0x16, 7]).write(to: folder.appendingPathComponent(".._Book.txt.icloud"))
        let summary = try await service.importBooks(in: folder)
        XCTAssertEqual(summary.totalCount, 1)
        XCTAssertEqual(summary.importedCount, 1)
        XCTAssertEqual(summary.failedCount, 0)
        let imported = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        let book = try XCTUnwrap(imported.first)
        let saved = try String(contentsOf: store.url(forRelativePath: book.sourcePath), encoding: .utf8)
        XCTAssertEqual(saved, text)
    }

    func testPipelineImportsLocalBooksWhileCloudIsBlockedAndCapsPrefetch() async throws {
        let probe = ImportPipelineProbe()
        let worker = Task {
            try await ImportBatchPipeline.run(pendingIndexes: Array(0..<7), isAvailable: { index in
                index == 1 || index == 6
            }, download: { index in
                try await probe.download(index)
            }, importFile: { index, failure in
                XCTAssertNil(failure)
                await probe.recordImport(index, failure: failure)
            }, waitingForDownload: { _ in })
        }
        defer { worker.cancel() }
        let blocked = try await waitForImportPipeline(probe) { $0.started.count == 3 && $0.imported.count == 2 }
        XCTAssertEqual(blocked.imported, [1, 6], "前面的慢云文件不能挡住本地文件")
        XCTAssertEqual(blocked.started, Set([0, 2, 3]))
        XCTAssertEqual(blocked.peakDownloads, 3)
        await probe.release([2])
        let overtaken = try await waitForImportPipeline(probe) { $0.imported.contains(2) && $0.started.contains(4) }
        XCTAssertFalse(overtaken.imported.contains(0), "已下载完成的后续章节可以越过慢文件先导入")
        await probe.release(Set(0..<7))
        try await worker.value
        let finished = await probe.snapshot()
        XCTAssertEqual(Set(finished.imported), Set(0..<7))
        XCTAssertEqual(finished.imported.count, 7)
        XCTAssertLessThanOrEqual(finished.peakDownloads, 3)
        XCTAssertEqual(finished.activeDownloads, 0)
    }

    func testPipelineCancellationStopsWaitersAndKeepsOutOfOrderCheckpointForResume() async throws {
        let probe = ImportPipelineProbe()
        let checkpoint = ImportBatchCheckpoint()
        let urls = (0..<4).map { URL(fileURLWithPath: "/pipeline/\($0).txt") }
        await checkpoint.initialize(urls)
        let worker = Task {
            try await ImportBatchPipeline.run(pendingIndexes: Array(urls.indices), isAvailable: { $0 == 2 },
                download: { try await probe.download($0) }, importFile: { index, failure in
                    XCTAssertNil(failure)
                    _ = await checkpoint.record(nil, failure: ImportBatchFailure(fileName: "\(index).txt", errorDescription: "已处理"), at: index)
                    await probe.recordImport(index, failure: failure)
                }, waitingForDownload: { _ in })
        }
        defer { worker.cancel() }
        _ = try await waitForImportPipeline(probe) { $0.imported == [2] && $0.started.count == 3 }
        worker.cancel()
        do { try await worker.value; XCTFail("取消应结束预取与导入") }
        catch { XCTAssertTrue(error is CancellationError) }
        let stopped = await probe.snapshot()
        XCTAssertEqual(stopped.activeDownloads, 0, "暂停返回前应清理完所有下载等待者")
        let saved = await checkpoint.snapshot()
        XCTAssertEqual(saved.completedIndexes, [2])
        XCTAssertEqual(saved.processedCount, 1)
        let pending = urls.indices.filter { !saved.completedIndexes.contains($0) }
        try await ImportBatchPipeline.run(pendingIndexes: pending, isAvailable: { _ in true },
            download: { _ in XCTFail("本地可用文件不应发起下载") }, importFile: { index, failure in
                _ = await checkpoint.record(nil, failure: ImportBatchFailure(fileName: "\(index).txt", errorDescription: "已处理"), at: index)
            }, waitingForDownload: { _ in XCTFail("不应等待云文件") })
        let resumed = await checkpoint.snapshot()
        XCTAssertEqual(resumed.completedIndexes, Set(0..<4))
        XCTAssertEqual(resumed.processedCount, 4)
        XCTAssertEqual(resumed.summary.failures.map(\.fileName), ["2.txt", "0.txt", "1.txt", "3.txt"], "续导不重复处理已越序完成的文件")
    }

    func testPipelineRecordsDownloadFailureAndContinuesOtherFiles() async throws {
        let probe = ImportPipelineProbe()
        try await ImportBatchPipeline.run(pendingIndexes: Array(0..<4), isAvailable: { _ in false },
            download: { index in
                if index == 1 { throw ImportService.ImportError.downloadTimedOut }
            }, importFile: { index, failure in
                await probe.recordImport(index, failure: failure)
            }, waitingForDownload: { _ in })
        let finished = await probe.snapshot()
        XCTAssertEqual(Set(finished.imported), Set(0..<4))
        XCTAssertEqual(finished.failures.count, 1)
        XCTAssertEqual(finished.failures[1], ImportService.ImportError.downloadTimedOut.localizedDescription)
    }

    func testBatchCancellationKeepsCompletedBooksAndOriginalSources() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let folder = root.appendingPathComponent("Input", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<3 { try Data("第一章\n不同的正文 \(index)".utf8).write(to: folder.appendingPathComponent("\(index).txt")) }
        let task = Task {
            try await service.importBooks(in: folder) { progress in
                if progress.phase == .importing, progress.processedCount == 1 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do { _ = try await task.value; XCTFail("取消后不得继续导入剩余文件") }
        catch is CancellationError { }
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 3)
        XCTAssertTrue(try FileManager.default.fileExists(atPath: store.url(forRelativePath: try XCTUnwrap(books.first).sourcePath).path))
    }

    func testCloudPlaceholderQueueReadsLogicalTextAndCancellationKeepsCommittedBookOnReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase(fileStore: store))
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let folder = root.appendingPathComponent("Cloud", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let placeholders = (0..<2).map { folder.appendingPathComponent(".\($0).txt.icloud") }
        for index in 0..<2 {
            try Data("第一章\n云端下载完成后的真实正文 \(index)".utf8).write(to: folder.appendingPathComponent("\(index).txt"))
            try Data().write(to: placeholders[index])
            XCTAssertEqual(ImportService.readableSourceURL(placeholders[index]), folder.appendingPathComponent("\(index).txt"))
        }
        let checkpoint = ImportBatchCheckpoint()
        await checkpoint.initialize(placeholders)
        let task = Task {
            try await service.importBooks(in: folder, checkpoint: checkpoint) { progress in
                if progress.processedCount == 1, progress.currentFileName == nil {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do { _ = try await task.value; XCTFail("应停止剩余导入") }
        catch { XCTAssertTrue(error is CancellationError) }
        let saved = await checkpoint.snapshot()
        XCTAssertEqual(saved.summary.importedCount, 1)
        XCTAssertEqual(saved.summary.failedCount, 0, "不能把空占位文件当正文并记为空文件失败")
        let reopened = GRDBLibraryRepository(database: try AppDatabase(fileStore: store))
        let books = try await reopened.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertEqual(books.count, 1, "取消后重新打开数据库仍应保留之前提交的书")
        let book = try XCTUnwrap(books.first)
        XCTAssertEqual(book.fileName, "0.txt")
        let persistedText = try String(contentsOf: store.url(forRelativePath: book.sourcePath), encoding: .utf8)
        XCTAssertEqual(persistedText, "第一章\n云端下载完成后的真实正文 0")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 4, "取消不能删除源文件或占位记录")
    }

    func testBatchResumesAroundAlreadyCommittedLaterFileWithoutDuplicateImport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let folder = root.appendingPathComponent("Batch", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let urls = (0..<3).map { folder.appendingPathComponent("\($0).txt") }
        for (index, url) in urls.enumerated() { try Data("第一章\n越序续导不同正文 \(index)".utf8).write(to: url) }
        let checkpoint = ImportBatchCheckpoint()
        await checkpoint.initialize(urls)
        let committed = try await service.importBookCheckingDuplicate(from: urls[2])
        _ = await checkpoint.record(committed, failure: nil, at: 2)
        // 已完成来源可被移除；续导只使用 App 中已提交的书，不重新读取来源。
        try FileManager.default.removeItem(at: urls[2])
        let summary = try await service.importBooks(in: folder, checkpoint: checkpoint)
        XCTAssertEqual(summary.importedCount, 3)
        XCTAssertEqual(summary.duplicateCount, 0)
        XCTAssertEqual(summary.failedCount, 0)
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertEqual(books.count, 3)
        XCTAssertEqual(Set(books.map(\.fileName)), Set(["0.txt", "1.txt", "2.txt"]))
    }

    func testBatchCheckpointResumesWithoutRescanningOrLosingCancelledResults() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let folder = root.appendingPathComponent("Input", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<3 { try Data("第一章\n续导不同内容 \(index)".utf8).write(to: folder.appendingPathComponent("\(index).txt")) }
        let checkpoint = ImportBatchCheckpoint()
        let task = Task {
            try await service.importBooks(in: folder, checkpoint: checkpoint) { progress in
                if progress.processedCount == 1, progress.currentFileName == nil {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do { _ = try await task.value; XCTFail("暂停必须结束本轮处理") } catch is CancellationError {}
        let paused = await checkpoint.snapshot()
        XCTAssertEqual(paused.processedCount, 1)
        XCTAssertEqual(paused.summary.importedCount, 1)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("0.txt"))
        try Data("后加文件不能进入已有队列".utf8).write(to: folder.appendingPathComponent("Later.txt"))
        let recorder = ImportBatchProgressRecorder()
        let summary = try await service.importBooks(in: folder, checkpoint: checkpoint) { await recorder.append($0) }
        XCTAssertEqual(summary.totalCount, 3)
        XCTAssertEqual(summary.importedCount, 3)
        XCTAssertEqual(summary.duplicateCount, 0)
        XCTAssertEqual(summary.failedCount, 0)
        let events = await recorder.events
        XCTAssertFalse(events.contains { $0.phase == .scanning })
        XCTAssertEqual(events.last?.importedCount, 3)
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertEqual(books.count, 3)
        XCTAssertEqual(Set(books.map(\.fileName)), Set(["0.txt", "1.txt", "2.txt"]))
    }

    func testCompletedBatchWinsOverLateCancellationAndResumesWithoutWork() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let folder = root.appendingPathComponent("Input", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("第一章\n末本已完成后不应标记为取消。".utf8).write(to: folder.appendingPathComponent("Last.txt"))
        let checkpoint = ImportBatchCheckpoint()
        let task = Task {
            try await service.importBooks(in: folder, checkpoint: checkpoint) { progress in
                if progress.processedCount == 1, progress.currentFileName == nil {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        let summary = try await task.value
        XCTAssertEqual(summary.importedCount, 1)
        XCTAssertEqual(summary.failedCount, 0)
        try FileManager.default.removeItem(at: folder)
        let resumed = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.importBooks(in: folder, checkpoint: checkpoint) { _ in
                XCTFail("已完成检查点不应重新扫描或导入")
            }
        }
        let resumedSummary = try await resumed.value
        XCTAssertEqual(resumedSummary, summary)
    }

    func testSingleAndBatchConcurrentDuplicateImportKeepOneBookAndDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let folder = root.appendingPathComponent("Input", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("Same.txt")
        try Data("第一章\n单本与批量导入同一本书的正文。".utf8).write(to: source)
        async let batch = service.importBooks(in: folder)
        async let single = service.importBookCheckingDuplicate(from: source)
        let (summary, result) = try await (batch, single)
        let singleImported: Int
        switch result {
        case .imported: singleImported = 1
        case .duplicate: singleImported = 0
        case .restored: return XCTFail("新建的书库没有需要修复的旧书")
        }
        XCTAssertEqual(summary.importedCount + singleImported, 1)
        XCTAssertEqual(summary.importedCount + summary.duplicateCount, 1)
        XCTAssertEqual(summary.failedCount, 0)
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertEqual(books.count, 1)
        let directories = try FileManager.default.contentsOfDirectory(at: store.booksURL, includingPropertiesForKeys: [.isDirectoryKey])
            .filter { $0.lastPathComponent != ".deleting" && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        XCTAssertEqual(directories.count, 1)
    }

    func testLegacyUnreadableDuplicateCandidateIsSkipped() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let database = try AppDatabase(fileStore: fileStore)
        let repository = GRDBLibraryRepository(database: database)
        let importService = ImportService(
            fileStore: fileStore,
            libraryRepository: repository
        )
        let legacyBookID = UUID()
        _ = try await repository.insertImportedBook(
            ImportedBookDraft(
                id: legacyBookID,
                title: "Legacy",
                author: nil,
                intro: nil,
                fileName: "legacy.txt",
                fileSize: 1,
                encoding: "utf-8",
                wordCount: 1,
                contentHash: "legacy-\(UUID().uuidString)",
                chapters: [],
                importedAt: Date(timeIntervalSince1970: 0),
                sourcePath: "../bad.txt"
            )
        )
        try await database.writer.write { db in
            try db.execute(
                sql: "UPDATE books SET contentHash = NULL WHERE id = ?",
                arguments: [legacyBookID.uuidString]
            )
        }
        let sourceURL = rootURL.appendingPathComponent("new.txt", isDirectory: false)
        try Data("Chapter 1\nNew".utf8).write(to: sourceURL, options: .atomic)

        let result = try await importService.importBookCheckingDuplicate(from: sourceURL)
        guard case .imported = result else {
            XCTFail("Unreadable legacy sourcePath should not block import")
            return
        }

        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertEqual(books.count, 2)
    }

    func testBatchImportReportsUnreadableSubdirectorySeparatelyAndRejectsUnreadableRoot() async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let batch = root.appendingPathComponent("Batch", isDirectory: true)
        let hidden = batch.appendingPathComponent("Nested/Blocked", isDirectory: true)
        try manager.createDirectory(at: hidden, withIntermediateDirectories: true)
        try Data("可导入的书".utf8).write(to: batch.appendingPathComponent("Readable.txt"))
        try Data("无法读取的书".utf8).write(to: hidden.appendingPathComponent("Hidden.txt"))
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: hidden.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hidden.path) }
        try XCTSkipIf(manager.isReadableFile(atPath: hidden.path), "当前进程可绕过目录权限限制")

        let checkpoint = ImportBatchCheckpoint()
        let summary = try await service.importBooks(in: batch, checkpoint: checkpoint)
        XCTAssertEqual(summary.totalCount, 1)
        XCTAssertEqual(summary.importedCount, 1)
        XCTAssertEqual(summary.failedCount, 0)
        XCTAssertEqual(summary.scanFailures.map(\.fileName), ["Nested/Blocked"])
        XCTAssertFalse(try XCTUnwrap(summary.scanFailures.first).errorDescription.isEmpty)
        let resumed = try await service.importBooks(in: batch, checkpoint: checkpoint)
        XCTAssertEqual(resumed, summary)
        do {
            _ = try await service.importBooks(in: hidden)
            XCTFail("根目录读取失败时不能返回空目录成功")
        } catch let error as ImportService.ImportError {
            XCTAssertEqual(error, .cannotReadFile)
        }
    }

    func testBatchFailuresDistinguishSubdirectoriesAndUseLogicalCloudNames() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try AppFileStore.preview(rootURL: root)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: store, libraryRepository: repository)
        let folder = root.appendingPathComponent("书库", isDirectory: true)
        for name in ["甲", "乙"] {
            let child = folder.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
            try Data().write(to: child.appendingPathComponent("正文.txt"))
            let cloud = child.appendingPathComponent(".正文.txt.icloud")
            XCTAssertEqual(ImportService.batchDisplayPath(for: cloud, in: folder), "\(name)/正文.txt")
        }
        let summary = try await service.importBooks(in: folder)
        XCTAssertEqual(summary.failedCount, 2)
        XCTAssertEqual(Set(summary.failures.map(\.fileName)), ["甲/正文.txt", "乙/正文.txt"])
        XCTAssertEqual(Set(summary.failures.map(\.errorDescription)).count, 1)
    }

    func testBatchImportImportsTextFilesAndReportsFailures() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let database = try AppDatabase(fileStore: fileStore)
        let repository = GRDBLibraryRepository(database: database)
        let importService = ImportService(
            fileStore: fileStore,
            libraryRepository: repository
        )
        let importDirectoryURL = rootURL.appendingPathComponent("Batch", isDirectory: true)
        let nestedDirectoryURL = importDirectoryURL.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(
            at: nestedDirectoryURL,
            withIntermediateDirectories: true
        )
        try Data("Chapter 1\nFirst".utf8).write(
            to: importDirectoryURL.appendingPathComponent("First.txt"),
            options: .atomic
        )
        try Data("Chapter 1\nSecond".utf8).write(
            to: nestedDirectoryURL.appendingPathComponent("Second.txt"),
            options: .atomic
        )
        try Data("Chapter 1\nCloud".utf8).write(
            to: importDirectoryURL.appendingPathComponent("Cloud.txt"),
            options: .atomic
        )
        // 占位文件没有正文，同一逻辑文件与占位文件同时出现时只导入一次。
        try Data().write(to: importDirectoryURL.appendingPathComponent(".Cloud.txt.icloud"))
        try Data(" \n\t ".utf8).write(
            to: importDirectoryURL.appendingPathComponent("Empty.txt"),
            options: .atomic
        )
        try Data("Ignored".utf8).write(
            to: importDirectoryURL.appendingPathComponent("Ignored.md"),
            options: .atomic
        )

        let progressRecorder = ImportBatchProgressRecorder()
        let summary = try await importService.importBooks(in: importDirectoryURL) { progress in
            await progressRecorder.append(progress)
        }
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        let progressEvents = await progressRecorder.events

        XCTAssertEqual(summary.totalCount, 4)
        XCTAssertEqual(summary.importedCount, 3)
        XCTAssertEqual(summary.duplicateCount, 0)
        XCTAssertEqual(summary.failedCount, 1)
        XCTAssertEqual(summary.failures.first?.fileName, "Empty.txt")
        XCTAssertEqual(Set(books.map(\.fileName)), Set(["Cloud.txt", "First.txt", "Second.txt"]))
        XCTAssertEqual(Set(books.map(\.title)), Set(["Cloud", "First", "Second"]))
        XCTAssertEqual(books.count, 3)
        XCTAssertEqual(progressEvents.first?.phase, .scanning)
        XCTAssertEqual(progressEvents.last?.processedCount, 4)
        XCTAssertEqual(progressEvents.last?.totalCount, 4)
    }

    func testBatchImportReportsDuplicatesWithoutCreatingExtraBooks() async throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        defer {
            try? FileManager.default.removeItem(at: rootURL)
        }
        let database = try AppDatabase(fileStore: fileStore)
        let repository = GRDBLibraryRepository(database: database)
        let importService = ImportService(
            fileStore: fileStore,
            libraryRepository: repository
        )
        let importDirectoryURL = rootURL.appendingPathComponent("Batch", isDirectory: true)
        try FileManager.default.createDirectory(
            at: importDirectoryURL,
            withIntermediateDirectories: true
        )
        try Data("Chapter 1\nSame".utf8).write(
            to: importDirectoryURL.appendingPathComponent("A.txt"),
            options: .atomic
        )
        try Data("Chapter 1\nSame".utf8).write(
            to: importDirectoryURL.appendingPathComponent("B.txt"),
            options: .atomic
        )

        let summary = try await importService.importBooks(in: importDirectoryURL)
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        let bookDirectories = try FileManager.default.contentsOfDirectory(
            at: fileStore.booksURL,
            includingPropertiesForKeys: [.isDirectoryKey]
        ).filter { url in
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            return values?.isDirectory == true && url.lastPathComponent != ".deleting"
        }

        XCTAssertEqual(summary.totalCount, 2)
        XCTAssertEqual(summary.importedCount, 1)
        XCTAssertEqual(summary.duplicateCount, 1)
        XCTAssertEqual(summary.failedCount, 0)
        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(bookDirectories.count, 1)
    }
}

private actor ImportBatchProgressRecorder {
    private var storedEvents: [ImportBatchProgress] = []

    var events: [ImportBatchProgress] {
        storedEvents
    }

    func append(_ progress: ImportBatchProgress) {
        storedEvents.append(progress)
    }
}

final class ModuleReviewPersistenceTests: XCTestCase {
    func testTagRenamePreservesBookRelationsAndRejectsConflictingName() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await repository.insertImportedBook(makeDraft())
        let tag = try await repository.createTag(name: "原标签").tag
        let other = try await repository.createTag(name: "Other").tag
        _ = try await repository.updateBookDetails(id: book.id, title: book.title, author: book.author, intro: book.intro, tagIDs: [tag.id])
        let original = try await repository.fetchTags(bookID: book.id)
        try await repository.renameTag(id: tag.id, name: "  新标签  ")
        let tags = try await repository.fetchTags(bookID: book.id)
        XCTAssertEqual(tags.first?.id, tag.id)
        XCTAssertEqual(tags.first?.name, "新标签")
        XCTAssertEqual(tags.first?.createdAt, original.first?.createdAt)
        let books = try await repository.fetchBooks(scope: .tag(tag.id), sortOrder: .lastReadAt)
        XCTAssertEqual(books.map(\.id), [book.id])
        do {
            try await repository.renameTag(id: tag.id, name: "other")
            XCTFail("大小写等价的重名不能覆盖其他标签")
        } catch LibraryRepositoryError.duplicateTagName { }
        do {
            try await repository.renameTag(id: tag.id, name: "　 ")
            XCTFail("空标签名不能保存")
        } catch LibraryRepositoryError.emptyTagName { }
        let unchanged = try await repository.fetchTags(bookID: book.id)
        XCTAssertEqual(unchanged.first?.name, "新标签")
        let duplicate = try await repository.createTag(name: "OTHER").tag
        XCTAssertEqual(duplicate.id, other.id, "选择器仍可复用并选中已有标签")
    }

    func testMetadataAndTagsRollbackTogetherWhenTagWriteFails() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await repository.insertImportedBook(makeDraft())
        let tag = try await repository.createTag(name: "原标签").tag
        _ = try await repository.updateBookDetails(id: book.id, title: book.title, author: book.author, intro: book.intro, tagIDs: [tag.id])
        do {
            _ = try await repository.updateBookDetails(
                id: book.id, title: "不应提交", author: "新作者", intro: "新简介", tagIDs: [UUID()]
            )
            XCTFail("不存在的标签必须使整个保存失败")
        } catch { }
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        let tags = try await repository.fetchTags(bookID: book.id)
        XCTAssertEqual(books.first?.title, book.title)
        XCTAssertEqual(books.first?.author, book.author)
        XCTAssertEqual(tags.map(\.id), [tag.id])
    }

    func testAtomicMetadataUpdatePreservesOrExplicitlyReplacesTags() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await repository.insertImportedBook(makeDraft())
        let tag = try await repository.createTag(name: "标签").tag
        _ = try await repository.updateBookDetails(
            id: book.id, title: "新标题", author: nil, intro: nil, tagIDs: [tag.id]
        )
        _ = try await repository.updateBookDetails(id: book.id, title: "保留标签", author: nil, intro: nil, tagIDs: nil)
        let preserved = try await repository.fetchTags(bookID: book.id)
        XCTAssertEqual(preserved.map(\.id), [tag.id])
        _ = try await repository.updateBookDetails(
            id: book.id, title: "主动清空", author: nil, intro: nil, tagIDs: []
        )
        let cleared = try await repository.fetchTags(bookID: book.id)
        XCTAssertTrue(cleared.isEmpty)
    }

    func testImportTagFailureRollsBackBookAndFilesAndRetryAppliesTags() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ModuleReview-\(UUID())")
        let fileStore = try AppFileStore.preview(rootURL: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let service = ImportService(fileStore: fileStore, libraryRepository: repository)
        let url = root.appendingPathComponent("source.txt")
        try "原子导入正文".write(to: url, atomically: true, encoding: .utf8)
        let tag = try await repository.createTag(name: "导入标签").tag
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_import_tag BEFORE INSERT ON book_tags BEGIN SELECT RAISE(ABORT, '测试标签写入失败'); END")
        }
        do {
            _ = try await service.importBookCheckingDuplicate(from: url, tagIDs: [tag.id])
            XCTFail("标签写入失败必须回滚导入")
        } catch { }
        let failedBooks = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertTrue(failedBooks.isEmpty)
        XCTAssertTrue(try fileStore.pendingImports().isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: fileStore.booksURL.path).isEmpty)
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER reject_import_tag") }
        let result = try await service.importBookCheckingDuplicate(from: url, tagIDs: [tag.id])
        guard case let .imported(book) = result else { return XCTFail("失败后的重试不应被当成重复书籍") }
        XCTAssertTrue(try fileStore.pendingImports().isEmpty)
        let tags = try await repository.fetchTags(bookID: book.id)
        XCTAssertEqual(tags.map(\.id), [tag.id])
    }

    private func makeDraft() -> ImportedBookDraft {
        ImportedBookDraft(
            id: UUID(), title: "原标题", author: "原作者", intro: nil,
            fileName: "source.txt", fileSize: 10, encoding: "utf-8", wordCount: 4,
            contentHash: UUID().uuidString, chapters: [], importedAt: Date(),
            sourcePath: "Books/test/content.txt"
        )
    }
}

/// 用可控的等待模拟 iCloud，不依赖网络速度或固定下载耗时。
private actor ImportPipelineProbe {
    struct State: Sendable {
        var started = Set<Int>()
        var inspected: [Int] = []
        var activeDownloads = 0
        var peakDownloads = 0
        var imported: [Int] = []
        var failures: [Int: String] = [:]
    }
    private var state = State()
    private var released = Set<Int>()

    func recordInspection(_ index: Int) { state.inspected.append(index) }

    func download(_ index: Int) async throws {
        XCTAssertTrue(state.started.insert(index).inserted, "每个文件只发起一次下载")
        state.activeDownloads += 1
        state.peakDownloads = max(state.peakDownloads, state.activeDownloads)
        defer { state.activeDownloads -= 1 }
        while !released.contains(index) { try await Task.sleep(nanoseconds: 5_000_000) }
        try Task.checkCancellation()
    }
    func release(_ indexes: Set<Int>) { released.formUnion(indexes) }
    func recordImport(_ index: Int, failure: String?) {
        state.imported.append(index)
        if let failure { state.failures[index] = failure }
    }
    func snapshot() -> State { state }
}

private func waitForImportPipeline(_ probe: ImportPipelineProbe,
    condition: (ImportPipelineProbe.State) -> Bool) async throws -> ImportPipelineProbe.State {
    for _ in 0..<1_000 {
        let state = await probe.snapshot()
        if condition(state) { return state }
        try await Task.sleep(nanoseconds: 5_000_000)
    }
    XCTFail("下载与导入流水线未达到预期状态")
    throw NSError(domain: "ImportPipelineTests", code: 1)
}
