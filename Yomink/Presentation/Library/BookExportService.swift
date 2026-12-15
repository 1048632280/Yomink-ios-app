import Foundation
import SwiftUI
import UIKit

enum BookExportService {
    struct ExportedFiles: Sendable {
        let urls: [URL]
        let directoryURL: URL
    }

    struct ExportedFile {
        let url: URL
        let directoryURL: URL
    }

    static func prepareExport(for books: [Book], fileStore: AppFileStore) async throws -> ExportedFiles {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try exportURLs(for: books, fileStore: fileStore)
        }
        let result = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        do {
            try Task.checkCancellation()
            return result
        } catch {
            cleanupExportDirectory(result.directoryURL)
            throw error
        }
    }

    static func exportURL(for book: Book, fileStore: AppFileStore) throws -> ExportedFile {
        let export = try exportURLs(for: [book], fileStore: fileStore)
        return ExportedFile(url: export.urls[0], directoryURL: export.directoryURL)
    }

    static func exportURLs(for books: [Book], fileStore: AppFileStore) throws -> ExportedFiles {
        let exportDirectory = exportDirectoryURL()
        try FileManager.default.createDirectory(
            at: exportDirectory,
            withIntermediateDirectories: true
        )

        var completed = false
        defer {
            // 任意一本复制失败时，回收本次导出的全部临时副本。
            if !completed {
                cleanupExportDirectory(exportDirectory)
            }
        }

        var usedFileNames: Set<String> = []
        let urls = try books.map { book in
            try Task.checkCancellation()
            let contentURL = try fileStore.url(forRelativePath: book.sourcePath)
            let destinationURL = exportDirectory.appendingPathComponent(
                exportFileName(for: book, contentURL: contentURL, usedFileNames: &usedFileNames),
                isDirectory: false
            )
            try FileManager.default.copyItem(at: contentURL, to: destinationURL)
            return destinationURL
        }
        try Task.checkCancellation()
        completed = true
        return ExportedFiles(urls: urls, directoryURL: exportDirectory)
    }

    static func cleanupExportDirectory(_ directoryURL: URL) {
        try? FileManager.default.removeItem(at: directoryURL)
    }

    private static func exportDirectoryURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("YominkExports-\(UUID().uuidString)", isDirectory: true)
    }

    private static func exportFileName(
        for book: Book,
        contentURL: URL,
        usedFileNames: inout Set<String>
    ) -> String {
        let rawTitle = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = sanitizedExportFileName(
            rawTitle.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : rawTitle
        )
        let contentExtension = contentURL.pathExtension
        let fileExtension = contentExtension.isEmpty ? "txt" : contentExtension
        var candidate = "\(baseName).\(fileExtension)"
        var suffix = 2
        while usedFileNames.contains(candidate.precomposedStringWithCanonicalMapping.lowercased()) {
            candidate = "\(baseName) \(suffix).\(fileExtension)"
            suffix += 1
        }
        usedFileNames.insert(candidate.precomposedStringWithCanonicalMapping.lowercased())
        return candidate
    }

    private static func sanitizedExportFileName(_ fileName: String) -> String {
        let illegalCharacters = CharacterSet(charactersIn: "/\\?%*|\"<>:")
            .union(.newlines)
            .union(.controlCharacters)
        let sanitized = fileName
            .components(separatedBy: illegalCharacters)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "." || $0.isWhitespace })
        return sanitized.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : String(sanitized)
    }
}

