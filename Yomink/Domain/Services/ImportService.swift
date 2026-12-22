import Foundation

final class ImportService {
    enum ImportResult: Sendable {
        case imported(Book)
        case duplicate(Book)
        case restored(Book)
    }

    enum ImportError: LocalizedError, Equatable {
        case unsupportedFileType
        case cannotReadFile
        case cannotWriteUTF8Content
        case existingUnavailable
        case cannotRestore
        case emptyContent
        case downloadTimedOut

        var errorDescription: String? {
            switch self {
            case .unsupportedFileType:
                return NSLocalizedString("import.error.unsupportedFileType", comment: "")
            case .cannotReadFile:
                return NSLocalizedString("import.error.cannotReadFile", comment: "")
            case .cannotWriteUTF8Content:
                return NSLocalizedString("import.error.cannotWriteUTF8Content", comment: "")
            case .existingUnavailable:
                return NSLocalizedString("import.error.existingUnavailable", comment: "")
            case .cannotRestore:
                return NSLocalizedString("import.error.cannotRestore", comment: "")
            case .emptyContent:
                return NSLocalizedString("import.error.emptyContent", comment: "")
            case .downloadTimedOut:
                return NSLocalizedString("import.error.downloadTimedOut", comment: "")
            }
        }
    }

    private let fileStore: AppFileStore
    private let libraryRepository: any BookImportRepository
    private let decoder: TXTTextDecoder
    private let chapterIndexer: ChapterIndexer
    private let contentHashIndex: ImportContentHashIndex

    init(
        fileStore: AppFileStore,
        libraryRepository: any BookImportRepository,
        decoder: TXTTextDecoder = TXTTextDecoder(),
        chapterIndexer: ChapterIndexer = ChapterIndexer()
    ) {
        self.fileStore = fileStore
        self.libraryRepository = libraryRepository
        self.decoder = decoder
        self.chapterIndexer = chapterIndexer
        self.contentHashIndex = ImportContentHashIndex(fileStore: fileStore, repository: libraryRepository)
    }

    @discardableResult
    func importBookCheckingDuplicate(
        from sourceURL: URL,
        metadata: ImportBookMetadata? = nil,
        targetGroupID: UUID? = nil,
        tagIDs: Set<UUID> = []
    ) async throws -> ImportResult {
        try await importSource(sourceURL, metadata: metadata, targetGroupID: targetGroupID,
            tagIDs: tagIDs, batchID: nil)
    }

    // 单本确认和批量共用提交路径，批量已经在同一轮准备中确认了可读状态。
    private func importSource(
        _ sourceURL: URL, metadata: ImportBookMetadata?, targetGroupID: UUID?,
        tagIDs: Set<UUID>, batchID: UUID?
    ) async throws -> ImportResult {
        let decoded = try await readSource(sourceURL, alreadyAvailable: batchID != nil)
        try Task.checkCancellation()
        if let existing = try await contentHashIndex.existingBook(for: decoded.hash,
            byteCount: Int64(decoded.content.utf8Data.count), batchID: batchID) {
            return try await handleDuplicate(existing, data: decoded.content.utf8Data)
        }
        let fileStore = fileStore
        let indexer = chapterIndexer
        let draft = try await Self.runInBackground {
            let id = UUID()
            let text = decoded.content.text
            let chapters = indexer.indexChapters(for: text)
            try Task.checkCancellation()
            let intro = Self.normalizedOptionalText(metadata?.intro)
                ?? chapters.first.flatMap { Self.generatedIntro(from: text, chapter: $0) }
            let draft = ImportedBookDraft(
                id: id, title: Self.normalizedTitle(metadata?.title, fallback: Self.title(from: sourceURL)),
                author: Self.normalizedOptionalText(metadata?.author), intro: intro,
                fileName: Self.sourceFileName(from: sourceURL), fileSize: Int64(decoded.content.utf8Data.count),
                encoding: decoded.content.encodingName, wordCount: decoded.content.wordCount,
                contentHash: decoded.hash, chapters: chapters, importedAt: Date(),
                sourcePath: try fileStore.relativePath(for: fileStore.contentURL(for: id)),
                groupID: targetGroupID, tagIDs: tagIDs
            )
            try Task.checkCancellation()
            do { try fileStore.writePendingImport(id: id, data: decoded.content.utf8Data) }
            catch is CancellationError { throw CancellationError() }
            catch { throw ImportError.cannotWriteUTF8Content }
            return draft
        }
        // 写事务成功后不再响应本书的取消；失败由事务回滚，文件清理失败则保留启动标记。
        var committed = false
        defer { fileStore.finishPendingImport(id: draft.id, committed: committed) }
        try Task.checkCancellation()
        do {
            let book = try await libraryRepository.insertImportedBook(draft)
            committed = true
            return .imported(book)
        } catch LibraryRepositoryError.duplicateBookContent(let existing) {
            return try await handleDuplicate(existing, data: decoded.content.utf8Data)
        }
    }

