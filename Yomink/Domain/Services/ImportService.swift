import CryptoKit
import Foundation

final class ImportService {
    enum ImportResult: Sendable {
        case imported(Book)
        case duplicate(Book)
    }

    enum ImportError: LocalizedError, Equatable {
        case unsupportedFileType
        case cannotReadFile
        case cannotWriteUTF8Content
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
            case .emptyContent:
                return NSLocalizedString("import.error.emptyContent", comment: "")
            case .downloadTimedOut:
                return NSLocalizedString("import.error.downloadTimedOut", comment: "")
            }
        }
    }

    private let fileStore: AppFileStore
    private let libraryRepository: any LibraryRepository
    private let decoder: TXTTextDecoder
    private let chapterIndexer: ChapterIndexer
    private let contentHashIndex: ImportContentHashIndex

    init(
        fileStore: AppFileStore,
        libraryRepository: any LibraryRepository,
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
        let candidate = try await prepareImportCandidate(
            from: sourceURL,
            metadata: metadata,
            targetGroupID: targetGroupID
        )
        return try await importCandidateCheckingDuplicate(candidate, tagIDs: tagIDs)
    }

    private func importCandidateCheckingDuplicate(_ candidate: ImportPreparationCandidate, tagIDs: Set<UUID>) async throws -> ImportResult {
        try Task.checkCancellation()

        if let existingBook = try await findExistingBook(
            contentHash: candidate.contentHash
        ) {
            return .duplicate(existingBook)
        }

        let preparedImport = try await finalizeImport(from: candidate, tagIDs: tagIDs)
        do {
            return .imported(try await persistPreparedImport(preparedImport))
        } catch let error as LibraryRepositoryError {
            if case .duplicateBookContent(let existingBook) = error {
                return .duplicate(existingBook)
            }
            throw error
        }
    }

    @discardableResult
    func importBook(
        from sourceURL: URL,
        metadata: ImportBookMetadata? = nil,
        targetGroupID: UUID? = nil,
        tagIDs: Set<UUID> = []
    ) async throws -> Book {
        let candidate = try await prepareImportCandidate(
            from: sourceURL,
            metadata: metadata,
            targetGroupID: targetGroupID
        )
        try Task.checkCancellation()
        let preparedImport = try await finalizeImport(from: candidate, tagIDs: tagIDs)
        return try await persistPreparedImport(preparedImport)
    }

    // 内外导入共用轻量预览：只验证文件访问，不能在显示表单前解码或分章。
    func previewImport(from sourceURL: URL) async throws -> ImportBookPreview {
        try await validateImportSource(sourceURL)
        return ImportBookPreview(
            sourceURL: sourceURL,
            fileName: Self.sourceFileName(from: sourceURL),
            title: Self.title(from: sourceURL),
            author: nil,
            intro: nil
        )
    }

    func importBooks(
        in directoryURL: URL,
        targetGroupID: UUID? = nil,
        checkpoint: ImportBatchCheckpoint = ImportBatchCheckpoint(),
        progress: ((ImportBatchProgress) async -> Void)? = nil
    ) async throws -> ImportBatchSummary {
        try await ImportExecutionContext.$priority.withValue(.utility) {
            try await performBatchImport(in: directoryURL, targetGroupID: targetGroupID,
                checkpoint: checkpoint, progress: progress)
        }
    }

    private func performBatchImport(
        in directoryURL: URL, targetGroupID: UUID?, checkpoint: ImportBatchCheckpoint,
        progress: ((ImportBatchProgress) async -> Void)?
    ) async throws -> ImportBatchSummary {
        let accessGranted = directoryURL.startAccessingSecurityScopedResource()
        defer { if accessGranted { directoryURL.stopAccessingSecurityScopedResource() } }
        var saved = await checkpoint.snapshot()
        if saved.urls == nil {
            await progress?(ImportBatchProgress(phase: .scanning, processedCount: 0, totalCount: 0, currentFileName: nil))
            let urls = try await supportedTextFiles(in: directoryURL)
            try Task.checkCancellation()
            await checkpoint.initialize(urls)
            saved = await checkpoint.snapshot()
        }
        let urls = saved.urls ?? []
        let pending = urls.indices.filter { !saved.completedIndexes.contains($0) }
        guard !pending.isEmpty else { return saved.summary }
        var processedCount = saved.processedCount
        var importedCount = saved.summary.importedCount
        try await ImportBatchPipeline.run(pendingIndexes: pending, isAvailable: { index in
            let source = Self.readableSourceURL(urls[index])
            return try await self.ubiquitousDownloadState(source, waitsForCloudFile: source != urls[index]).isAvailable
        }, download: { index in
            let selected = urls[index]
            let source = Self.readableSourceURL(selected)
            try await self.waitForUbiquitousDownload(source, wasPlaceholder: source != selected)
        }, importFile: { index, preparationFailure in
            let sourceURL = Self.readableSourceURL(urls[index])
            var result: ImportResult?
            var failure = preparationFailure.map {
                ImportBatchFailure(fileName: Self.sourceFileName(from: sourceURL), errorDescription: $0)
            }
            if failure == nil {
                do {
                    try Task.checkCancellation()
                    await progress?(ImportBatchProgress(phase: .importing, processedCount: processedCount,
                        totalCount: urls.count, currentFileName: Self.sourceFileName(from: sourceURL), importedCount: importedCount))
                    result = try await self.importBookCheckingDuplicate(from: sourceURL, targetGroupID: targetGroupID)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    failure = ImportBatchFailure(fileName: Self.sourceFileName(from: sourceURL), errorDescription: error.localizedDescription)
                }
            }
            // 单本事务成功后先按文件标识记账，后续取消不能抹掉已提交的结果。
            let counts = await checkpoint.record(result, failure: failure, at: index)
            processedCount = counts.processedCount
            importedCount = counts.importedCount
            await progress?(ImportBatchProgress(phase: .importing, processedCount: processedCount,
                totalCount: urls.count, currentFileName: nil, importedCount: importedCount))
        }, waitingForDownload: { index in
            await progress?(ImportBatchProgress(phase: .downloading, processedCount: processedCount,
                totalCount: urls.count, currentFileName: Self.sourceFileName(from: Self.readableSourceURL(urls[index])),
                importedCount: importedCount))
        })
        // 队列已全部记账即视为完成，最后一刻的取消不能把完整结果改成暂停或取消。
        return await checkpoint.snapshot().summary
    }

    func findExistingBook(for sourceURL: URL) async throws -> Book? {
        let contentHash = try await contentHash(for: sourceURL)
        return try await findExistingBook(contentHash: contentHash)
    }

    private func supportedTextFiles(in directoryURL: URL) async throws -> [URL] {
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

            let resourceKeys: [URLResourceKey] = [
                .isDirectoryKey,
                .isPackageKey
            ]
            guard let enumerator = fileManager.enumerator(
                at: directoryURL,
                includingPropertiesForKeys: resourceKeys,
                options: [
                    .skipsPackageDescendants
                ],
                errorHandler: { _, _ in true }
            ) else {
                throw ImportError.cannotReadFile
            }

            var sourceURLs: [URL: URL] = [:]
            for case let fileURL as URL in enumerator {
                try Task.checkCancellation()

                guard Self.isSupportedTextFile(fileURL) else {
                    continue
                }

                let values = try? fileURL.resourceValues(forKeys: Set(resourceKeys))
                guard values?.isDirectory != true,
                      values?.isPackage != true
                else {
                    continue
                }

                // iCloud 的隐藏占位文件只描述云端对象，正文必须通过逻辑 URL 下载并协调读取。
                let logicalURL = Self.readableSourceURL(fileURL)
                if sourceURLs[logicalURL] == nil || fileURL.pathExtension.lowercased() == "txt" {
                    sourceURLs[logicalURL] = fileURL
                }
            }

            return sourceURLs.values.sorted { lhs, rhs in
                lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
            }
        }
    }

    private func findExistingBook(contentHash: String) async throws -> Book? {
        try await contentHashIndex.prepare()
        try Task.checkCancellation()
        return try await libraryRepository.findBook(contentHash: contentHash)
    }

    private func persistPreparedImport(_ preparedImport: PreparedImport) async throws -> Book {
        do {
            try Task.checkCancellation()
            // 数据库事务成功返回即已完成一本书，之后的取消只阻止继续导入下一本。
            return try await libraryRepository.insertImportedBook(preparedImport.draft)
        } catch {
            await cleanUpFailedImport(preparedImport, deletingDatabaseRecord: error is CancellationError)
            throw error
        }
    }

    private func prepareImportCandidate(
        from sourceURL: URL,
        metadata: ImportBookMetadata?,
        targetGroupID: UUID?
    ) async throws -> ImportPreparationCandidate {
        let fileStore = fileStore
        let decoder = decoder
        let sourceDisplayPath = sourceURL.path
        let sourceFileName = Self.sourceFileName(from: sourceURL)
        let sourceTitle = Self.normalizedTitle(
            metadata?.title,
            fallback: Self.title(from: sourceURL)
        )
        let sourceAuthor = Self.normalizedOptionalText(metadata?.author)
        let sourceIntro = Self.normalizedOptionalText(metadata?.intro)

        let coordinator = NSFileCoordinator(filePresenter: nil)
        return try await Self.runInBackground(onCancel: { coordinator.cancel() }) {
            let accessGranted = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if accessGranted { sourceURL.stopAccessingSecurityScopedResource() }
            }
            guard Self.isSupportedTextFile(sourceURL) else { throw ImportError.unsupportedFileType }
            try Self.requestUbiquitousDownloadIfNeeded(sourceURL)
            let data: Data
            do {
                data = try Self.readDataCoordinated(from: sourceURL, coordinator: coordinator)
            } catch {
                throw ImportError.cannotReadFile
            }
            let decodedText = try decoder.decode(data)
            try Task.checkCancellation()
            let bookID = UUID()
            let contentURL = fileStore.contentURL(for: bookID)
            let contentPath = try fileStore.relativePath(for: contentURL)
            guard Self.containsVisibleContent(decodedText.text) else {
                throw ImportError.emptyContent
            }
            let utf8Data = Data(decodedText.text.utf8)
            let contentHash = Self.sha256Hex(for: utf8Data)

            return ImportPreparationCandidate(
                bookID: bookID,
                bookDirectoryURL: fileStore.bookDirectoryURL(for: bookID),
                contentURL: contentURL,
                contentPath: contentPath,
                sourceDisplayPath: sourceDisplayPath,
                sourceFileName: sourceFileName,
                sourceTitle: sourceTitle,
                sourceAuthor: sourceAuthor,
                sourceIntro: sourceIntro,
                targetGroupID: targetGroupID,
                decodedText: decodedText,
                utf8Data: utf8Data,
                contentHash: contentHash
            )
        }
    }

    private func finalizeImport(
        from candidate: ImportPreparationCandidate,
        tagIDs: Set<UUID>
    ) async throws -> PreparedImport {
        let chapterIndexer = chapterIndexer
        return try await Self.runInBackground {
            let fileManager = FileManager.default

            do {
                try fileManager.createDirectory(
                    at: candidate.bookDirectoryURL,
                    withIntermediateDirectories: true
                )
            } catch {
                throw ImportError.cannotWriteUTF8Content
            }

            do {
                try Task.checkCancellation()
                do {
                    try candidate.utf8Data.write(to: candidate.contentURL, options: .atomic)
                } catch {
                    throw ImportError.cannotWriteUTF8Content
                }
                try Task.checkCancellation()

                let chapters = chapterIndexer.indexChapters(for: candidate.decodedText.text)
                try Task.checkCancellation()
                var intro = candidate.sourceIntro
                if intro == nil, let first = chapters.first {
                    intro = Self.generatedIntro(from: candidate.decodedText.text, chapter: first)
                }
                let importedAt = Date()
                let draft = ImportedBookDraft(
                    id: candidate.bookID,
                    title: candidate.sourceTitle,
                    author: candidate.sourceAuthor,
                    intro: intro,
                    fileName: candidate.sourceFileName,
                    fileSize: Int64(candidate.utf8Data.count),
                    encoding: candidate.decodedText.encodingName,
                    wordCount: Self.visibleCharacterCount(in: candidate.decodedText.text),
                    contentHash: candidate.contentHash,
                    chapters: chapters,
                    importedAt: importedAt,
                    importSourceDisplayPath: candidate.sourceDisplayPath,
                    sourcePath: candidate.contentPath,
                    groupID: candidate.targetGroupID,
                    tagIDs: tagIDs
                )
                try Task.checkCancellation()
                return PreparedImport(
                    draft: draft,
                    bookDirectoryURL: candidate.bookDirectoryURL
                )
            } catch {
                try? AppFileStore.removeBookFiles(at: candidate.bookDirectoryURL)
                throw error
            }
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

    private func contentHash(for sourceURL: URL) async throws -> String {
        let decoder = decoder
        let coordinator = NSFileCoordinator(filePresenter: nil)
        return try await Self.runInBackground(onCancel: { coordinator.cancel() }) {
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

            let data: Data
            do {
                data = try Self.readDataCoordinated(from: sourceURL, coordinator: coordinator)
            } catch {
                throw ImportError.cannotReadFile
            }
            let decodedText = try decoder.decode(data)
            return Self.sha256Hex(for: Data(decodedText.text.utf8))
        }
    }

    struct UbiquitousDownloadState: Sendable {
        var isAvailable: Bool
        var percentDownloaded: Double? = nil
        var downloadingError: NSError? = nil
    }

    private func ubiquitousDownloadState(_ sourceURL: URL, waitsForCloudFile: Bool = false) async throws -> UbiquitousDownloadState {
        try await Self.runInBackground(priority: .utility) {
            let accessGranted = sourceURL.startAccessingSecurityScopedResource()
            defer { if accessGranted { sourceURL.stopAccessingSecurityScopedResource() } }
            var freshURL = sourceURL
            freshURL.removeAllCachedResourceValues()
            let identity: URLResourceValues
            do { identity = try freshURL.resourceValues(forKeys: [.isUbiquitousItemKey]) }
            catch {
                let fileError = error as NSError
                // 已识别的云端占位文件尚未物化时继续等待，其他读取错误仍及时报告。
                if waitsForCloudFile, fileError.domain == NSCocoaErrorDomain,
                   fileError.code == NSFileReadNoSuchFileError || fileError.code == NSFileNoSuchFileError {
                    return UbiquitousDownloadState(isAvailable: false)
                }
                throw error
            }
            guard identity.isUbiquitousItem == true else { return UbiquitousDownloadState(isAvailable: true) }
            let values = try freshURL.resourceValues(forKeys: [
                .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey
            ])
            if Self.isUbiquitousItemAvailable(values.ubiquitousItemDownloadingStatus) {
                return UbiquitousDownloadState(isAvailable: true)
            }
            let error = values.allValues[.ubiquitousItemDownloadingErrorKey] as? NSError
            return UbiquitousDownloadState(isAvailable: false, downloadingError: error)
        }
    }

    // 无进展超过上限才结束；有真实下载进度时继续等待，取消仍立即向整批上传播。
    static func waitForDownloadProgress(
        timeout: TimeInterval = 30, pollInterval: TimeInterval = 0.25,
        previousDownloadError: NSError? = nil,
        state: () async throws -> UbiquitousDownloadState
    ) async throws {
        var ignoredDownloadError = previousDownloadError
        var lastProgress = 0.0
        var lastProgressAt = ProcessInfo.processInfo.systemUptime
        while true {
            try Task.checkCancellation()
            let current = try await state()
            try Task.checkCancellation()
            if current.isAvailable { return }
            // 上次下载的错误只在它仍被元数据缓存时忽略；清除后同样的错误再次出现也属于本次失败。
            if let error = current.downloadingError {
                if !error.isEqual(ignoredDownloadError) { throw error }
            } else { ignoredDownloadError = nil }
            let now = ProcessInfo.processInfo.systemUptime
            if let progress = current.percentDownloaded, progress.isFinite, progress > lastProgress {
                lastProgress = progress
                lastProgressAt = now
            }
            if now - lastProgressAt >= timeout { throw ImportError.downloadTimedOut }
            try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }

    private func waitForUbiquitousDownload(_ sourceURL: URL, wasPlaceholder: Bool = false) async throws {
        let accessGranted = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessGranted { sourceURL.stopAccessingSecurityScopedResource() } }
        let previousError = try await ubiquitousDownloadState(sourceURL, waitsForCloudFile: wasPlaceholder).downloadingError
        try await Self.runInBackground {
            try Self.requestUbiquitousDownloadIfNeeded(sourceURL, waitsForCloudFile: wasPlaceholder)
        }
        let monitor = await UbiquitousDownloadProgressMonitor(sourceURL: sourceURL)
        do {
            try await Self.waitForDownloadProgress(previousDownloadError: previousError) {
                var state = try await self.ubiquitousDownloadState(sourceURL, waitsForCloudFile: wasPlaceholder)
                if !state.isAvailable { state.percentDownloaded = await monitor.percentDownloaded() }
                return state
            }
            await monitor.stop()
        } catch {
            await monitor.stop()
            throw error
        }
    }

    private static func runInBackground<Value: Sendable>(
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

    private static func requestUbiquitousDownloadIfNeeded(_ sourceURL: URL, waitsForCloudFile: Bool = false) throws {
        var freshURL = sourceURL
        freshURL.removeAllCachedResourceValues()
        let identity: URLResourceValues
        do { identity = try freshURL.resourceValues(forKeys: [.isUbiquitousItemKey]) }
        catch {
            let fileError = error as NSError
            guard waitsForCloudFile, fileError.domain == NSCocoaErrorDomain,
                  fileError.code == NSFileReadNoSuchFileError || fileError.code == NSFileNoSuchFileError else { throw error }
            try FileManager.default.startDownloadingUbiquitousItem(at: sourceURL)
            return
        }
        guard identity.isUbiquitousItem == true else { return }
        let initialValues = try freshURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        if isUbiquitousItemAvailable(initialValues.ubiquitousItemDownloadingStatus) {
            return
        }

        try FileManager.default.startDownloadingUbiquitousItem(at: sourceURL)
    }

    private static func isUbiquitousItemAvailable(
        _ status: URLUbiquitousItemDownloadingStatus?
    ) -> Bool {
        status == .current || status == .downloaded
    }

    private static func readDataCoordinated(from sourceURL: URL, coordinator: NSFileCoordinator) throws -> Data {
        try withCoordinatedRead(from: sourceURL, coordinator: coordinator) { try Data(contentsOf: $0, options: .mappedIfSafe) }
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

    fileprivate static func contentHashForReadableFile(at url: URL) async throws -> String {
        return try await Self.runInBackground(priority: .utility) {
            let data: Data
            do {
                data = try Data(contentsOf: url, options: .mappedIfSafe)
            } catch {
                throw ImportError.cannotReadFile
            }
            return Self.sha256Hex(for: data)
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

    private static func sourceFileName(from url: URL) -> String {
        var fileName = url.lastPathComponent
        if url.pathExtension.lowercased() == "icloud" {
            fileName = url.deletingPathExtension().lastPathComponent
            if fileName.hasPrefix(".") {
                fileName.removeFirst()
            }
        }
        return fileName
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

    private static func sha256Hex(for data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func cleanUpFailedImport(
        _ preparedImport: PreparedImport,
        deletingDatabaseRecord: Bool
    ) async {
        let bookID = preparedImport.draft.id
        let bookDirectoryURL = preparedImport.bookDirectoryURL
        try? AppFileStore.removeBookFiles(at: bookDirectoryURL)

        guard deletingDatabaseRecord else {
            return
        }

        let libraryRepository = libraryRepository
        await Task.detached {
            try? await libraryRepository.deleteBook(id: bookID)
        }.value
    }

    private static func visibleCharacterCount(in text: String) -> Int {
        text.unicodeScalars.lazy.filter { !$0.properties.isWhitespace }.count
    }

    private static func containsVisibleContent(_ text: String) -> Bool {
        text.unicodeScalars.contains { !$0.properties.isWhitespace }
    }
}

private struct PreparedImport: Sendable {
    let draft: ImportedBookDraft
    let bookDirectoryURL: URL
}

private struct ImportPreparationCandidate: Sendable {
    let bookID: UUID
    let bookDirectoryURL: URL
    let contentURL: URL
    let contentPath: String
    let sourceDisplayPath: String
    let sourceFileName: String
    let sourceTitle: String
    let sourceAuthor: String?
    let sourceIntro: String?
    let targetGroupID: UUID?
    let decodedText: TXTTextDecoder.DecodedText
    let utf8Data: Data
    let contentHash: String
}

/// 缺失哈希只集中整理一次，并发导入共用同一任务，不再每本书遍历整个书架。
private actor ImportContentHashIndex {
    let fileStore: AppFileStore
    let repository: any LibraryRepository
    private var prepared = false
    private var task: Task<Void, Error>?

    init(fileStore: AppFileStore, repository: any LibraryRepository) {
        self.fileStore = fileStore
        self.repository = repository
    }

    func prepare() async throws {
        try Task.checkCancellation()
        if prepared { return }
        let worker: Task<Void, Error>
        if let task { worker = task }
        else {
            let fileStore = fileStore
            let repository = repository
            worker = Task(priority: .utility) {
                do {
                    let books = try await repository.fetchBooksMissingContentHash()
                    for book in books {
                        guard let url = try? fileStore.url(forRelativePath: book.sourcePath) else { continue }
                        let hash: String
                        do { hash = try await ImportService.contentHashForReadableFile(at: url) }
                        catch { continue }
                        try await repository.saveBookContentHash(id: book.id, contentHash: hash)
                    }
                    self.prepared = true
                    self.task = nil
                } catch {
                    self.task = nil
                    throw error
                }
            }
            task = worker
        }
        // 调用者立即响应取消，共享回填独立完成；取消不能清除另一调用者正在复用的任务。
        try await ImportHashPreparationWaiter().wait(for: worker)
        try Task.checkCancellation()
    }
}

// 元数据查询在主运行循环工作，单个等待结束或取消后立即停止，不遗留后台下载任务。
@MainActor
private final class UbiquitousDownloadProgressMonitor {
    private let query = NSMetadataQuery()
    private let sourcePath: String

    init(sourceURL: URL) {
        sourcePath = sourceURL.resolvingSymlinksInPath().standardizedFileURL.path
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope, NSMetadataQueryUbiquitousDataScope,
            NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope]
        query.predicate = NSPredicate(format: "%K == %@", NSMetadataItemFSNameKey, sourceURL.lastPathComponent)
        query.start()
    }

    func percentDownloaded() -> Double? {
        query.disableUpdates()
        defer { query.enableUpdates() }
        for case let item as NSMetadataItem in query.results {
            guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                  url.resolvingSymlinksInPath().standardizedFileURL.path == sourcePath else { continue }
            return (item.value(forAttribute: NSMetadataUbiquitousItemPercentDownloadedKey) as? NSNumber)?.doubleValue
        }
        return nil
    }

    func stop() { query.stop() }
}

private enum ImportExecutionContext {
    @TaskLocal static var priority: TaskPriority = .userInitiated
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

/// 本地文件先消费，最多三本云端文件并发准备；每次只调用一个导入操作，不缓存正文数据。
enum ImportBatchPipeline {
    private struct PreparedFile: Sendable {
        let index: Int
        var failure: String? = nil
    }

    static func run(
        pendingIndexes: [Int],
        isAvailable: (Int) async throws -> Bool,
        download: @escaping @Sendable (Int) async throws -> Void,
        importFile: (Int, String?) async throws -> Void,
        waitingForDownload: (Int) async -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: PreparedFile.self) { group in
            defer { group.cancelAll() }
            var cursor = 0
            var active = Set<Int>()
            let prepare: @Sendable (Int) async throws -> PreparedFile = { index in
                do {
                    try Task.checkCancellation()
                    try await download(index)
                    try Task.checkCancellation()
                    return PreparedFile(index: index)
                } catch {
                    try Task.checkCancellation()
                    return PreparedFile(index: index, failure: error.localizedDescription)
                }
            }
            var cloud: [Int] = []
            // 边检查边导入/预取，不再等整个目录的云端元数据预检完成。
            for index in pendingIndexes {
                try Task.checkCancellation()
                let available: Bool
                do { available = try await isAvailable(index) }
                catch {
                    try Task.checkCancellation()
                    try await importFile(index, error.localizedDescription)
                    continue
                }
                if available {
                    try await importFile(index, nil)
                } else if active.count < 3 {
                    active.insert(index)
                    group.addTask(priority: .utility) { try await prepare(index) }
                    if active.count == 1 { await waitingForDownload(index) }
                } else {
                    cloud.append(index)
                }
            }
            while !active.isEmpty {
                try Task.checkCancellation()
                if let index = active.min() { await waitingForDownload(index) }
                guard let file = try await group.next() else { break }
                active.remove(file.index)
                if cursor < cloud.count {
                    let index = cloud[cursor]
                    active.insert(index)
                    group.addTask(priority: .utility) { try await prepare(index) }
                    cursor += 1
                }
                try Task.checkCancellation()
                try await importFile(file.index, file.failure)
            }
        }
    }
}
