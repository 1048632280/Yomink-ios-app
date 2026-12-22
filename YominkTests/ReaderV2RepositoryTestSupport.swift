import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink


actor ModuleReviewGate {
    private(set) var entered = false
    private(set) var entries = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        entries += 1
        entered = true
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

struct ModuleReviewRepository: LibraryRepository {
    let base: any LibraryRepository
    func addReadingTime(_ entries: [ReadingTimeEntry]) async throws { try await base.addReadingTime(entries) }
    func fetchReadingStatistics() async throws -> ReadingStatistics { try await base.fetchReadingStatistics() }
    func clearReadingStatistics() async throws { try await base.clearReadingStatistics() }

    var searchRequests: BookSearchRequests? = nil
    var delayedSearchKeyword: String? = nil
    var bookSearchGate: ModuleReviewGate? = nil
    var searchHistoryGate: ModuleReviewGate? = nil
    var failsSearchHistorySave = false
    var groupReadAttempts: StartupSettingsReads? = nil
    var groupOrderGate: ModuleReviewGate? = nil
    var groupOrderAttempts: StartupSettingsReads? = nil
    var groupWriteEvents: GroupWriteEvents? = nil
    var bookmarkCreateGate: ModuleReviewGate? = nil
    var bookmarkReadGate: ModuleReviewGate? = nil
    var bookmarkReadAttempts: TagLoadAttempts? = nil
    var filterDeleteGate: ModuleReviewGate? = nil
    var failedFilterDeletionID: UUID? = nil
    var failedBookmarkDeletionID: UUID? = nil
    var bookmarkFailureGate: ModuleReviewGate? = nil
    var bookDetailsSaveGate: ModuleReviewGate? = nil
    var tagsGate: ModuleReviewGate? = nil
    var tagLoadAttempts: TagLoadAttempts? = nil
    var tagCatalogSnapshotGate: ModuleReviewGate? = nil
    var tagCreateGate: ModuleReviewGate? = nil
    var moveGate: ModuleReviewGate? = nil
    var favoriteGate: ModuleReviewGate? = nil
    var deletionGate: ModuleReviewGate? = nil
    var pickerSaveGate: ModuleReviewGate? = nil
    var pickerSaveAttempts: StartupSettingsReads? = nil
    var pickerReadAttempts: StartupSettingsReads? = nil
    var pickerReadGate: ModuleReviewGate? = nil
    var settingsReadGate: ModuleReviewGate? = nil
    var settingsSaveGate: ModuleReviewGate? = nil
    var settingsReads: StartupSettingsReads? = nil
    var bookReads: LibraryBookReads? = nil
    var storageReadGate: ModuleReviewGate? = nil
    var storageReadAttempts: StartupSettingsReads? = nil
    var librarySettingsWrites: LibrarySettingsWrites? = nil
    var failedLibraryAppearance: LibrarySettings.Appearance? = nil
    var readerSettingsReadGate: ModuleReviewGate? = nil
    var readerSettingsReads: StartupSettingsReads? = nil
    var progressSaveGate: ModuleReviewGate? = nil
    var historyDeleteGate: ModuleReviewGate? = nil
    var historyReads: StartupSettingsReads? = nil
    var historyReadGate: ModuleReviewGate? = nil
    var historyRecoveryGate: ModuleReviewGate? = nil
    var historyAppendGate: ModuleReviewGate? = nil
    var cancelsHistoryRead = false
    var historyClearGate: ModuleReviewGate? = nil
    var historyClearCalls: StartupSettingsReads? = nil
    var historyDeleteCalls: StartupSettingsReads? = nil
    var failsHistoryDelete = false
    var readerSettingsSaveGate: ModuleReviewGate? = nil
    var importInsertGate: ModuleReviewGate? = nil
    var gatedImportFileName: String? = nil
    var missingHashGate: ModuleReviewGate? = nil
    var missingHashReads: ImportHashReads? = nil
    var duplicateLookupGate: ModuleReviewGate? = nil

    var databaseMaintenance: DatabaseMaintenance? { base.databaseMaintenance }
    var bookInsertions: BookInsertions { base.bookInsertions }
    var readerWrites: ReaderWriteQueue { base.readerWrites }
    var pickerWrites: RandomPickerWrites { base.pickerWrites }
    var searchState: LibrarySearchState { base.searchState }

    func fetchGroupCounts() async throws -> LibraryCounts {
        try await groupReadAttempts?.read()
        return try await base.fetchGroupCounts()
    }

    func fetchShelf(scope: LibraryScope, sortOrder: LibrarySettings.SortOrder, includeLatest: Bool) async throws -> ShelfSnapshot {
        await bookReads?.record(sortOrder)
        try await groupReadAttempts?.read()
        try await storageReadAttempts?.read()
        let snapshot = try await base.fetchShelf(scope: scope, sortOrder: sortOrder, includeLatest: includeLatest)
        if let storageReadGate {
            let attempt = await storageReadAttempts?.count
            if attempt == nil || attempt == 1 { await storageReadGate.wait() }
        }
        return snapshot
    }

    func fetchBooks(scope: LibraryScope, sortOrder: LibrarySettings.SortOrder) async throws -> [Book] {
        if let bookReads { await bookReads.record(sortOrder) }
        if let storageReadAttempts { try await storageReadAttempts.read() }
        let books = try await base.fetchBooks(scope: scope, sortOrder: sortOrder)
        if let storageReadGate {
            if let storageReadAttempts {
                let attempt = await storageReadAttempts.count
                if attempt == 1 { await storageReadGate.wait() }
            } else { await storageReadGate.wait() }
        }
        return books
    }

    func fetchBooksMissingContentHash(ids: [UUID]?) async throws -> [ImportHashCandidate] {
        if let missingHashGate { await missingHashGate.wait() }
        let rows = try await base.fetchBooksMissingContentHash(ids: ids)
        await missingHashReads?.record(rows.count)
        return rows
    }
    @discardableResult func saveBookContentHash(id: UUID, contentHash: String) async throws -> Bool {
        try await base.saveBookContentHash(id: id, contentHash: contentHash)
    }

    func findBook(contentHash: String) async throws -> Book? {
        let book = try await base.findBook(contentHash: contentHash)
        if book != nil { await duplicateLookupGate?.wait() }
        return book
    }

    func searchBooks(keyword: String, sortOrder: LibrarySettings.SortOrder) async throws -> [Book] {
        if let searchRequests { await searchRequests.record(keyword) }
        if keyword == delayedSearchKeyword, let bookSearchGate { await bookSearchGate.wait() }
        return try await base.searchBooks(keyword: keyword, sortOrder: sortOrder)
    }

    func fetchSearchHistory() async throws -> [SearchHistoryItem] {
        return try await base.fetchSearchHistory()
    }

    func saveSearchKeyword(_ keyword: String) async throws {
        if let searchHistoryGate { await searchHistoryGate.wait() }
        if failsSearchHistorySave { throw NSError(domain: "搜索历史保存测试", code: 1) }
        try await base.saveSearchKeyword(keyword)
    }

    func clearSearchHistory() async throws {
        try await base.clearSearchHistory()
    }

    func fetchTagsWithUsage() async throws -> [BookTagUsage] {
        let snapshot = try await base.fetchTagsWithUsage()
        if let tagCatalogSnapshotGate { await tagCatalogSnapshotGate.wait() }
        return snapshot
    }

    func fetchTags(bookID: UUID) async throws -> [BookTag] {
        if let tagsGate { await tagsGate.wait() }
        if let tagLoadAttempts { try await tagLoadAttempts.read() }
        return try await base.fetchTags(bookID: bookID)
    }

    func createTag(name: String) async throws -> (tag: BookTag, created: Bool) {
        if let tagCreateGate { await tagCreateGate.wait() }
        return try await base.createTag(name: name)
    }

    func renameTag(id: UUID, name: String) async throws {
        try await base.renameTag(id: id, name: name)
    }

    func deleteTag(id: UUID) async throws {
        try await base.deleteTag(id: id)
    }

    func fetchGroups() async throws -> [BookGroup] {
        if let groupReadAttempts { try await groupReadAttempts.read() }
        return try await base.fetchGroups()
    }

    func createGroup(name: String) async throws -> BookGroup {
        if let groupWriteEvents { await groupWriteEvents.record("create") }
        return try await base.createGroup(name: name)
    }

    func renameGroup(id: UUID, name: String) async throws {
        if let groupWriteEvents { await groupWriteEvents.record("rename") }
        try await base.renameGroup(id: id, name: name)
    }

    func deleteGroup(id: UUID) async throws {
        if let groupWriteEvents { await groupWriteEvents.record("delete") }
        try await base.deleteGroup(id: id)
    }

    func reorderGroups(ids: [UUID]) async throws {
        if let groupWriteEvents { await groupWriteEvents.record("reorder") }
        if let groupOrderGate { await groupOrderGate.wait() }
        if let groupOrderAttempts { try await groupOrderAttempts.read() }
        try await base.reorderGroups(ids: ids)
    }

    func moveBooks(ids: Set<UUID>, to groupID: UUID?) async throws {
        if let moveGate { await moveGate.wait() }
        try await base.moveBooks(ids: ids, to: groupID)
    }

    func setBookPinned(id: UUID, isPinned: Bool) async throws {
        try await base.setBookPinned(id: id, isPinned: isPinned)
    }

    func fetchFavoriteDate(bookID: UUID) async throws -> Date? {
        try await base.fetchFavoriteDate(bookID: bookID)
    }

    func setBookFavorite(id: UUID, isFavorite: Bool) async throws -> Date? {
        if let favoriteGate { await favoriteGate.wait() }
        return try await base.setBookFavorite(id: id, isFavorite: isFavorite)
    }

    func updateBookDetails(id: UUID, title: String, author: String?, intro: String?, tagIDs: Set<UUID>?) async throws -> Book {
        if let bookDetailsSaveGate { await bookDetailsSaveGate.wait() }
        return try await base.updateBookDetails(id: id, title: title, author: author, intro: intro, tagIDs: tagIDs)
    }

    func fetchChapters(bookID: UUID) async throws -> [Chapter] {
        return try await base.fetchChapters(bookID: bookID)
    }

    func fetchBookmarks(bookID: UUID) async throws -> [Bookmark] {
        if let bookmarkReadGate { await bookmarkReadGate.wait() }
        if let bookmarkReadAttempts { try await bookmarkReadAttempts.read() }
        return try await base.fetchBookmarks(bookID: bookID)
    }

    func createBookmark(bookID: UUID, chapterID: UUID?, offset: Int, replacementOffset: Int, preview: String) async throws -> Bookmark {
        await bookmarkCreateGate?.wait()
        try Task.checkCancellation()
        return try await base.createBookmark(bookID: bookID, chapterID: chapterID, offset: offset, replacementOffset: replacementOffset, preview: preview)
    }

    func deleteBookmark(id: UUID) async throws {
        if id == failedBookmarkDeletionID {
            if let bookmarkFailureGate { await bookmarkFailureGate.wait() }
            throw NSError(domain: "书签删除测试", code: 1)
        }
        try await base.deleteBookmark(id: id)
    }

    func fetchFilterRules(bookID: UUID) async throws -> [TextFilterRule] {
        return try await base.fetchFilterRules(bookID: bookID)
    }

    func createFilterRule(bookID: UUID, source: String, replacement: String?) async throws -> TextFilterRule {
        return try await base.createFilterRule(bookID: bookID, source: source, replacement: replacement)
    }

    func updateFilterRule(id: UUID, source: String, replacement: String?) async throws -> TextFilterRule {
        return try await base.updateFilterRule(id: id, source: source, replacement: replacement)
    }

    func deleteFilterRule(id: UUID) async throws {
        if let filterDeleteGate { await filterDeleteGate.wait() }
        if id == failedFilterDeletionID { throw NSError(domain: "过滤删除测试", code: 1) }
        try await base.deleteFilterRule(id: id)
    }

    func fetchReadingProgress(bookID: UUID) async throws -> ReadingProgress? {
        return try await base.fetchReadingProgress(bookID: bookID)
    }

    func saveReadingProgress(_ progress: ReadingProgress, openedAt: Date? = nil) async throws {
        if let progressSaveGate { await progressSaveGate.wait() }
        try await base.saveReadingProgress(progress, openedAt: openedAt)
    }

    func fetchReadingHistory(limit: Int, before: ReadingHistoryItem?) async throws -> [ReadingHistoryItem] {
        if let historyReadGate { await historyReadGate.wait() }
        if let historyReads {
            try await historyReads.read()
            if await historyReads.count == 2 { await historyRecoveryGate?.wait() }
        }
        if cancelsHistoryRead { throw CancellationError() }
        let items = try await base.fetchReadingHistory(limit: limit, before: before)
        if before != nil, let historyAppendGate { await historyAppendGate.wait() }
        return items
    }

    func deleteReadingHistory(id: UUID) async throws -> Bool {
        if let historyDeleteCalls { try await historyDeleteCalls.read() }
        if let historyDeleteGate { await historyDeleteGate.wait() }
        if failsHistoryDelete { throw NSError(domain: "测试足迹删除失败", code: 1) }
        return try await base.deleteReadingHistory(id: id)
    }

    func clearReadingHistory() async throws {
        if let historyClearCalls { try await historyClearCalls.read() }
        if let historyClearGate { await historyClearGate.wait() }
        try await base.clearReadingHistory()
    }

    func fetchLibrarySettings() async throws -> LibrarySettings {
        if let settingsReads { try await settingsReads.read() }
        let value = try await base.fetchLibrarySettings()
        if let settingsReadGate { await settingsReadGate.wait() }
        return value
    }

    func saveLibrarySettings(_ settings: LibrarySettings) async throws {
        if let settingsSaveGate { await settingsSaveGate.wait() }
        if settings.appearance == failedLibraryAppearance { throw NSError(domain: "书架外观保存测试", code: 1) }
        try await base.saveLibrarySettings(settings)
        if let librarySettingsWrites { await librarySettingsWrites.record() }
    }

    func fetchRandomPickerState() async throws -> RandomPickerState {
        if let pickerReadGate { await pickerReadGate.wait() }
        if let pickerReadAttempts { try await pickerReadAttempts.read() }
        return try await base.fetchRandomPickerState()
    }

    func saveRandomPickerState(_ state: RandomPickerState) async throws {
        if let pickerSaveGate { await pickerSaveGate.wait() }
        try await pickerSaveAttempts?.read()
        try await base.saveRandomPickerState(state)
    }

    func fetchReaderSettings() async throws -> ReaderSettings {
        await readerSettingsReadGate?.wait()
        if let readerSettingsReads { try await readerSettingsReads.read() }
        return try await base.fetchReaderSettings()
    }

    func saveReaderSettings(_ settings: ReaderSettings) async throws {
        if let readerSettingsSaveGate { await readerSettingsSaveGate.wait() }
        try await base.saveReaderSettings(settings)
    }


    func insertImportedBook(_ draft: ImportedBookDraft) async throws -> Book {
        if draft.fileName == gatedImportFileName, let importInsertGate {
            await importInsertGate.wait()
            try Task.checkCancellation()
        }
        return try await base.insertImportedBook(draft)
    }

    func deleteBooks(ids: Set<UUID>, scope: LibraryScope) async throws {
        if let deletionGate { await deletionGate.wait() }
        try Task.checkCancellation()
        try await base.deleteBooks(ids: ids, scope: scope)
    }
}

actor ImportHashReads {
    private(set) var rowCounts: [Int] = []
    func record(_ count: Int) { rowCounts.append(count) }
}

actor StartupSettingsReads {
    private(set) var count = 0
    private var failNext: Bool
    init(failsFirst: Bool = false) { failNext = failsFirst }
    func failNextRead() { failNext = true }
    func read() throws {
        count += 1
        if failNext {
            failNext = false
            throw NSError(domain: "启动读取测试", code: 1)
        }
    }
}

actor TagLoadAttempts {
    private var count = 0
    func read() throws {
        count += 1
        if count == 1 { throw NSError(domain: "标签读取测试", code: 1) }
    }
}

actor LibraryBookReads {
    private(set) var sorts: [LibrarySettings.SortOrder] = []
    func record(_ sort: LibrarySettings.SortOrder) { sorts.append(sort) }
}

actor LibrarySettingsWrites {
    private(set) var count = 0
    func record() { count += 1 }
}

actor GroupWriteEvents {
    private(set) var values: [String] = []
    func record(_ value: String) { values.append(value) }
}

actor BookSearchRequests {
    private(set) var values: [String] = []
    func record(_ value: String) { values.append(value) }
}

extension ImportService {
    @discardableResult
    func importFixture(
        from url: URL, metadata: ImportBookMetadata? = nil,
        targetGroupID: UUID? = nil, tagIDs: Set<UUID> = []
    ) async throws -> Book {
        switch try await importBookCheckingDuplicate(from: url, metadata: metadata, targetGroupID: targetGroupID, tagIDs: tagIDs) {
        case .imported(let book), .restored(let book): return book
        case .duplicate(let book): throw LibraryRepositoryError.duplicateBookContent(book)
        }
    }
}

extension ReadingRepository {
    func markBookOpened(id: UUID, at date: Date) async throws {
        let progress = try await fetchReadingProgress(bookID: id)
            ?? ReadingProgress(bookID: id, chapterID: nil, chapterOffset: 0, globalProgress: 0)
        try await saveReadingProgress(progress, openedAt: date)
    }
}
