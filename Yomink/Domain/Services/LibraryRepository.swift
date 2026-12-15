import Foundation

enum LibraryRepositoryError: LocalizedError, Sendable {
    case emptyTagName
    case duplicateTagName
    case emptyGroupName
    case duplicateGroupName
    case reservedGroupName
    case groupNotFound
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

protocol LibraryRepository: Sendable {
    func fetchBooks(scope: LibraryScope, sortOrder: LibrarySettings.SortOrder) async throws -> [Book]
    func findBook(contentHash: String) async throws -> Book?
    func fetchBooksMissingContentHash() async throws -> [Book]
    func saveBookContentHash(id: UUID, contentHash: String) async throws
    func searchBooks(keyword: String, sortOrder: LibrarySettings.SortOrder) async throws -> [Book]
    func fetchSearchHistory() async throws -> [SearchHistoryItem]
    func saveSearchKeyword(_ keyword: String) async throws
    func clearSearchHistory() async throws
    func fetchTagsWithUsage() async throws -> [BookTagUsage]
    func fetchTags(bookID: UUID) async throws -> [BookTag]
    func createTag(name: String) async throws -> BookTag
    func renameTag(id: UUID, name: String) async throws
    func deleteTag(id: UUID) async throws
    func setBookTags(bookID: UUID, tagIDs: Set<UUID>) async throws
    func fetchGroups() async throws -> [BookGroup]
    func createGroup(name: String) async throws -> BookGroup
    func renameGroup(id: UUID, name: String) async throws
    func deleteGroup(id: UUID) async throws
    func reorderGroups(ids: [UUID]) async throws
    func moveBooks(ids: Set<UUID>, to groupID: UUID?) async throws
    func setBookPinned(id: UUID, isPinned: Bool) async throws
    func setBookFavorite(id: UUID, isFavorite: Bool) async throws -> Book
    func updateBookDetails(
        id: UUID,
        title: String,
        author: String?,
        intro: String?
    ) async throws -> Book
    // 元数据与标签在同一事务中提交，避免部分保存。
    func updateBookDetails(
        id: UUID,
        title: String,
        author: String?,
        intro: String?,
        tagIDs: Set<UUID>?
    ) async throws -> Book
    func fetchChapters(bookID: UUID) async throws -> [Chapter]
    func fetchBookmarks(bookID: UUID) async throws -> [Bookmark]
    func createBookmark(
        bookID: UUID,
        chapterID: UUID?,
        offset: Int,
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
    func fetchReadingProgress(bookID: UUID) async throws -> ReadingProgress?
    func saveReadingProgress(_ progress: ReadingProgress) async throws
    func fetchReadingHistory(limit: Int) async throws -> [ReadingHistoryItem]
    func deleteReadingHistory(bookID: UUID) async throws
    func clearReadingHistory() async throws
    func fetchLibrarySettings() async throws -> LibrarySettings
    func saveLibrarySettings(_ settings: LibrarySettings) async throws
    func fetchRandomPickerState() async throws -> RandomPickerState
    func saveRandomPickerState(_ state: RandomPickerState) async throws
    func fetchReaderSettings() async throws -> ReaderSettings
    func saveReaderSettings(_ settings: ReaderSettings) async throws
    func markBookOpened(id: UUID, at date: Date) async throws
    func insertImportedBook(_ draft: ImportedBookDraft) async throws -> Book

    /// Removes database rows only.
    /// Caller should stage on-disk artifacts before deleting rows so failures remain retryable.
    func deleteBook(id: UUID) async throws
    func deleteBooks(ids: Set<UUID>) async throws
}
