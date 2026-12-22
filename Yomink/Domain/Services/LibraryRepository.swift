import Combine
import Foundation

/// 同一数据库共用新增和修复正文的提交事件，未入库的文件和重复书不触发统计。
@MainActor
final class BookInsertions {
    nonisolated init() {}
    let committed = PassthroughSubject<Book, Never>()
    func publish(_ book: Book) { committed.send(book) }
}

enum LibraryRepositoryError: LocalizedError, Sendable {
    case emptyTagName
    case duplicateTagName
    case emptyGroupName
    case duplicateGroupName
    case reservedGroupName
    case groupNotFound
    case staleBookSelection
    case emptyFilterSource
    case filterRuleNotFound
    case duplicateBookContent(Book)
    case duplicateBookContentMissingExistingBook

    var errorDescription: String? {
        switch self {
        case .emptyTagName:
            return NSLocalizedString("tags.error.emptyName", comment: "")
        case .duplicateTagName:
            return NSLocalizedString("tags.alreadyExists", comment: "")
        case .emptyGroupName:
            return NSLocalizedString("groups.error.emptyName", comment: "")
        case .duplicateGroupName:
            return NSLocalizedString("groups.error.duplicateName", comment: "")
        case .reservedGroupName:
            return NSLocalizedString("groups.error.reservedName", comment: "")
        case .staleBookSelection:
            return NSLocalizedString("library.delete.stale", comment: "")
        case .groupNotFound:
            return NSLocalizedString("groups.error.notFound", comment: "")
        case .emptyFilterSource:
            return NSLocalizedString("reader.filter.error.emptySource", comment: "")
        case .filterRuleNotFound:
            return NSLocalizedString("reader.filter.error.ruleNotFound", comment: "")
        case .duplicateBookContent:
            return NSLocalizedString("import.duplicate.message", comment: "")
        case .duplicateBookContentMissingExistingBook:
            return NSLocalizedString("import.error.cannotReadFile", comment: "")
        }
    }
}

struct LibraryCounts: Equatable, Sendable {
    var groups: [UUID: Int] = [:]
    var ungrouped = 0
    var favorites = 0
}

struct ShelfSnapshot: Equatable, Sendable {
    let scope: LibraryScope
    let sortOrder: LibrarySettings.SortOrder
    let books: [Book]
    let groups: [BookGroup]
    let counts: LibraryCounts
    let latestBook: Book?
}

protocol DatabaseMaintenanceProviding: Sendable {
    var databaseMaintenance: DatabaseMaintenance? { get }
}

protocol BookImportRepository: DatabaseMaintenanceProviding {
    var bookInsertions: BookInsertions { get }
    func insertImportedBook(_ draft: ImportedBookDraft) async throws -> Book
    func findBook(contentHash: String) async throws -> Book?
    func fetchBooksMissingContentHash(ids: [UUID]?) async throws -> [ImportHashCandidate]
    @discardableResult func saveBookContentHash(id: UUID, contentHash: String) async throws -> Bool
}

protocol ReadingRepository: Sendable {
    var readerWrites: ReaderWriteQueue { get }
    func fetchReadingProgress(bookID: UUID) async throws -> ReadingProgress?
    func saveReadingProgress(_ progress: ReadingProgress, openedAt: Date?) async throws
    func fetchReaderSettings() async throws -> ReaderSettings
    func saveReaderSettings(_ settings: ReaderSettings) async throws
}

protocol BookDetailsRepository: Sendable {
    func fetchTagsWithUsage() async throws -> [BookTagUsage]
    func fetchTags(bookID: UUID) async throws -> [BookTag]
    func createTag(name: String) async throws -> (tag: BookTag, created: Bool)
    func updateBookDetails(
        id: UUID,
        title: String,
        author: String?,
        intro: String?,
        tagIDs: Set<UUID>?
    ) async throws -> Book
}

protocol BookFavoriteRepository: Sendable {
    func setBookFavorite(id: UUID, isFavorite: Bool) async throws -> Date?
}

