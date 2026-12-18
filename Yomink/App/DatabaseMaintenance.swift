import UIKit

/// 每个磁盘库共用一个调度器。主线程只协调导入与应用状态，数据库操作在写队列上执行。
@MainActor
final class DatabaseMaintenance {
    enum Outcome: Equatable, Sendable {
        case skipped, checkpointed, insufficientSpace, vacuumed, vacuumedWithPendingCheckpoint, failed
    }

    private let operation: @Sendable () async -> Outcome
    private(set) var worker: Task<Outcome, Never>?
    private var running: Task<Outcome, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var needsMaintenance = false
    private var checkedStorage = false
    private var activeImports = 0
    private var maintenanceWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var importWaiter: CheckedContinuation<Void, Never>?

    nonisolated init(operation: @escaping @Sendable () async -> Outcome) {
        self.operation = operation
    }

    func withBatchImport<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        activeImports += 1
        defer {
            activeImports -= 1
            if activeImports == 0 {
                importWaiter?.resume()
                importWaiter = nil
            }
        }
        // 已经在重建的库先完成本轮，新请求等所有导入退出后再处理。
        if running != nil {
            let id = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    guard running != nil, !Task.isCancelled else { continuation.resume(); return }
                    maintenanceWaiters[id] = continuation
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.maintenanceWaiters.removeValue(forKey: id)?.resume()
                }
            }
        }
        try Task.checkCancellation()
        return try await body()
    }

    func taskForStorageScan(
        databaseBytes: Int64,
        pendingAtStart: Task<Outcome, Never>? = nil
    ) -> Task<Outcome, Never>? {
        // 文件扫描期间回收可能已结束，仍需使用整理后的文件大小。
        if let task = worker ?? pendingAtStart { return task }
        // 升级前删书遗留的空闲页也可在首次查看存储时回收。失败只在下次主动访问时重试。
        guard needsMaintenance || (!checkedStorage && databaseBytes >= 1_024 * 1_024) else { return nil }
        return request()
    }

    @discardableResult
    func request() -> Task<Outcome, Never> {
        needsMaintenance = true
        if let worker { return worker }
        let task = Task(priority: .utility) {
            defer { worker = nil }
            var outcome = Outcome.skipped
            repeat {
                // 先让删书后的界面刷新，合并连续提交的请求。
                try? await Task.sleep(nanoseconds: 350_000_000)
                await waitUntilReady()
                needsMaintenance = false
                outcome = await runOnce()
            } while needsMaintenance
            checkedStorage = true
            needsMaintenance = outcome != .checkpointed && outcome != .vacuumed
            return outcome
        }
        worker = task
        return task
    }

    private func waitUntilReady() async {
        while activeImports > 0 || UIApplication.shared.applicationState == .background {
            if activeImports > 0 {
                await withCheckedContinuation { importWaiter = $0 }
            } else {
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                    break
                }
            }
        }
    }

    private func runOnce() async -> Outcome {
        let task = Task(priority: .utility) { [operation] in
            guard !Task.isCancelled else { return Outcome.skipped }
            return await operation()
        }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "YominkDatabaseMaintenance") { [weak self] in
            // 系统在主线程通知到期。立即归还标识，数据库退出独占区前仍保留导入互斥。
            MainActor.assumeIsolated {
                guard let self, self.running == task else { return }
                task.cancel()
                self.endBackgroundTime()
            }
        }
        guard backgroundTask != .invalid else {
            task.cancel()
            return .skipped
        }
        running = task
        defer {
            running = nil
            let waiters = maintenanceWaiters.values
            maintenanceWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            endBackgroundTime()
        }
        return await task.value
    }

    private func endBackgroundTime() {
        let id = backgroundTask
        backgroundTask = .invalid
        if id != .invalid { UIApplication.shared.endBackgroundTask(id) }
    }
}
