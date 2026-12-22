import Foundation
import GRDB

extension GRDBLibraryRepository {

    func findBook(contentHash: String) async throws -> Book? {
        return try await database.writer.read { db in
            try Self.fetchBook(db, contentHash: contentHash)
        }
    }

    func fetchBooksMissingContentHash(ids: [UUID]? = nil) async throws -> [ImportHashCandidate] {
        try await database.writer.read { db in
            let sql = "SELECT id, sourcePath, fileSize, contentHash IS NULL AS missing FROM books WHERE "
            var candidates = [ImportHashCandidate]()
            func collect(_ condition: String, arguments: StatementArguments = []) throws {
                let rows = try Row.fetchCursor(db, sql: sql + condition, arguments: arguments)
                while let row = try rows.next() {
                    guard row["missing"] as Bool, let id = UUID(uuidString: row["id"]) else { continue }
                    candidates.append(ImportHashCandidate(id: id, sourcePath: row["sourcePath"], fileSize: row["fileSize"]))
                }
            }
            if let ids {
                // 重试仅按主键检索。判空放在结果列，避免 SQLite 改用哈希索引遍历所有空值。
                for start in stride(from: 0, to: ids.count, by: 500) {
                    let keys = ids[start..<min(start + 500, ids.count)].map(\.uuidString)
                    try collect("id IN (\(Self.placeholders(keys.count)))", arguments: StatementArguments(keys))
                }
            } else {
                try collect("contentHash IS NULL")
            }
            return candidates
        }
    }

    @discardableResult
    func saveBookContentHash(id: UUID, contentHash: String) async throws -> Bool {
        try await database.writer.write { db in
            // 旧库可能已有重复正文；保留其书籍关系，由现有哈希记录承接查重。
            try db.execute(sql: """
                UPDATE books SET contentHash = ?
                WHERE id = ? AND contentHash IS NULL
                    AND NOT EXISTS (SELECT 1 FROM books WHERE contentHash = ? AND id <> ?)
                """, arguments: [contentHash, id.uuidString, contentHash, id.uuidString])
            return db.changesCount == 1
        }
    }

    func fetchBooks(
        scope: LibraryScope = .all,
        sortOrder: LibrarySettings.SortOrder = .lastReadAt
    ) async throws -> [Book] {
        try await database.writer.read { db in
            try Self.books(db, scope: scope, sortOrder: sortOrder)
        }
    }

    func fetchGroupCounts() async throws -> LibraryCounts {
        try await database.writer.read { db in try Self.counts(db) }
    }

    func fetchShelf(scope: LibraryScope, sortOrder: LibrarySettings.SortOrder, includeLatest: Bool) async throws -> ShelfSnapshot {
        try await database.writer.read { db in
            let latest: Book?
            if includeLatest {
                let sql = BookQuery.booksSQL(where: "books.lastReadAt IS NOT NULL")
                latest = try Row.fetchOne(db, sql: sql + " ORDER BY books.lastReadAt DESC LIMIT 1").flatMap(Book.init(row:))
            } else {
                latest = nil
            }
            let groups = try Self.groups(db)
            let target: LibraryScope
            if case let .group(id) = scope, !groups.contains(where: { $0.id == id }) {
                target = .ungrouped
            } else {
                target = scope
            }
            return try ShelfSnapshot(scope: target, sortOrder: sortOrder,
                                     books: Self.books(db, scope: target, sortOrder: sortOrder),
                                     groups: groups, counts: Self.counts(db), latestBook: latest)
        }
    }

    private static func counts(_ db: Database) throws -> LibraryCounts {
        var result = LibraryCounts()
        let rows = try Row.fetchAll(db, sql: """
            SELECT groupId, COUNT(*) AS total, COUNT(favoriteAt) AS favorites FROM books GROUP BY groupId
            """)
        for row in rows {
            if let group = (row["groupId"] as String?).flatMap(UUID.init(uuidString:)) {
                result.groups[group] = row["total"]
            } else {
                result.ungrouped = row["total"]
            }
            result.favorites += row["favorites"] as Int
        }
        return result
    }

