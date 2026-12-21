import Darwin
import Foundation
import OSLog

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

    private struct InvalidContent: LocalizedError {
        let title: String
        var errorDescription: String? {
            String(format: NSLocalizedString("library.export.invalidContent", comment: ""), title)
        }
    }

    struct ExportedFiles: Sendable {
        let urls: [URL]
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
        var names = ExportNames(directory: exportDirectory)
        let urls = try books.map { book in
            try Task.checkCancellation()
            let contentURL = try fileStore.url(forRelativePath: book.sourcePath)
            let destinationURL = exportDirectory.appendingPathComponent(
                names.reserve(title: book.title),
                isDirectory: false
            )
            try FileManager.default.copyItem(at: contentURL, to: destinationURL)
            let values = try destinationURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize, Int64(size) == book.fileSize else {
                throw InvalidContent(title: book.title)
            }
            return destinationURL
        }
        try Task.checkCancellation()
        completed = true
        return ExportedFiles(urls: urls, directoryURL: exportDirectory)
    }

    static func scheduleCleanup(of directoryURL: URL) {
        DispatchQueue.global(qos: .utility).async { cleanupExportDirectory(directoryURL) }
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

    private struct ExportNames {
        private let byteLimit: Int
        private var nextSuffix: [String: Int] = [:]
        private var used = Set<String>()

        init(directory: URL) {
            let nameLimit = pathconf(directory.path, Int32(_PC_NAME_MAX))
            // 同时为目录后的斜杠与结尾零字节预留空间。
            byteLimit = min(nameLimit > 0 ? nameLimit : 255, Int(PATH_MAX) - directory.path.utf8.count - 2)
        }

        mutating func reserve(title: String) -> String {
            let base = BookExportService.sanitizedExportFileName(title).precomposedStringWithCanonicalMapping
            let first = fileName(base, number: 1)
            let key = first.lowercased()
            var number = nextSuffix[key, default: 1]
            while true {
                let candidate = number == 1 ? first : fileName(base, number: number)
                number += 1
                // 已有名为「书名 2」的书、截短和不同大小写都可能与自动后缀冲突。
                if used.insert(candidate.lowercased()).inserted {
                    nextSuffix[key] = number
                    return candidate
                }
            }
        }

        private func fileName(_ base: String, number: Int) -> String {
            let suffix = number == 1 ? ".txt" : " \(number).txt"
            let limit = byteLimit - suffix.utf8.count
            var end = base.startIndex
            var bytes = 0
            while end < base.endIndex {
                let next = base.index(after: end)
                bytes += base[end..<next].utf8.count
                guard bytes <= limit else { break }
                end = next
            }
            return (end == base.startIndex ? "_" : String(base[..<end])) + suffix
        }
    }

    private static func sanitizedExportFileName(_ fileName: String) -> String {
        let illegalCharacters = CharacterSet(charactersIn: "/\\?%*|\"<>:")
            .union(.newlines)
            // 格式控制字符中的连接符参与 Emoji 与文字组合，不能在截断前拆散字形。
            .union(.controlCharacters.subtracting(CharacterSet(charactersIn: "\u{200C}\u{200D}")))
        let sanitized = fileName
            .components(separatedBy: illegalCharacters)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "." || $0.isWhitespace })
        return sanitized.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : String(sanitized)
    }
}

