import Foundation

enum BookDeletionService {
    static func deleteBooks(
        ids: Set<UUID>,
        scope: LibraryScope,
        fileStore: AppFileStore,
        repository: any ShelfRepository
    ) async throws {
        guard !ids.isEmpty else { return }
        try await fileStore.bookOperations.withAccess(to: ids) {
            try await deleteStagedBooks(ids: ids, scope: scope, fileStore: fileStore, repository: repository)
        }
        // 空间回收独立于删书事务，不能阻塞后续正文操作。
        await repository.databaseMaintenance?.request()
    }

    private static func deleteStagedBooks(
        ids: Set<UUID>,
        scope: LibraryScope,
        fileStore: AppFileStore,
        repository: any ShelfRepository
    ) async throws {
        defer { fileStore.finishDeletionBatch() }
        var stagedFiles: [(id: UUID, url: URL)] = []
        do {
            try Task.checkCancellation()
            for id in ids.sorted(by: { $0.uuidString < $1.uuidString }) {
                try Task.checkCancellation()
                if let url = try fileStore.stageBookFilesForDeletion(id: id) {
                    stagedFiles.append((id, url))
                }
            }
            try Task.checkCancellation()
            try await repository.deleteBooks(ids: ids, scope: scope)
        } catch {
            // 数据库未提交时恢复正文，暂存目录同时保留启动恢复的依据。
            for entry in stagedFiles.reversed() {
                try? fileStore.restoreStagedBookFiles(entry.url, id: entry.id)
            }
            throw error
        }
        // 数据库提交后只清理暂存文件，不能再因取消而恢复已删除的书籍。
        for entry in stagedFiles {
            try? fileStore.removeStagedBookFiles(entry.url)
        }
    }
}
