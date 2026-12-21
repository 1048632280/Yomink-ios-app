import Darwin
import Foundation
import OSLog

// 等待数据库提交时也要保留书籍的操作权，不同书籍可以并行处理。
actor BookFileOperations {
    private var active: Set<UUID> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withAccess<T: Sendable>(
        to ids: Set<UUID>, perform: @Sendable () async throws -> T
    ) async throws -> T {
        while !active.isDisjoint(with: ids) {
            try Task.checkCancellation()
            await withCheckedContinuation { waiters.append($0) }
        }
        try Task.checkCancellation()
        active.formUnion(ids)
        defer {
            active.subtract(ids)
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }
        return try await perform()
    }
}

final class AppFileStore: @unchecked Sendable {
    private static let recoveryLogger = Logger(subsystem: "com.yomink.reader", category: "FileRecovery")
    enum StoreError: LocalizedError {
        case missingSystemDirectory(FileManager.SearchPathDirectory)
        case invalidRelativePath(String)
        case cannotRestoreContent

        var errorDescription: String? {
            switch self {
            case let .missingSystemDirectory(directory):
                return "Missing system directory: \(directory)"
            case let .invalidRelativePath(path):
                return "Invalid relative path: \(path)"
            case .cannotRestoreContent:
                return NSLocalizedString("import.error.cannotRestore", comment: "")
            }
        }
    }

    private let stagingLock = NSLock()
    let bookOperations = BookFileOperations()
    let booksURL: URL
    let applicationSupportURL: URL
    let databaseURL: URL

    init(fileManager: FileManager = .default) throws {
        guard let supportRootURL = fileManager.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first else {
            throw StoreError.missingSystemDirectory(.applicationSupportDirectory)
        }

        let applicationSupportURL = supportRootURL
            .appendingPathComponent("Yomink", isDirectory: true)
        let booksURL = applicationSupportURL.appendingPathComponent("Books", isDirectory: true)
        let databaseURL = applicationSupportURL
            .appendingPathComponent("yomink.sqlite", isDirectory: false)

        try Self.createRequiredDirectories(
            fileManager: fileManager,
            booksURL: booksURL,
            applicationSupportURL: applicationSupportURL
        )

        self.booksURL = booksURL
        self.applicationSupportURL = applicationSupportURL
        self.databaseURL = databaseURL
    }

    private init(
        booksURL: URL,
        applicationSupportURL: URL,
        databaseURL: URL
    ) {
        self.booksURL = booksURL
        self.applicationSupportURL = applicationSupportURL
        self.databaseURL = databaseURL
    }

    static func preview(rootURL: URL? = nil) throws -> AppFileStore {
        let fileManager = FileManager.default
        let rootURL = rootURL ?? fileManager.temporaryDirectory
            .appendingPathComponent("YominkPreview", isDirectory: true)
        let supportURL = rootURL
            .appendingPathComponent("ApplicationSupport", isDirectory: true)
            .appendingPathComponent("Yomink", isDirectory: true)
        let booksURL = supportURL.appendingPathComponent("Books", isDirectory: true)

        try createRequiredDirectories(
            fileManager: fileManager,
            booksURL: booksURL,
            applicationSupportURL: supportURL
        )

        return AppFileStore(
            booksURL: booksURL,
            applicationSupportURL: supportURL,
            databaseURL: supportURL.appendingPathComponent("preview.sqlite")
        )
    }

    func bookDirectoryURL(for bookID: UUID) -> URL {
        booksURL.appendingPathComponent(bookID.uuidString.lowercased(), isDirectory: true)
    }

    func contentURL(for bookID: UUID) -> URL {
        bookDirectoryURL(for: bookID)
            .appendingPathComponent("content.txt", isDirectory: false)
    }

