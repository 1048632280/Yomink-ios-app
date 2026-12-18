import Foundation
import GRDB
import OSLog

extension AppDatabase {
    private static let maintenanceLogger = Logger(subsystem: "com.yomink.reader", category: "DatabaseMaintenance")

    static func makeMaintenance(writer: DatabaseWriter, databaseURL: URL) -> DatabaseMaintenance {
        DatabaseMaintenance {
            await reclaimDatabaseSpace(writer: writer) {
                let attributes = try? FileManager.default.attributesOfFileSystem(forPath: databaseURL.path)
                return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
            }
        }
    }

    static func shouldVacuum(pageSize: Int64, pageCount: Int64, freePages: Int64) -> Bool {
        let freeBytes = freePages * pageSize
        return freeBytes >= 4 * 1_024 * 1_024
            || (freeBytes >= 1_024 * 1_024 && freePages * 4 >= pageCount)
    }

    static func reclaimDatabaseSpace(
        writer: DatabaseWriter,
        availableBytes: @Sendable () -> Int64?
    ) async -> DatabaseMaintenance.Outcome {
        do {
            // 排空池内读者，整个过程共用写连接。VACUUM 不能放在事务内。
            return try await writer.barrierWriteWithoutTransaction { db in
                try db.checkpoint(.truncate)
                guard let pageSize = try Int64.fetchOne(db, sql: "PRAGMA page_size"),
                      let pageCount = try Int64.fetchOne(db, sql: "PRAGMA page_count"),
                      let freePages = try Int64.fetchOne(db, sql: "PRAGMA freelist_count") else {
                    maintenanceLogger.warning("未能读取数据库页统计，已跳过整理")
                    return .failed
                }
                guard shouldVacuum(pageSize: pageSize, pageCount: pageCount, freePages: freePages) else {
                    return .checkpointed
                }
                // 按整理前的整个主库预留两倍空间，另留 32 MiB 给其他写入。
                let requiredBytes = 2 * pageSize * pageCount + 32 * 1_024 * 1_024
                guard let available = availableBytes(), available >= requiredBytes else {
                    return .insufficientSpace
                }

                try db.execute(sql: "VACUUM")
                do {
                    // WAL 模式下重建的页面仍在日志里，必须再次写回并截断。
                    try db.checkpoint(.truncate)
                    return .vacuumed
                } catch {
                    maintenanceLogger.warning("数据库已整理，日志截断失败：\(error.localizedDescription, privacy: .private)")
                    return .vacuumedWithPendingCheckpoint
                }
            }
        } catch {
            maintenanceLogger.warning("数据库空间回收未完成：\(error.localizedDescription, privacy: .private)")
            return .failed
        }
    }
}
