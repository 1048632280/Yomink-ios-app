import Foundation

struct PreviewLibraryRepository: LibraryRepository {
    var databaseMaintenance: DatabaseMaintenance? { nil }
    let bookInsertions = BookInsertions()
    let readerWrites = ReaderWriteQueue()
    let pickerWrites = RandomPickerWrites()

    func addReadingTime(_ entries: [ReadingTimeEntry]) async throws {}
    func fetchReadingStatistics() async throws -> ReadingStatistics { ReadingStatistics(daily: [:], ranking: []) }
    func clearReadingStatistics() async throws {}

    func fetchGroupCounts() async throws -> LibraryCounts { LibraryCounts(ungrouped: 1) }

    func fetchShelf(scope: LibraryScope, sortOrder: LibrarySettings.SortOrder, includeLatest: Bool) async throws -> ShelfSnapshot {
        let books = try await fetchBooks(scope: scope, sortOrder: sortOrder)
        return ShelfSnapshot(scope: scope, sortOrder: sortOrder, books: books, groups: [],
                             counts: try await fetchGroupCounts(), latestBook: nil)
    }

    static let sampleBookID = UUID(uuidString: "4D52E7FE-A7ED-41F1-8C49-55C3E22B6B48") ?? UUID()
    static let sampleTagID = UUID(uuidString: "2F1E4B06-89A2-45A3-A088-96F005EAE2D9") ?? UUID()
    static let sampleText = "这是一段阅读器预览文本。\n\nPhase 2 已接入按章节读取、分页、点击热区和阅读进度恢复。\n\nPhase 3 会继续加入平移翻页、滚动阅读、目录跳转和阅读设置。"

    func fetchBooks(
        scope: LibraryScope,
        sortOrder: LibrarySettings.SortOrder
    ) async throws -> [Book] {
        let books = [
            Book(
                id: Self.sampleBookID,
                title: "示例小说",
                author: nil,
                intro: nil,
                fileName: "sample.txt",
                fileSize: 1_024,
                encoding: "utf-8",
                wordCount: 480,
                importedAt: Date(),
                lastReadAt: nil,
                groupID: nil,
                progressPercentage: 0,
                contentHash: nil,
                sourcePath: "Books/\(Self.sampleBookID.uuidString.lowercased())/content.txt"
            )
        ]

        switch scope {
        case .all, .ungrouped:
            return books
        case .favorites:
            return []
        case .group:
            return []
        case let .tag(id):
            return id == Self.sampleTagID ? books : []
        }
    }

    func searchBooks(
        keyword: String,
        sortOrder: LibrarySettings.SortOrder
    ) async throws -> [Book] {
        let search = BookTitleSearch(keyword: keyword)
        return try await fetchBooks(scope: .all, sortOrder: sortOrder)
            .filter { search.matches($0.title) }
    }

    func fetchBooksMissingContentHash() async throws -> [Book] { [] }
    @discardableResult func saveBookContentHash(id: UUID, contentHash: String) async throws -> Bool { false }

    func findBook(contentHash: String) async throws -> Book? {
        nil
    }

    func fetchSearchHistory() async throws -> [SearchHistoryItem] {
        []
    }

    func saveSearchKeyword(_ keyword: String) async throws {}

    func clearSearchHistory() async throws {}

    func fetchTagsWithUsage() async throws -> [BookTagUsage] {
        [
            BookTagUsage(
                tag: BookTag(
                    id: Self.sampleTagID,
                    name: NSLocalizedString("tags.preview.favorite", comment: ""),
                    createdAt: Date()
                ),
                bookCount: 1
            )
        ]
    }

    func fetchTags(bookID: UUID) async throws -> [BookTag] {
        guard bookID == Self.sampleBookID else {
            return []
        }

        return [
            BookTag(
                id: Self.sampleTagID,
                name: NSLocalizedString("tags.preview.favorite", comment: ""),
                createdAt: Date()
            )
        ]
    }

    func createTag(name: String) async throws -> (tag: BookTag, created: Bool) {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (BookTag(
            id: UUID(),
            name: trimmedName.isEmpty ? NSLocalizedString("tags.untitled", comment: "") : trimmedName,
            createdAt: Date()
        ), true)
    }

    func renameTag(id: UUID, name: String) async throws {}

    func deleteTag(id: UUID) async throws {}

    func fetchGroups() async throws -> [BookGroup] {
        []
    }

    func createGroup(name: String) async throws -> BookGroup {
        BookGroup(id: UUID(), name: try BookGroup.validatedName(name), sortOrder: 0)
    }

    func renameGroup(id: UUID, name: String) async throws { _ = try BookGroup.validatedName(name) }

    func deleteGroup(id: UUID) async throws {}

    func reorderGroups(ids: [UUID]) async throws {}

    func moveBooks(ids: Set<UUID>, to groupID: UUID?) async throws {}

    func setBookPinned(id: UUID, isPinned: Bool) async throws {}

    func fetchFavoriteDate(bookID: UUID) async throws -> Date? {
        try await fetchBooks(scope: .all, sortOrder: .lastReadAt).first { $0.id == bookID }?.favoriteAt
    }

