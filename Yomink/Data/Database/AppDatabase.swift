import Foundation
import GRDB
import OSLog

final class AppDatabase: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.yomink.reader", category: "DatabaseRecovery")
    let writer: DatabaseWriter
    let activity = LibraryActivity()
    let maintenance: DatabaseMaintenance?
    private let fileStore: AppFileStore?

    convenience init(fileStore: AppFileStore) throws {
        let pool = try DatabasePool(path: fileStore.databaseURL.path, configuration: Self.configuration())
        try self.init(writer: pool, fileStore: fileStore)
    }

    private init(writer: DatabaseWriter, fileStore: AppFileStore?) throws {
        self.fileStore = fileStore
        self.writer = writer
        self.maintenance = fileStore.map { Self.makeMaintenance(writer: writer, databaseURL: $0.databaseURL) }
        try migrate()
    }

    private static func configuration() -> Configuration {
        var config = Configuration()
        config.busyMode = .timeout(5)
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        return config
    }

    static func inMemory() throws -> AppDatabase {
        try AppDatabase(writer: DatabaseQueue(configuration: configuration()), fileStore: nil)
    }

    private func migrate() throws {
        let migrator = Self.makeMigrator()
        try migrator.migrate(writer)
        try recoverBookFilesIfNeeded()
    }

    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1_create_core_tables") { db in
            try db.execute(sql: """
            CREATE TABLE book_groups (
                id TEXT PRIMARY KEY NOT NULL,
                name TEXT NOT NULL,
                sortOrder INTEGER NOT NULL,
                createdAt TEXT NOT NULL
            )
            """)

            try db.execute(sql: """
            CREATE TABLE books (
                id TEXT PRIMARY KEY NOT NULL,
                title TEXT NOT NULL,
                author TEXT,
                intro TEXT,
                fileName TEXT NOT NULL,
                fileSize INTEGER NOT NULL CHECK (fileSize >= 0),
                encoding TEXT,
                wordCount INTEGER NOT NULL DEFAULT 0 CHECK (wordCount >= 0),
                importedAt TEXT NOT NULL,
                lastReadAt TEXT,
                groupId TEXT REFERENCES book_groups(id) ON DELETE SET NULL,
                importSourceDisplayPath TEXT,
                sourceBookmark BLOB,
                sourcePath TEXT NOT NULL
            )
            """)

            try db.execute(sql: """
            CREATE INDEX books_importedAt_index
            ON books(importedAt)
            """)

            try db.execute(sql: """
            CREATE INDEX books_lastReadAt_index
            ON books(lastReadAt)
            """)

            try db.execute(sql: """
            CREATE TABLE reading_progress (
                bookId TEXT PRIMARY KEY NOT NULL
                    REFERENCES books(id) ON DELETE CASCADE,
                chapterId TEXT REFERENCES chapters(id) ON DELETE SET NULL,
                chapterOffset INTEGER NOT NULL DEFAULT 0 CHECK (chapterOffset >= 0),
                globalProgress REAL NOT NULL DEFAULT 0 CHECK (globalProgress >= 0 AND globalProgress <= 1),
                updatedAt TEXT NOT NULL
            )
            """)

            // Chapter offsets are UTF-8 byte offsets in the canonical content file:
            // startOffset is inclusive and endOffset is exclusive.
            try db.execute(sql: """
            CREATE TABLE chapters (
                id TEXT PRIMARY KEY NOT NULL,
                bookId TEXT NOT NULL REFERENCES books(id) ON DELETE CASCADE,
                title TEXT NOT NULL,
                startOffset INTEGER NOT NULL CHECK (startOffset >= 0),
                endOffset INTEGER NOT NULL CHECK (endOffset >= startOffset),
                sortOrder INTEGER NOT NULL CHECK (sortOrder >= 0)
            )
            """)

            try db.execute(sql: """
            CREATE INDEX chapters_book_sort_index
            ON chapters(bookId, sortOrder)
            """)

            try db.execute(sql: """
            CREATE INDEX reading_progress_book_chapter_index
            ON reading_progress(bookId, chapterId)
            """)

            try db.execute(sql: """
            CREATE TABLE bookmarks (
                id TEXT PRIMARY KEY NOT NULL,
                bookId TEXT NOT NULL REFERENCES books(id) ON DELETE CASCADE,
                chapterId TEXT REFERENCES chapters(id) ON DELETE SET NULL,
                offset INTEGER NOT NULL CHECK (offset >= 0),
                preview TEXT NOT NULL,
                createdAt TEXT NOT NULL
            )
            """)

            try db.execute(sql: """
            CREATE INDEX bookmarks_book_created_index
            ON bookmarks(bookId, createdAt)
            """)

            try db.execute(sql: """
            CREATE INDEX bookmarks_book_chapter_index
            ON bookmarks(bookId, chapterId)
            """)

            try db.execute(sql: """
            CREATE TABLE search_history (
                id TEXT PRIMARY KEY NOT NULL,
                keyword TEXT NOT NULL,
                createdAt TEXT NOT NULL
            )
            """)

            try db.execute(sql: """
            CREATE UNIQUE INDEX search_history_keyword_index
            ON search_history(keyword)
            """)

            try db.execute(sql: """
            CREATE TABLE filter_rules (
                id TEXT PRIMARY KEY NOT NULL,
                bookId TEXT NOT NULL REFERENCES books(id) ON DELETE CASCADE,
                source TEXT NOT NULL CHECK (length(trim(source)) > 0),
                replacement TEXT,
                createdAt TEXT NOT NULL
            )
            """)

            try db.execute(sql: """
            CREATE INDEX filter_rules_book_index
            ON filter_rules(bookId)
            """)

            try db.execute(sql: """
            CREATE TABLE reading_history (
                id TEXT PRIMARY KEY NOT NULL,
                bookId TEXT NOT NULL REFERENCES books(id) ON DELETE CASCADE,
                chapterId TEXT REFERENCES chapters(id) ON DELETE SET NULL,
                offset INTEGER NOT NULL CHECK (offset >= 0),
                readAt TEXT NOT NULL
            )
            """)

            try db.execute(sql: """
            CREATE INDEX reading_history_book_readAt_index
            ON reading_history(bookId, readAt)
            """)

            try db.execute(sql: """
            CREATE INDEX reading_history_book_chapter_index
            ON reading_history(bookId, chapterId)
            """)

            try db.execute(sql: """
            CREATE TABLE app_settings (
                key TEXT PRIMARY KEY NOT NULL,
                value TEXT NOT NULL
            )
            """)
        }

        migrator.registerMigration("v2_add_chapter_source") { db in
            // Older iOS SQLite builds reject ADD COLUMN with a CHECK constraint.
            // v4 installs triggers that enforce the same valid values after migration.
            try db.execute(sql: """
            ALTER TABLE chapters
            ADD COLUMN source TEXT NOT NULL DEFAULT 'pseudo'
            """)
        }

        migrator.registerMigration("v3_add_book_content_hash") { db in
            try db.execute(sql: """
            ALTER TABLE books
            ADD COLUMN contentHash TEXT
            """)

            try db.execute(sql: """
            CREATE INDEX books_contentHash_index
            ON books(contentHash)
            """)
        }

        migrator.registerMigration("v4_add_data_bounds_guards") { db in
            try db.execute(sql: """
            UPDATE books
            SET fileSize = 0
            WHERE fileSize < 0
            """)

            try db.execute(sql: """
            UPDATE books
            SET wordCount = 0
            WHERE wordCount < 0
            """)

            try db.execute(sql: """
            UPDATE reading_progress
            SET chapterOffset = 0
            WHERE chapterOffset < 0
            """)

            try db.execute(sql: """
            UPDATE reading_progress
            SET globalProgress = 0
            WHERE globalProgress < 0
            """)

            try db.execute(sql: """
            UPDATE reading_progress
            SET globalProgress = 1
            WHERE globalProgress > 1
            """)

            try db.execute(sql: """
            UPDATE chapters
            SET startOffset = 0
            WHERE startOffset < 0
            """)

            try db.execute(sql: """
            UPDATE chapters
            SET endOffset = startOffset
            WHERE endOffset < startOffset
            """)

            try db.execute(sql: """
            UPDATE chapters
            SET sortOrder = 0
            WHERE sortOrder < 0
            """)

            try db.execute(sql: """
            UPDATE chapters
            SET source = 'pseudo'
            WHERE source NOT IN ('regex', 'pseudo')
            """)

            try db.execute(sql: """
            UPDATE bookmarks
            SET offset = 0
            WHERE offset < 0
            """)

            try db.execute(sql: """
            DELETE FROM filter_rules
            WHERE bookId IS NULL
                OR length(trim(source)) = 0
            """)

            try db.execute(sql: """
            UPDATE filter_rules
            SET source = trim(source)
            """)

            try db.execute(sql: """
            UPDATE reading_history
            SET offset = 0
            WHERE offset < 0
            """)

            try db.execute(sql: """
            CREATE TRIGGER books_bounds_insert
            BEFORE INSERT ON books
            WHEN NEW.fileSize < 0
                OR NEW.wordCount < 0
            BEGIN
                SELECT RAISE(ABORT, 'invalid book bounds');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER books_bounds_update
            BEFORE UPDATE OF fileSize, wordCount ON books
            WHEN NEW.fileSize < 0
                OR NEW.wordCount < 0
            BEGIN
                SELECT RAISE(ABORT, 'invalid book bounds');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER reading_progress_bounds_insert
            BEFORE INSERT ON reading_progress
            WHEN NEW.chapterOffset < 0
                OR NEW.globalProgress < 0
                OR NEW.globalProgress > 1
            BEGIN
                SELECT RAISE(ABORT, 'invalid reading progress bounds');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER reading_progress_bounds_update
            BEFORE UPDATE OF chapterOffset, globalProgress ON reading_progress
            WHEN NEW.chapterOffset < 0
                OR NEW.globalProgress < 0
                OR NEW.globalProgress > 1
            BEGIN
                SELECT RAISE(ABORT, 'invalid reading progress bounds');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER chapters_bounds_insert
            BEFORE INSERT ON chapters
            WHEN NEW.startOffset < 0
                OR NEW.endOffset < NEW.startOffset
                OR NEW.sortOrder < 0
                OR NEW.source NOT IN ('regex', 'pseudo')
            BEGIN
                SELECT RAISE(ABORT, 'invalid chapter bounds');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER chapters_bounds_update
            BEFORE UPDATE OF startOffset, endOffset, sortOrder, source ON chapters
            WHEN NEW.startOffset < 0
                OR NEW.endOffset < NEW.startOffset
                OR NEW.sortOrder < 0
                OR NEW.source NOT IN ('regex', 'pseudo')
            BEGIN
                SELECT RAISE(ABORT, 'invalid chapter bounds');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER bookmarks_bounds_insert
            BEFORE INSERT ON bookmarks
            WHEN NEW.offset < 0
            BEGIN
                SELECT RAISE(ABORT, 'invalid bookmark offset');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER bookmarks_bounds_update
            BEFORE UPDATE OF offset ON bookmarks
            WHEN NEW.offset < 0
            BEGIN
                SELECT RAISE(ABORT, 'invalid bookmark offset');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER filter_rules_bounds_insert
            BEFORE INSERT ON filter_rules
            WHEN NEW.bookId IS NULL
                OR length(trim(NEW.source)) = 0
            BEGIN
                SELECT RAISE(ABORT, 'invalid filter rule');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER filter_rules_bounds_update
            BEFORE UPDATE OF bookId, source ON filter_rules
            WHEN NEW.bookId IS NULL
                OR length(trim(NEW.source)) = 0
            BEGIN
                SELECT RAISE(ABORT, 'invalid filter rule');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER reading_history_bounds_insert
            BEFORE INSERT ON reading_history
            WHEN NEW.offset < 0
            BEGIN
                SELECT RAISE(ABORT, 'invalid reading history offset');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER reading_history_bounds_update
            BEFORE UPDATE OF offset ON reading_history
            WHEN NEW.offset < 0
            BEGIN
                SELECT RAISE(ABORT, 'invalid reading history offset');
            END
            """)
        }

        migrator.registerMigration("v5_unique_book_content_hash") { db in
            try db.execute(sql: """
            DROP INDEX IF EXISTS books_contentHash_index
            """)

            try db.execute(sql: """
            UPDATE books
            SET contentHash = NULL
            WHERE contentHash IS NOT NULL
                AND rowid NOT IN (
                    SELECT MIN(rowid)
                    FROM books
                    WHERE contentHash IS NOT NULL
                    GROUP BY contentHash
                )
            """)

            try db.execute(sql: """
            CREATE UNIQUE INDEX books_contentHash_unique_index
            ON books(contentHash)
            """)
        }

        migrator.registerMigration("v6_create_tags") { db in
            try db.execute(sql: """
            CREATE TABLE tags (
                id TEXT PRIMARY KEY NOT NULL,
                name TEXT NOT NULL CHECK (length(trim(name)) > 0),
                createdAt TEXT NOT NULL
            )
            """)

            try db.execute(sql: """
            CREATE UNIQUE INDEX tags_name_unique_index
            ON tags(name COLLATE NOCASE)
            """)

            try db.execute(sql: """
            CREATE TABLE book_tags (
                bookId TEXT NOT NULL REFERENCES books(id) ON DELETE CASCADE,
                tagId TEXT NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
                createdAt TEXT NOT NULL,
                PRIMARY KEY (bookId, tagId)
            )
            """)

            try db.execute(sql: """
            CREATE INDEX book_tags_book_index
            ON book_tags(bookId)
            """)

            try db.execute(sql: """
            CREATE INDEX book_tags_tag_book_index
            ON book_tags(tagId, bookId)
            """)
        }

        migrator.registerMigration("v7_add_reading_progress_page_snapshot") { db in
            try db.execute(sql: """
            ALTER TABLE reading_progress
            ADD COLUMN pageIndex INTEGER
            """)

            try db.execute(sql: """
            ALTER TABLE reading_progress
            ADD COLUMN pageCount INTEGER
            """)

            try db.execute(sql: """
            ALTER TABLE reading_progress
            ADD COLUMN usesPageIndex INTEGER NOT NULL DEFAULT 0
            """)

            try db.execute(sql: """
            ALTER TABLE reading_progress
            ADD COLUMN paginationSignature TEXT
            """)

            try db.execute(sql: """
            UPDATE reading_progress
            SET pageIndex = NULL
            WHERE pageIndex IS NOT NULL
                AND pageIndex < 0
            """)

            try db.execute(sql: """
            UPDATE reading_progress
            SET pageCount = NULL
            WHERE pageCount IS NOT NULL
                AND pageCount <= 0
            """)

            try db.execute(sql: """
            UPDATE reading_progress
            SET usesPageIndex = 0
            WHERE usesPageIndex NOT IN (0, 1)
                OR pageIndex IS NULL
                OR pageCount IS NULL
            """)

            try db.execute(sql: """
            CREATE TRIGGER reading_progress_page_snapshot_insert
            BEFORE INSERT ON reading_progress
            WHEN (NEW.pageIndex IS NOT NULL AND NEW.pageIndex < 0)
                OR (NEW.pageCount IS NOT NULL AND NEW.pageCount <= 0)
                OR NEW.usesPageIndex NOT IN (0, 1)
                OR (NEW.usesPageIndex = 1 AND (NEW.pageIndex IS NULL OR NEW.pageCount IS NULL))
            BEGIN
                SELECT RAISE(ABORT, 'invalid reading progress page snapshot');
            END
            """)

            try db.execute(sql: """
            CREATE TRIGGER reading_progress_page_snapshot_update
            BEFORE UPDATE OF pageIndex, pageCount, usesPageIndex ON reading_progress
            WHEN (NEW.pageIndex IS NOT NULL AND NEW.pageIndex < 0)
                OR (NEW.pageCount IS NOT NULL AND NEW.pageCount <= 0)
                OR NEW.usesPageIndex NOT IN (0, 1)
                OR (NEW.usesPageIndex = 1 AND (NEW.pageIndex IS NULL OR NEW.pageCount IS NULL))
            BEGIN
                SELECT RAISE(ABORT, 'invalid reading progress page snapshot');
            END
            """)
        }

        migrator.registerMigration("v8_add_book_favorites") { db in
            try db.execute(sql: """
            ALTER TABLE books
            ADD COLUMN favoriteAt TEXT
            """)

            try db.execute(sql: """
            CREATE INDEX books_favoriteAt_index
            ON books(favoriteAt)
            """)
        }

        migrator.registerMigration("v9_add_book_pins") { db in
            try db.execute(sql: "ALTER TABLE books ADD COLUMN pinnedAt TEXT")
            try db.execute(sql: "CREATE INDEX books_pinnedAt_index ON books(pinnedAt)")
        }

        migrator.registerMigration("v10_library_indexes_and_history_cleanup") { db in
            try db.execute(sql: "CREATE INDEX books_groupId_index ON books(groupId)")
            // 与足迹读取保持相同的时间、ID 顺序，每本书只保留最新一条旧记录。
            try db.execute(sql: """
                DELETE FROM reading_history
                WHERE id IN (
                    SELECT id FROM (
                        SELECT id, ROW_NUMBER() OVER (
                            PARTITION BY bookId ORDER BY readAt DESC, id DESC
                        ) AS position
                        FROM reading_history
                    ) WHERE position > 1
                )
                """)
        }

        migrator.registerMigration("v11_chapter_references_and_latest_history") { db in
            // v10 只在升级当时去重，此后仍允许写入多条。建唯一索引前按既有显示顺序保留最新足迹。
            try db.execute(sql: """
                DELETE FROM reading_history AS older
                WHERE EXISTS (
                    SELECT 1 FROM reading_history AS newer
                    WHERE newer.bookId = older.bookId
                      AND (newer.readAt, newer.id) > (older.readAt, older.id)
                )
                """)
            // 按章节删除时 SQLite 需要以 chapterId 开头的外键索引。
            try db.execute(sql: """
                DROP INDEX reading_progress_book_chapter_index;
                DROP INDEX bookmarks_book_chapter_index;
                DROP INDEX reading_history_book_chapter_index;
                DROP INDEX reading_history_book_readAt_index;
                CREATE INDEX reading_progress_chapter_index ON reading_progress(chapterId);
                CREATE INDEX bookmarks_chapter_index ON bookmarks(chapterId);
                CREATE INDEX reading_history_chapter_index ON reading_history(chapterId);
                CREATE UNIQUE INDEX reading_history_book_unique ON reading_history(bookId);
                CREATE INDEX reading_history_recent ON reading_history(readAt DESC, id DESC);
                """)
            // v1 建表已有同等的 NOT NULL 和 CHECK，保留含额外约束的触发器。
            try db.execute(sql: """
                DROP TRIGGER books_bounds_insert;
                DROP TRIGGER books_bounds_update;
                DROP TRIGGER reading_progress_bounds_insert;
                DROP TRIGGER reading_progress_bounds_update;
                DROP TRIGGER bookmarks_bounds_insert;
                DROP TRIGGER bookmarks_bounds_update;
                DROP TRIGGER reading_history_bounds_insert;
                DROP TRIGGER reading_history_bounds_update;
                """)
        }

        migrator.registerMigration("v12_reader_replacement_offsets") { db in
            // SQLite 3.37 关闭双引号字符串时，ADD COLUMN 携带 CHECK 会失败。用触发器约束替换文本内的偏移。
            for table in ["reading_progress", "bookmarks"] {
                try db.execute(sql: """
                    ALTER TABLE \(table) ADD COLUMN replacementOffset INTEGER NOT NULL DEFAULT 0;
                    CREATE TRIGGER \(table)_replacement_insert BEFORE INSERT ON \(table)
                    WHEN NEW.replacementOffset < 0 BEGIN
                        SELECT RAISE(ABORT, 'invalid replacement offset');
                    END;
                    CREATE TRIGGER \(table)_replacement_update BEFORE UPDATE OF replacementOffset ON \(table)
                    WHEN NEW.replacementOffset < 0 BEGIN
                        SELECT RAISE(ABORT, 'invalid replacement offset');
                    END;
                    """)
            }
        }

        migrator.registerMigration("v13_unicode_library_names") { db in
            // GRDB 的大小写比较也识别组合字符。旧库的同名项按写入顺序加序号，保留 ID 和所有关联。
            try db.execute(sql: "DROP INDEX tags_name_unique_index")
            for table in ["tags", "book_groups"] {
                let duplicates = try Row.fetchAll(db, sql: """
                    SELECT id, name FROM \(table)
                    WHERE rowid NOT IN (SELECT MIN(rowid) FROM \(table) GROUP BY name COLLATE swiftCaseInsensitiveCompare)
                    ORDER BY rowid
                    """)
                for row in duplicates {
                    let id: String = row["id"]
                    let name: String = row["name"]
                    var number = 2
                    while try Row.fetchOne(db, sql: "SELECT 1 FROM \(table) WHERE name = ? COLLATE swiftCaseInsensitiveCompare",
                                           arguments: ["\(name) (\(number))"]) != nil {
                        number += 1
                    }
                    try db.execute(sql: "UPDATE \(table) SET name = ? WHERE id = ?", arguments: ["\(name) (\(number))", id])
                }
                try db.execute(sql: "CREATE UNIQUE INDEX \(table)_name_unique_index ON \(table)(name COLLATE swiftCaseInsensitiveCompare)")
            }
        }

        // 新表从空白开始记录，不从进度和足迹推算时长。删书只保留匿名的每日时长。
        migrator.registerMigration("v14_create_reading_time") { db in
            try db.execute(sql: """
            CREATE TABLE reading_time (
                day INTEGER NOT NULL,
                bookId TEXT REFERENCES books(id) ON DELETE SET NULL,
                seconds REAL NOT NULL CHECK (seconds > 0),
                UNIQUE(day, bookId)
            );
            CREATE INDEX reading_time_book ON reading_time(bookId);
            """)
        }

        return migrator
    }

    private func recoverBookFilesIfNeeded() throws {
        guard let fileStore else { return }
        let staged: [UUID: [URL]]
        do { staged = try fileStore.stagedBookDeletions() }
        catch {
            Self.logger.error("暂存目录读取失败，保留现场：\(error.localizedDescription, privacy: .public)")
            staged = [:]
        }
        let pending: [UUID: String]
        do { pending = try fileStore.pendingImports() }
        catch {
            Self.logger.error("待提交目录读取失败，保留现场：\(error.localizedDescription, privacy: .public)")
            pending = [:]
        }
        guard !pending.isEmpty || !staged.isEmpty else { return }
        defer { if !staged.isEmpty { fileStore.finishDeletionBatch() } }
        var paths = pending
        for id in staged.keys {
            paths[id] = try fileStore.relativePath(for: fileStore.contentURL(for: id))
        }
        // 全库只核对一次路径占用。仅为有标记的书和路径保留核对结果。
        let expected = try paths.mapValues { (path: $0, key: try AppFileStore.recoveryPathKey(for: $0)) }
        let trackedPaths = Set(expected.values.map { $0.key })
        let owners = try writer.read { db in
            var records: [UUID: [(path: String, size: Int64, hash: String?)]] = [:]
            var pathCounts: [String: Int] = [:]
            let rows = try Row.fetchCursor(db, sql: "SELECT id, sourcePath, fileSize, contentHash FROM books")
            while let row = try rows.next() {
                let path: String = row["sourcePath"]
                if let id = UUID(uuidString: row["id"]), expected[id] != nil {
                    records[id, default: []].append((path, row["fileSize"], row["contentHash"]))
                }
                if let key = try? AppFileStore.recoveryPathKey(for: path), trackedPaths.contains(key) {
                    pathCounts[key, default: 0] += 1
                }
            }
            return (records: records, counts: pathCounts)
        }
        for (id, target) in expected {
            let records = owners.records[id] ?? []
            let count = owners.counts[target.key, default: 0]
            do {
                if records.isEmpty, count == 0 {
                    for url in staged[id] ?? [] { try fileStore.removeStagedBookFiles(url) }
                    if pending[id] != nil { fileStore.finishPendingImport(id: id, committed: false) }
                } else if records.count == 1, let record = records.first, record.path == target.path, count == 1 {
                    if let copies = staged[id] {
                        guard copies.count == 1 else { throw AppFileStore.StoreError.cannotRestoreContent }
                        try fileStore.recoverStagedBook(copies[0], id: id, fileSize: record.size, contentHash: record.hash)
                    }
                    if pending[id] != nil { fileStore.finishPendingImport(id: id, committed: true) }
                } else {
                    Self.logger.error("书籍与正文归属冲突，保留现场：\(id.uuidString, privacy: .public)")
                }
            } catch {
                Self.logger.error("无法确认或恢复正文，保留现场：\(id.uuidString, privacy: .public)，\(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
