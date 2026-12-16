import Foundation

enum ImportBatchPipeline {
    private struct PreparedFile: Sendable {
        let index: Int
        var failure: String? = nil
    }

    static func run(
        pendingIndexes: [Int],
        isAvailable: (Int) async throws -> Bool,
        download: @escaping @Sendable (Int) async throws -> Void,
        importFile: (Int, String?) async throws -> Void,
        waitingForDownload: (Int) async -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: PreparedFile.self) { group in
            defer { group.cancelAll() }
            var cursor = 0
            var active = Set<Int>()
            let prepare: @Sendable (Int) async throws -> PreparedFile = { index in
                do {
                    try Task.checkCancellation()
                    try await download(index)
                    try Task.checkCancellation()
                    return PreparedFile(index: index)
                } catch {
                    try Task.checkCancellation()
                    return PreparedFile(index: index, failure: error.localizedDescription)
                }
            }
            var cloud: [Int] = []
            // 边检查边导入/预取，不再等整个目录的云端元数据预检完成。
            for index in pendingIndexes {
                try Task.checkCancellation()
                let available: Bool
                do { available = try await isAvailable(index) }
                catch {
                    try Task.checkCancellation()
                    try await importFile(index, error.localizedDescription)
                    continue
                }
                if available {
                    try await importFile(index, nil)
                } else if active.count < 3 {
                    active.insert(index)
                    group.addTask(priority: .utility) { try await prepare(index) }
                    if active.count == 1 { await waitingForDownload(index) }
                } else {
                    cloud.append(index)
                }
            }
            while !active.isEmpty {
                try Task.checkCancellation()
                if let index = active.min() { await waitingForDownload(index) }
                guard let file = try await group.next() else { break }
                active.remove(file.index)
                if cursor < cloud.count {
                    let index = cloud[cursor]
                    active.insert(index)
                    group.addTask(priority: .utility) { try await prepare(index) }
                    cursor += 1
                }
                try Task.checkCancellation()
                try await importFile(file.index, file.failure)
            }
        }
    }
}

enum ImportExecutionContext {
    @TaskLocal static var priority: TaskPriority = .userInitiated
}
