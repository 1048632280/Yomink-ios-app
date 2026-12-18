import Combine
import Foundation
import SwiftUI

/// 设置总量和详情共用同一轮统计，最后一个等待者退出时才取消扫描。
@MainActor
final class StorageUsageLoader: ObservableObject {
    private let repository: any ShelfRepository
    private let fileStore: AppFileStore
    @Published private(set) var cached: StorageUsageSnapshot?
    private var insertionSubscription: AnyCancellable?
    private var scheduledReload: Task<Void, Never>?
    private var databaseRefresh: Task<Void, Never>?
    private var worker: Task<StorageUsageSnapshot, Error>?
    private var waiters = Set<UUID>()

    init(repository: any ShelfRepository, fileStore: AppFileStore) {
        self.repository = repository
        self.fileStore = fileStore
        insertionSubscription = repository.bookInsertions.committed.sink { [weak self] in
            self?.bookInserted()
        }
    }

    private func bookInserted() {
        guard cached != nil || worker != nil else { return }
        invalidate()
        // 立即废弃旧扫描；详情主动打开时直接读取，连续入库则合并刷新。
        scheduledReload = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
            self?.scheduledReload = nil
            _ = try? await self?.load()
        }
    }

    func invalidate() {
        scheduledReload?.cancel()
        scheduledReload = nil
        databaseRefresh?.cancel()
        databaseRefresh = nil
        waiters.removeAll()
        cached = nil
        worker?.cancel()
        worker = nil
    }

    func load() async throws -> StorageUsageSnapshot {
        try Task.checkCancellation()
        if let cached { return cached }
        scheduledReload?.cancel()
        scheduledReload = nil
        let pending = repository.databaseMaintenance?.worker
        let token = UUID()
        waiters.insert(token)
        let scan = worker ?? Task { [repository, fileStore] in
            async let books = repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
            async let groups = repository.fetchGroups()
            let inputs = try await (books, groups)
            try Task.checkCancellation()
            return try await StorageUsageScanner.snapshot(fileStore: fileStore, books: inputs.0, groups: inputs.1)
        }
        worker = scan
        defer { release(token) }
        let result = await withTaskCancellationHandler(operation: { await scan.result }, onCancel: {
            Task { @MainActor [weak self] in self?.release(token) }
        })
        try Task.checkCancellation()
        guard waiters.contains(token) else { throw CancellationError() }
        if let cached { return cached }
        let snapshot = try result.get()
        cached = snapshot
        if let bytes = snapshot.categories.first(where: { $0.kind == .database })?.bytes,
           let task = repository.databaseMaintenance?.taskForStorageScan(databaseBytes: bytes, pendingAtStart: pending) {
            refreshDatabaseUsage(after: task)
        }
        return snapshot
    }

    func didDeleteBook(id: UUID) {
        guard let snapshot = cached else {
            invalidate()
            scheduledReload = Task { [weak self] in
                self?.scheduledReload = nil
                _ = try? await self?.load()
            }
            return
        }
        invalidate()
        let removed = snapshot.books.first(where: { $0.id == id })?.bytes ?? 0
        let categories = snapshot.categories.map { category in
            category.kind == .txt ? StorageUsageCategory(kind: .txt, bytes: max(0, category.bytes - removed)) : category
        }
        // 先移除已经提交删除的书，整理结束后只重读数据库及其日志。
        cached = StorageUsageSnapshot(categories: categories, books: snapshot.books.filter { $0.id != id },
                                      groups: snapshot.groups)
        if let maintenance = repository.databaseMaintenance {
            refreshDatabaseUsage(after: maintenance.worker)
        }
    }

    private func refreshDatabaseUsage(after task: Task<DatabaseMaintenance.Outcome, Never>?) {
        databaseRefresh = Task(priority: .utility) { [weak self, fileStore] in
            _ = await task?.value
            guard !Task.isCancelled else { return }
            let bytes = await StorageUsageScanner.databaseBytes(fileStore: fileStore)
            guard !Task.isCancelled, let self, let snapshot = self.cached else { return }
            let categories = snapshot.categories.map { category in
                category.kind == .database ? StorageUsageCategory(kind: .database, bytes: bytes) : category
            }
            self.cached = StorageUsageSnapshot(categories: categories, books: snapshot.books, groups: snapshot.groups)
        }
    }

    private func release(_ token: UUID) {
        guard waiters.remove(token) != nil, waiters.isEmpty else { return }
        worker?.cancel()
        worker = nil
    }
}

