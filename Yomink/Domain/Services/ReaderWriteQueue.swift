import Foundation

/// 同一数据库的所有阅读入口共用写入顺序，互不阻塞不同书籍。
@MainActor
final class ReaderWriteQueue {
    nonisolated init() {}

    struct FailedProgress: Identifiable {
        let id = UUID()
        let progress: ReadingProgress
        let openedAt: Date?
        let message: String
    }

    struct SaveFailure: Identifiable {
        let id = UUID()
        let bookTitle: String
        let progress: FailedProgress?
        let favoriteError: String?
        let bookmarkError: String?
        let filterError: String?
    }

    enum Change: Hashable { case favorite, bookmark, filter }
    private struct WriteKey: Hashable {
        let bookID: UUID
        let change: Change
    }

    fileprivate var progress: [UUID: Task<Void, Error>] = [:]
    fileprivate(set) var failedProgress: [UUID: FailedProgress] = [:]
    private var writes: [WriteKey: (id: UUID, task: Task<Void, Never>)] = [:]
    private var errors: [WriteKey: Error] = [:]
    private var pendingReports: [(id: UUID, title: String)] = []
    var hasPendingReports: Bool { !pendingReports.isEmpty }

    // 离场时保留最后一份未写入的位置；新会话或新快照接手后，不再接受旧提示的重试。
    func retry(_ failure: FailedProgress, repository: any ReadingRepository) async {
        let id = failure.progress.bookID
        guard failedProgress[id]?.id == failure.id, progress[id] == nil else { return }
        let writer = ReaderProgressWriter(repository: repository, openedAt: failure.openedAt)
        _ = await writer.save(failure.progress).result
    }

    @discardableResult
    func save(
        _ change: Change, bookID: UUID, onFailure: (@MainActor () -> Void)? = nil,
        operation: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Never> {
        let key = WriteKey(bookID: bookID, change: change)
        let previous = writes[key]?.task
        let id = UUID()
        let task = Task {
            await previous?.value
            do {
                try await operation()
                if change == .favorite { errors[key] = nil }
            } catch {
                // 不同书签的操作相互独立，后一次成功不能掩盖另一个书签的失败。
                if writes[key] != nil {
                    errors[key] = error
                    onFailure?()
                }
            }
            if writes[key]?.id == id { writes[key] = nil }
        }
        writes[key] = (id, task)
        return task
    }

    func wait(for change: Change, bookID: UUID) async {
        let key = WriteKey(bookID: bookID, change: change)
        while let task = writes[key]?.task { await task.value }
    }

    func takeFailure(_ change: Change, bookID: UUID) -> Error? {
        errors.removeValue(forKey: WriteKey(bookID: bookID, change: change))
    }

    // 离开阅读器后独立于导航会话等待。这里只登记书籍，展示时再读取尚未解决的失败。
    func collectFailures(bookID: UUID, title: String) async {
        await wait(for: .favorite, bookID: bookID)
        await wait(for: .bookmark, bookID: bookID)
        await waitForFilterChange(bookID: bookID)
        while let task = progress[bookID] { _ = await task.result }
        guard failedProgress[bookID] != nil || errors.keys.contains(where: { $0.bookID == bookID }) else { return }
        if !pendingReports.contains(where: { $0.id == bookID }) { pendingReports.append((bookID, title)) }
    }

    func takeNextFailure() -> SaveFailure? {
        while let index = pendingReports.firstIndex(where: { report in
            progress[report.id] == nil && !writes.keys.contains { $0.bookID == report.id }
        }) {
            let book = pendingReports.remove(at: index)
            let progress = failedProgress[book.id]
            let favorite = takeFailure(.favorite, bookID: book.id)
            let bookmark = takeFailure(.bookmark, bookID: book.id)
            let filter = takeFailure(.filter, bookID: book.id)
            if progress != nil || favorite != nil || bookmark != nil || filter != nil {
                return SaveFailure(bookTitle: book.title, progress: progress,
                    favoriteError: favorite?.localizedDescription, bookmarkError: bookmark?.localizedDescription,
                    filterError: filter?.localizedDescription)
            }
        }
        return nil
    }

    func discardDeletedBooks(_ ids: Set<UUID>) {
        pendingReports.removeAll { ids.contains($0.id) }
        errors = errors.filter { !ids.contains($0.key.bookID) }
        writes = writes.filter { !ids.contains($0.key.bookID) }
        for id in ids {
            sessions.removeValue(forKey: id)?.writer?.superseded = true
            progress[id] = nil
            failedProgress[id] = nil
        }
    }

    private var filterWaiters: [UUID: [CheckedContinuation<Void, Never>]] = [:]

    func isSavingFilters(bookID: UUID) -> Bool { filterWaiters[bookID] != nil }

    func recordFilterFailure(_ error: Error, bookID: UUID) {
        errors[WriteKey(bookID: bookID, change: .filter)] = error
    }

    func beginFilterChange(bookID: UUID) {
        filterWaiters[bookID] = []
    }

    func endFilterChange(bookID: UUID) {
        for waiter in filterWaiters.removeValue(forKey: bookID) ?? [] { waiter.resume() }
    }

    func waitForFilterChange(bookID: UUID) async {
        while isSavingFilters(bookID: bookID) {
            await withCheckedContinuation { filterWaiters[bookID]?.append($0) }
        }
    }

    fileprivate var sessions: [UUID: Session] = [:]
    private var settingsTask: Task<Void, Never>?
    private var pendingSettings: SettingsWrite?
    // 不同页面可能持有不同时刻的初始值。失败时以这份数据库最后成功写入的值为准。
    private var lastSavedSettings: ReaderSettings?

    private struct SettingsWrite {
        let repository: any ReadingRepository
        let value: ReaderSettings
        let onFailure: (ReaderSettings?, String) -> Void
    }

    func saveSettings(
        _ value: ReaderSettings, baseline: ReaderSettings, repository: any ReadingRepository,
        onFailure: @escaping (ReaderSettings?, String) -> Void
    ) {
        pendingSettings = SettingsWrite(repository: repository, value: value, onFailure: onFailure)
        guard settingsTask == nil else { return }
        settingsTask = Task {
            defer { settingsTask = nil }
            while let next = pendingSettings {
                pendingSettings = nil
                do {
                    try await next.repository.saveReaderSettings(next.value)
                    lastSavedSettings = next.value
                } catch {
                    next.onFailure(pendingSettings == nil ? (lastSavedSettings ?? baseline) : nil, error.localizedDescription)
                }
            }
        }
    }

    func waitForSettings() async {
        while let task = settingsTask { await task.value }
    }

    final class Session {
        weak var writer: ReaderProgressWriter?
        init(_ writer: ReaderProgressWriter) { self.writer = writer }
    }
}

@MainActor
final class ReaderProgressWriter {
    private let repository: any ReadingRepository
    fileprivate var superseded = false
    private let openedAt: Date?
    private var lastSavedProgress: ReadingProgress?
    private var pending: Task<Void, Error>?
    private var latestProgress: ReadingProgress?

