import Combine
import SwiftUI
import UIKit

@MainActor
final class LibraryViewModel: ObservableObject {
    @Published private(set) var snapshot: ShelfSnapshot?
    @Published private(set) var settings = LibrarySettings.default
    @Published private var requestedScope: LibraryScope?
    private(set) var scopeRevision = 0
    private var retryScope: LibraryScope = .ungrouped
    private(set) var storageLoader: StorageUsageLoader?

    func storageUsage(repository: any ShelfRepository, fileStore: AppFileStore) -> StorageUsageLoader {
        if let storageLoader { return storageLoader }
        let loader = StorageUsageLoader(repository: repository, fileStore: fileStore)
        storageLoader = loader
        return loader
    }

    var books: [Book] { snapshot?.books ?? [] }
    var groups: [BookGroup] { snapshot?.groups ?? [] }
    var counts: LibraryCounts { snapshot?.counts ?? LibraryCounts() }
    var currentScope: LibraryScope { snapshot?.scope ?? retryScope }
    var hasLoadedInitialData: Bool { snapshot != nil }
    var isChangingScope: Bool { requestedScope.map { $0 != currentScope } ?? false }

    @Published private(set) var initialLoadError: String?
    @Published private(set) var selectedBookIDs: Set<UUID> = []
    @Published private(set) var isSelecting = false
    @Published private(set) var isImporting = false
    @Published private(set) var isCancellingImport = false
    @Published private var exportTask: Task<Void, Never>?
    var isExporting: Bool { exportTask != nil }
    @Published private(set) var isMutating = false

    var isBusy: Bool { isMutating || isExporting || isImporting || isChangingScope }
    @Published private(set) var importErrorTitle: LocalizedStringKey = "library.error.title"
    @Published private(set) var importErrorMessage: String?
    @Published private(set) var importPreview: ImportBookPreview?
    @Published private(set) var importTargetGroupID: UUID?
    @Published private(set) var batchImportProgress: ImportBatchProgress?
    @Published private(set) var batchImportFileName: String?
    @Published private var batchJob: LibraryBatchImportJob?
    var isBatchImporting: Bool { batchJob != nil }
    @Published private(set) var isBatchImportPaused = false
    @Published private(set) var batchCardID: UUID?
    var showsBatchImportCard: Bool { batchCardID != nil }
    @Published private(set) var batchImportOutcome: LibraryBatchImportOutcome?
    private var insertionSubscription: AnyCancellable?
    private var shelfRepository: (any ShelfRepository)?
    private var refreshRevision = 0
    private var displayedRevision = 0
    private var refreshDelay: Task<Void, Never>?
    private var shelfRead: Task<Void, Never>?
    private var isShelfVisible = true
    private var isApplicationActive = true
    private var loadGeneration = 0
    private var previewTask: Task<Void, Never>?
    private var hasInitialSettings = false
    private var settingsSaveTask: Task<Void, Never>?
    private var settingsSaveGeneration = 0
    private var persistedSettings = LibrarySettings.default

