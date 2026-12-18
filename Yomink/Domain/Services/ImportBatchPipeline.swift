import Foundation

enum ImportBatchPipeline {
    private struct PreparedFile: Sendable {
        let index: Int
        var failure: String? = nil
    }

    private enum Event: Sendable {
        case inspected(Int, available: Bool, failure: String?)
        case downloaded(PreparedFile)
        case imported(cancelled: Bool)
    }

    // 全程只运行一个正文导入。文件准备与导入分别报告完成，慢导入期间也能归还下载名额。
    static func run(
        pendingIndexes: [Int],
        isAvailable: @escaping @Sendable (Int) async throws -> Bool,
        download: @escaping @Sendable (Int) async throws -> Void,
        importFile: @escaping @Sendable (Int, String?) async throws -> Void,
        waitingForDownload: (Int) async -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: Event.self) { group in
            defer { group.cancelAll() }
            var pending = pendingIndexes[...]
            var cloud: [Int] = []
            var cursor = 0
            var active = Set<Int>()
            var ready: [PreparedFile] = []
            var reportedDownload: Int?
            var inspecting = false
            var importing = false
            var remaining = pendingIndexes.count

            while remaining > 0 {
                try Task.checkCancellation()
                // 已准备结果只保存索引和错误，积压三本后停止补位，最多再接收两本在途结果。
                while active.count < 3, ready.count < 3, cursor < cloud.count {
                    let index = cloud[cursor]
                    cursor += 1
                    active.insert(index)
                    group.addTask(priority: .utility) {
                        try Task.checkCancellation()
                        do {
                            try await download(index)
                            return .downloaded(PreparedFile(index: index))
                        } catch {
                            try Task.checkCancellation()
                            return .downloaded(PreparedFile(index: index, failure: error.localizedDescription))
                        }
                    }
                }
                if !importing, !ready.isEmpty {
                    let file = ready.removeFirst()
                    importing = true
                    group.addTask {
                        try Task.checkCancellation()
                        try await importFile(file.index, file.failure)
                        return .imported(cancelled: Task.isCancelled)
                    }
                }
                if !inspecting, !importing, let index = pending.popFirst() {
                    inspecting = true
                    group.addTask {
                        try Task.checkCancellation()
                        do { return .inspected(index, available: try await isAvailable(index), failure: nil) }
                        catch {
                            try Task.checkCancellation()
                            return .inspected(index, available: false, failure: error.localizedDescription)
                        }
                    }
                }
                let waiting = importing ? nil : active.min()
                if waiting != reportedDownload {
                    reportedDownload = waiting
                    if let waiting { await waitingForDownload(waiting) }
                }
                guard let event = try await group.next() else { break }
                switch event {
                case let .inspected(index, available, failure):
                    inspecting = false
                    if available || failure != nil { ready.insert(PreparedFile(index: index, failure: failure), at: 0) }
                    else { cloud.append(index) }
                case let .downloaded(file):
                    active.remove(file.index)
                    ready.append(file)
                case let .imported(cancelled):
                    importing = false
                    remaining -= 1
                    if cancelled && remaining > 0 { throw CancellationError() }
                }
            }
        }
    }
}

enum ImportExecutionContext {
    @TaskLocal static var priority: TaskPriority = .userInitiated
}
