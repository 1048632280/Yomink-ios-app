import Combine
import Foundation
import SwiftUI

/// 书架持有统计器。设置行观察容量和刷新失败状态，详情单独订阅完整快照。
@MainActor
final class StorageUsageLoader: ObservableObject {
    private let repository: any ShelfRepository
    private let fileStore: AppFileStore
    @Published private(set) var totalText: String?
    @Published private(set) var refreshError: String?
    private(set) var cached: StorageUsageSnapshot?
    let snapshotUpdates = PassthroughSubject<StorageUsageSnapshot, Never>()
    private var categories: [StorageUsageCategory] = []
    private var shelfBookSizes: [UUID: Int64] = [:]
    private var pendingSources: [UUID: String] = [:]
    private var requiresReconciliation = false
    private var settingsActive = false
    private var needsRefresh = true
    private var refreshAfterScan = false
    private var activeDeletions = 0
    private var reloadAfterDeletion = false
    private var insertionSubscription: AnyCancellable?
    private var scheduledReload: Task<Void, Never>?
    private var databaseRefresh: Task<Void, Never>?
    private var worker: Task<StorageUsageSnapshot, Error>?
    private var waiters = Set<UUID>()

    init(repository: any ShelfRepository, fileStore: AppFileStore) {
        self.repository = repository
        self.fileStore = fileStore
        insertionSubscription = repository.bookInsertions.committed.sink { [weak self] book in
            self?.bookInserted(book)
        }
    }

    func beginSettingsAccess() {
        guard !settingsActive else { return }
        settingsActive = true
        scheduleReload()
    }

    func endSettingsAccess() {
        guard settingsActive else { return }
        settingsActive = false
        reloadAfterDeletion = false
        invalidate()
        releaseDetails()
        // 首次扫描未完成时没有可增减的基线。下次进入设置再从完整书库读取。
        guard totalText != nil else {
            pendingSources.removeAll()
            return
        }
        if requiresReconciliation || !pendingSources.isEmpty {
            scheduleReload(coalescingImports: true)
        }
    }

    private func releaseDetails() {
        // 离开设置后释放书籍元数据，只保留书架删书时扣减容量所需的大小。
        guard let cached else { return }
        shelfBookSizes = Dictionary(uniqueKeysWithValues: cached.books.lazy.map { ($0.id, $0.bytes) })
        self.cached = nil
    }

    private var hasPendingScan: Bool { worker != nil || scheduledReload != nil }

    private func bookInserted(_ book: Book) {
        // 首次访问前不启动统计，此后在书架导入也要更新下次打开设置时显示的容量。
        guard settingsActive || totalText != nil || hasPendingScan else { return }
        pendingSources[book.id] = book.sourcePath
        // 连续入库不能打断首屏扫描，也不能反复推迟已排定的下一次刷新。
        if worker != nil {
            refreshAfterScan = true
            return
        }
        needsRefresh = true
        if scheduledReload == nil { scheduleReload(coalescingImports: true) }
    }

