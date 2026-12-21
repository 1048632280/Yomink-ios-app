import Foundation
import GRDB

extension GRDBLibraryRepository {

    func fetchChapters(bookID: UUID) async throws -> [Chapter] {
        try await database.writer.read { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT id, bookId, title, startOffset, endOffset, sortOrder, source
                FROM chapters
                WHERE bookId = ?
                ORDER BY sortOrder
                """,
                arguments: [bookID.uuidString]
            )
            return rows.compactMap(Chapter.init(row:))
        }
    }

    func fetchReadingProgress(bookID: UUID) async throws -> ReadingProgress? {
        try await database.writer.read { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                SELECT bookId, chapterId, chapterOffset, globalProgress, replacementOffset
                FROM reading_progress
                WHERE bookId = ?
                """,
                arguments: [bookID.uuidString]
            ) else {
                return nil
            }
            return ReadingProgress(row: row)
        }
    }

    func saveReadingProgress(_ progress: ReadingProgress, openedAt: Date? = nil) async throws {
        try await database.writer.write { db in
            let bookID = progress.bookID.uuidString
            let chapterID = progress.chapterID?.uuidString
            try db.execute(sql: """
                INSERT INTO reading_progress (bookId, chapterId, chapterOffset, globalProgress, replacementOffset, updatedAt)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(bookId) DO UPDATE SET
                    chapterId = excluded.chapterId,
                    chapterOffset = excluded.chapterOffset,
                    replacementOffset = excluded.replacementOffset,
                    globalProgress = excluded.globalProgress,
                    updatedAt = excluded.updatedAt
                """, arguments: [bookID, chapterID, progress.chapterOffset, progress.globalProgress, progress.replacementOffset,
                                 DatabaseDateFormatter.string(from: Date())])
            guard let openedAt else { return }
            let date = DatabaseDateFormatter.string(from: openedAt)
            try db.execute(sql: "UPDATE books SET lastReadAt = ? WHERE id = ?", arguments: [date, bookID])
            try db.execute(sql: """
                INSERT INTO reading_history (id, bookId, chapterId, offset, readAt)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(bookId) DO UPDATE SET
                    id = excluded.id, chapterId = excluded.chapterId,
                    offset = excluded.offset, readAt = excluded.readAt
                """, arguments: [UUID().uuidString, bookID, chapterID, progress.chapterOffset, date])
        }
    }

    func fetchReadingHistory(limit: Int, before: ReadingHistoryItem? = nil) async throws -> [ReadingHistoryItem] {
        guard limit > 0 else {
            return []
        }

        return try await database.writer.read { db in
            // 同一毫秒内也按记录 ID 稳定翻页，删除上一批的末行不影响下一批。
            let condition: String
            let arguments: StatementArguments
            if let before {
                condition = "WHERE (reading_history.readAt, reading_history.id) < (?, ?)"
                arguments = [DatabaseDateFormatter.string(from: before.readAt), before.id.uuidString, limit]
            } else {
                condition = ""
                arguments = [limit]
            }
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT
                    reading_history.id AS historyId,
                    reading_history.offset,
                    reading_history.readAt,
                    chapters.title AS chapterTitle,
                    \(BookQuery.selectedColumns)
                FROM reading_history
                INNER JOIN books
                    ON books.id = reading_history.bookId
                LEFT JOIN chapters
                    ON chapters.id = reading_history.chapterId
                \(BookQuery.progressJoin)
                \(condition)
                ORDER BY reading_history.readAt DESC, reading_history.id DESC
                LIMIT ?
                """,
                arguments: arguments
            )
            return rows.compactMap(ReadingHistoryItem.init(row:))
        }
    }

    func clearReadingHistory() async throws {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM reading_history")
        }
    }

    func deleteReadingHistory(bookID: UUID) async throws {
        try await database.writer.write { db in
            try db.execute(
                sql: """
                DELETE FROM reading_history
                WHERE bookId = ?
                """,
                arguments: [bookID.uuidString]
            )
        }
    }
}