    init(repository: any ReadingRepository, openedAt: Date?) {
        self.repository = repository
        self.openedAt = openedAt
    }

    static func waitForPendingSave(repository: any ReadingRepository, bookID: UUID) async {
        let queue = repository.readerWrites
        queue.sessions[bookID]?.writer?.superseded = true
        await waitForCommittedProgress(repository: repository, bookID: bookID)
    }

    static func waitForCommittedProgress(repository: any ReadingRepository, bookID: UUID) async {
        while let writing = repository.readerWrites.progress[bookID] { _ = await writing.result }
    }

    @discardableResult
    func save(_ progress: ReadingProgress) -> Task<Void, Error> {
        guard !superseded else { return Task {} }
        latestProgress = progress
        if let pending { return pending }
        let queue = repository.readerWrites
        let id = progress.bookID
        if queue.sessions[id]?.writer !== self {
            queue.sessions[id]?.writer?.superseded = true
            queue.sessions = queue.sessions.filter { $0.value.writer != nil }
            queue.sessions[id] = .init(self)
        }
        let previous = queue.progress[id]
        let writing = Task<Void, Error> {
            defer {
                pending = nil
                if queue.sessions[id]?.writer === self { queue.progress[id] = nil }
            }
            _ = await previous?.result
            while let progress = latestProgress {
                latestProgress = nil
                do {
                    if lastSavedProgress != progress {
                        try await repository.saveReadingProgress(progress, openedAt: lastSavedProgress == nil ? openedAt : nil)
                        lastSavedProgress = progress
                    }
                    if queue.sessions[id]?.writer === self { queue.failedProgress[id] = nil }
                } catch {
                    // 新快照仍可继续尝试；最后一次失败交给全部等待者，后续保存可重新发起。
                    if latestProgress == nil {
                        if queue.sessions[id]?.writer === self {
                            queue.failedProgress[id] = .init(progress: progress,
                                openedAt: lastSavedProgress == nil ? openedAt : nil,
                                message: error.localizedDescription)
                        }
                        throw error
                    }
                }
            }
        }
        queue.progress[id] = writing
        pending = writing
        return writing
    }
}
