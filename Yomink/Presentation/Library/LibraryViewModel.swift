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
    @Published private(set) var batchImportProgress: ImportBatchProgress?
    @Published private(set) var batchImportFileName: String?
    @Published private(set) var isBatchImporting = false
    @Published private(set) var isBatchImportPaused = false
    @Published private(set) var showsBatchImportCard = false
    @Published private(set) var batchImportOutcome: LibraryBatchImportOutcome?
    @Published private(set) var batchRefreshRevision = 0
    private var currentImportTask: Task<Void, Never>?
    private var batchImportTask: Task<Void, Never>?
    private var batchExpirationTask: Task<Void, Never>?
    private var batchShelfPublishTask: Task<Void, Never>?
    private var batchJob: LibraryBatchImportJob?
    private var batchPauseRequested = false
    private var discardsBatchImportResult = false
    private var batchBackgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var batchBackgroundSessionID: UUID?
    private var batchNeedsShelfRefresh = false
    private var isShelfVisible = true
    private var isApplicationActive = true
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
        case .downloading, .importing:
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
        guard !isBatchImporting, !isImporting else {
            return
        }

        switch result {
        case let .success(urls):
            guard let url = urls.first else {
                return
            }
            // 在 picker 回调结束前取得访问范围，不能等待后台任务调度后再申请。
            let directoryAccess = ImportDirectoryAccess(url: url)
            startBatchImport(
                directoryAccess: directoryAccess,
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

        showsBatchImportCard = false
        isImporting = true
        importTargetGroupID = targetGroupID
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

    func presentBatchImportCard() {
        guard batchImportProgress != nil || batchImportOutcome != nil else { return }
        showsBatchImportCard = true
    }

    func minimizeBatchImport() { showsBatchImportCard = false }

    func dismissBatchImportOutcome() {
        guard !isBatchImporting else { return }
        showsBatchImportCard = false
        batchImportOutcome = nil
    }

    func setShelfVisible(_ visible: Bool) {
        isShelfVisible = visible
        if !visible {
            showsBatchImportCard = false
            batchShelfPublishTask?.cancel()
            batchShelfPublishTask = nil
        }
        if visible { publishBatchShelfChanges(immediately: true) }
    }

    private func publishBatchShelfChanges(immediately: Bool = false) {
        guard isShelfVisible, isApplicationActive, batchNeedsShelfRefresh else { return }
        if immediately {
            batchShelfPublishTask?.cancel()
            batchShelfPublishTask = nil
            batchNeedsShelfRefresh = false
            batchRefreshRevision += 1
            return
        }
        guard batchShelfPublishTask == nil else { return }
        // 合并快速连续提交，给系统布局动画留出完整一轮时间；数据库仍逐本提交。
        batchShelfPublishTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 400_000_000) } catch { return }
            guard let self else { return }
            self.batchShelfPublishTask = nil
            self.publishBatchShelfChanges(immediately: true)
        }
    }

    func cancelBatchImport() {
        guard isBatchImporting, !isCancellingImport else { return }
        isCancellingImport = true
        batchPauseRequested = false
        // 扫描还未进入逐本导入，取消后直接放弃，不留下取消汇总或顶部状态条。
        discardsBatchImportResult = batchImportProgress?.phase == .scanning
        if discardsBatchImportResult {
            showsBatchImportCard = false
            batchImportProgress = nil
        }
        if let task = batchImportTask { task.cancel() }
        else if let job = batchJob {
            batchImportTask = Task {
                let saved = await job.checkpoint.snapshot()
                finishBatchImport(job: job, outcome: LibraryBatchImportOutcome(summary: saved.summary, wasCancelled: true))
            }
        }
    }

    private func startBatchImport(
        directoryAccess: ImportDirectoryAccess, importService: ImportService, targetGroupID: UUID?, onCompleted: @escaping () -> Void
    ) {
        guard !isBatchImporting else { return }
        isBatchImporting = true
        isCancellingImport = false
        isBatchImportPaused = false
        batchPauseRequested = false
        discardsBatchImportResult = false
        batchImportOutcome = nil
        batchImportFileName = nil
        showsBatchImportCard = true
        batchImportProgress = ImportBatchProgress(phase: .scanning, processedCount: 0, totalCount: 0, currentFileName: nil)
        let job = LibraryBatchImportJob(directoryAccess: directoryAccess, service: importService,
            targetGroupID: targetGroupID, onCompleted: onCompleted)
        batchJob = job
        runBatchImport(job)
    }

    private func runBatchImport(_ job: LibraryBatchImportJob) {
        guard batchImportTask == nil, batchJob?.id == job.id else { return }
        isBatchImportPaused = false
        batchPauseRequested = false
        beginBatchBackgroundTask()
        batchImportTask = Task(priority: .utility) {
            do {
                let summary = try await job.service.importBooks(in: job.directoryAccess.url,
                    targetGroupID: job.targetGroupID, checkpoint: job.checkpoint) { progress in
                    await MainActor.run {
                        guard self.batchJob?.id == job.id, !self.isCancellingImport else { return }
                        let previousCount = self.batchImportProgress?.importedCount ?? 0
                        // 单本记账回调不带文件名，保留本批最近的书名，避免顶部闪回“正在导入”。
                        if progress.phase == .scanning { self.batchImportFileName = nil }
                        else if let name = progress.currentFileName { self.batchImportFileName = name }
                        self.batchImportProgress = progress
                        if progress.importedCount > previousCount {
                            self.batchNeedsShelfRefresh = true
                            self.publishBatchShelfChanges()
                        }
                    }
                }
                finishBatchImport(job: job, outcome: LibraryBatchImportOutcome(summary: summary))
            } catch is CancellationError {
                let saved = await job.checkpoint.snapshot()
                guard batchJob?.id == job.id else { return }
                batchImportTask = nil
                endBatchBackgroundTask()
                if batchPauseRequested, !isCancellingImport {
                    isBatchImportPaused = true
                    batchImportProgress = ImportBatchProgress(phase: saved.urls == nil ? .scanning : .importing, processedCount: saved.processedCount,
                        totalCount: saved.summary.totalCount, currentFileName: nil, importedCount: saved.summary.importedCount)
                    if isApplicationActive { resumeBatchImportIfNeeded() }
                } else {
                    finishBatchImport(job: job, outcome: LibraryBatchImportOutcome(summary: saved.summary, wasCancelled: true))
                }
            } catch {
                let saved = await job.checkpoint.snapshot()
                finishBatchImport(job: job, outcome: LibraryBatchImportOutcome(summary: saved.summary, errorMessage: error.localizedDescription))
            }
        }
    }

    private func finishBatchImport(job: LibraryBatchImportJob, outcome: LibraryBatchImportOutcome) {
        guard batchJob?.id == job.id else { return }
        batchShelfPublishTask?.cancel()
        batchShelfPublishTask = nil
        endBatchBackgroundTask()
        batchImportTask = nil
        batchJob = nil
        isBatchImporting = false
        isBatchImportPaused = false
        isCancellingImport = false
        batchPauseRequested = false
        batchImportProgress = nil
        batchImportFileName = nil
        let shouldDiscardResult = discardsBatchImportResult
            && outcome.summary.importedCount == 0
            && outcome.summary.duplicateCount == 0
            && outcome.summary.failedCount == 0
        discardsBatchImportResult = false
        batchImportOutcome = shouldDiscardResult ? nil : outcome
        if shouldDiscardResult { showsBatchImportCard = false }
        showsBatchImportCard = showsBatchImportCard && isShelfVisible
        // 即使扫描取消前已有书入库，也必须刷新书架并完成外层回调。
        batchNeedsShelfRefresh = true
        publishBatchShelfChanges(immediately: true)
        job.onCompleted()
    }

    private func beginBatchBackgroundTask() {
        guard batchBackgroundTask == .invalid else { return }
        let sessionID = UUID()
        batchBackgroundSessionID = sessionID
        batchBackgroundTask = UIApplication.shared.beginBackgroundTask(withName: "YominkBatchImport") { [weak self] in
            Task { @MainActor in
                guard let self, self.batchBackgroundSessionID == sessionID else { return }
                self.pauseBatchImportForBackgroundExpiration()
            }
        }
    }

    private func endBatchBackgroundTask() {
        batchExpirationTask?.cancel()
        batchExpirationTask = nil
        batchBackgroundSessionID = nil
        guard batchBackgroundTask != .invalid else { return }
        let identifier = batchBackgroundTask
        batchBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }

    func pauseBatchImportForBackgroundExpiration() {
        guard isBatchImporting else { endBatchBackgroundTask(); return }
        if !isCancellingImport { batchPauseRequested = true }
        // 等当前事务和取消清理退出后，由任务结束分支归还后台时间，不能带着文件锁挂起。
        batchImportTask?.cancel()
    }

    func batchImportWillResignActive() {
        // 控制中心等暂时失活只暂停刷新，不改变用户正在查看的弹窗。
        isApplicationActive = false
    }

    func batchImportDidEnterBackground() {
        batchImportWillResignActive()
        guard isBatchImporting else { return }
        if batchBackgroundTask == .invalid { pauseBatchImportForBackgroundExpiration(); return }
        let remaining = UIApplication.shared.backgroundTimeRemaining
        guard remaining.isFinite, remaining < 86_400 else { return }
        batchExpirationTask?.cancel()
        let sessionID = batchBackgroundSessionID
        // 提前停止接单，为在途事务退出保留时间；系统到期回调仍负责最后的取消通知。
        batchExpirationTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(max(0, remaining - 5) * 1_000_000_000)) }
            catch { return }
            guard let self, self.batchBackgroundSessionID == sessionID else { return }
            self.pauseBatchImportForBackgroundExpiration()
        }
    }

    func resumeBatchImportIfNeeded() {
        isApplicationActive = true
        batchExpirationTask?.cancel()
        batchExpirationTask = nil
        publishBatchShelfChanges(immediately: true)
        guard isBatchImporting, isBatchImportPaused, !isCancellingImport,
              batchImportTask == nil, let job = batchJob else { return }
        runBatchImport(job)
    }

    func showError(_ error: Error, title: LocalizedStringKey) {
        guard !(error is CancellationError) else {
            return
        }
        importErrorTitle = title
        importErrorMessage = error.localizedDescription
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

private struct LibraryBatchImportJob {
    let id = UUID()
    let checkpoint = ImportBatchCheckpoint()
    let directoryAccess: ImportDirectoryAccess
    let service: ImportService
    let targetGroupID: UUID?
    let onCompleted: () -> Void
}

struct LibraryBatchImportOutcome {
    let summary: ImportBatchSummary
    var wasCancelled = false
    var errorMessage: String? = nil

    var hasWarning: Bool { wasCancelled || errorMessage != nil || summary.failedCount > 0 }
    var hasDetails: Bool { errorMessage != nil || summary.failedCount > 0 }

    var title: String {
        NSLocalizedString(wasCancelled ? "import.batch.result.cancelled" :
            (errorMessage == nil ? "import.batch.result.title" : "import.error.title"), comment: "")
    }

    var summaryMessage: String {
        var messages: [String] = []
        if let errorMessage { messages.append(errorMessage) }
        messages.append(String(format: NSLocalizedString("import.batch.result.summary", comment: ""),
            summary.totalCount, summary.importedCount, summary.duplicateCount, summary.failedCount))
        return messages.joined(separator: "\n\n")
    }
}