enum StorageUsageScanner {
    static func snapshot(fileStore: AppFileStore, books: [Book], groups: [BookGroup]) async throws -> StorageUsageSnapshot {
        let worker = Task.detached(priority: .utility) {
            let manager = FileManager.default
            let root = fileStore.applicationSupportURL.resolvingSymlinksInPath().standardizedFileURL
            var contentIDs: [String: [UUID]] = [:]
            for book in books {
                try Task.checkCancellation()
                if let url = try? fileStore.url(forRelativePath: book.sourcePath) {
                    contentIDs[canonicalPath(url), default: []].append(book.id)
                }
            }
            let booksPrefix = canonicalPath(fileStore.booksURL) + "/"
            let databasePath = canonicalPath(fileStore.databaseURL)
            let databasePaths: Set<String> = [databasePath, databasePath + "-wal", databasePath + "-shm"]
            var bookSizes: [UUID: Int64] = [:]
            var txt: Int64 = 0
            var database: Int64 = 0
            var indexCache: Int64 = 0
            var other: Int64 = 0
            // 每个实际文件只读取一次大小，同一遍扫描完成正文、数据库、索引和其他分类。
            // 从已解析的根目录枚举；子项不跟随软链，无需逐文件再次解析。
            try enumerateFiles(at: root, manager: manager) { url, bytes in
                let path = url.standardizedFileURL.path
                if let ids = contentIDs[path] {
                    txt += bytes
                    for id in ids { bookSizes[id] = bytes }
                } else if databasePaths.contains(path) { database += bytes }
                else if path.hasPrefix(booksPrefix) { indexCache += bytes }
                else { other += bytes }
            }
            var temporary: Int64 = 0
            let temporaryRoot = manager.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL
            let exports: [URL]
            if manager.fileExists(atPath: temporaryRoot.path) {
                exports = try manager.contentsOfDirectory(at: temporaryRoot,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            } else {
                exports = []
            }
            for url in exports where url.lastPathComponent.hasPrefix("YominkExports-") {
                try Task.checkCancellation()
                guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink != true else { continue }
                // 分享会话可能刚好结束，已经消失的临时目录不计入本次统计。
                guard manager.fileExists(atPath: url.path) else { continue }
                do { try enumerateFiles(at: url, manager: manager) { _, bytes in temporary += bytes } }
                catch {
                    try Task.checkCancellation()
                    if manager.fileExists(atPath: url.path) { throw error }
                }
            }
            try Task.checkCancellation()
            return StorageUsageSnapshot(categories: [
                StorageUsageCategory(kind: .txt, bytes: txt),
                StorageUsageCategory(kind: .database, bytes: database),
                StorageUsageCategory(kind: .temporaryExport, bytes: temporary),
                StorageUsageCategory(kind: .indexCache, bytes: indexCache),
                StorageUsageCategory(kind: .other, bytes: other)
            ], books: books.map { StorageBookUsage(book: $0, bytes: bookSizes[$0.id, default: 0]) }, groups: groups)
        }
        return try await withTaskCancellationHandler(operation: {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        }, onCancel: { worker.cancel() })
    }

    // 回收仅改变这三个文件，避免再次遍历全部书籍目录。
    static func databaseBytes(fileStore: AppFileStore) async -> Int64 {
        let path = fileStore.databaseURL.path
        return [path, path + "-wal", path + "-shm"].reduce(Int64(0)) { total, path in
            total + (allocatedBytes(at: URL(fileURLWithPath: path)) ?? 0)
        }
    }

    private static let sizeKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey,
        .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey]

    private static func allocatedBytes(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: sizeKeys), values.isRegularFile == true,
              values.isSymbolicLink != true else { return nil }
        return max(0, Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0))
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func enumerateFiles(at root: URL, manager: FileManager,
                                       visit: (URL, Int64) -> Void) throws {
        var scanError: Error?
        guard let enumerator = manager.enumerator(at: root, includingPropertiesForKeys: Array(sizeKeys),
            errorHandler: { url, error in
                if !manager.fileExists(atPath: url.path) { return true }
                scanError = error
                return false
            }) else {
            throw CocoaError(.fileReadUnknown)
        }
        for case let url as URL in enumerator {
            try Task.checkCancellation()
            if let bytes = allocatedBytes(at: url) { visit(url, bytes) }
        }
        if let scanError { throw scanError }
    }
}

struct StorageUsageSnapshot: Sendable {
    let categories: [StorageUsageCategory]
    let books: [StorageBookUsage]
    let groups: [BookGroup]