    private static func scopeFilter(_ scope: LibraryScope) -> (String?, StatementArguments) {
        let whereClause: String?
        let arguments: StatementArguments

        switch scope {
        case .all:
            whereClause = nil
            arguments = []
        case .favorites:
            whereClause = "books.favoriteAt IS NOT NULL"
            arguments = []
        case .ungrouped:
            whereClause = "books.groupId IS NULL"
            arguments = []
        case let .group(groupID):
            whereClause = "books.groupId = ?"
            arguments = [groupID.uuidString]
        case let .tag(tagID):
            whereClause = """
            books.id IN (
                SELECT bookId
                FROM book_tags
                WHERE tagId = ?
            )
            """
            arguments = [tagID.uuidString]
        }

        return (whereClause, arguments)
    }

    private static func books(_ db: Database, scope: LibraryScope, sortOrder: LibrarySettings.SortOrder) throws -> [Book] {
        let (whereClause, arguments) = scopeFilter(scope)
        let rows = try Row.fetchCursor(
            db,
            sql: BookQuery.booksSQL(
                where: whereClause,
                sortOrder: sortOrder,
                usesFavoriteDateForImportedAt: scope == .favorites
            ),
            arguments: arguments
        )
        var books: [Book] = []
        while let row = try rows.next() {
            if let book = Book(row: row) { books.append(book) }
        }
        return books
    }

