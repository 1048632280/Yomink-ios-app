import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class LibraryViewModel: ObservableObject {
    @Published var books: [Book] = []
    @Published var allBooks: [Book] = []
    @Published var groups: [BookGroup] = []
    @Published var settings = LibrarySettings.default
    @Published private(set) var hasLoadedInitialData = false
    @Published private(set) var initialLoadError: String?
    @Published var selectedBookIDs: Set<UUID> = []
    @Published var isSelectionMode = false
    @Published var isImporting = false
    @Published private(set) var isCancellingImport = false
    @Published private(set) var isExporting = false
    @Published private(set) var isMutating = false

    var isBusy: Bool { isMutating || isExporting || isImporting }
    @Published var importErrorTitle: LocalizedStringKey = "library.error.title"
    @Published var importErrorMessage: String?
    @Published var importPreview: ImportBookPreview?
    @Published private(set) var importTargetGroupID: UUID?
    @Published var batchImportProgress: ImportBatchProgress?
    private var currentImportTask: Task<Void, Never>?
    private var loadGeneration = 0
    private(set) var currentScope: LibraryScope = .all
    private var settingsSaveTask: Task<Void, Never>?
    private var settingsSaveGeneration = 0
    private var persistedSettings = LibrarySettings.default
    private var loadedSortOrder: LibrarySettings.SortOrder?

    var isSelecting: Bool {
        isSelectionMode
    }

    var hasFavoriteBooks: Bool {
        allBooks.contains(where: \.isFavorite)
    }

    var selectionCountText: String {
        String(
            format: NSLocalizedString("library.selection.count", comment: ""),
            selectedBookIDs.count
        )
    }

    var importProgressStatusText: String {
        guard let progress = batchImportProgress else {
            return NSLocalizedString("import.progress.message", comment: "")
        }

        switch progress.phase {
        case .scanning:
            return NSLocalizedString("import.batch.scanning", comment: "")
        case .downloading:
            return NSLocalizedString("import.batch.downloading.prefix", comment: "")
        case .importing:
            return NSLocalizedString("import.batch.progress.prefix", comment: "")
        }
    }

    var importProgressCountText: String? {
        guard let progress = batchImportProgress,
              progress.phase != .scanning,
              progress.totalCount > 0 else {
            return nil
        }
        return "\(importProgressDisplayCount)/\(progress.totalCount)"
    }

    private var importProgressDisplayCount: Int {
        guard let progress = batchImportProgress else {
            return 0
        }

        switch progress.phase {
        case .scanning:
            return progress.processedCount
        case .downloading:
            return min(progress.processedCount + 1, progress.totalCount)
        case .importing:
            return min(
                progress.processedCount + (progress.currentFileName == nil ? 0 : 1),
                progress.totalCount
            )
        }
    }

    private func bootstrap(
        repository: any LibraryRepository,
        scope: LibraryScope
    ) async {
        currentScope = scope
        guard !isImporting else {
            return
        }

        let generation = nextLoadGeneration()
        let settingsGeneration = settingsSaveGeneration
        initialLoadError = nil
        do {
            async let fetchedSettings = repository.fetchLibrarySettings()
            async let fetchedGroups = repository.fetchGroups()
            let storedSettings = try await fetchedSettings
            let settings = settingsSaveGeneration == 0 ? storedSettings : self.settings
            async let fetchedAllBooks = repository.fetchBooks(
                scope: .all,
                sortOrder: settings.sortOrder
            )
            async let fetchedBooks = repository.fetchBooks(
                scope: scope,
                sortOrder: settings.sortOrder
            )
            let groups = try await fetchedGroups
            let allBooks = try await fetchedAllBooks
            let books = try await fetchedBooks
            guard !Task.isCancelled, currentScope == scope, isCurrentLoadGeneration(generation) else {
                return
            }
            // 设置读取开始后，用户的新选择优先于数据库旧快照。
            if settingsSaveGeneration == settingsGeneration, settingsGeneration == 0 {
                self.settings = settings
                self.persistedSettings = settings
            }
            self.groups = groups
            self.allBooks = allBooks
            self.books = books
            self.loadedSortOrder = settings.sortOrder
            self.hasLoadedInitialData = true
            pruneSelection()
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, currentScope == scope, isCurrentLoadGeneration(generation) else {
                return
            }
            initialLoadError = error.localizedDescription
        }
    }

    func loadBooks(
        repository: any LibraryRepository,
        scope: LibraryScope
    ) async {
        guard hasLoadedInitialData else {
            await bootstrap(repository: repository, scope: scope)
            return
        }
        currentScope = scope
        guard !isImporting else {
            return
        }

        let generation = nextLoadGeneration()
        let sortOrder = settings.sortOrder
        do {
            async let fetchedGroups = repository.fetchGroups()
            async let fetchedAllBooks = repository.fetchBooks(
                scope: .all,
                sortOrder: sortOrder
            )
            async let fetchedBooks = repository.fetchBooks(
                scope: scope,
                sortOrder: sortOrder
            )
            let groups = try await fetchedGroups
            let allBooks = try await fetchedAllBooks
            let books = try await fetchedBooks
            guard !Task.isCancelled, currentScope == scope, isCurrentLoadGeneration(generation) else {
                return
            }
            self.groups = groups
            self.allBooks = allBooks
            self.books = books
            self.loadedSortOrder = sortOrder
            self.hasLoadedInitialData = true
            pruneSelection()
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, currentScope == scope, isCurrentLoadGeneration(generation) else {
                return
            }
            hasLoadedInitialData = true
            showError(error, title: "library.error.title")
        }
    }

    private func reloadCurrentBooks(repository: any LibraryRepository) async {
        await loadBooks(repository: repository, scope: currentScope)
    }

    func handleImportResult(
        _ result: Result<[URL], Error>,
        importService: ImportService,
        targetGroupID: UUID?
    ) {
        guard !isImporting else {
            return
        }

        switch result {
        case let .success(urls):
            guard let url = urls.first else {
                return
            }
            _ = prepareImportPreview(
                from: url,
                importService: importService,
                targetGroupID: targetGroupID
            )
        case let .failure(error):
            showError(error, title: "import.error.title")
        }
    }

    func handleBatchImportResult(
        _ result: Result<[URL], Error>,
        importService: ImportService,
        targetGroupID: UUID?,
        onCompleted: @escaping () -> Void
    ) {
        guard !isImporting else {
            return
        }

        switch result {
        case let .success(urls):
            guard let url = urls.first else {
                return
            }
            startBatchImport(
                in: url,
                importService: importService,
                targetGroupID: targetGroupID,
                onCompleted: onCompleted
            )
        case let .failure(error):
            showError(error, title: "import.error.title")
        }
    }

    func loadIfNeededAfterPickerDismissal(
        repository: any LibraryRepository,
        scope: LibraryScope
    ) {
        guard !isImporting else {
            return
        }

        Task {
            await loadBooks(repository: repository, scope: scope)
        }
    }

    func beginSelection(with bookID: UUID) {
        guard !isBusy, !isSelectionMode else { return }
        isSelectionMode = true
        selectedBookIDs = [bookID]
    }

    func toggleSelection(for bookID: UUID) {
        guard !isBusy else { return }
        if selectedBookIDs.contains(bookID) {
            selectedBookIDs.remove(bookID)
        } else {
            selectedBookIDs.insert(bookID)
        }
    }

    func invertSelection() {
        guard !isBusy else { return }
        isSelectionMode = true
        let visibleIDs = Set(books.map(\.id))
        selectedBookIDs = visibleIDs.subtracting(selectedBookIDs)
    }

    func exitSelection() {
        isSelectionMode = false
        selectedBookIDs.removeAll()
    }

    func updateLibrarySettings(
        _ settings: LibrarySettings,
        repository: any LibraryRepository
    ) {
        let previousSettings = self.settings
        guard settings != previousSettings else {
            return
        }

        self.settings = settings
        settingsSaveGeneration += 1
        let generation = settingsSaveGeneration
        let previousSaveTask = settingsSaveTask
        settingsSaveTask = Task {
            if let previousSaveTask {
                await previousSaveTask.value
            }
            do {
                try Task.checkCancellation()
                try await repository.saveLibrarySettings(settings)
                persistedSettings = settings
                try Task.checkCancellation()
                guard isCurrentSettingsSaveGeneration(generation) else {
                    return
                }
                // 比较列表实际采用的排序，连续保存外观等设置也不会漏掉先前的排序变更。
                if loadedSortOrder != self.settings.sortOrder {
                    await reloadCurrentBooks(repository: repository)
                }
                if isCurrentSettingsSaveGeneration(generation) {
                    settingsSaveTask = nil
                }
            } catch is CancellationError {
            } catch {
                guard isCurrentSettingsSaveGeneration(generation) else {
                    return
                }
                if self.settings == settings {
                    self.settings = persistedSettings
                }
                settingsSaveTask = nil
                if loadedSortOrder != self.settings.sortOrder {
                    await reloadCurrentBooks(repository: repository)
                }
                showError(error, title: "settings.error.title")
            }
        }
    }

    func canMoveSelection(to groupID: UUID?) -> Bool {
        books.contains { selectedBookIDs.contains($0.id) && $0.groupID != groupID }
    }

    func moveSelectedBooks(
        to groupID: UUID?,
        repository: any LibraryRepository
    ) {
        let ids = Set(books.filter { selectedBookIDs.contains($0.id) && $0.groupID != groupID }.map(\.id))
        guard !isBusy, !ids.isEmpty else {
            return
        }

        isMutating = true
        Task {
            defer { isMutating = false }
            do {
                try await repository.moveBooks(ids: ids, to: groupID)
                await reloadCurrentBooks(repository: repository)
                exitSelection()
            } catch {
                showError(error, title: "library.move.error.title")
            }
        }
    }

    func toggleBookPin(_ book: Book, repository: any LibraryRepository) {
        guard !isBusy else { return }
        isMutating = true
        Task {
            defer { isMutating = false }
            do {
                try await repository.setBookPinned(id: book.id, isPinned: book.pinnedAt == nil)
                await reloadCurrentBooks(repository: repository)
            } catch {
                showError(error, title: "library.pin.error.title")
            }
        }
    }

    func setBookFavorite(
        id: UUID,
        isFavorite: Bool,
        repository: any LibraryRepository
    ) {
        guard !isBusy else { return }
        isMutating = true
        Task {
            defer { isMutating = false }
            do {
                _ = try await repository.setBookFavorite(id: id, isFavorite: isFavorite)
                await reloadCurrentBooks(repository: repository)
            } catch {
                showError(error, title: "library.favorite.error.title")
            }
        }
    }

    func deleteBooks(
        ids: Set<UUID>,
        repository: any LibraryRepository,
        fileStore: AppFileStore
    ) {
        let ids = ids.intersection(books.map(\.id))
        guard !isBusy, !ids.isEmpty else {
            return
        }

        isMutating = true
        Task {
            defer { isMutating = false }
            do {
                try await BookDeletionService.deleteBooks(
                    ids: Set(ids), fileStore: fileStore, repository: repository
                )
                exitSelection()
                await reloadCurrentBooks(repository: repository)
            } catch {
                showError(error, title: "library.delete.error.title")
            }
        }
    }

    func exportURLs(fileStore: AppFileStore) async throws -> BookExportService.ExportedFiles {
        guard !isBusy else { throw CancellationError() }
        isExporting = true
        defer { isExporting = false }
        let selectedBooks = books.filter { selectedBookIDs.contains($0.id) }
        return try await BookExportService.prepareExport(for: selectedBooks, fileStore: fileStore)
    }

    @discardableResult
    func prepareImportPreview(
        from url: URL,
        importService: ImportService,
        targetGroupID: UUID?,
        onFailure: @escaping () -> Void = {}
    ) -> Bool {
        guard !isImporting else {
            return false
        }

        isImporting = true
        importTargetGroupID = targetGroupID
        batchImportProgress = nil
        currentImportTask = Task {
            do {
                importPreview = try await importService.previewImport(from: url)
                try Task.checkCancellation()
                currentImportTask = nil
            } catch {
                if !Task.isCancelled {
                    showError(error, title: "import.error.title")
                    currentImportTask = nil
                    importTargetGroupID = nil
                    onFailure()
                }
            }
            isImporting = false
            if Task.isCancelled {
                currentImportTask = nil
            }
        }
        return true
    }

    func cancelBatchImport() {
        guard batchImportProgress != nil, !isCancellingImport else { return }
        isCancellingImport = true
        currentImportTask?.cancel()
    }

    private func startBatchImport(
        in directoryURL: URL,
        importService: ImportService,
        targetGroupID: UUID?,
        onCompleted: @escaping () -> Void
    ) {
        isImporting = true
        isCancellingImport = false
        clearError()
        batchImportProgress = ImportBatchProgress(
            phase: .scanning,
            processedCount: 0,
            totalCount: 0,
            currentFileName: nil
        )
        currentImportTask = Task {
            do {
                let summary = try await importService.importBooks(
                    in: directoryURL,
                    targetGroupID: targetGroupID
                ) { progress in
                    await MainActor.run {
                        if !self.isCancellingImport { self.batchImportProgress = progress }
                    }
                }
                batchImportProgress = nil
                isImporting = false
                isCancellingImport = false
                currentImportTask = nil
                showBatchImportResult(summary)
                onCompleted()
            } catch is CancellationError {
                batchImportProgress = nil
                isImporting = false
                isCancellingImport = false
                currentImportTask = nil
                onCompleted()
            } catch {
                batchImportProgress = nil
                isImporting = false
                isCancellingImport = false
                currentImportTask = nil
                onCompleted()
                showError(error, title: "import.error.title")
            }
        }
    }

    func showError(_ error: Error, title: LocalizedStringKey) {
        guard !(error is CancellationError) else {
            return
        }
        importErrorTitle = title
        importErrorMessage = error.localizedDescription
    }

    func showBatchImportResult(_ summary: ImportBatchSummary) {
        let message = ImportBatchResultMessage(summary: summary).message
        importErrorMessage = nil
        Task { @MainActor in
            await Task.yield()
            self.importErrorTitle = "import.batch.result.title"
            self.importErrorMessage = message
        }
    }

    func clearError() {
        importErrorMessage = nil
    }

    func clearImportPreview() {
        importPreview = nil
        importTargetGroupID = nil
    }

    private func pruneSelection() {
        let visibleIDs = Set(books.map(\.id))
        selectedBookIDs.formIntersection(visibleIDs)
    }

    private func nextLoadGeneration() -> Int {
        loadGeneration += 1
        return loadGeneration
    }

    private func isCurrentLoadGeneration(_ generation: Int) -> Bool {
        generation == loadGeneration
    }

    private func isCurrentSettingsSaveGeneration(_ generation: Int) -> Bool {
        generation == settingsSaveGeneration
    }
}

private struct ImportBatchResultMessage {
    let summary: ImportBatchSummary

    var message: String {
        var lines = [
            String(
                format: NSLocalizedString("import.batch.result.summary", comment: ""),
                summary.totalCount,
                summary.importedCount,
                summary.duplicateCount,
                summary.failedCount
            )
        ]

        if summary.totalCount == 0 {
            lines.append(NSLocalizedString("import.batch.result.empty", comment: ""))
        }

        if !summary.failures.isEmpty {
            let visibleFailures = summary.failures.prefix(5).map { failure in
                String(
                    format: NSLocalizedString("import.batch.result.failureLine", comment: ""),
                    failure.fileName,
                    failure.errorDescription
                )
            }
            lines.append("")
            lines.append(NSLocalizedString("import.batch.result.failures", comment: ""))
            lines.append(contentsOf: visibleFailures)

            let remainingCount = summary.failures.count - visibleFailures.count
            if remainingCount > 0 {
                lines.append(
                    String(
                        format: NSLocalizedString("import.batch.result.moreFailures", comment: ""),
                        remainingCount
                    )
                )
            }
        }

        return lines.joined(separator: "\n")
    }
}