    private func scheduleReload(coalescingImports: Bool = false) {
        guard activeDeletions == 0 else { reloadAfterDeletion = true; return }
        scheduledReload?.cancel()
        scheduledReload = Task { [weak self] in
            if coalescingImports {
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            let summaryOnly = !self.settingsActive && self.cached == nil && self.totalText != nil
            if summaryOnly, !self.requiresReconciliation, !self.pendingSources.isEmpty {
                let changes = self.pendingSources
                let sizes = await StorageUsageScanner.bookSizes(fileStore: self.fileStore, paths: changes)
                guard !Task.isCancelled else { return }
                if let sizes {
                    self.scheduledReload = nil
                    self.applyBookSizes(sizes)
                    if !self.pendingSources.isEmpty { self.scheduleReload(coalescingImports: true) }
                    return
                }
            }
            self.scheduledReload = nil
            await self.reloadForDisplay(summaryOnly: summaryOnly)
        }
    }

    private func applyBookSizes(_ sizes: [UUID: Int64]) {
        // 同一 ID 修复或重复通知时，先扣除原分配空间，避免重复累计。
        var delta: Int64 = 0
        for (id, bytes) in sizes {
            pendingSources.removeValue(forKey: id)
            delta += bytes - (shelfBookSizes.updateValue(bytes, forKey: id) ?? 0)
        }
        let updated = categories.map { category in
            category.kind == .txt ? StorageUsageCategory(kind: .txt, bytes: max(0, category.bytes + delta)) : category
        }
        publish(updated, books: nil, groups: nil)
        refreshDatabaseUsage(after: repository.databaseMaintenance?.worker)
    }

    func refresh() async {
        guard !Task.isCancelled else { return }
        invalidate()
        await reloadForDisplay(summaryOnly: false)
    }

    private func reloadForDisplay(summaryOnly: Bool) async {
        do {
            _ = try await load()
            if summaryOnly && !settingsActive { releaseDetails() }
        } catch is CancellationError {
        } catch {
            refreshError = error.localizedDescription
        }
    }

    func invalidate() {
        scheduledReload?.cancel()
        scheduledReload = nil
        waiters.removeAll()
        needsRefresh = true
        refreshAfterScan = false
        worker?.cancel()
        worker = nil
    }

    func load() async throws -> StorageUsageSnapshot {
        try Task.checkCancellation()
        if !needsRefresh, let cached { return cached }
        guard activeDeletions == 0 else {
            reloadAfterDeletion = true
            throw CancellationError()
        }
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
        if !needsRefresh, let cached { return cached }
        let snapshot = try result.get()
        needsRefresh = false
        if refreshError != nil { refreshError = nil }
        // 扫描期间新增的文件可能已被计入索引缓存，重新核对前不能把它再次计入正文。
        requiresReconciliation = refreshAfterScan
        if !refreshAfterScan { pendingSources.removeAll() }
        shelfBookSizes.removeAll()
        databaseRefresh?.cancel()
        publish(snapshot.categories, books: snapshot.books, groups: snapshot.groups)
        if let bytes = snapshot.categories.first(where: { $0.kind == .database })?.bytes,
           let task = repository.databaseMaintenance?.taskForStorageScan(databaseBytes: bytes, pendingAtStart: pending) {
            refreshDatabaseUsage(after: task)
        }
        return snapshot
    }

    // 暂存正文时文件路径和数据库暂时不一致。跨过这个区间的扫描作废，最后一批提交或回滚后再补扫。
    func trackDeletion(ids: Set<UUID>, _ operation: () async throws -> Void) async rethrows {
        activeDeletions += 1
        if hasPendingScan {
            reloadAfterDeletion = true
            invalidate()
        }
        defer {
            activeDeletions -= 1
            if activeDeletions == 0, reloadAfterDeletion {
                reloadAfterDeletion = false
                scheduleReload()
            }
        }
        try await operation()
        didDeleteBooks(ids: ids)
    }

    private func didDeleteBooks(ids: Set<UUID>) {
        for id in ids { pendingSources.removeValue(forKey: id) }
        if !categories.isEmpty {
            let removed = cached?.books.reduce(Int64(0)) { $0 + (ids.contains($1.id) ? $1.bytes : 0) }
                ?? ids.reduce(Int64(0)) { $0 + (shelfBookSizes.removeValue(forKey: $1) ?? 0) }
            let updated = categories.map { category in
                category.kind == .txt ? StorageUsageCategory(kind: .txt, bytes: max(0, category.bytes - removed)) : category
            }
            publish(updated, books: cached?.books.filter { !ids.contains($0.id) }, groups: cached?.groups)
            if let maintenance = repository.databaseMaintenance {
                refreshDatabaseUsage(after: maintenance.worker)
            }
        }
        // 入库与删除交错时，扣减旧结果后仍须补齐尚未计入的新书。
        if (needsRefresh && (settingsActive || cached != nil)) || requiresReconciliation || !pendingSources.isEmpty {
            reloadAfterDeletion = true
        }
    }

    private func publish(_ categories: [StorageUsageCategory], books: [StorageBookUsage]?, groups: [BookGroup]?) {
        self.categories = categories
        let text = StorageByteCountFormatter.string(from: categories.reduce(Int64(0)) { $0 + $1.bytes })
        if totalText != text { totalText = text }
        guard let books, let groups else { return }
        let snapshot = StorageUsageSnapshot(categories: categories, books: books, groups: groups)
        guard cached != snapshot else { return }
        cached = snapshot
        snapshotUpdates.send(snapshot)
    }

    private func refreshDatabaseUsage(after task: Task<DatabaseMaintenance.Outcome, Never>?) {
        databaseRefresh?.cancel()
        databaseRefresh = Task(priority: .utility) { [weak self, fileStore] in
            _ = await task?.value
            guard !Task.isCancelled else { return }
            let bytes = await StorageUsageScanner.databaseBytes(fileStore: fileStore)
            guard !Task.isCancelled, let self else { return }
            let updated = self.categories.map { category in
                category.kind == .database ? StorageUsageCategory(kind: .database, bytes: bytes) : category
            }
            self.publish(updated, books: self.cached?.books, groups: self.cached?.groups)
        }
    }

    private func release(_ token: UUID) {
        guard waiters.remove(token) != nil, waiters.isEmpty else { return }
        worker?.cancel()
        worker = nil
        if refreshAfterScan {
            refreshAfterScan = false
            needsRefresh = true
            scheduleReload(coalescingImports: true)
        }
    }
}

enum StorageUsageScanner {
    // 只核对归属明确的正文文件。路径异常或文件正在变化时由完整扫描重新分类。
    static func bookSizes(fileStore: AppFileStore, paths: [UUID: String]) async -> [UUID: Int64]? {
        var sizes: [UUID: Int64] = [:]
        for (id, path) in paths {
            let url = fileStore.contentURL(for: id)
            guard !Task.isCancelled, (try? fileStore.relativePath(for: url)) == path,
                  let bytes = allocatedBytes(at: url) else { return nil }
            sizes[id] = bytes
        }
        return sizes
    }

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
                } else if databasePaths.contains(path) {
                    database += bytes
                } else if !fileStore.isPendingImportFile(url) {
                    // 尚未提交的正文及标记会一起消失或由提交事件接管，不能先计入缓存。
                    if path.hasPrefix(booksPrefix) { indexCache += bytes }
                    else { other += bytes }
                }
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

struct StorageUsageSnapshot: Equatable, Sendable {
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

struct StorageUsageCategory: Identifiable, Equatable, Sendable {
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

struct StorageBookUsage: Identifiable, Equatable, Sendable {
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
        lastReadAt == nil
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