    func searchBooks(
        keyword: String,
        sortOrder: LibrarySettings.SortOrder
    ) async throws -> [Book] {
        guard !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let search = BookTitleSearch(keyword: keyword)
        let candidates = try await database.writer.read { db -> [(id: String, title: String)] in
            let order = BookQuery.orderClause(for: sortOrder, usesFavoriteDateForImportedAt: false)
            let rows = try Row.fetchCursor(db, sql: "SELECT id, title FROM books \(order)")
            var titles: [(id: String, title: String)] = []
            while let row = try rows.next() {
                try Task.checkCancellation()
                titles.append((row["id"], row["title"]))
            }
            return titles
        }
        // ICU 拼音转换在读事务外完成。只回取命中的详情，保持候选顺序。
        let worker = Task.detached(priority: .userInitiated) {
            try candidates.filter {
                try Task.checkCancellation()
                return search.matches($0.title)
            }
        }
        let hits = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        guard !hits.isEmpty else { return [] }
        return try await database.writer.read { db in
            var result = [Book]()
            for start in stride(from: 0, to: hits.count, by: 500) {
                try Task.checkCancellation()
                let batch = hits[start..<min(start + 500, hits.count)]
                let ids = batch.map(\.id)
                let sql = BookQuery.booksSQL(where: "books.id IN (\(Self.placeholders(ids.count)))")
                let rows = try Row.fetchCursor(db, sql: sql, arguments: StatementArguments(ids))
                var books = [String: Book]()
                while let row = try rows.next() { books[row["id"] as String] = Book(row: row) }
                for hit in batch {
                    if let book = books[hit.id], book.title == hit.title { result.append(book) }
                }
            }
            return result
        }
    }

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    func fetchSearchHistory() async throws -> [SearchHistoryItem] {
        try await database.writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, keyword, createdAt
                FROM search_history
                ORDER BY createdAt DESC, rowid DESC
                LIMIT 20
                """
            )
            return rows.compactMap(SearchHistoryItem.init(row:))
        }
    }

    func saveSearchKeyword(_ keyword: String) async throws {
        let normalizedKeyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedKeyword.isEmpty else {
            return
        }

        try await database.writer.write { db in
            let now = DatabaseDateFormatter.string(from: Date())
            try db.execute(
                sql: """
                INSERT INTO search_history (id, keyword, createdAt)
                VALUES (?, ?, ?)
                ON CONFLICT(keyword) DO UPDATE SET
                    createdAt = excluded.createdAt,
                    rowid = (SELECT COALESCE(MAX(rowid), 0) + 1 FROM search_history)
                """,
                arguments: [
                    UUID().uuidString,
                    normalizedKeyword,
                    now
                ]
            )
            try db.execute(sql: """
                DELETE FROM search_history
                WHERE id NOT IN (
                    SELECT id FROM search_history ORDER BY createdAt DESC, rowid DESC LIMIT 20
                )
                """)
        }
    }

    func clearSearchHistory() async throws {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM search_history")
        }
    }

    func moveBooks(ids: Set<UUID>, to groupID: UUID?) async throws {
        guard !ids.isEmpty else {
            return
        }

        try await database.writer.write { db in
            if let groupID,
               try Row.fetchOne(db, sql: "SELECT 1 FROM book_groups WHERE id = ?", arguments: [groupID.uuidString]) == nil {
                throw LibraryRepositoryError.groupNotFound
            }
            let destination: StatementArguments = [groupID?.uuidString]
            let keys = ids.map(\.uuidString)
            for start in stride(from: 0, to: keys.count, by: 500) {
                let batch = keys[start..<min(start + 500, keys.count)]
                try db.execute(sql: "UPDATE books SET groupId = ? WHERE id IN (\(Self.placeholders(batch.count)))",
                               arguments: destination + StatementArguments(batch))
            }
        }
        await searchState.booksChanged()
    }

    func setBookPinned(id: UUID, isPinned: Bool) async throws {
        let pinnedAt = isPinned ? DatabaseDateFormatter.string(from: Date()) : nil
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET pinnedAt = ? WHERE id = ?",
                           arguments: [pinnedAt, id.uuidString])
            guard db.changesCount > 0 else { throw Self.bookNotFoundError() }
        }
        await searchState.booksChanged()
    }

    func fetchFavoriteDate(bookID: UUID) async throws -> Date? {
        try await database.writer.read { db in
            let value = try String.fetchOne(db, sql: "SELECT favoriteAt FROM books WHERE id = ?",
                                            arguments: [bookID.uuidString])
            return value.flatMap(DatabaseDateFormatter.date(from:))
        }
    }

    func setBookFavorite(id: UUID, isFavorite: Bool) async throws -> Date? {
        let favoriteAt = isFavorite ? DatabaseDateFormatter.string(from: Date()) : nil
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET favoriteAt = ? WHERE id = ?",
                           arguments: [favoriteAt, id.uuidString])
            guard db.changesCount > 0 else { throw Self.bookNotFoundError() }
        }
        await searchState.booksChanged()
        return favoriteAt.flatMap(DatabaseDateFormatter.date(from:))
    }

    func updateBookDetails(
        id: UUID,
        title: String,
        author: String?,
        intro: String?,
        tagIDs: Set<UUID>?
    ) async throws -> Book {
        let normalizedTitle = Self.normalizedBookTitle(title)
        let normalizedAuthor = Self.normalizedOptionalText(author)
        let normalizedIntro = Self.normalizedOptionalText(intro)

        let updated = try await database.writer.write { db in
            try db.execute(
                sql: """
                UPDATE books
                SET title = ?, author = ?, intro = ?
                WHERE id = ?
                """,
                arguments: [
                    normalizedTitle,
                    normalizedAuthor,
                    normalizedIntro,
                    id.uuidString
                ]
            )

            guard let row = try Row.fetchOne(
                db,
                sql: BookQuery.booksSQL(where: "books.id = ?"),
                arguments: [id.uuidString]
            ),
                let book = Book(row: row)
            else {
                throw Self.bookNotFoundError()
            }

            if let tagIDs {
                try Self.replaceBookTags(db, bookID: id, tagIDs: tagIDs)
            }
            return book
        }
        await searchState.booksChanged()
        return updated
    }

    func insertImportedBook(_ draft: ImportedBookDraft) async throws -> Book {
        let importedAt = DatabaseDateFormatter.string(from: draft.importedAt)
        let book = try await database.writer.write { db in
            let groupID: UUID?
            if let requested = draft.groupID,
               try Row.fetchOne(db, sql: "SELECT 1 FROM book_groups WHERE id = ?", arguments: [requested.uuidString]) != nil {
                groupID = requested
            } else { groupID = nil }
            try db.execute(
                sql: """
                INSERT INTO books (
                    id, title, author, intro, fileName, fileSize, encoding, wordCount,
                    importedAt, lastReadAt, favoriteAt, groupId, contentHash, sourcePath
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, ?)
                ON CONFLICT(contentHash) DO NOTHING
                """,
                arguments: [
                    draft.id.uuidString,
                    draft.title,
                    draft.author,
                    draft.intro,
                    draft.fileName,
                    draft.fileSize,
                    draft.encoding,
                    draft.wordCount,
                    importedAt,
                    groupID?.uuidString,
                    draft.contentHash,
                    draft.sourcePath
                ]
            )
            guard db.changesCount == 1 else {
                if let existingBook = try Self.fetchBook(db, contentHash: draft.contentHash) {
                    throw LibraryRepositoryError.duplicateBookContent(existingBook)
                }
                throw LibraryRepositoryError.duplicateBookContentMissingExistingBook
            }
            let insert = try db.makeStatement(sql: """
                INSERT INTO chapters (id, bookId, title, startOffset, endOffset, sortOrder, source)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """)
            for chapter in draft.chapters {
                try insert.execute(arguments: [
                        chapter.id.uuidString,
                        draft.id.uuidString,
                        chapter.title,
                        chapter.startOffset,
                        chapter.endOffset,
                        chapter.sortOrder,
                        chapter.source.rawValue
                    ]
                )
            }
            try db.execute(sql: """
                INSERT INTO reading_progress (bookId, chapterId, updatedAt) VALUES (?, ?, ?)
                """, arguments: [draft.id.uuidString, draft.chapters.first?.id.uuidString, importedAt])
            if !draft.tagIDs.isEmpty {
                let tag = try db.makeStatement(sql: """
                    INSERT INTO book_tags (bookId, tagId, createdAt)
                    SELECT ?, id, ? FROM tags WHERE id = ?
                    """)
                for id in draft.tagIDs {
                    try tag.execute(arguments: [draft.id.uuidString, importedAt, id.uuidString])
                }
            }

            return Book(
                id: draft.id,
                title: draft.title,
                author: draft.author,
                intro: draft.intro,
                fileName: draft.fileName,
                fileSize: draft.fileSize,
                encoding: draft.encoding,
                wordCount: draft.wordCount,
                importedAt: draft.importedAt,
                lastReadAt: nil,
                favoriteAt: nil,
                groupID: groupID,
                progressPercentage: 0,
                contentHash: draft.contentHash,
                sourcePath: draft.sourcePath
            )
        }
        await searchState.booksChanged()
        await bookInsertions.publish(book)
        return book
    }

    func deleteBooks(ids: Set<UUID>, scope: LibraryScope) async throws {
        guard !ids.isEmpty else { return }
        let keys = ids.map(\.uuidString)
        try await database.writer.write { db in
            for start in stride(from: 0, to: keys.count, by: 500) {
                let batch = keys[start..<min(start + 500, keys.count)]
                // 与书架查询共用范围条件，任一本已移走就回滚整批删除。
                let (filter, arguments) = Self.scopeFilter(scope)
                let constraint = filter.map { " AND (\($0))" } ?? ""
                try db.execute(sql: "DELETE FROM books WHERE id IN (\(Self.placeholders(batch.count)))" + constraint,
                               arguments: StatementArguments(batch) + arguments)
                guard db.changesCount == batch.count else { throw LibraryRepositoryError.staleBookSelection }
            }
        }
        await searchState.booksChanged()
        await readerWrites.discardDeletedBooks(ids)
    }
}
