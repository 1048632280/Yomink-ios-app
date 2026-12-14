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
                if accessGranted { sourceURL.stopAccessingSecurityScopedResource() }
            }
            guard Self.isSupportedTextFile(sourceURL) else { throw ImportError.unsupportedFileType }
            try Self.requestUbiquitousDownloadIfNeeded(sourceURL)
            let data: Data
            do {
                data = try Self.readDataCoordinated(from: sourceURL)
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

                let chapters = chapterIndexer.indexChapters(for: candidate.decodedText.text)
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

    private static func requestUbiquitousDownloadIfNeeded(_ sourceURL: URL) throws {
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

        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: sourceURL)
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

    private static func withCoordinatedRead<Value>(from sourceURL: URL, _ read: (URL) throws -> Value) throws -> Value {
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

    private static func isSupportedTextFile(_ url: URL) -> Bool {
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