    private func handleDuplicate(_ book: Book, data: Data) async throws -> ImportResult {
        let store = fileStore
        let repository = libraryRepository
        return try await store.bookOperations.withAccess(to: [book.id]) {
            // 查重和恢复之间，原书可能已被删除，或同一内容已重新入库。
            guard let hash = book.contentHash,
                  let current = try await repository.findBook(contentHash: hash),
                  current.id == book.id, current.sourcePath == book.sourcePath else {
                throw ImportError.existingUnavailable
            }
            let restored = try await Self.runInBackground {
                do { return try store.restoreBookContentIfNeeded(current, data: data) }
                catch is CancellationError { throw CancellationError() }
                catch AppFileStore.StoreError.cannotRestoreContent { throw ImportError.cannotRestore }
                catch { throw ImportError.existingUnavailable }
            }
            guard restored else { return .duplicate(current) }
            await repository.bookInsertions.publish(current)
            return .restored(current)
        }
    }

    // 内外导入共用轻量预览：只验证文件访问，不能在显示表单前解码或分章。
    func previewImport(from sourceURL: URL) async throws -> ImportBookPreview {
        try await validateImportSource(sourceURL)
        return ImportBookPreview(
            sourceURL: sourceURL,
            fileName: Self.sourceFileName(from: sourceURL),
            title: Self.title(from: sourceURL)
        )
    }

    func importBooks(
        in directoryURL: URL,
        targetGroupID: UUID? = nil,
        checkpoint: ImportBatchCheckpoint = ImportBatchCheckpoint(),
        progress: ((ImportBatchProgress) async -> Void)? = nil
    ) async throws -> ImportBatchSummary {
        // 已完成批次无需等待整理，迟到的取消也不能覆盖已提交的结果。
        let saved = await checkpoint.snapshot()
        if saved.urls?.count == saved.processedCount { return saved.summary }
        func run() async throws -> ImportBatchSummary {
            try await ImportExecutionContext.$priority.withValue(.utility) {
                try await performBatchImport(in: directoryURL, targetGroupID: targetGroupID,
                    checkpoint: checkpoint, saved: saved, progress: progress)
            }
        }
        if let maintenance = libraryRepository.databaseMaintenance {
            return try await maintenance.withBatchImport(run)
        }
        return try await run()
    }