    private let beginBackgroundTask: @MainActor (@escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier
    private let endBackgroundTask: @MainActor (UIBackgroundTaskIdentifier) -> Void

    init(
        beginBackgroundTask: @escaping @MainActor (@escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier = { expire in
            UIApplication.shared.beginBackgroundTask(withName: "YominkBatchImport") {
                // UIKit 保证在主线程调用最终到期处理器，返回前必须归还本次后台时间。
                MainActor.assumeIsolated { expire() }
            }
        },
        endBackgroundTask: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
    ) {
        self.beginBackgroundTask = beginBackgroundTask
        self.endBackgroundTask = endBackgroundTask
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

    func applyInitialSettings(_ settings: LibrarySettings) {
        guard !hasInitialSettings, settingsSaveGeneration == 0 else { return }
        hasInitialSettings = true
        self.settings = settings
        persistedSettings = settings
    }

    // 先同步冻结旧列表上的操作，再发起异步读取。只有完整快照可以改变页面的操作语义。
    func selectScope(_ scope: LibraryScope, repository: any ShelfRepository) {
        _ = beginLoad(scope, repository: repository)
    }

    func loadBooks(repository: any ShelfRepository, scope: LibraryScope) async {
        guard !Task.isCancelled else { return }
        let read = beginLoad(scope, repository: repository)
        await withTaskCancellationHandler(operation: { await read.value }, onCancel: { read.cancel() })
    }

    private func beginLoad(_ scope: LibraryScope, repository: any ShelfRepository) -> Task<Void, Never> {
        if shelfRepository?.bookInsertions !== repository.bookInsertions {
            insertionSubscription = repository.bookInsertions.committed.sink { [weak self] _ in
                self?.requestShelfRefresh()
            }
        }
        shelfRepository = repository
        if scope != (requestedScope ?? currentScope) { scopeRevision += 1 }
        loadGeneration += 1
        requestedScope = scope
        initialLoadError = nil
        let generation = loadGeneration
        let previous = shelfRead
        // 过期请求在取得读取权时直接退出，任意时刻只执行一次书架查询。
        let read = Task {
            await previous?.value
            await fetchShelf(repository: repository, scope: scope, generation: generation)
        }
        shelfRead = read
        return read
    }

    private func fetchShelf(repository: any ShelfRepository, scope: LibraryScope, generation: Int) async {
        guard generation == loadGeneration else { return }
        var readRevision = refreshRevision
        defer {
            if generation == loadGeneration {
                requestedScope = nil
                shelfRead = nil
                // 切组失败后补读仍在显示的分组。同一分组读取失败则等下一次触发，避免循环重试。
                if scope != currentScope || Task.isCancelled || readRevision != refreshRevision {
                    scheduleShelfRefresh()
                }
            }
        }
        guard !Task.isCancelled else { return }
        do {
            var result: ShelfSnapshot
            repeat {
                // 只有成功发布的快照才能确认入库事件。过期或失败的读取不能吞掉刷新。
                refreshDelay?.cancel()
                refreshDelay = nil
                readRevision = refreshRevision
                result = try await repository.fetchShelf(
                    scope: scope,
                    sortOrder: settings.sortOrder,
                    includeLatest: snapshot == nil && settings.resumesLastBookOnLaunch
                )
                guard generation == loadGeneration, requestedScope == scope, !Task.isCancelled else { return }
                // 排序可能在读取期间切换或回滚，保留用户最后请求的分组并用最新排序重读。
            } while result.sortOrder != settings.sortOrder
            let changedScope = currentScope != result.scope
            displayedRevision = readRevision
            snapshot = result
            if changedScope {
                exitSelection()
            } else if !selectedBookIDs.isEmpty {
                selectedBookIDs.formIntersection(result.books.lazy.map(\.id))
            }
        } catch is CancellationError {
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            if snapshot == nil { initialLoadError = error.localizedDescription }
            else { showError(error, title: "library.error.title") }
        }
    }

    // 提交已改变列表归属，旧的读取、勾选和删除确认都不能再生效。
    private func invalidateShelf(target: LibraryScope) {
        scopeRevision += 1
        loadGeneration += 1
        retryScope = target
        requestedScope = nil
        exitSelection()
        snapshot = nil
    }

    func didDeleteBookInStorage(repository: any ShelfRepository) {
        let target = requestedScope ?? currentScope
        invalidateShelf(target: target)
        selectScope(target, repository: repository)
    }

    func didDeleteGroup(_ id: UUID, repository: any ShelfRepository) {
        let removed = LibraryScope.group(id)
        if currentScope == removed || requestedScope == removed {
            invalidateShelf(target: .ungrouped)
        }
        selectScope(requestedScope ?? currentScope, repository: repository)
    }

    func reloadCurrentBooks(repository: any ShelfRepository) async {
        await loadBooks(repository: repository, scope: requestedScope ?? currentScope)
    }

    func startBatchImport(from url: URL, importService: ImportService, targetGroupID: UUID?) {
        guard !isBatchImporting, !isBusy else { return }
        // 在选择器回调内取得目录权限，不能等到后台任务开始才申请。
        let job = LibraryBatchImportJob(directoryAccess: ImportDirectoryAccess(url: url),
                                        service: importService, targetGroupID: targetGroupID)
        batchImportOutcome = nil
        batchImportFileName = nil
        batchCardID = UUID()
        batchImportProgress = ImportBatchProgress(phase: .scanning, processedCount: 0, totalCount: 0, currentFileName: nil)
        batchJob = job
        runBatchImport(job)
    }

    func beginSelection(with bookID: UUID) {
        // 列表更新可能晚于切组完成，旧单元格不能向新快照提交操作。
        guard !isBusy, currentScope != .favorites, !isSelecting, books.contains(where: { $0.id == bookID }) else { return }
        isSelecting = true
        selectedBookIDs = [bookID]
    }

    func toggleSelection(for bookID: UUID) {
        guard !isBusy, isSelecting, books.contains(where: { $0.id == bookID }) else { return }
        if selectedBookIDs.contains(bookID) {
            selectedBookIDs.remove(bookID)
        } else {
            selectedBookIDs.insert(bookID)
        }
    }

    func invertSelection() {
        guard !isBusy, isSelecting else { return }
        let visibleIDs = Set(books.map(\.id))
        selectedBookIDs = visibleIDs.subtracting(selectedBookIDs)
    }

    func exitSelection() {
        isSelecting = false
        selectedBookIDs.removeAll()
    }

    func updateLibrarySettings(
        _ settings: LibrarySettings,
        repository: any ShelfRepository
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
                if snapshot?.sortOrder != self.settings.sortOrder {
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
                if snapshot?.sortOrder != self.settings.sortOrder {
                    await reloadCurrentBooks(repository: repository)
                }
                showError(error, title: "settings.error.title")
            }
        }
    }

    var moveTargets: (ungrouped: Bool, groups: [BookGroup]) {
        guard !selectedBookIDs.isEmpty else { return (false, []) }
        // 选中项来自多个分组时，任一目标都能接收至少一本书。
        var sources = Set<UUID?>()
        for book in books where selectedBookIDs.contains(book.id) {
            sources.insert(book.groupID)
            if sources.count > 1 { return (true, groups) }
        }
        guard !sources.isEmpty else { return (false, []) }
        return (!sources.contains(nil), groups.filter { !sources.contains($0.id) })
    }

    func moveSelectedBooks(
        to groupID: UUID?,
        repository: any ShelfRepository
    ) {
        guard !isBusy, !selectedBookIDs.isEmpty else { return }
        let ids = Set(books.lazy.filter { self.selectedBookIDs.contains($0.id) && $0.groupID != groupID }.map(\.id))
        guard !ids.isEmpty else { return }

        isMutating = true
        Task {
            defer { isMutating = false }
            do {
                try await repository.moveBooks(ids: ids, to: groupID)
                invalidateShelf(target: requestedScope ?? currentScope)
                await reloadCurrentBooks(repository: repository)
            } catch {
                showError(error, title: "library.move.error.title")
            }
        }
    }

    func toggleBookPin(id: UUID, repository: any ShelfRepository) {
        guard !isBusy, let book = books.first(where: { $0.id == id }) else { return }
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
        repository: any ShelfRepository
    ) {
        guard !isBusy, books.contains(where: { $0.id == id }) else { return }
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
        _ deletion: PendingBookDeletion,
        repository: any ShelfRepository,
        fileStore: AppFileStore
    ) {
        guard !isBusy, currentScope != .favorites, scopeRevision == deletion.revision,
              !deletion.ids.isEmpty, deletion.ids.isSubset(of: books.lazy.map(\.id)) else { return }

        let scope = currentScope
        isMutating = true
        Task {
            defer { isMutating = false }
            do {
                let loader = storageUsage(repository: repository, fileStore: fileStore)
                try await loader.trackDeletion(ids: deletion.ids) {
                    try await BookDeletionService.deleteBooks(
                        ids: deletion.ids, scope: scope, fileStore: fileStore, repository: repository
                    )
                }
                invalidateShelf(target: requestedScope ?? currentScope)
                await reloadCurrentBooks(repository: repository)
            } catch LibraryRepositoryError.staleBookSelection {
                invalidateShelf(target: requestedScope ?? currentScope)
                await reloadCurrentBooks(repository: repository)
                showError(LibraryRepositoryError.staleBookSelection, title: "library.delete.error.title")
            } catch {
                showError(error, title: "library.delete.error.title")
            }
        }
    }

    func exportSelection(fileStore: AppFileStore, onReady: @escaping (ExportPayload) -> Void) {
        guard !isBusy else { return }
        let selectedBooks = books.filter { selectedBookIDs.contains($0.id) }
        guard !selectedBooks.isEmpty else { return }
        exportTask = ExportPayload.prepare(books: selectedBooks, fileStore: fileStore) { [weak self] result in
            guard let self else { return }
            self.exportTask = nil
            switch result {
            case .success(let payload): onReady(payload)
            case .failure(let error): self.showError(error, title: "library.export.error.title")
            }
        }
    }

    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
    }

    func prepareImportPreview(
        from url: URL,
        importService: ImportService,
        targetGroupID: UUID?
    ) {
        guard !isBusy else { return }
        batchCardID = nil
        isImporting = true
        importTargetGroupID = targetGroupID
        previewTask = Task {
            do {
                let preview = try await importService.previewImport(from: url)
                try Task.checkCancellation()
                importPreview = preview
            } catch {
                guard !Task.isCancelled else { return }
                showError(error, title: "import.error.title")
                importTargetGroupID = nil
            }
            previewTask = nil
            isImporting = false
        }
    }

    func presentBatchImportCard() {
        guard batchImportProgress != nil || batchImportOutcome != nil else { return }
        batchCardID = UUID()
    }

    func minimizeBatchImport() { batchCardID = nil }

    func dismissBatchImportOutcome() {
        guard !isBatchImporting else { return }
        batchCardID = nil
        batchImportOutcome = nil
    }

    func setShelfVisible(_ visible: Bool) {
        isShelfVisible = visible
        if !visible {
            batchCardID = nil
            refreshDelay?.cancel()
            refreshDelay = nil
        }
        if visible { scheduleShelfRefresh(immediately: true) }
    }

    func requestShelfRefresh() {
        refreshRevision &+= 1
        scheduleShelfRefresh()
    }

    private func scheduleShelfRefresh(immediately: Bool = false) {
        guard refreshRevision != displayedRevision, isShelfVisible, isApplicationActive,
              shelfRead == nil, let shelfRepository else { return }
        if immediately || !isBatchImporting {
            selectScope(currentScope, repository: shelfRepository)
            return
        }
        guard refreshDelay == nil else { return }
        refreshDelay = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 400_000_000) } catch { return }
            self?.refreshDelay = nil
            self?.scheduleShelfRefresh(immediately: true)
        }
    }

    func cancelBatchImport() {
        guard let job = batchJob, !isCancellingImport else { return }
        isCancellingImport = true
        job.pauseRequested = false
        // 扫描还未进入逐本导入，取消后直接放弃，不留下取消汇总或顶部状态条。
        job.discardsResult = batchImportProgress?.phase == .scanning
        if job.discardsResult {
            batchCardID = nil
            batchImportProgress = nil
        }
        if let task = job.task { task.cancel() }
        else {
            job.task = Task {
                let saved = await job.checkpoint.snapshot()
                finishBatchImport(job: job, outcome: LibraryBatchImportOutcome(summary: saved.summary, wasCancelled: true))
            }
        }
    }

    private func runBatchImport(_ job: LibraryBatchImportJob) {
        guard job.task == nil, batchJob === job else { return }
        isBatchImportPaused = false
        job.pauseRequested = false
        job.beginBackgroundTime(beginBackgroundTask, end: endBackgroundTask)
        job.task = Task(priority: .utility) {
            do {
                let summary = try await job.service.importBooks(in: job.directoryAccess.url,
                    targetGroupID: job.targetGroupID, checkpoint: job.checkpoint) { progress in
                    await MainActor.run {
                        guard self.batchJob === job, !self.isCancellingImport else { return }
                        // 单本记账回调不带文件名，保留本批最近的书名，避免顶部闪回“正在导入”。
                        if progress.phase == .scanning { self.batchImportFileName = nil }
                        else if let name = progress.currentFileName { self.batchImportFileName = name }
                        self.batchImportProgress = progress
                    }
                }
                finishBatchImport(job: job, outcome: LibraryBatchImportOutcome(summary: summary))
            } catch is CancellationError {
                let saved = await job.checkpoint.snapshot()
                guard batchJob === job else { return }
                job.task = nil
                job.endBackgroundTime()
                if job.pauseRequested, !isCancellingImport {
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
        guard batchJob === job else { return }
        job.endBackgroundTime()
        job.task = nil
        batchJob = nil
        isBatchImportPaused = false
        isCancellingImport = false
        batchImportProgress = nil
        batchImportFileName = nil
        let shouldDiscardResult = job.discardsResult
            && outcome.summary.importedCount == 0
            && outcome.summary.restoredCount == 0
            && outcome.summary.duplicateCount == 0
            && outcome.summary.failedCount == 0 && outcome.summary.scanFailures.isEmpty
        batchImportOutcome = shouldDiscardResult ? nil : outcome
        if shouldDiscardResult { batchCardID = nil }
        if !isShelfVisible { batchCardID = nil }
        scheduleShelfRefresh(immediately: true)
    }

    func batchImportWillResignActive() {
        // 控制中心等暂时失活只暂停刷新，不改变用户正在查看的弹窗。
        isApplicationActive = false
    }

    func batchImportDidEnterBackground(remaining: TimeInterval? = nil) {
        batchImportWillResignActive()
        batchJob?.schedulePause(remaining: remaining ?? UIApplication.shared.backgroundTimeRemaining)
    }

    func resumeBatchImportIfNeeded() {
        isApplicationActive = true
        batchJob?.cancelScheduledPause()
        scheduleShelfRefresh(immediately: true)
        guard let job = batchJob, isBatchImportPaused, !isCancellingImport else { return }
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
        previewTask?.cancel()
        previewTask = nil
        isImporting = false
        importPreview = nil
        importTargetGroupID = nil
    }

    private func isCurrentSettingsSaveGeneration(_ generation: Int) -> Bool {
        generation == settingsSaveGeneration
    }
}

/// 批次持有自身的目录权限、检查点和运行任务。每次恢复只续借一段新的后台时间。
@MainActor
private final class LibraryBatchImportJob {
    let checkpoint = ImportBatchCheckpoint()
    let directoryAccess: ImportDirectoryAccess
    let service: ImportService
    let targetGroupID: UUID?
    var task: Task<Void, Never>?
    var pauseRequested = false
    var discardsResult = false
    private var backgroundSessionID: UUID?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var expirationTask: Task<Void, Never>?
    private var end: (@MainActor (UIBackgroundTaskIdentifier) -> Void)?

    init(directoryAccess: ImportDirectoryAccess, service: ImportService, targetGroupID: UUID?) {
        self.directoryAccess = directoryAccess
        self.service = service
        self.targetGroupID = targetGroupID
    }

    func beginBackgroundTime(
        _ begin: @MainActor (@escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier,
        end: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void
    ) {
        let id = UUID()
        backgroundSessionID = id
        self.end = end
        backgroundTask = begin { [weak self] in
            guard let self, self.backgroundSessionID == id else { return }
            self.requestPause()
            self.endBackgroundTime()
        }
    }

    func endBackgroundTime() {
        cancelScheduledPause()
        backgroundSessionID = nil
        let identifier = backgroundTask
        backgroundTask = .invalid
        if identifier != .invalid { end?(identifier) }
        end = nil
    }

    private func requestPause() {
        pauseRequested = true
        task?.cancel()
    }

    func schedulePause(remaining: TimeInterval) {
        guard backgroundTask != .invalid, remaining > 5 else { requestPause(); return }
        guard remaining.isFinite, remaining < 86_400 else { return }
        cancelScheduledPause()
        let id = backgroundSessionID
        // 提前暂停留出事务清理时间。系统最终到期时必须在回调返回前归还本次标识。
        expirationTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64((remaining - 5) * 1_000_000_000)) }
            catch { return }
            guard let self, self.backgroundSessionID == id else { return }
            self.requestPause()
        }
    }

    func cancelScheduledPause() {
        expirationTask?.cancel()
        expirationTask = nil
    }
}

