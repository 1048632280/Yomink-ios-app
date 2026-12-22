import Foundation
import GRDB

extension GRDBLibraryRepository {

    func fetchTagsWithUsage() async throws -> [BookTagUsage] {
        try await database.writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT
                    tags.id,
                    tags.name,
                    tags.createdAt,
                    COUNT(book_tags.bookId) AS bookCount
                FROM tags
                LEFT JOIN book_tags
                    ON book_tags.tagId = tags.id
                GROUP BY tags.id, tags.name, tags.createdAt
                ORDER BY bookCount DESC, tags.name COLLATE swiftCaseInsensitiveCompare ASC, tags.createdAt ASC
                """
            )
            return rows.compactMap(BookTagUsage.init(row:))
        }
    }

    func fetchTags(bookID: UUID) async throws -> [BookTag] {
        try await database.writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT tags.id, tags.name, tags.createdAt
                FROM tags
                INNER JOIN book_tags
                    ON book_tags.tagId = tags.id
                WHERE book_tags.bookId = ?
                ORDER BY tags.name COLLATE swiftCaseInsensitiveCompare ASC, tags.createdAt ASC
                """,
                arguments: [bookID.uuidString]
            )
            return rows.compactMap(BookTag.init(row:))
        }
    }

    func createTag(name: String) async throws -> (tag: BookTag, created: Bool) {
        let trimmedName = Self.normalizedTagName(name)
        let id = UUID()
        let createdAt = Date()
        let createdAtString = DatabaseDateFormatter.string(from: createdAt)

        return try await database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO tags (id, name, createdAt) VALUES (?, ?, ?)
                ON CONFLICT(name COLLATE swiftCaseInsensitiveCompare) DO NOTHING
                """, arguments: [id.uuidString, trimmedName, createdAtString])
            if db.changesCount == 1 {
                return (BookTag(id: id, name: trimmedName, createdAt: createdAt), true)
            }
            guard let existing = try Self.fetchTag(db, name: trimmedName) else {
                throw LibraryRepositoryError.duplicateTagName
            }
            return (existing, false)
        }
    }

    func renameTag(id: UUID, name: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw LibraryRepositoryError.emptyTagName }
        try await database.writer.write { db in
            if let existing = try Self.fetchTag(db, name: name), existing.id != id {
                throw LibraryRepositoryError.duplicateTagName
            }
            // 仅修改名称，保留标签 ID 与已有书籍关联。
            try db.execute(sql: "UPDATE tags SET name = ? WHERE id = ?", arguments: [name, id.uuidString])
        }
    }

    func deleteTag(id: UUID) async throws {
        try await database.writer.write { db in
            try db.execute(
                sql: """
                DELETE FROM tags
                WHERE id = ?
                """,
                arguments: [id.uuidString]
            )
        }
    }

    static func replaceBookTags(_ db: Database, bookID: UUID, tagIDs: Set<UUID>) throws {
        let previous = try Set(String.fetchAll(db, sql: "SELECT tagId FROM book_tags WHERE bookId = ?",
                                               arguments: [bookID.uuidString]))
        let next = Set(tagIDs.map(\.uuidString))
        guard previous != next else { return }
        for tagID in previous.subtracting(next) {
            try db.execute(sql: "DELETE FROM book_tags WHERE bookId = ? AND tagId = ?",
                           arguments: [bookID.uuidString, tagID])
        }
        let createdAt = DatabaseDateFormatter.string(from: Date())
        for tagID in next.subtracting(previous).sorted() {
            try db.execute(
                sql: "INSERT INTO book_tags (bookId, tagId, createdAt) VALUES (?, ?, ?)",
                arguments: [bookID.uuidString, tagID, createdAt]
            )
        }
    }

    func fetchGroups() async throws -> [BookGroup] {
        try await database.writer.read { db in try Self.groups(db) }
    }

    static func groups(_ db: Database) throws -> [BookGroup] {
        try BookGroupRecord.order(Column("sortOrder"), Column("createdAt"))
            .fetchAll(db).compactMap(BookGroup.init(record:))
    }

    func createGroup(name: String) async throws -> BookGroup {
        let trimmedName = try BookGroup.validatedName(name)
        let id = UUID()
        let createdAt = Date()

        return try await database.writer.write { db in
            // 校验与写入在同一事务内，多个入口并发新建也不能产生同名分组。
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM book_groups WHERE name = ? COLLATE swiftCaseInsensitiveCompare)", arguments: [trimmedName]) == true {
                throw LibraryRepositoryError.duplicateGroupName
            }
            let nextSortOrder = (try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(sortOrder), -1) + 1 FROM book_groups"
            ) ?? 0)
            let record = BookGroupRecord(
                id: id.uuidString,
                name: trimmedName,
                sortOrder: nextSortOrder,
                createdAt: DatabaseDateFormatter.string(from: createdAt)
            )
            try record.insert(db)
            return BookGroup(
                id: id,
                name: trimmedName,
                sortOrder: nextSortOrder
            )
        }
    }

    func renameGroup(id: UUID, name: String) async throws {
        let trimmedName = try BookGroup.validatedName(name)
        try await database.writer.write { db in
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM book_groups WHERE name = ? COLLATE swiftCaseInsensitiveCompare AND id != ?)", arguments: [trimmedName, id.uuidString]) == true {
                throw LibraryRepositoryError.duplicateGroupName
            }
            try db.execute(
                sql: """
                UPDATE book_groups
                SET name = ?
                WHERE id = ?
                """,
                arguments: [
                    trimmedName,
                    id.uuidString
                ]
            )
        }
    }

    func deleteGroup(id: UUID) async throws {
        _ = try await database.writer.write { db in
            try BookGroupRecord.deleteOne(db, key: id.uuidString)
        }
        await searchState.booksChanged()
    }

    func reorderGroups(ids: [UUID]) async throws {
        try await database.writer.write { db in
            for (index, id) in ids.enumerated() {
                try db.execute(
                    sql: """
                    UPDATE book_groups
                    SET sortOrder = ?
                    WHERE id = ?
                    """,
                    arguments: [
                        index,
                        id.uuidString
                    ]
                )
            }
        }
    }

    func fetchBookmarks(bookID: UUID) async throws -> [Bookmark] {
        try await database.writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, bookId, chapterId, offset, replacementOffset, preview, createdAt
                FROM bookmarks
                WHERE bookId = ?
                ORDER BY createdAt DESC
                """,
                arguments: [bookID.uuidString]
            )
            return rows.compactMap(Bookmark.init(row:))
        }
    }

    func createBookmark(
        bookID: UUID,
        chapterID: UUID?,
        offset: Int,
        replacementOffset: Int = 0,
        preview: String
    ) async throws -> Bookmark {
        let bookmark = Bookmark(
            id: UUID(),
            bookID: bookID,
            chapterID: chapterID,
            offset: offset,
            replacementOffset: replacementOffset,
            preview: preview,
            createdAt: Date()
        )

        return try await database.writer.write { db in
            // 查重与插入共用写事务，包含无章节的书签。
            if let row = try Row.fetchOne(db, sql: """
                SELECT id, bookId, chapterId, offset, replacementOffset, preview, createdAt FROM bookmarks
                WHERE bookId = ? AND chapterId IS ? AND offset = ? AND replacementOffset = ? LIMIT 1
                """, arguments: [bookID.uuidString, chapterID?.uuidString, bookmark.offset, bookmark.replacementOffset]),
               let existing = Bookmark(row: row) {
                return existing
            }
            try db.execute(
                sql: """
                INSERT INTO bookmarks (
                    id, bookId, chapterId, offset, replacementOffset, preview, createdAt
                )
                VALUES (?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [
                    bookmark.id.uuidString,
                    bookmark.bookID.uuidString,
                    bookmark.chapterID?.uuidString,
                    bookmark.offset,
                    bookmark.replacementOffset,
                    bookmark.preview,
                    DatabaseDateFormatter.string(from: bookmark.createdAt)
                ]
            )
            return bookmark
        }
    }

    func deleteBookmark(id: UUID) async throws {
        try await database.writer.write { db in
            try db.execute(
                sql: """
                DELETE FROM bookmarks
                WHERE id = ?
                """,
                arguments: [id.uuidString]
            )
        }
    }

    func fetchFilterRules(bookID: UUID) async throws -> [TextFilterRule] {
        try await database.writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, bookId, source, replacement, createdAt
                FROM filter_rules
                WHERE bookId = ?
                ORDER BY createdAt ASC, rowid ASC
                """,
                arguments: [bookID.uuidString]
            )
            return rows.compactMap(TextFilterRule.init(row:))
        }
    }

    func createFilterRule(
        bookID: UUID,
        source: String,
        replacement: String?
    ) async throws -> TextFilterRule {
        let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSource.isEmpty else {
            throw LibraryRepositoryError.emptyFilterSource
        }

        let rule = TextFilterRule(
            id: UUID(),
            bookID: bookID,
            source: normalizedSource,
            replacement: Self.normalizedOptionalText(replacement),
            createdAt: Date()
        )

        try await database.writer.write { db in
            try db.execute(
                sql: """
                INSERT INTO filter_rules (
                    id, bookId, source, replacement, createdAt
                )
                VALUES (?, ?, ?, ?, ?)
                """,
                arguments: [
                    rule.id.uuidString,
                    rule.bookID.uuidString,
                    rule.source,
                    rule.replacement,
                    DatabaseDateFormatter.string(from: rule.createdAt)
                ]
            )
        }

        return rule
    }

    func updateFilterRule(
        id: UUID,
        source: String,
        replacement: String?
    ) async throws -> TextFilterRule {
        let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedSource.isEmpty else {
            throw LibraryRepositoryError.emptyFilterSource
        }

        let normalizedReplacement = Self.normalizedOptionalText(replacement)

        return try await database.writer.write { db in
            try db.execute(
                sql: """
                UPDATE filter_rules
                SET source = ?, replacement = ?
                WHERE id = ?
                """,
                arguments: [
                    normalizedSource,
                    normalizedReplacement,
                    id.uuidString
                ]
            )

            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT id, bookId, source, replacement, createdAt
                FROM filter_rules
                WHERE id = ?
                """,
                arguments: [id.uuidString]
            ),
                let rule = TextFilterRule(row: row)
            else {
                throw LibraryRepositoryError.filterRuleNotFound
            }

            return rule
        }
    }

    func deleteFilterRule(id: UUID) async throws {
        try await database.writer.write { db in
            try db.execute(
                sql: """
                DELETE FROM filter_rules
                WHERE id = ?
                """,
                arguments: [id.uuidString]
            )
        }
    }
}
