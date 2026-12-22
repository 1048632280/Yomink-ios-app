import Foundation

@MainActor
final class ReaderPaginationSession {
    private(set) var generation = 0
    private(set) var cache: [Int: ReaderDivisionResult] = [:]
    private(set) var retainedLayout: (layout: ReaderLayout, size: CGSize)?
    // 版式变化需要重启跳转时，目标和成功后要做的导航操作必须一起保留。
    var opening: (record: ReaderRecord, onSuccess: (() -> Void)?)?
    var openingRecord: ReaderRecord? { opening?.record }
    var openTask: Task<Void, Never>?
    var waitingChapter: Int?
    var failures: [Int: Error] = [:]
    private var pruneScheduled = false
    private var tasks: [Int: (id: UUID, task: Task<ReaderDivisionResult, Error>)] = [:]

    private let cacheBudget: Int
    private var reducedViewport: Set<Int>?
    var hasPendingLoads: Bool { !tasks.isEmpty }

    init(cacheBudget: Int = 32 * 1024 * 1024) {
        self.cacheBudget = cacheBudget
    }

    deinit {
        openTask?.cancel()
        tasks.values.forEach { $0.task.cancel() }
    }

    // 代次隔离前台跳转。同版式下跳章保留目标章任务，翻页继续共享邻章预读。
    @discardableResult
    func beginOpen(record: ReaderRecord? = nil, onSuccess: (() -> Void)? = nil) -> Int {
        generation += 1
        openTask?.cancel()
        openTask = nil
        opening = record.map { ($0, onSuccess) }
        pruneScheduled = false
        waitingChapter = nil
        if let record {
            failures.removeAll()
            for index in Array(tasks.keys) where index != record.chapterIndex { cancel(index) }
        }
        return generation
    }

    // 同一会话只持有一本书、一套正文规则和一种有效版式。任一变化都使旧结果和在途任务失效。
    func invalidateLayout() {
        beginOpen()
        failures.removeAll()
        installLayout([:])
    }

    // 试排期间保留当前缓存及其排版参数。连续调节时始终以最后成功显示的版式为准。
    func prepareReflow(layout: ReaderLayout, size: CGSize) {
        cancelAll()
        if retainedLayout == nil, !cache.isEmpty {
            retainedLayout = (layout, size)
        }
    }

    func installLayout(_ results: [Int: ReaderDivisionResult]) {
        cancelAll()
        retainedLayout = nil
        reducedViewport = nil
        cache = results
    }

    // 预算触发淘汰后，用同一视口锁住缩小的半径，防止下一帧重新装载刚淘汰的大章。
    func preloadRadius(current: Int, visible: Set<Int>) -> Int {
        let viewport = visible.union([current])
        if reducedViewport == viewport { return 1 }
        if cache.values.reduce(0, { $0 + $1.estimatedBytes }) > cacheBudget {
            reducedViewport = viewport
            return 1
        }
        reducedViewport = nil
        return 2
    }

    func schedulePrune(_ prune: @escaping @MainActor () -> Void) {
        guard !pruneScheduled else { return }
        pruneScheduled = true
        let requestedGeneration = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == requestedGeneration else { return }
            self.pruneScheduled = false
            prune()
        }
    }

    func prune(around current: Int, chapterCount: Int, visible: Set<Int>) -> Set<Int> {
        var retained = ReaderPageCalculator.cachedChapterIndexes(
            around: current, chapterCount: chapterCount, visibleIndexes: visible
        )
        if preloadRadius(current: current, visible: visible) == 1 {
            // 只收缩远端缓存，保护同屏章节及直接邻居，避免反复读取大章。
            let protected = visible.union([current])
            retained = retained.filter { index in protected.contains { abs($0 - index) <= 1 } }
        }
        if let waitingChapter { retained.insert(waitingChapter) }
        retainChapters(retained)
        return retained
    }

    func isLoading(_ chapterIndex: Int) -> Bool {
        tasks[chapterIndex] != nil
    }

    @discardableResult
    func load(
        _ chapterIndex: Int,
        operation: @escaping @MainActor () async throws -> ReaderDivisionResult,
        onLoaded: (@MainActor (ReaderDivisionResult) -> Void)? = nil,
        onError: (@MainActor (Error) -> Void)? = nil
    ) -> Task<ReaderDivisionResult, Error> {
        if let existing = tasks[chapterIndex] { return existing.task }
        let id = UUID()
        let task = Task<ReaderDivisionResult, Error> { [weak self] in
            do {
                let result = try await operation()
                try Task.checkCancellation()
                guard let self, self.tasks[chapterIndex]?.id == id else { throw CancellationError() }
                self.tasks[chapterIndex] = nil
                self.cache[chapterIndex] = result
                onLoaded?(result)
                return result
            } catch {
                // 旧任务不能清除或回写同章的新任务。
                guard let self, self.tasks[chapterIndex]?.id == id else { throw CancellationError() }
                self.tasks[chapterIndex] = nil
                if !Task.isCancelled, !(error is CancellationError) { onError?(error) }
                throw error
            }
        }
        tasks[chapterIndex] = (id, task)
        return task
    }

    // 前台翻章等待同一份分页结果；单个等待者取消不能取消共享的预加载。
    func result(
        for chapterIndex: Int,
        operation: @escaping @MainActor () async throws -> ReaderDivisionResult
    ) async throws -> ReaderDivisionResult {
        try Task.checkCancellation()
        if let cached = cache[chapterIndex] { return cached }
        let result = try await load(chapterIndex, operation: operation).value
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
        for index in Array(cache.keys) where !chapterIndexes.contains(index) {
            cache.removeValue(forKey: index)
        }
        for index in Array(tasks.keys) where !chapterIndexes.contains(index) {
            cancel(index)
        }
    }
}