    private func performBatchImport(
        in directoryURL: URL, targetGroupID: UUID?, checkpoint: ImportBatchCheckpoint,
        saved: ImportBatchCheckpoint.Snapshot, progress: ((ImportBatchProgress) async -> Void)?
    ) async throws -> ImportBatchSummary {
        var saved = saved
        try Task.checkCancellation()
        let accessGranted = directoryURL.startAccessingSecurityScopedResource()
        defer { if accessGranted { directoryURL.stopAccessingSecurityScopedResource() } }
        if saved.urls == nil {
            await progress?(ImportBatchProgress(phase: .scanning, processedCount: 0, totalCount: 0, currentFileName: nil))
            let scan = try await supportedTextFiles(in: directoryURL)
            try Task.checkCancellation()
            await checkpoint.initialize(scan.urls, scanFailures: scan.failures)
            saved = await checkpoint.snapshot()
        }
        let urls = saved.urls ?? []
        let pending = urls.indices.filter { !saved.completedIndexes.contains($0) }
        guard !pending.isEmpty else { return saved.summary }
        let batchID = UUID()
        let downloads = BatchDownloads()
        try await ImportBatchPipeline.run(pendingIndexes: pending, isAvailable: { index in
            try await downloads.isAvailable(urls[index])
        }, download: { index in
            try await downloads.download(urls[index])
        }, importFile: { index, preparationFailure in
            let sourceURL = Self.readableSourceURL(urls[index])
            let displayPath = Self.batchDisplayPath(for: urls[index], in: directoryURL)
            var result: ImportResult?
            var failure = preparationFailure.map {
                ImportBatchFailure(fileName: displayPath, errorDescription: $0)
            }
            if failure == nil {
                do {
                    try Task.checkCancellation()
                    let before = await checkpoint.counts
                    await progress?(ImportBatchProgress(phase: .importing, processedCount: before.processedCount,
                        totalCount: urls.count, currentFileName: Self.sourceFileName(from: sourceURL), importedCount: before.importedCount))
                    result = try await self.importSource(sourceURL, metadata: nil, targetGroupID: targetGroupID,
                        tagIDs: [], batchID: batchID)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    failure = ImportBatchFailure(fileName: displayPath, errorDescription: error.localizedDescription)
                }
            }
            // 单本事务成功后先按文件标识记账，后续取消不能抹掉已提交的结果。
            let counts = await checkpoint.record(result, failure: failure, at: index)
            await progress?(ImportBatchProgress(phase: .importing, processedCount: counts.processedCount,
                totalCount: urls.count, currentFileName: nil, importedCount: counts.importedCount))
        }, waitingForDownload: { index in
            let current = await checkpoint.counts
            await progress?(ImportBatchProgress(phase: .downloading, processedCount: current.processedCount,
                totalCount: urls.count, currentFileName: Self.sourceFileName(from: Self.readableSourceURL(urls[index])),
                importedCount: current.importedCount))
        })
        // 队列已全部记账即视为完成，最后一刻的取消不能把完整结果改成暂停或取消。
        return await checkpoint.snapshot().summary
    }

    private func supportedTextFiles(in directoryURL: URL) async throws -> (urls: [URL], failures: [ImportBatchFailure]) {
        try await Self.runInBackground {
            let fileManager = FileManager.default
            let directoryValues: URLResourceValues
            do {
                directoryValues = try directoryURL.resourceValues(forKeys: [.isDirectoryKey])
            } catch {
                throw ImportError.cannotReadFile
            }

            guard directoryValues.isDirectory == true else {
                throw ImportError.cannotReadFile
            }

            let resourceKeys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey]
            let root = directoryURL.standardizedFileURL.pathComponents
            var failures: [ImportBatchFailure] = []
            var failedPaths: Set<String> = []
            var rootFailed = false
            func recordFailure(_ url: URL, _ error: Error) -> Bool {
                let components = url.standardizedFileURL.pathComponents
                guard components != root else {
                    rootFailed = true
                    return false
                }
                // 目录枚举和属性读取可能对同一项重复报错，按相对路径只报告一次。
                let name = Self.batchDisplayPath(for: url, in: directoryURL)
                if failedPaths.insert(name).inserted {
                    failures.append(ImportBatchFailure(fileName: name, errorDescription: error.localizedDescription))
                }
                return !Task.isCancelled
            }
            guard let enumerator = fileManager.enumerator(
                at: directoryURL,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsPackageDescendants],
                errorHandler: recordFailure
            ) else {
                throw ImportError.cannotReadFile
            }

            var sourceURLs: [URL: URL] = [:]
            for case let fileURL as URL in enumerator {
                try Task.checkCancellation()
                do {
                    let values = try fileURL.resourceValues(forKeys: resourceKeys)
                    guard values.isDirectory != true, values.isPackage != true,
                          Self.isSupportedTextFile(fileURL) else { continue }
                } catch {
                    if !recordFailure(fileURL, error) { break }
                    continue
                }

                // iCloud 的隐藏占位文件只描述云端对象，正文必须通过逻辑 URL 下载并协调读取。
                let logicalURL = Self.readableSourceURL(fileURL)
                if sourceURLs[logicalURL] == nil || fileURL.pathExtension.lowercased() == "txt" {
                    sourceURLs[logicalURL] = fileURL
                }
            }

