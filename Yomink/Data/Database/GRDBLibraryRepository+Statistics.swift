import Foundation
import GRDB

extension GRDBLibraryRepository {
    func addReadingTime(_ entries: [ReadingTimeEntry]) async throws {
        guard !entries.isEmpty else { return }
        try await database.writer.write { db in
            for entry in entries {
                // 最后一笔写入可能晚于删书，此时只保留匿名时长。
                try db.execute(sql: """
                    INSERT INTO reading_time (day, bookId, seconds)
                    VALUES (?, (SELECT id FROM books WHERE id = ?), ?)
                    ON CONFLICT(day, bookId) DO UPDATE SET seconds = seconds + excluded.seconds
                    """, arguments: [entry.day, entry.bookID.uuidString, entry.seconds])
            }
        }
    }

    func fetchReadingStatistics() async throws -> ReadingStatistics {
        try await database.writer.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT day, SUM(seconds) AS duration FROM reading_time GROUP BY day
                """)
            var daily: [Int: TimeInterval] = [:]
            for row in rows {
                let day: Int = row["day"]
                let seconds: Double = row["duration"]
                daily[day] = seconds
            }
            let ranking = try Row.fetchAll(db, sql: """
                SELECT b.id, b.title, SUM(t.seconds) AS duration
                FROM reading_time t JOIN books b ON b.id = t.bookId
                GROUP BY t.bookId
                ORDER BY duration DESC, b.title, b.id
                """).compactMap { row -> ReadingStatistics.RankedBook? in
                    guard let id = UUID(uuidString: row["id"]) else { return nil }
                    return .init(id: id, title: row["title"], seconds: row["duration"])
                }
            return ReadingStatistics(daily: daily, ranking: ranking)
        }
    }

    func clearReadingStatistics() async throws {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM reading_time")
        }
    }
}