    var totalBytes: Int64 {
        categories.reduce(Int64(0)) { $0 + $1.bytes }
    }

    var bookCount: Int {
        books.count
    }
}

struct StorageUsageCategory: Identifiable, Sendable {
    let kind: StorageUsageKind
    let bytes: Int64

    var id: String {
        kind.rawValue
    }
}

enum StorageUsageKind: String, Sendable {
    case txt
    case database
    case temporaryExport
    case indexCache
    case other

    var titleKey: LocalizedStringKey {
        switch self {
        case .txt:
            return "storage.category.txt"
        case .database:
            return "storage.category.database"
        case .temporaryExport:
            return "storage.category.temporaryExport"
        case .indexCache:
            return "storage.category.indexCache"
        case .other:
            return "storage.category.other"
        }
    }

    var color: Color {
        switch self {
        case .txt:
            return Color(red: 0.20, green: 0.45, blue: 0.78)
        case .database:
            return Color(red: 0.28, green: 0.58, blue: 0.34)
        case .temporaryExport:
            return Color(red: 0.84, green: 0.52, blue: 0.22)
        case .indexCache:
            return Color(red: 0.48, green: 0.38, blue: 0.70)
        case .other:
            return Color(.systemGray3)
        }
    }
}

struct StorageDonutSlice: Identifiable {
    let category: StorageUsageCategory
    let start: Double
    let end: Double

    var id: String {
        category.id
    }
}

struct StorageBookUsage: Identifiable, Sendable {
    let book: Book
    let bytes: Int64

    var id: UUID {
        book.id
    }

    var title: String {
        book.title
    }

    var groupID: UUID? {
        book.groupID
    }

    var importedAt: Date {
        book.importedAt
    }

    var lastReadAt: Date? {
        book.lastReadAt
    }

    var progressPercentage: Double {
        book.progressPercentage
    }

    var isUnread: Bool {
        progressPercentage <= 0.0001
    }
}

enum StorageBookSort: CaseIterable, Hashable {
    case size
    case lastReadAt
    case importedAt

    var titleKey: LocalizedStringKey {
        switch self {
        case .size:
            return "storage.sort.size"
        case .lastReadAt:
            return "storage.sort.lastReadAt"
        case .importedAt:
            return "storage.sort.importedAt"
        }
    }

    func areInIncreasingOrder(_ lhs: StorageBookUsage, _ rhs: StorageBookUsage) -> Bool {
        switch self {
        case .size:
            if lhs.bytes == rhs.bytes {
                return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
            }
            return lhs.bytes > rhs.bytes
        case .lastReadAt:
            let leftDate = lhs.lastReadAt ?? .distantPast
            let rightDate = rhs.lastReadAt ?? .distantPast
            if leftDate == rightDate {
                return lhs.importedAt > rhs.importedAt
            }
            return leftDate > rightDate
        case .importedAt:
            return lhs.importedAt > rhs.importedAt
        }
    }
}

enum StorageBookFilter: Equatable {
    case all
    case ungrouped
    case group(UUID)
    case unread
    case longUnread

    private static let longUnreadInterval: TimeInterval = 30 * 24 * 60 * 60

    func title(groups: [BookGroup]) -> String {
        switch self {
        case .all:
            return NSLocalizedString("storage.filter.all", comment: "")
        case .ungrouped:
            return NSLocalizedString("sidebar.ungrouped", comment: "")
        case let .group(id):
            return groups.first { $0.id == id }?.name
                ?? NSLocalizedString("sidebar.untitledGroup", comment: "")
        case .unread:
            return NSLocalizedString("storage.filter.unread", comment: "")
        case .longUnread:
            return NSLocalizedString("storage.filter.longUnread", comment: "")
        }
    }

    func includes(
        _ book: StorageBookUsage,
        groups: [BookGroup],
        now: Date
    ) -> Bool {
        switch self {
        case .all:
            return true
        case .ungrouped:
            return book.groupID == nil
        case let .group(id):
            return book.groupID == id && groups.contains { $0.id == id }
        case .unread:
            return book.isUnread
        case .longUnread:
            return (book.lastReadAt ?? book.importedAt) < now.addingTimeInterval(-Self.longUnreadInterval)
        }
    }
}

enum StorageByteCountFormatter {
    private static let lock = NSLock()
    private static let formatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter
    }()

    static func string(from bytes: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(fromByteCount: max(bytes, 0))
    }
}

enum StorageDateFormatter {
    static func string(from date: Date) -> String {
        formatter.string(from: date)
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}