    // 来源已命中书库的正文哈希。与删书暂存互斥，只允许恢复缺失文件或原文的严格前缀。
    func restoreBookContentIfNeeded(_ book: Book, data: Data) throws -> Bool {
        stagingLock.lock()
        defer { stagingLock.unlock() }
        let manager = FileManager.default
        let directory = bookDirectoryURL(for: book.id)
        let content = contentURL(for: book.id)
        guard try relativePath(for: content) == book.sourcePath else {
            throw StoreError.invalidRelativePath(book.sourcePath)
        }
        func fileType(at url: URL) throws -> FileAttributeType? {
            do {
                let attributes = try manager.attributesOfItem(atPath: url.path)
                guard let type = attributes[.type] as? FileAttributeType else { throw CocoaError(.fileReadUnknown) }
                return type
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                return nil
            }
        }
        guard Int64(data.count) == book.fileSize else { throw CocoaError(.fileReadCorruptFile) }
        let directoryType = try fileType(at: directory)
        if let directoryType {
            guard directoryType == .typeDirectory else { throw CocoaError(.fileReadCorruptFile) }
            if let type = try fileType(at: content) {
                guard type == .typeRegular else { throw CocoaError(.fileReadCorruptFile) }
                let saved = try Data(contentsOf: content, options: .mappedIfSafe)
                if saved == data { return false }
                guard saved.count < data.count, data.prefix(saved.count) == saved else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        } else if hasStagedBookDeletions {
            let staged = try manager.contentsOfDirectory(at: deletionStagingURL(), includingPropertiesForKeys: nil)
            guard !staged.contains(where: { Self.bookID(fromStagedDeletionURL: $0) == book.id }) else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        try Task.checkCancellation()
        do {
            if directoryType == nil { try manager.createDirectory(at: directory, withIntermediateDirectories: false) }
            try data.write(to: content, options: .atomic)
            return true
        } catch {
            if directoryType == nil { _ = rmdir(directory.path) }
            throw StoreError.cannotRestoreContent
        }
    }

    private var pendingImportsURL: URL {
        applicationSupportURL.appendingPathComponent(".importing", isDirectory: true)
    }

    private func importMarker(for id: UUID) -> URL {
        pendingImportsURL.appendingPathComponent(id.uuidString.lowercased(), isDirectory: false)
    }

    // 只给新建的随机目录写标记。标记先于正文落盘，数据库提交后才能移除。
    func writePendingImport(id: UUID, data: Data) throws {
        let manager = FileManager.default
        let directory = bookDirectoryURL(for: id)
        let content = contentURL(for: id)
        let marker = importMarker(for: id)
        guard !manager.fileExists(atPath: directory.path) else { throw CocoaError(.fileWriteFileExists) }
        try manager.createDirectory(at: pendingImportsURL, withIntermediateDirectories: true)
        let path = try relativePath(for: content)
        try Data(path.utf8).write(to: marker, options: .withoutOverwriting)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        } catch {
            try? manager.removeItem(at: marker)
            throw error
        }
        do {
            try Task.checkCancellation()
            try data.write(to: content, options: .withoutOverwriting)
        } catch {
            finishPendingImport(id: id, committed: false)
            throw error
        }
    }

    func finishPendingImport(id: UUID, committed: Bool) {
        let manager = FileManager.default
        let content = contentURL(for: id)
        let directory = bookDirectoryURL(for: id)
        do {
            if manager.fileExists(atPath: directory.path) {
                let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values.isDirectory == true, values.isSymbolicLink != true else {
                    throw StoreError.invalidRelativePath(directory.lastPathComponent)
                }
            }
            if committed {
                let values = try content.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            } else {
                // 只移除该次导入的正文，目录中有其他内容时保留现场。
                if manager.fileExists(atPath: content.path) {
                    let values = try content.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    try manager.removeItem(at: content)
                }
                if rmdir(directory.path) != 0 && errno != ENOENT {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            try manager.removeItem(at: importMarker(for: id))
        } catch {
            Self.recoveryLogger.error("导入收尾失败，保留标记：\(id.uuidString, privacy: .public)，\(error.localizedDescription, privacy: .public)")
        }
    }

    // 启动仅枚举应用登记的待提交项，绝不从 Books 目录差集推断可删除文件。
    func pendingImports() throws -> [UUID: String] {
        let manager = FileManager.default
        guard manager.fileExists(atPath: pendingImportsURL.path) else { return [:] }
        let values = try pendingImportsURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw StoreError.invalidRelativePath(pendingImportsURL.lastPathComponent)
        }
        let markers = try manager.contentsOfDirectory(at: pendingImportsURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        var paths: [UUID: String] = [:]
        for marker in markers {
            guard let id = UUID(uuidString: marker.lastPathComponent),
                  marker.lastPathComponent == id.uuidString.lowercased(),
                  let values = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let path = try? String(contentsOf: marker, encoding: .utf8),
                  path == (try? relativePath(for: contentURL(for: id))) else {
                Self.recoveryLogger.error("待提交标记无效，保留现场")
                continue
            }
            paths[id] = path
        }
        return paths
    }

    func stageBookFilesForDeletion(id bookID: UUID) throws -> URL? {
        stagingLock.lock()
        defer { stagingLock.unlock() }
        let bookDirectoryURL = bookDirectoryURL(for: bookID)
        guard FileManager.default.fileExists(atPath: bookDirectoryURL.path) else {
            return nil
        }

        let deletionStagingURL = deletionStagingURL()
        try FileManager.default.createDirectory(
            at: deletionStagingURL,
            withIntermediateDirectories: true
        )

        let stagedURL = deletionStagingURL.appendingPathComponent(
            "\(bookID.uuidString.lowercased())-\(UUID().uuidString)",
            isDirectory: true
        )
        try FileManager.default.moveItem(at: bookDirectoryURL, to: stagedURL)
        return stagedURL
    }

    func restoreStagedBookFiles(_ stagedURL: URL, id bookID: UUID) throws {
        let bookDirectoryURL = bookDirectoryURL(for: bookID)
        // 目标被另一操作恢复时不能先删除目标，保留冲突暂存项交给启动核对。
        try FileManager.default.moveItem(at: stagedURL, to: bookDirectoryURL)
    }

    func removeStagedBookFiles(_ stagedURL: URL) throws {
        guard FileManager.default.fileExists(atPath: stagedURL.path) else {
            return
        }
        try FileManager.default.removeItem(at: stagedURL)
    }

    var hasStagedBookDeletions: Bool {
        FileManager.default.fileExists(atPath: deletionStagingURL().path)
    }

    func recoverStagedBookDeletions(validBookIDs: Set<UUID>) throws {
        let stagingURL = deletionStagingURL()
        guard FileManager.default.fileExists(atPath: stagingURL.path) else {
            return
        }

        let stagedURLs = try FileManager.default.contentsOfDirectory(
            at: stagingURL,
            includingPropertiesForKeys: [.isDirectoryKey]
        )
        defer { finishDeletionBatch() }
        for stagedURL in stagedURLs {
            do {
                let values = try stagedURL.resourceValues(forKeys: [.isDirectoryKey])
                guard values.isDirectory == true else {
                    try removeStagedBookFiles(stagedURL)
                    continue
                }
                guard let bookID = Self.bookID(fromStagedDeletionURL: stagedURL) else {
                    try removeStagedBookFiles(stagedURL)
                    continue
                }
                let bookDirectoryURL = bookDirectoryURL(for: bookID)
                if validBookIDs.contains(bookID),
                   !FileManager.default.fileExists(atPath: bookDirectoryURL.path) {
                    try restoreStagedBookFiles(stagedURL, id: bookID)
                } else {
                    try removeStagedBookFiles(stagedURL)
                }
            } catch {
                Self.recoveryLogger.error("单项暂存删书恢复失败，保留文件继续处理其他书籍：\(stagedURL.lastPathComponent, privacy: .public)，\(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// 数据库只保存位于应用私有存储根目录下的相对路径。
    func relativePath(for url: URL) throws -> String {
        let rootURL = applicationSupportURL.standardizedFileURL
        let targetURL = url.standardizedFileURL
        let rootPath = rootURL.path
        let targetPath = targetURL.path

        guard targetPath == rootPath || targetPath.hasPrefix(rootPath + "/") else {
            throw StoreError.invalidRelativePath(targetPath)
        }

        let relativePath = String(targetPath.dropFirst(rootPath.count))
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return relativePath
    }

    func url(forRelativePath relativePath: String) throws -> URL {
        let pathComponents = relativePath.split(separator: "/")
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !pathComponents.contains("..")
        else {
            throw StoreError.invalidRelativePath(relativePath)
        }

        return applicationSupportURL.appendingPathComponent(relativePath, isDirectory: false)
    }

    private static func createRequiredDirectories(
        fileManager: FileManager,
        booksURL: URL,
        applicationSupportURL: URL
    ) throws {
        try fileManager.createDirectory(
            at: applicationSupportURL,
            withIntermediateDirectories: true
        )
        try fileManager.createDirectory(
            at: booksURL,
            withIntermediateDirectories: true
        )
    }

    private func deletionStagingURL() -> URL {
        booksURL.appendingPathComponent(".deleting", isDirectory: true)
    }

    func finishDeletionBatch() {
        stagingLock.lock()
        defer { stagingLock.unlock() }
        // rmdir 原子地只删除空目录，不枚举或递归删除另一批操作的暂存项。
        if rmdir(deletionStagingURL().path) != 0 && errno != ENOENT && errno != ENOTEMPTY {
            Self.recoveryLogger.error("暂存目录收尾失败，保留至下次启动重试")
        }
    }

    private static func bookID(fromStagedDeletionURL stagedURL: URL) -> UUID? {
        let name = stagedURL.lastPathComponent
        guard name.count > 36 else {
            return nil
        }
        let idString = String(name.prefix(36))
        return UUID(uuidString: idString)
    }
}
