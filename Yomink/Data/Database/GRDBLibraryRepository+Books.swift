import Foundation
import GRDB
import OSLog

extension GRDBLibraryRepository {

    func findBook(contentHash: String) async throws -> Book? {
        return try await database.writer.read { db in
            try Self.fetchBook(db, contentHash: contentHash)
        }
    }

    func fetchBooksMissingContentHash() async throws -> [Book] {
        try await database.writer.read { db in
            try Row.fetchAll(db, sql: BookQuery.booksSQL(where: "books.contentHash IS NULL"))
                .compactMap(Book.init(row:))
        }
    }

    func saveBookContentHash(id: UUID, contentHash: String) async throws {
        try await database.writer.write { db in
            // 旧库可能已有重复正文；保留其书籍关系，由现有哈希记录承接查重。
            try db.execute(sql: """
                UPDATE books SET contentHash = ?
                WHERE id = ? AND contentHash IS NULL
                    AND NOT EXISTS (SELECT 1 FROM books WHERE contentHash = ? AND id <> ?)
                """, arguments: [contentHash, id.uuidString, contentHash, id.uuidString])
        }
    }

    func fetchBooks(
        scope: LibraryScope = .all,
        sortOrder: LibrarySettings.SortOrder = .lastReadAt
    ) async throws -> [Book] {
        try await database.writer.read { db in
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

            let rows = try Row.fetchAll(
                db,
                sql: BookQuery.booksSQL(
                    where: whereClause,
                    sortOrder: sortOrder,
                    usesFavoriteDateForImportedAt: scope == .favorites
                ),
                arguments: arguments
            )
            return rows.compactMap(Book.init(row:))
        }
    }

    func searchBooks(
        keyword: String,
        sortOrder: LibrarySettings.SortOrder
    ) async throws -> [Book] {
        guard !keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        let search = BookTitleSearch(keyword: keyword)
        let books = try await database.writer.read { db in
            let rows = try Row.fetchAll(db, sql: BookQuery.booksSQL(sortOrder: sortOrder))
            return rows.compactMap(Book.init(row:))
        }
        // 释放数据库连接后在后台匹配，首次 ICU 拼音转换不占用读事务或主线程。
        let worker = Task.detached(priority: .userInitiated) {
            try books.filter { book in
                try Task.checkCancellation()
                return search.matches(book.title)
            }
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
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
            for bookID in ids {
                try db.execute(
                    sql: """
                    UPDATE books
                    SET groupId = ?
                    WHERE id = ?
                    """,
                    arguments: [
                        groupID?.uuidString,
                        bookID.uuidString
                    ]
                )
            }
        }
    }

    func setBookPinned(id: UUID, isPinned: Bool) async throws {
        let pinnedAt = isPinned ? DatabaseDateFormatter.string(from: Date()) : nil
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET pinnedAt = ? WHERE id = ?",
                           arguments: [pinnedAt, id.uuidString])
            guard db.changesCount > 0 else { throw Self.bookNotFoundError() }
        }
    }

    func setBookFavorite(id: UUID, isFavorite: Bool) async throws -> Book {
        let favoriteAt = isFavorite ? DatabaseDateFormatter.string(from: Date()) : nil

        return try await database.writer.write { db in
            try db.execute(
                sql: """
                UPDATE books
                SET favoriteAt = ?
                WHERE id = ?
                """,
                arguments: [
                    favoriteAt,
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

            return book
        }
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

        return try await database.writer.write { db in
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
    }

    func insertImportedBook(_ draft: ImportedBookDraft) async throws -> Book {
        let normalizedFileSize = max(draft.fileSize, 0)
        let normalizedWordCount = max(draft.wordCount, 0)
        let normalizedChapters = draft.chapters.enumerated().map { index, chapter in
            Self.normalizedImportedChapter(chapter, fallbackSortOrder: index)
        }
        let importedAt = DatabaseDateFormatter.string(from: draft.importedAt)
        let progress = ReadingProgressRecord(
            bookId: draft.id.uuidString,
            chapterId: normalizedChapters.first?.id.uuidString,
            chapterOffset: 0,
            globalProgress: 0,
            pageIndex: nil,
            pageCount: nil,
            usesPageIndex: false,
            paginationSignature: nil,
            updatedAt: importedAt
        )

        return try await database.writer.write { db in
            let groupID: UUID?
            if let requested = draft.groupID,
               try Row.fetchOne(db, sql: "SELECT 1 FROM book_groups WHERE id = ?", arguments: [requested.uuidString]) != nil {
                groupID = requested
            } else { groupID = nil }
            try db.execute(
                sql: """
                INSERT INTO books (
                    id, title, author, intro, fileName, fileSize, encoding, wordCount,
                    importedAt, lastReadAt, favoriteAt, groupId, contentHash, importSourceDisplayPath,
                    sourceBookmark, sourcePath
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?, ?, NULL, ?)
                ON CONFLICT(contentHash) DO NOTHING
                """,
                arguments: [
                    draft.id.uuidString,
                    draft.title,
                    draft.author,
                    draft.intro,
                    draft.fileName,
                    normalizedFileSize,
                    draft.encoding,
                    normalizedWordCount,
                    importedAt,
                    groupID?.uuidString,
                    draft.contentHash,
                    draft.importSourceDisplayPath,
                    draft.sourcePath
                ]
            )
            let didInsert = try Row.fetchOne(
                db,
                sql: "SELECT 1 FROM books WHERE id = ?",
                arguments: [draft.id.uuidString]
            ) != nil
            guard didInsert else {
                if let existingBook = try Self.fetchBook(db, contentHash: draft.contentHash) {
                    throw LibraryRepositoryError.duplicateBookContent(existingBook)
                }
                throw LibraryRepositoryError.duplicateBookContentMissingExistingBook
            }
            for chapter in normalizedChapters {
                try db.execute(
                    sql: """
                    INSERT INTO chapters (
                        id, bookId, title, startOffset, endOffset, sortOrder, source
                    )
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [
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
            try progress.insert(db)
            let tagIDs = try Set(draft.tagIDs.filter { id in
                try Row.fetchOne(db, sql: "SELECT 1 FROM tags WHERE id = ?", arguments: [id.uuidString]) != nil
            })
            try Self.replaceBookTags(db, bookID: draft.id, tagIDs: tagIDs)

            return Book(
                id: draft.id,
                title: draft.title,
                author: draft.author,
                intro: draft.intro,
                fileName: draft.fileName,
                fileSize: normalizedFileSize,
                encoding: draft.encoding,
                wordCount: normalizedWordCount,
                importedAt: draft.importedAt,
                lastReadAt: nil,
                favoriteAt: nil,
                groupID: groupID,
                progressPercentage: 0,
                contentHash: draft.contentHash,
                sourcePath: draft.sourcePath
            )
        }
    }

    func deleteBook(id: UUID) async throws {
        _ = try await database.writer.write { db in
            try BookRecord.deleteOne(db, key: id.uuidString)
        }
    }

    func deleteBooks(ids: Set<UUID>) async throws {
        guard !ids.isEmpty else {
            return
        }

        try await database.writer.write { db in
            for id in ids {
                _ = try BookRecord.deleteOne(db, key: id.uuidString)
            }
        }
    }
}