protocol ReaderRepository: ReadingRepository, BookDetailsRepository, BookFavoriteRepository {
    func fetchFavoriteDate(bookID: UUID) async throws -> Date?
    func fetchChapters(bookID: UUID) async throws -> [Chapter]
    func fetchBookmarks(bookID: UUID) async throws -> [Bookmark]
    func createBookmark(
        bookID: UUID,
        chapterID: UUID?,
        offset: Int,
        replacementOffset: Int,
        preview: String
    ) async throws -> Bookmark
    func deleteBookmark(id: UUID) async throws
    func fetchFilterRules(bookID: UUID) async throws -> [TextFilterRule]
    func createFilterRule(
        bookID: UUID,
        source: String,
        replacement: String?
    ) async throws -> TextFilterRule
    func updateFilterRule(
        id: UUID,
        source: String,
        replacement: String?
    ) async throws -> TextFilterRule
    func deleteFilterRule(id: UUID) async throws
}

protocol ShelfRepository: BookFavoriteRepository, DatabaseMaintenanceProviding {
    var bookInsertions: BookInsertions { get }
    func fetchShelf(scope: LibraryScope, sortOrder: LibrarySettings.SortOrder, includeLatest: Bool) async throws -> ShelfSnapshot
    func fetchGroupCounts() async throws -> LibraryCounts
    func fetchBooks(scope: LibraryScope, sortOrder: LibrarySettings.SortOrder) async throws -> [Book]
    func fetchGroups() async throws -> [BookGroup]
    func createGroup(name: String) async throws -> BookGroup
    func renameGroup(id: UUID, name: String) async throws
    func deleteGroup(id: UUID) async throws
    func reorderGroups(ids: [UUID]) async throws
    func moveBooks(ids: Set<UUID>, to groupID: UUID?) async throws
    func setBookPinned(id: UUID, isPinned: Bool) async throws
    func fetchLibrarySettings() async throws -> LibrarySettings
    func saveLibrarySettings(_ settings: LibrarySettings) async throws
    /// 仅删除数据库记录，调用方须先暂存正文。
    func deleteBooks(ids: Set<UUID>, scope: LibraryScope) async throws
}

/// 同一书库的抽书页共用保存顺序，重新打开时先等待上一页的写入。
@MainActor
final class RandomPickerWrites {
    nonisolated init() {}
    private(set) var pending: Task<Void, Never>?
    private var next: (@MainActor () async -> Void)?

    func enqueue(_ write: @escaping @MainActor () async -> Void) {
        // 最新状态已包含此前抽取的结果。保留在途写和下一份快照，重新进页时等待两者完成。
        next = write
        guard pending == nil else { return }
        pending = Task {
            while let write = next {
                next = nil
                await write()
            }
            pending = nil
        }
    }
}

/// 同一书库的各个仓储实例共用提交事件与写入顺序。
final class LibraryActivity: Sendable {
    let bookInsertions = BookInsertions()
    let readerWrites = ReaderWriteQueue()
    let pickerWrites = RandomPickerWrites()
    let searchState = LibrarySearchState()
}

@MainActor
final class LibrarySearchState {
    nonisolated init() {}
    private(set) var revision = 0
    private var historyTask: Task<Void, Never>?

    func booksChanged() { revision &+= 1 }

    // 只串行处理历史，搜索本身可以独立取消。
    func enqueueHistory(_ operation: @escaping @MainActor () async -> Void) {
        let previous = historyTask
        historyTask = Task {
            await previous?.value
            await operation()
        }
    }

    func waitForHistory() async { await historyTask?.value }
}

protocol LibraryRepository: BookImportRepository, ReaderRepository, ShelfRepository, ReadingStatisticsRepository {
    var pickerWrites: RandomPickerWrites { get }
    var searchState: LibrarySearchState { get }
    func searchBooks(keyword: String, sortOrder: LibrarySettings.SortOrder) async throws -> [Book]
    func fetchSearchHistory() async throws -> [SearchHistoryItem]
    func saveSearchKeyword(_ keyword: String) async throws
    func clearSearchHistory() async throws
    func renameTag(id: UUID, name: String) async throws
    func deleteTag(id: UUID) async throws
    func fetchReadingHistory(limit: Int, before: ReadingHistoryItem?) async throws -> [ReadingHistoryItem]
    func deleteReadingHistory(id: UUID) async throws -> Bool
    func clearReadingHistory() async throws
    func fetchRandomPickerState() async throws -> RandomPickerState
    func saveRandomPickerState(_ state: RandomPickerState) async throws
}
