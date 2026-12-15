import Foundation

@MainActor
final class ReaderChapterPreloader {
    private var tasks: [Int: (id: UUID, task: Task<ReaderDivisionResult, Error>)] = [:]

    deinit {
        tasks.values.forEach { $0.task.cancel() }
    }

    func isLoading(_ chapterIndex: Int) -> Bool {
        tasks[chapterIndex] != nil
    }

    func load(
        _ chapterIndex: Int,
        operation: @escaping @MainActor () async throws -> ReaderDivisionResult,
        onLoaded: @escaping @MainActor (ReaderDivisionResult) -> Void,
        onError: @escaping @MainActor (Error) -> Void
    ) {
        guard !isLoading(chapterIndex) else { return }
        let id = UUID()
        let task = Task<ReaderDivisionResult, Error> { [weak self] in
            do {
                let result = try await operation()
                try Task.checkCancellation()
                guard let self, self.tasks[chapterIndex]?.id == id else { throw CancellationError() }
                self.tasks[chapterIndex] = nil
                onLoaded(result)
                return result
            } catch {
                // 旧任务不能清除或回写同章的新任务。
                guard let self, self.tasks[chapterIndex]?.id == id else { throw CancellationError() }
                self.tasks[chapterIndex] = nil
                if !Task.isCancelled, !(error is CancellationError) { onError(error) }
                throw error
            }
        }
        tasks[chapterIndex] = (id, task)
    }

    // 前台翻章等待同一份分页结果；单个等待者取消不能取消共享的预加载。
    func resultIfLoading(_ chapterIndex: Int) async throws -> ReaderDivisionResult? {
        guard let task = tasks[chapterIndex]?.task else { return nil }
        let result = try await task.value
        try Task.checkCancellation()
        return result
    }

    func cancel(_ chapterIndex: Int) {
        tasks.removeValue(forKey: chapterIndex)?.task.cancel()
    }

    func cancelAll() {
        tasks.values.forEach { $0.task.cancel() }
        tasks.removeAll()
    }

    func retainChapters(_ chapterIndexes: Set<Int>) {
        for index in Array(tasks.keys) where !chapterIndexes.contains(index) {
            cancel(index)
        }
    }
}
