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

    fileprivate var progress: [UUID: Task<Void, Error>] = [:]
    fileprivate(set) var failedProgress: [UUID: FailedProgress] = [:]
    private var favorites: [UUID: (id: UUID, task: Task<Void, Never>)] = [:]
    private var favoriteFailures: [UUID: Error] = [:]

    // 离场时保留最后一份未写入的位置；新会话或新快照接手后，不再接受旧提示的重试。
    func retry(_ failure: FailedProgress, repository: any ReadingRepository) async {
        let id = failure.progress.bookID
        guard failedProgress[id]?.id == failure.id, progress[id] == nil else { return }
        let writer = ReaderProgressWriter(repository: repository, openedAt: failure.openedAt)
        _ = await writer.save(failure.progress).result
    }

    func saveFavorite(bookID: UUID, operation: @escaping @MainActor () async -> Error?) -> Task<Void, Never> {
        let previous = favorites[bookID]?.task
        let id = UUID()
        let task = Task {
            await previous?.value
            let error = await operation()
            if favorites[bookID]?.id == id {
                favoriteFailures[bookID] = error
                favorites[bookID] = nil
            }
        }
        favorites[bookID] = (id, task)
        return task
    }

    func waitForFavorite(bookID: UUID) async {
        while let task = favorites[bookID]?.task { await task.value }
    }

    func takeFavoriteFailure(bookID: UUID) -> Error? {
        return favoriteFailures.removeValue(forKey: bookID)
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
    private var superseded = false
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
