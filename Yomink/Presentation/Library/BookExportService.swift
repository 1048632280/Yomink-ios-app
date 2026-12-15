import Foundation
import OSLog
import SwiftUI
import UIKit

enum BookExportService {
    private static let logger = Logger(subsystem: "com.yomink.reader", category: "ExportCleanup")
    private static let directoryLock = NSLock()
    private static var sessionDirectories: Set<String> = []
    private static let startupCleanup: Void = {
        DispatchQueue.global(qos: .utility).async { cleanupAbandonedExports() }
    }()

    static func scheduleStartupCleanup() { _ = startupCleanup }

    /// 只清理本进程未登记的旧导出；分享表持有期间仍保留登记，不依赖启动清理的执行时机。
    static func cleanupAbandonedExports(in directory: URL = FileManager.default.temporaryDirectory) {
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return }
        let directories: [URL]
        do {
            directories = try manager.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        } catch {
            logger.error("读取旧导出目录失败，不影响启动：\(error.localizedDescription, privacy: .public)")
            return
        }
        for url in directories {
            let prefix = "YominkExports-"
            guard url.lastPathComponent.hasPrefix(prefix),
                  UUID(uuidString: String(url.lastPathComponent.dropFirst(prefix.count))) != nil else { continue }
            do {
                let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else { continue }
                let path = directoryKey(url)
                directoryLock.lock()
                let isCurrentSession = sessionDirectories.contains(path)
                directoryLock.unlock()
                guard !isCurrentSession else { continue }
                // 当前会话的目录在创建前登记，且每次使用新 UUID，清理不会与新导出复用同一路径。
                try manager.removeItem(at: url)
            } catch {
                logger.error("旧导出目录清理失败，保留后续重试：\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private static func directoryKey(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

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
        directoryLock.lock()
        sessionDirectories.insert(directoryKey(exportDirectory))
        directoryLock.unlock()
        var completed = false
        defer {
            // 任意一本复制失败时，回收本次导出的全部临时副本。
            if !completed {
                cleanupExportDirectory(exportDirectory)
            }
        }

        try FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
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
        directoryLock.lock()
        sessionDirectories.remove(directoryKey(directoryURL))
        directoryLock.unlock()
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

