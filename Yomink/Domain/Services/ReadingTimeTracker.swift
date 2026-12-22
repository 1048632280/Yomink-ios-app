import Foundation

protocol ReadingStatisticsRepository: Sendable {
    func addReadingTime(_ entries: [ReadingTimeEntry]) async throws
    func fetchReadingStatistics() async throws -> ReadingStatistics
    func clearReadingStatistics() async throws
}

/// 同一书库按提交顺序执行写入、读取和清空。离开阅读页后，最后一段保存仍由书库持有。
@MainActor
final class ReadingStatisticsStore {
    private let repository: any ReadingStatisticsRepository
    private var pending: Task<Void, Never>?
    private struct TimeKey: Hashable {
        let day: Int
        let bookID: UUID
    }

    private var unsaved: [TimeKey: TimeInterval] = [:]

    nonisolated init(repository: any ReadingStatisticsRepository) {
        self.repository = repository
    }

    func record(_ entries: [ReadingTimeEntry]) {
        guard !entries.isEmpty else { return }
        let previous = pending
        pending = Task {
            await previous?.value
            for entry in entries {
                unsaved[TimeKey(day: entry.day, bookID: entry.bookID), default: 0] += entry.seconds
            }
            // 数据库事务失败时保留整批，下一次写入或用户查看统计时再尝试。
            do {
                try await flush()
            } catch {
                NSLog("阅读时长暂未写入，等待下一次保存")
            }
        }
    }

    func waitForPendingWrites() async { await pending?.value }

    private func flush() async throws {
        guard !unsaved.isEmpty else { return }
        try await repository.addReadingTime(unsaved.map { key, seconds in
            ReadingTimeEntry(bookID: key.bookID, day: key.day, seconds: seconds)
        })
        unsaved.removeAll(keepingCapacity: true)
    }

    func load() async throws -> ReadingStatistics {
        let previous = pending
        let read = Task {
            await previous?.value
            try await flush()
            return try await repository.fetchReadingStatistics()
        }
        pending = Task { _ = await read.result }
        return try await read.value
    }

    func clear() async throws {
        let previous = pending
        let deletion = Task {
            await previous?.value
            try await repository.clearReadingStatistics()
            unsaved.removeAll()
        }
        pending = Task { _ = await deletion.result }
        try await deletion.value
    }
}

@MainActor
final class ReadingTimeTracker {
    let store: ReadingStatisticsStore
    private var clock: ReadingClock
    var mode: ReadingClock.Mode { clock.mode }
    private var checkpointTask: Task<Void, Never>?
    private let now: () -> ReadingClock.Instant
    private let notificationCenter: NotificationCenter
    private var timeZoneObserver: NSObjectProtocol?

    init(bookID: UUID, store: ReadingStatisticsStore, notificationCenter: NotificationCenter = .default,
         now: @escaping () -> ReadingClock.Instant = { .now }) {
        clock = ReadingClock(bookID: bookID)
        self.store = store
        self.now = now
        self.notificationCenter = notificationCenter
        timeZoneObserver = notificationCenter.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            // 时区变化只切分计时段，不视作用户操作，也不延长手动阅读的空闲期限。
            MainActor.assumeIsolated { self?.checkpoint() }
        }
    }

    deinit {
        checkpointTask?.cancel()
        if let timeZoneObserver { notificationCenter.removeObserver(timeZoneObserver) }
    }

    func update(_ mode: ReadingClock.Mode) {
        guard mode != clock.mode else { return }
        store.record(clock.change(to: mode, at: now()))
        scheduleCheckpoint()
    }

    func interact() {
        guard clock.mode == .manual else { return }
        store.record(clock.interact(at: now()))
        scheduleCheckpoint()
    }

    private func checkpoint() {
        guard clock.isCounting else { return }
        store.record(clock.checkpoint(at: now()))
        scheduleCheckpoint()
    }

    private func scheduleCheckpoint() {
        guard clock.isCounting else {
            checkpointTask?.cancel()
            checkpointTask = nil
            return
        }
        guard checkpointTask == nil else { return }
        // 每分钟最多唤醒一次，超时或离开正文即停。用户翻页不会重建定时任务。
        checkpointTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.checkpointTask = nil
            self.checkpoint()
        }
    }
}