            try Task.checkCancellation()
            guard !rootFailed else { throw ImportError.cannotReadFile }
            let urls = sourceURLs.values.sorted { lhs, rhs in
                lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
            }
            return (urls, failures)
        }
    }

    private func readSource(_ sourceURL: URL, alreadyAvailable: Bool) async throws -> (content: TXTTextDecoder.DecodedText, hash: String) {
        let decoder = decoder
        let coordinator = NSFileCoordinator(filePresenter: nil)
        return try await Self.runInBackground(onCancel: { coordinator.cancel() }) {
            let accessGranted = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if accessGranted { sourceURL.stopAccessingSecurityScopedResource() }
            }
            if !alreadyAvailable {
                guard Self.isSupportedTextFile(sourceURL) else { throw ImportError.unsupportedFileType }
                try Self.requestUbiquitousDownloadIfNeeded(sourceURL)
            }
            let data: Data
            do {
                data = try Self.readDataCoordinated(from: sourceURL, coordinator: coordinator)
            } catch {
                throw ImportError.cannotReadFile
            }
            let decodedText = try decoder.decode(data)
            try Task.checkCancellation()
            guard decodedText.wordCount > 0 else { throw ImportError.emptyContent }
            return (decodedText, decodedText.utf8Data.bookContentHash)
        }
    }

    private func validateImportSource(_ sourceURL: URL) async throws {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        try await Self.runInBackground(onCancel: { coordinator.cancel() }) {
            let accessGranted = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if accessGranted {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
            }

            guard Self.isSupportedTextFile(sourceURL) else {
                throw ImportError.unsupportedFileType
            }

            try Self.requestUbiquitousDownloadIfNeeded(sourceURL)

            // 文件提供器可能尚未把文件实体化，应在协调访问内验证，而不是先检查路径权限。
            try Self.withCoordinatedRead(from: sourceURL, coordinator: coordinator) { coordinatedURL in
                let handle = try FileHandle(forReadingFrom: coordinatedURL)
                try handle.close()
            }
        }
    }

    static func runInBackground<Value: Sendable>(
        priority: TaskPriority? = nil,
        onCancel: @escaping @Sendable () -> Void = {},
        _ operation: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        let worker = Task.detached(priority: priority ?? ImportExecutionContext.priority) {
            try Task.checkCancellation()
            return try operation()
        }
        return try await withTaskCancellationHandler(operation: {
            do { return try await worker.value }
            catch { try Task.checkCancellation(); throw error }
        }, onCancel: { worker.cancel(); onCancel() })
    }

    private static func readDataCoordinated(from sourceURL: URL, coordinator: NSFileCoordinator) throws -> Data {
        // 正文将跨越协调读取区间用于哈希和写盘，不跨区间持有外部来源的文件映射。
        try withCoordinatedRead(from: sourceURL, coordinator: coordinator) { try Data(contentsOf: $0) }
    }

    private static func withCoordinatedRead<Value>(from sourceURL: URL, coordinator: NSFileCoordinator, _ read: (URL) throws -> Value) throws -> Value {
        try Task.checkCancellation()
        var coordinatorError: NSError?
        var result: Result<Value, Error>?
        // 导入只读取已交付的文件，不要求提供方先保存，避免只读分享触发源目录的写权限错误。
        coordinator.coordinate(readingItemAt: sourceURL, options: .withoutChanges, error: &coordinatorError) { coordinatedURL in
            result = Result { try read(coordinatedURL) }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else { throw ImportError.cannotReadFile }
        return try result.get()
    }

    fileprivate static func contentHashForReadableFile(at url: URL, expectedSize: Int64) async throws -> String {
        return try await Self.runInBackground(priority: .utility) {
            let data: Data
            do {
                data = try Data(contentsOf: url, options: .mappedIfSafe)
            } catch {
                throw ImportError.cannotReadFile
            }
            guard Int64(data.count) == expectedSize else { throw ImportError.cannotReadFile }
            return data.bookContentHash
        }
    }

    static func readableSourceURL(_ url: URL) -> URL {
        guard url.pathExtension.lowercased() == "icloud",
              url.deletingPathExtension().pathExtension.lowercased() == "txt" else { return url }
        var name = url.deletingPathExtension().lastPathComponent
        if name.hasPrefix(".") { name.removeFirst() }
        return url.deletingLastPathComponent().appendingPathComponent(name)
    }

    private static func isSupportedTextFile(_ url: URL) -> Bool {
        // AppleDouble 是 macOS 辅助数据，不是正文；不能因保留 iCloud 隐藏占位文件而一并导入。
        guard !readableSourceURL(url).lastPathComponent.hasPrefix("._") else { return false }
        let pathExtension = url.pathExtension.lowercased()
        if pathExtension == "txt" {
            return true
        }
        if pathExtension == "icloud" {
            return url.deletingPathExtension().pathExtension.lowercased() == "txt"
        }
        return false
    }

    private static func title(from url: URL) -> String {
        let title = (sourceFileName(from: url) as NSString)
            .deletingPathExtension
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? NSLocalizedString("book.untitled", comment: "") : title
    }

    static func batchDisplayPath(for url: URL, in directory: URL) -> String {
        let source = readableSourceURL(url)
        let root = directory.standardizedFileURL.pathComponents
        let path = source.standardizedFileURL.pathComponents
        guard path.count > root.count, path.starts(with: root) else { return source.lastPathComponent }
        return path.dropFirst(root.count).joined(separator: "/")
    }

    private static func sourceFileName(from url: URL) -> String {
        readableSourceURL(url).lastPathComponent
    }

    static func generatedIntro(from text: String, chapter: ImportedChapterDraft) -> String? {
        guard let utf8Start = text.utf8.index(text.utf8.startIndex, offsetBy: chapter.startOffset, limitedBy: text.utf8.endIndex),
              let utf8End = text.utf8.index(text.utf8.startIndex, offsetBy: chapter.endOffset, limitedBy: text.utf8.endIndex),
              let start = String.Index(utf8Start, within: text),
              let end = String.Index(utf8End, within: text), start <= end else { return nil }
        return generatedIntro(from: text[start..<end], chapterTitle: chapter.title)
    }

    // 标题识别与正文截取各最多查看 161 个字符，不扫描整章寻找换行。
    static func generatedIntro(from text: Substring, chapterTitle: String) -> String? {
        var content = text.drop(while: { $0.isWhitespace })
        let head = content.prefix(161)
        let firstLine = head.prefix(while: { !$0.isNewline })
        let title = chapterTitle.unicodeScalars.filter { !$0.properties.isWhitespace }
        if !title.isEmpty,
           firstLine.endIndex == content.endIndex || (firstLine.endIndex < head.endIndex && content[firstLine.endIndex].isNewline),
           firstLine.unicodeScalars.filter({ !$0.properties.isWhitespace }).elementsEqual(title) {
            content = content[firstLine.endIndex...].drop(while: { $0.isWhitespace })
        }
        let sample = Array(content.prefix(161))
        guard !sample.isEmpty else { return nil }
        if sample.count <= 100 {
            return String(sample).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let limit = min(160, sample.count)
        var bestEnd: Int?
        for index in 79..<limit where "。！？.!?".contains(sample[index]) || sample[index].isNewline {
            if sample[index] == "." {
                let previous = sample[index - 1]
                let next = index + 1 < sample.count ? sample[index + 1] : nil
                // 小数和连续句点不作为自然句尾候选，避免从数字或省略号中间切断。
                if previous == "." || next == "." || (previous.isNumber && next?.isNumber == true) { continue }
            }
            var end = index + 1
            if end < limit, "”’」』\"'".contains(sample[end]) { end += 1 }
            if bestEnd.map({ abs(end - 100) < abs($0 - 100) }) ?? true { bestEnd = end }
        }
        let end = bestEnd ?? limit
        let result = String(sample.prefix(end)).trimmingCharacters(in: .whitespacesAndNewlines)
        return result + (bestEnd == nil && sample.count > end ? "…" : "")
    }

    private static func normalizedTitle(_ title: String?, fallback: String) -> String {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? fallback : trimmed
    }

    private static func normalizedOptionalText(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// 缺失哈希只读取一次轻量目录，正文按规范化的 UTF-8 字节长度分组，按需读取。
private actor ImportContentHashIndex {
    let fileStore: AppFileStore
    let repository: any BookImportRepository
    private var loaded = false
    private var loading: Task<Void, Error>?
    private var pending: [Int64: [ImportHashCandidate]] = [:]
    private var workers: [Int64: Task<Void, Error>] = [:]
    private var lastAttempt: [Int64: UUID] = [:]
    private var conflicts: [String: Set<UUID>] = [:]

    init(fileStore: AppFileStore, repository: any BookImportRepository) {
        self.fileStore = fileStore
        self.repository = repository
    }

    // 同一本旧书可能没有可写入的唯一哈希。持有者被删除后只提升该哈希的候选书。
    func existingBook(for hash: String, byteCount: Int64, batchID: UUID?) async throws -> Book? {
        try await prepare(byteCount: byteCount, batchID: batchID)
        if let book = try await repository.findBook(contentHash: hash) { return book }
        for id in conflicts[hash] ?? [] {
            try Task.checkCancellation()
            let saved = try await repository.saveBookContentHash(id: id, contentHash: hash)
            let book = try await repository.findBook(contentHash: hash)
            if saved || book == nil {
                conflicts[hash]?.remove(id)
                if conflicts[hash]?.isEmpty == true { conflicts[hash] = nil }
            }
            if let book { return book }
        }
        return nil
    }

    private func prepare(byteCount: Int64, batchID: UUID?) async throws {
        try Task.checkCancellation()
        if !loaded, loading == nil {
            loading = Task(priority: .utility) {
                defer { self.loading = nil }
                let records = try await repository.fetchBooksMissingContentHash()
                pending = Dictionary(grouping: records, by: \.fileSize)
                loaded = true
            }
        }
        if let loading {
            try await ImportHashPreparationWaiter().wait(for: loading)
            try Task.checkCancellation()
        }
        let worker: Task<Void, Error>
        if let existing = workers[byteCount] {
            worker = existing
        } else {
            guard let candidates = pending[byteCount] else { return }
            if let batchID, lastAttempt[byteCount] == batchID { return }
            worker = Task(priority: .utility) {
                defer { self.workers[byteCount] = nil }
                try await backfill(candidates, byteCount: byteCount, batchID: batchID)
            }
            workers[byteCount] = worker
        }
        // 调用者立即响应取消，共享回填独立完成；取消不能清除另一调用者正在复用的任务。
        try await ImportHashPreparationWaiter().wait(for: worker)
        try Task.checkCancellation()
    }

    private func backfill(_ candidates: [ImportHashCandidate], byteCount: Int64, batchID: UUID?) async throws {
        // 只在下次提交时重试不可读项，先剔除已删、已补齐或已变更的记录。
        var current: Set<ImportHashCandidate>?
        if lastAttempt[byteCount] != nil {
            let records = try await repository.fetchBooksMissingContentHash()
            current = Set(records.lazy.filter { $0.fileSize == byteCount })
        }
        var unreadable: [ImportHashCandidate] = []
        for file in candidates {
            guard current?.contains(file) != false, let url = try? fileStore.url(forRelativePath: file.sourcePath) else { continue }
            let hash: String
            do { hash = try await ImportService.contentHashForReadableFile(at: url, expectedSize: byteCount) }
            catch { unreadable.append(file); continue }
            if try await repository.saveBookContentHash(id: file.id, contentHash: hash) == false {
                conflicts[hash, default: []].insert(file.id)
            }
        }
        pending[byteCount] = unreadable.isEmpty ? nil : unreadable
        lastAttempt[byteCount] = unreadable.isEmpty ? nil : (batchID ?? UUID())
    }
}

/// 取消只结束当前等待者，锁内只交换结果，恢复 continuation 放到锁外执行。
private final class ImportHashPreparationWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?

    func wait(for worker: Task<Void, Error>) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                let resolved = result
                if resolved == nil { self.continuation = continuation }
                lock.unlock()
                if let resolved { continuation.resume(with: resolved) }
                else { Task { self.finish(await worker.result) } }
            }
        } onCancel: { self.finish(.failure(CancellationError())) }
    }

    private func finish(_ result: Result<Void, Error>) {
        lock.lock()
        guard self.result == nil else { lock.unlock(); return }
        self.result = result
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
