import Foundation
import GRDB
import OSLog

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
                SELECT bookId, chapterId, chapterOffset, globalProgress,
                       pageIndex, pageCount, usesPageIndex, paginationSignature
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

    func saveReadingProgress(_ progress: ReadingProgress) async throws {
        let normalizedChapterOffset = max(progress.chapterOffset, 0)
        let normalizedGlobalProgress = min(max(progress.globalProgress, 0), 1)
        let normalizedPageIndex = progress.pageIndex.map { max($0, 0) }
        let normalizedPageCount = progress.pageCount.flatMap { $0 > 0 ? $0 : nil }
        let normalizedUsesPageIndex = progress.usesPageIndex
            && normalizedPageIndex != nil
            && normalizedPageCount != nil

        try await database.writer.write { db in
            try db.execute(
                sql: """
                INSERT INTO reading_progress (
                    bookId, chapterId, chapterOffset, globalProgress,
                    pageIndex, pageCount, usesPageIndex, paginationSignature, updatedAt
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(bookId) DO UPDATE SET
                    chapterId = excluded.chapterId,
                    chapterOffset = excluded.chapterOffset,
                    globalProgress = excluded.globalProgress,
                    pageIndex = excluded.pageIndex,
                    pageCount = excluded.pageCount,
                    usesPageIndex = excluded.usesPageIndex,
                    paginationSignature = excluded.paginationSignature,
                    updatedAt = excluded.updatedAt
                """,
                arguments: [
                    progress.bookID.uuidString,
                    progress.chapterID?.uuidString,
                    normalizedChapterOffset,
                    normalizedGlobalProgress,
                    normalizedPageIndex,
                    normalizedPageCount,
                    normalizedUsesPageIndex ? 1 : 0,
                    progress.paginationSignature,
                    DatabaseDateFormatter.string(from: Date())
                ]
            )
        }
    }

    func fetchReadingHistory(limit: Int) async throws -> [ReadingHistoryItem] {
        guard limit > 0 else {
            return []
        }

        return try await database.writer.read { db in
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
                WHERE reading_history.id = (
                    SELECT latest.id
                    FROM reading_history latest
                    WHERE latest.bookId = reading_history.bookId
                    ORDER BY latest.readAt DESC, latest.id DESC
                    LIMIT 1
                )
                ORDER BY reading_history.readAt DESC
                LIMIT ?
                """,
                arguments: [limit]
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

    func markBookOpened(id: UUID, at date: Date) async throws {
        try await database.writer.write { db in
            let progressRow = try Row.fetchOne(
                db,
                sql: """
                SELECT chapterId, chapterOffset
                FROM reading_progress
                WHERE bookId = ?
                """,
                arguments: [id.uuidString]
            )
            let chapterID: String? = progressRow?["chapterId"]
            let chapterOffset: Int64 = progressRow?["chapterOffset"] ?? 0
            let normalizedChapterOffset = max(chapterOffset, 0)
            let dateString = DatabaseDateFormatter.string(from: date)

            try db.execute(
                sql: """
                UPDATE books
                SET lastReadAt = ?
                WHERE id = ?
                """,
                arguments: [
                    dateString,
                    id.uuidString
                ]
            )

            guard db.changesCount > 0 else { throw Self.bookNotFoundError() }

            // 足迹只保留每本书最近一次打开；与登记同事务，插入失败会恢复旧记录。
            try db.execute(sql: "DELETE FROM reading_history WHERE bookId = ?", arguments: [id.uuidString])
            try db.execute(
                sql: """
                INSERT INTO reading_history (id, bookId, chapterId, offset, readAt)
                VALUES (?, ?, ?, ?, ?)
                """,
                arguments: [
                    UUID().uuidString,
                    id.uuidString,
                    chapterID,
                    normalizedChapterOffset,
                    dateString
                ]
            )
        }
    }
}
