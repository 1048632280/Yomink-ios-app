import CryptoKit
import Foundation
import OSLog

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
            }
        }
    }

    private let fileStore: AppFileStore
    private let libraryRepository: any LibraryRepository
    private let decoder: TXTTextDecoder
    private let chapterIndexer: ChapterIndexer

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
        progress: ((ImportBatchProgress) async -> Void)? = nil
    ) async throws -> ImportBatchSummary {
        let accessGranted = directoryURL.startAccessingSecurityScopedResource()
        defer {
            if accessGranted {
                directoryURL.stopAccessingSecurityScopedResource()
            }
        }

        if let progress = progress {
            await progress(
                ImportBatchProgress(
                    phase: .scanning,
                    processedCount: 0,
                    totalCount: 0,
                    currentFileName: nil
                )
            )
        }

        let sourceURLs = try await supportedTextFiles(in: directoryURL)
        var summary = ImportBatchSummary(
            totalCount: sourceURLs.count,
            importedBooks: [],
            duplicateBooks: [],
            failures: []
        )

        guard !sourceURLs.isEmpty else {
            return summary
        }

        requestUbiquitousDownloads(for: sourceURLs)

        for (index, sourceURL) in sourceURLs.enumerated() {
            try Task.checkCancellation()
            if await needsUbiquitousDownload(sourceURL),
               let progress = progress {
                await progress(
                    ImportBatchProgress(
                        phase: .downloading,
                        processedCount: index,
                        totalCount: sourceURLs.count,
                        currentFileName: Self.sourceFileName(from: sourceURL)
                    )
                )
            }

            if let progress = progress {
                await progress(
                    ImportBatchProgress(
                        phase: .importing,
                        processedCount: index,
                        totalCount: sourceURLs.count,
                        currentFileName: Self.sourceFileName(from: sourceURL)
                    )
                )
            }

            do {
                switch try await importBookCheckingDuplicate(
                    from: sourceURL,
                    targetGroupID: targetGroupID
                ) {
                case let .imported(book):
                    summary.importedBooks.append(book)
                case let .duplicate(book):
                    summary.duplicateBooks.append(book)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                summary.failures.append(
                    ImportBatchFailure(
                        fileName: Self.sourceFileName(from: sourceURL),
                        errorDescription: error.localizedDescription
                    )
                )
            }

            if let progress = progress {
                await progress(
                    ImportBatchProgress(
                        phase: .importing,
                        processedCount: index + 1,
                        totalCount: sourceURLs.count,
                        currentFileName: nil
                    )
                )
            }
        }

        return summary
    }

    func findExistingBook(for sourceURL: URL) async throws -> Book? {
        let contentHash = try await contentHash(for: sourceURL)
        return try await findExistingBook(contentHash: contentHash)
    }

    private func supportedTextFiles(in directoryURL: URL) async throws -> [URL] {
        try await Task.detached(priority: .userInitiated) {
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
                .isRegularFileKey,
                .isDirectoryKey,
                .isPackageKey,
                .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey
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

            var sourceURLs: [URL] = []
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

                sourceURLs.append(fileURL)
            }

            return sourceURLs.sorted { lhs, rhs in
                lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
            }
        }.value
    }

    private func findExistingBook(contentHash: String) async throws -> Book? {
        if let existingBook = try await libraryRepository.findBook(contentHash: contentHash) {
            return existingBook
        }

        let books = try await libraryRepository.fetchBooks(
            scope: .all,
            sortOrder: .importedAt
        )
        for book in books where book.contentHash == nil {
            guard let url = try? fileStore.url(forRelativePath: book.sourcePath) else {
                continue
            }
            guard let hash = try? await contentHashForReadableFile(at: url),
                  hash == contentHash else {
                continue
            }
            return book
        }
        return nil
    }

    private func persistPreparedImport(_ preparedImport: PreparedImport) async throws -> Book {
        do {
            try Task.checkCancellation()
            let book = try await libraryRepository.insertImportedBook(preparedImport.draft)
            try Task.checkCancellation()
            return book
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

        return try await Task.detached(priority: .userInitiated) {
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

            let bookID = UUID()
            let contentURL = fileStore.contentURL(for: bookID)
            let contentPath = try fileStore.relativePath(for: contentURL)

            let data: Data
            do {
                data = try Self.readDataCoordinated(from: sourceURL)
            } catch {
                throw ImportError.cannotReadFile
            }
            try Task.checkCancellation()
            let decodedText = try decoder.decode(data)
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
        }.value
    }

    private func finalizeImport(
        from candidate: ImportPreparationCandidate,
        tagIDs: Set<UUID>
    ) async throws -> PreparedImport {
        let chapterIndexer = chapterIndexer
        return try await Task.detached(priority: .userInitiated) {
            let fileManager = FileManager.default

            do {
                try fileManager.createDirectory(
                    at: candidate.bookDirectoryURL,
                    withIntermediateDirectories: true
                )
            } catch {
                throw ImportError.cannotReadFile
            }

            do {
                try Task.checkCancellation()
                do {
                    try candidate.utf8Data.write(to: candidate.contentURL, options: .atomic)
                } catch {
                    throw ImportError.cannotWriteUTF8Content
                }
                try Task.checkCancellation()

                let importedAt = Date()
                let draft = ImportedBookDraft(
                    id: candidate.bookID,
                    title: candidate.sourceTitle,
                    author: candidate.sourceAuthor,
                    intro: candidate.sourceIntro,
                    fileName: candidate.sourceFileName,
                    fileSize: Int64(candidate.utf8Data.count),
                    encoding: candidate.decodedText.encodingName,
                    wordCount: Self.visibleCharacterCount(in: candidate.decodedText.text),
                    contentHash: candidate.contentHash,
                    chapters: chapterIndexer.indexChapters(for: candidate.decodedText.text),
                    importedAt: importedAt,
                    importSourceDisplayPath: candidate.sourceDisplayPath,
                    sourcePath: candidate.contentPath,
                    groupID: candidate.targetGroupID,
                    tagIDs: tagIDs
                )
                return PreparedImport(
                    draft: draft,
                    bookDirectoryURL: candidate.bookDirectoryURL
                )
            } catch {
                try? AppFileStore.removeBookFiles(at: candidate.bookDirectoryURL)
                throw error
            }
        }.value
    }

    private func validateImportSource(_ sourceURL: URL) async throws {
        try await Task.detached(priority: .userInitiated) {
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
            try Self.withCoordinatedRead(from: sourceURL) { coordinatedURL in
                let handle = try FileHandle(forReadingFrom: coordinatedURL)
                try handle.close()
            }
        }.value
    }

    private func contentHash(for sourceURL: URL) async throws -> String {
        let decoder = decoder
        return try await Task.detached(priority: .userInitiated) {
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
                data = try Self.readDataCoordinated(from: sourceURL)
            } catch {
                throw ImportError.cannotReadFile
            }
            let decodedText = try decoder.decode(data)
            return Self.sha256Hex(for: Data(decodedText.text.utf8))
        }.value
    }

    private func needsUbiquitousDownload(_ sourceURL: URL) async -> Bool {
        (try? await Task.detached(priority: .utility) {
            let accessGranted = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if accessGranted {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
            }

            let values = try sourceURL.resourceValues(
                forKeys: [
                    .isUbiquitousItemKey,
                    .ubiquitousItemDownloadingStatusKey
                ]
            )
            guard values.isUbiquitousItem == true else {
                return false
            }

            return !Self.isUbiquitousItemAvailable(values.ubiquitousItemDownloadingStatus)
        }.value) ?? false
    }

    private func requestUbiquitousDownloads(for sourceURLs: [URL]) {
        _ = Task.detached(priority: .utility) {
            for sourceURL in sourceURLs {
                try Task.checkCancellation()
                let accessGranted = sourceURL.startAccessingSecurityScopedResource()
                defer {
                    if accessGranted {
                        sourceURL.stopAccessingSecurityScopedResource()
                    }
                }
                try? Self.requestUbiquitousDownloadIfNeeded(sourceURL)
            }
        }
    }

    static func triggerUbiquitousDownloadIfNeeded(_ sourceURL: URL) throws {
        let initialValues = try? sourceURL.resourceValues(
            forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey
            ]
        )
        guard initialValues?.isUbiquitousItem == true else {
            return
        }

        if isUbiquitousItemAvailable(initialValues?.ubiquitousItemDownloadingStatus) {
            return
        }

        try FileManager.default.startDownloadingUbiquitousItem(at: sourceURL)
    }

    private static func requestUbiquitousDownloadIfNeeded(_ sourceURL: URL) throws {
        do {
            try triggerUbiquitousDownloadIfNeeded(sourceURL)
        } catch {
            throw ImportError.cannotReadFile
        }
    }

    private static func isUbiquitousItemAvailable(
        _ status: URLUbiquitousItemDownloadingStatus?
    ) -> Bool {
        status == .current || status == .downloaded
    }

    private static func readDataCoordinated(from sourceURL: URL) throws -> Data {
        try withCoordinatedRead(from: sourceURL) { try Data(contentsOf: $0, options: .mappedIfSafe) }
    }

    static func withCoordinatedRead<Value>(from sourceURL: URL, _ read: (URL) throws -> Value) throws -> Value {
        let coordinator = NSFileCoordinator(filePresenter: nil)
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

    private func contentHashForReadableFile(at url: URL) async throws -> String {
        return try await Task.detached(priority: .utility) {
            let data: Data
            do {
                data = try Data(contentsOf: url, options: .mappedIfSafe)
            } catch {
                throw ImportError.cannotReadFile
            }
            return Self.sha256Hex(for: data)
        }.value
    }

    static func isSupportedTextFile(_ url: URL) -> Bool {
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

    static func sourceFileName(from url: URL) -> String {
        var fileName = url.lastPathComponent
        if url.pathExtension.lowercased() == "icloud" {
            fileName = url.deletingPathExtension().lastPathComponent
            if fileName.hasPrefix(".") {
                fileName.removeFirst()
            }
        }
        return fileName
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

private struct PreparedImport {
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

/// 外部分享只向界面交付私有副本，清理操作不得触及原始文档（沙盒 Inbox 系统副本除外）。
enum SharedImportFile {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Yomink", category: "SharedImport")

    private static var stagingRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("YominkSharedImports", isDirectory: true)
    }

    static var defaultInboxDirectory: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Inbox", isDirectory: true)
    }

    /// 调用方须在接收 URL 时尝试取得安全作用域，成功后保持到复制完成，并传入获取结果用于诊断。
    static func stage(
        from sourceURL: URL,
        securityScopeGranted: Bool,
        openInPlace: Bool? = nil,
        inboxDirectory: URL? = nil
    ) throws -> URL {
        guard sourceURL.isFileURL, ImportService.isSupportedTextFile(sourceURL) else {
            throw ImportService.ImportError.unsupportedFileType
        }
        let sourceLocation = SourceLocation.classify(sourceURL, inboxDirectory: inboxDirectory)
        let directory = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fileName = ImportService.sourceFileName(from: sourceURL)
        let destination = directory.appendingPathComponent(fileName, isDirectory: false)
        var step = AccessStep.downloadingUbiquitous
        do {
            // 来自 iCloud 云盘的占位或云端文件需先触发下载，再通过文件协调读取。
            try ImportService.triggerUbiquitousDownloadIfNeeded(sourceURL)
            step = .preparingCopy
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            step = .coordinatingRead
            try ImportService.withCoordinatedRead(from: sourceURL) { coordinatedURL in
                // 只复制数据，不要求文件提供器支持复制属性或完整的文件类型元数据。
                step = .openingSource
                let input = try FileHandle(forReadingFrom: coordinatedURL)
                defer { try? input.close() }
                step = .openingCopy
                guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let output = try FileHandle(forWritingTo: destination)
                defer { try? output.close() }
                while true {
                    step = .readingSource
                    guard let chunk = try input.read(upToCount: 1_048_576), !chunk.isEmpty else { break }
                    step = .writingCopy
                    try output.write(contentsOf: chunk)
                }
            }
            return destination
        } catch {
            let failure = error as NSError
            logger.error("外部文件暂存失败：环节 \(step.rawValue, privacy: .public)，来源 \(sourceLocation.rawValue, privacy: .public)，安全作用域 \(securityScopeGranted)，\(failure.domain, privacy: .public)，错误码 \(failure.code)")
            try? FileManager.default.removeItem(at: directory)
            throw AccessError(
                underlying: failure,
                step: step,
                securityScopeGranted: securityScopeGranted,
                openInPlace: openInPlace,
                sourceLocation: sourceLocation
            )
        }
    }

    /// 查找系统投递到沙盒 Documents/Inbox 且尚未处理的 TXT 文件。
    static func pendingInboxFileURL(in inboxDirectory: URL? = nil) -> URL? {
        guard let inbox = inboxDirectory ?? defaultInboxDirectory,
              FileManager.default.fileExists(atPath: inbox.path),
              let items = try? FileManager.default.contentsOfDirectory(
                  at: inbox,
                  includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
                  options: []
              )
        else { return nil }

        let candidates = items.filter { url in
            guard ImportService.isSupportedTextFile(url),
                  let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory != true,
                  values.isSymbolicLink != true
            else { return false }
            return true
        }
        return candidates.max { lhs, rhs in
            let lhsDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rhsDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if lhsDate != rhsDate { return lhsDate < rhsDate }
            return lhs.lastPathComponent < rhs.lastPathComponent
        }
    }

    static func isInboxFile(_ url: URL, inboxDirectory: URL? = nil) -> Bool {
        guard url.isFileURL,
              let inbox = inboxDirectory ?? defaultInboxDirectory else { return false }
        let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values?.isSymbolicLink != true, values?.isDirectory != true else { return false }
        let resolvedInbox = inbox.standardizedFileURL.resolvingSymlinksInPath()
        let resolvedParent = url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        return resolvedParent == resolvedInbox
    }

    /// 只能在当前接收事件已被界面确认接收后清理，后台暂存和过期请求不得删除投递文件。
    static func cleanupInboxFileIfNeeded(_ sourceURL: URL, inboxDirectory: URL? = nil) {
        guard isInboxFile(sourceURL, inboxDirectory: inboxDirectory) else { return }
        try? FileManager.default.removeItem(at: sourceURL)
    }

    enum SourceLocation: String {
        case inbox
        case ubiquitous
        case external

        var localizedDescription: String {
            NSLocalizedString("import.shared.location.\(rawValue)", comment: "")
        }

        static func classify(_ url: URL, inboxDirectory: URL? = nil) -> SourceLocation {
            if SharedImportFile.isInboxFile(url, inboxDirectory: inboxDirectory) {
                return .inbox
            }
            if url.pathExtension.lowercased() == "icloud"
                || (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true {
                return .ubiquitous
            }
            return .external
        }
    }

    enum AccessStep: String {
        case downloadingUbiquitous, preparingCopy, coordinatingRead, openingSource, openingCopy, readingSource, writingCopy

        var localizedDescription: String {
            NSLocalizedString("import.shared.step.\(rawValue)", comment: "")
        }
    }

    struct AccessError: LocalizedError {
        let underlying: NSError
        let step: AccessStep
        let securityScopeGranted: Bool
        var openInPlace: Bool? = nil
        var sourceLocation: SourceLocation = .external

        var errorDescription: String? {
            let message = String(format: NSLocalizedString("import.shared.fileAccessError", comment: ""),
                                 underlying.localizedDescription, underlying.domain, underlying.code)
            let scope = NSLocalizedString(securityScopeGranted ? "import.shared.scopeGranted" : "import.shared.scopeNotGranted", comment: "")
            let deliveryKey: String
            switch openInPlace {
            case true?: deliveryKey = "import.shared.delivery.original"
            case false?: deliveryKey = "import.shared.delivery.copy"
            case nil: deliveryKey = "import.shared.delivery.unspecified"
            }
            let detail = String(format: NSLocalizedString("import.shared.accessDiagnostics", comment: ""),
                                step.localizedDescription, sourceLocation.localizedDescription, scope,
                                NSLocalizedString(deliveryKey, comment: ""), errorCodes)
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
            let buildDetail = String(format: NSLocalizedString("import.shared.build", comment: ""), build)
            return message + "\n\n" + detail + "\n" + buildDetail
        }

        private var errorCodes: String {
            var codes: [String] = []
            var current: NSError? = underlying
            var visited: Set<ObjectIdentifier> = []
            // 保留底层系统错误码，不暴露源文件的完整路径或授权数据。
            while let error = current, codes.count < 4, visited.insert(ObjectIdentifier(error)).inserted {
                codes.append("\(error.domain) \(error.code)")
                current = error.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            return codes.joined(separator: " → ")
        }
    }

    static func discard(_ url: URL) {
        guard url.isFileURL else { return }
        let directory = url.deletingLastPathComponent().standardizedFileURL
        let root = stagingRoot.standardizedFileURL.resolvingSymlinksInPath()
        guard UUID(uuidString: directory.lastPathComponent) != nil,
              directory.resolvingSymlinksInPath().deletingLastPathComponent() == root,
              url.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent() == directory.resolvingSymlinksInPath()
        else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}
