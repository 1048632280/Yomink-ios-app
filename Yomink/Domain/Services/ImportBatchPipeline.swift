import Foundation

enum ImportBatchPipeline {
    private static let downloadLimit = 3
    private static let lookaheadLimit = 8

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
            var active = Set<Int>()
            var local: [PreparedFile] = []
            var downloaded: [PreparedFile] = []
            var reportedDownload: Int?
            var inspecting = false
            var importing = false
            var remaining = pendingIndexes.count

            while remaining > 0 {
                try Task.checkCancellation()
                // 已下载积压达到并发数就暂停补位，未完成的下载仍可交付。
                while active.count < downloadLimit, downloaded.count < downloadLimit, !cloud.isEmpty {
                    let index = cloud.removeFirst()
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
                // 两个就绪队列分别保持顺序，本地文件优先，正文解码和入库始终串行。
                if !importing, !local.isEmpty || !downloaded.isEmpty {
                    let file = local.isEmpty ? downloaded.removeFirst() : local.removeFirst()
                    importing = true
                    group.addTask {
                        try Task.checkCancellation()
                        try await importFile(file.index, file.failure)
                        return .imported(cancelled: Task.isCancelled)
                    }
                }
                // 待下载、下载中和已就绪文件共用前探窗口，正在导入的文件不占名额。
                let prepared = cloud.count + active.count + local.count + downloaded.count
                if !inspecting, prepared < lookaheadLimit, let index = pending.popFirst() {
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
                    if available || failure != nil {
                        local.append(PreparedFile(index: index, failure: failure))
                    } else {
                        cloud.append(index)
                    }
                case let .downloaded(file):
                    active.remove(file.index)
                    downloaded.append(file)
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