struct LibraryBatchImportOutcome {
    let summary: ImportBatchSummary
    var wasCancelled = false
    var errorMessage: String? = nil

    var hasWarning: Bool { wasCancelled || hasDetails }
    var hasDetails: Bool { errorMessage != nil || summary.failedCount > 0 || !summary.scanFailures.isEmpty }

    var title: String {
        if wasCancelled { return NSLocalizedString("import.batch.result.cancelled", comment: "") }
        if errorMessage != nil { return NSLocalizedString("import.error.title", comment: "") }
        if !summary.scanFailures.isEmpty { return NSLocalizedString("import.batch.scanIncomplete", comment: "") }
        return NSLocalizedString("import.batch.result.title", comment: "")
    }

    private var restoredMessage: String? {
        guard summary.restoredCount > 0 else { return nil }
        return String(format: NSLocalizedString("import.batch.result.restored", comment: ""), summary.restoredCount)
    }

    var compactMessage: String {
        if !summary.scanFailures.isEmpty {
            return String(format: NSLocalizedString("import.batch.scanFailures", comment: ""), summary.scanFailures.count)
        }
        let counts = String(format: NSLocalizedString("import.batch.result.compact", comment: ""),
                            summary.importedCount, summary.duplicateCount, summary.failedCount)
        return restoredMessage.map { $0 + " · " + counts } ?? counts
    }

    var summaryMessage: String {
        var messages: [String] = []
        if let errorMessage { messages.append(errorMessage) }
        messages.append(String(format: NSLocalizedString("import.batch.result.summary", comment: ""),
            summary.totalCount, summary.importedCount, summary.duplicateCount, summary.failedCount))
        if let restoredMessage { messages.append(restoredMessage) }
        if !summary.scanFailures.isEmpty {
            messages.append(compactMessage)
        }
        return messages.joined(separator: "\n\n")
    }
}