    func setBookFavorite(id: UUID, isFavorite: Bool) async throws -> Book {
        var book = try await fetchBooks(scope: .all, sortOrder: .lastReadAt)
            .first { $0.id == id } ?? Book(
                id: id,
                title: NSLocalizedString("library.untitledBook", comment: ""),
                author: nil,
                intro: nil,
                fileName: "sample.txt",
                fileSize: 0,
                encoding: "utf-8",
                wordCount: 0,
                importedAt: Date(),
                lastReadAt: nil,
                groupID: nil,
                progressPercentage: 0,
                contentHash: nil,
                sourcePath: "Books/\(id.uuidString.lowercased())/content.txt"
            )
        book.favoriteAt = isFavorite ? Date() : nil
        return book
    }

    func updateBookDetails(
        id: UUID,
        title: String,
        author: String?,
        intro: String?,
        tagIDs _: Set<UUID>?
    ) async throws -> Book {
        var book = try await fetchBooks(scope: .all, sortOrder: .lastReadAt)
            .first { $0.id == id } ?? Book(
                id: id,
                title: title,
                author: nil,
                intro: nil,
                fileName: "sample.txt",
                fileSize: 0,
                encoding: "utf-8",
                wordCount: 0,
                importedAt: Date(),
                lastReadAt: nil,
                groupID: nil,
                progressPercentage: 0,
                contentHash: nil,
                sourcePath: "Books/\(id.uuidString.lowercased())/content.txt"
            )
        book.title = title
        book.author = author
        book.intro = intro
        return book
    }

    func fetchChapters(bookID: UUID) async throws -> [Chapter] {
        [
            Chapter(
                id: UUID(),
                bookID: bookID,
                title: NSLocalizedString("reader.preview.chapter.title", comment: ""),
                startOffset: 0,
                endOffset: Self.sampleText.utf8.count,
                sortOrder: 0,
                source: .pseudo
            )
        ]
    }

    func fetchBookmarks(bookID: UUID) async throws -> [Bookmark] {
        []
    }

    func createBookmark(
        bookID: UUID,
        chapterID: UUID?,
        offset: Int,
        replacementOffset: Int = 0,
        preview: String
    ) async throws -> Bookmark {
        Bookmark(
            id: UUID(),
            bookID: bookID,
            chapterID: chapterID,
            offset: offset,
            replacementOffset: replacementOffset,
            preview: preview,
            createdAt: Date()
        )
    }

    func deleteBookmark(id: UUID) async throws {}

    func fetchFilterRules(bookID: UUID) async throws -> [TextFilterRule] {
        []
    }

    func createFilterRule(
        bookID: UUID,
        source: String,
        replacement: String?
    ) async throws -> TextFilterRule {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else {
            throw LibraryRepositoryError.emptyFilterSource
        }

        return TextFilterRule(
            id: UUID(),
            bookID: bookID,
            source: source,
            replacement: replacement,
            createdAt: Date()
        )
    }

    func updateFilterRule(
        id: UUID,
        source: String,
        replacement: String?
    ) async throws -> TextFilterRule {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else {
            throw LibraryRepositoryError.emptyFilterSource
        }

        return TextFilterRule(
            id: id,
            bookID: Self.sampleBookID,
            source: source,
            replacement: replacement,
            createdAt: Date()
        )
    }

    func deleteFilterRule(id: UUID) async throws {}

    func fetchReadingProgress(bookID: UUID) async throws -> ReadingProgress? {
        ReadingProgress(
            bookID: bookID,
            chapterID: nil,
            chapterOffset: 0,
            globalProgress: 0
        )
    }

    func saveReadingProgress(_ progress: ReadingProgress, openedAt: Date? = nil) async throws {}

    func fetchReadingHistory(limit: Int, before: ReadingHistoryItem? = nil) async throws -> [ReadingHistoryItem] {
        guard limit > 0, before == nil else {
            return []
        }

        let books = try await fetchBooks(scope: .all, sortOrder: .lastReadAt)
        return books.prefix(limit).map { book in
            ReadingHistoryItem(
                id: book.id,
                book: book,
                chapterTitle: NSLocalizedString("reader.preview.chapter.title", comment: ""),
                offset: 0,
                readAt: book.importedAt
            )
        }
    }

    func clearReadingHistory() async throws {}

    func deleteReadingHistory(bookID: UUID) async throws {}

    func fetchLibrarySettings() async throws -> LibrarySettings {
        .default
    }

    func saveLibrarySettings(_ settings: LibrarySettings) async throws {}

    func fetchRandomPickerState() async throws -> RandomPickerState {
        .default
    }

    func saveRandomPickerState(_ state: RandomPickerState) async throws {}

    func fetchReaderSettings() async throws -> ReaderSettings {
        .default
    }

    func saveReaderSettings(_ settings: ReaderSettings) async throws {}


    func insertImportedBook(_ draft: ImportedBookDraft) async throws -> Book {
        Book(
            id: draft.id,
            title: draft.title,
            author: draft.author,
            intro: draft.intro,
            fileName: draft.fileName,
            fileSize: draft.fileSize,
            encoding: draft.encoding,
            wordCount: draft.wordCount,
            importedAt: draft.importedAt,
            lastReadAt: nil,
            groupID: nil,
            progressPercentage: 0,
            contentHash: draft.contentHash,
            sourcePath: draft.sourcePath
        )
    }

    func deleteBooks(ids: Set<UUID>, scope: LibraryScope) async throws {
    }
}
