import CryptoKit
import Darwin
import Foundation
import OSLog

// 等待数据库提交时也要保留书籍的操作权，不同书籍可以并行处理。
actor BookFileOperations {
    private struct Waiter {
        let id: UUID
        let books: Set<UUID>
        let continuation: CheckedContinuation<Void, Error>
    }

    private var active: Set<UUID> = []
    private var waiters: [Waiter] = []

    func withAccess<T: Sendable>(
        to ids: Set<UUID>, perform: @Sendable () async throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        if active.isDisjoint(with: ids) {
            active.formUnion(ids)
        } else {
            let token = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    waiters.append(Waiter(id: token, books: ids, continuation: continuation))
                }
            } onCancel: {
                Task { await self.cancelWaiter(token) }
            }
        }
        defer { release(ids) }
        try Task.checkCancellation()
        return try await perform()
    }

    private func cancelWaiter(_ token: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == token }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release(_ ids: Set<UUID>) {
        active.subtract(ids)
        // 先登记再唤醒。即使唤醒后恰好取消，也由调用处的 defer 释放已登记的书。
        var index = 0
        while index < waiters.count {
            guard active.isDisjoint(with: waiters[index].books) else { index += 1; continue }
            let waiter = waiters.remove(at: index)
            active.formUnion(waiter.books)
            waiter.continuation.resume()
        }
    }
}

extension Data {
    var bookContentHash: String {
        SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined()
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
    // 只登记启动核对过唯一归属、但缺少完整正文的暂存目录。本次运行中的删除不能参与修复。
    private var interruptedDeletions: [UUID: URL] = [:]
    let bookOperations = BookFileOperations()
    let booksURL: URL
    let applicationSupportURL: URL
    let databaseURL: URL
    private let ownedPreviewRoot: URL?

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
        ownedPreviewRoot = nil
    }

    private init(previewRoot: URL?) throws {
        let fileManager = FileManager.default
        // 只回收预览自行创建的目录。调用方传入的目录可以跨实例重开。
        let rootURL: URL
        if let previewRoot {
            rootURL = previewRoot
            ownedPreviewRoot = nil
        } else {
            rootURL = fileManager.temporaryDirectory.appendingPathComponent("YominkPreview-\(UUID())", isDirectory: true)
            try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: false)
            ownedPreviewRoot = rootURL
        }
        applicationSupportURL = rootURL
            .appendingPathComponent("ApplicationSupport", isDirectory: true)
            .appendingPathComponent("Yomink", isDirectory: true)
        booksURL = applicationSupportURL.appendingPathComponent("Books", isDirectory: true)
        databaseURL = applicationSupportURL.appendingPathComponent("preview.sqlite")
        try Self.createRequiredDirectories(
            fileManager: fileManager,
            booksURL: booksURL,
            applicationSupportURL: applicationSupportURL
        )
    }

    static func preview(rootURL: URL? = nil) throws -> AppFileStore {
        try AppFileStore(previewRoot: rootURL)
    }

    deinit {
        if let ownedPreviewRoot { try? FileManager.default.removeItem(at: ownedPreviewRoot) }
    }

    func bookDirectoryURL(for bookID: UUID) -> URL {
        booksURL.appendingPathComponent(bookID.uuidString.lowercased(), isDirectory: true)
    }

    func contentURL(for bookID: UUID) -> URL {
        bookDirectoryURL(for: bookID)
            .appendingPathComponent("content.txt", isDirectory: false)
    }

    // 调用方持有这本书的操作权。整本比对和写入不占用其它书共用的暂存目录锁。
    func restoreBookContentIfNeeded(_ book: Book, data: Data) throws -> Bool {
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
        func isComplete(_ url: URL) throws -> Bool {
            guard let type = try fileType(at: url) else { return false }
            guard type == .typeRegular else { throw CocoaError(.fileReadCorruptFile) }
            let saved = try Data(contentsOf: url, options: .mappedIfSafe)
            if saved == data { return true }
            guard saved.count < data.count, data.prefix(saved.count) == saved else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return false
        }
        guard Int64(data.count) == book.fileSize else { throw CocoaError(.fileReadCorruptFile) }
        let directoryType = try fileType(at: directory)
        if let directoryType {
            guard directoryType == .typeDirectory else { throw CocoaError(.fileReadCorruptFile) }
            if try isComplete(content) { return false }
        }
        if let staged = try interruptedDeletion(for: book.id) {
            guard directoryType == nil, try fileType(at: staged) == .typeDirectory,
                  let hash = book.contentHash, data.bookContentHash == hash else { throw CocoaError(.fileReadCorruptFile) }
            let items = try manager.contentsOfDirectory(atPath: staged.path)
            guard items.isEmpty || items == ["content.txt"] else { throw CocoaError(.fileReadCorruptFile) }
            let saved = staged.appendingPathComponent("content.txt")
            let complete = try isComplete(saved)
            try Task.checkCancellation()
            do {
                // 在暂存目录中补完整再归位。若移动前退出，下次启动仍可按完整哈希恢复。
                if !complete { try data.write(to: saved, options: .atomic) }
                try restoreStagedBookFiles(staged, id: book.id)
            } catch { throw StoreError.cannotRestoreContent }
            stagingLock.lock()
            interruptedDeletions[book.id] = nil
            stagingLock.unlock()
            finishDeletionBatch()
            return true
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

    private func pendingImportPath(for marker: URL, id: UUID) -> String? {
        guard let values = try? marker.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let path = try? String(contentsOf: marker, encoding: .utf8),
              path == (try? relativePath(for: contentURL(for: id))) else { return nil }
        return path
    }

    // 统计时只识别本次枚举到的待提交文件，目录中的其他内容仍按实际用途分类。
    func isPendingImportFile(_ url: URL) -> Bool {
        let id: UUID
        let expected: URL
        if url.lastPathComponent == "content.txt",
           let bookID = UUID(uuidString: url.deletingLastPathComponent().lastPathComponent) {
            id = bookID
            expected = contentURL(for: id)
        } else if let markerID = UUID(uuidString: url.lastPathComponent) {
            id = markerID
            expected = importMarker(for: id)
        } else {
            return false
        }
        guard let directory = try? pendingImportsURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              directory.isDirectory == true, directory.isSymbolicLink != true,
              expected.resolvingSymlinksInPath().standardizedFileURL.path == url.standardizedFileURL.path else { return false }
        return pendingImportPath(for: importMarker(for: id), id: id) != nil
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
                  let path = pendingImportPath(for: marker, id: id) else {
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
        // 格式正确的名字也可能指向异常文件；只有应用暂存的目录才可清理。
        let values = try stagedURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else {
            throw StoreError.invalidRelativePath(stagedURL.lastPathComponent)
        }
        try FileManager.default.removeItem(at: stagedURL)
    }

    private func interruptedDeletion(for id: UUID) throws -> URL? {
        stagingLock.lock()
        defer { stagingLock.unlock() }
        guard let copies = try stagedBookDeletions()[id] else { return nil }
        guard copies.count == 1, copies[0] == interruptedDeletions[id] else { throw CocoaError(.fileReadUnknown) }
        return copies[0]
    }

    // 启动时先归集所有候选，不能按枚举顺序把第一份当成唯一正文。
    func stagedBookDeletions() throws -> [UUID: [URL]] {
        let stagingURL = deletionStagingURL()
        guard FileManager.default.fileExists(atPath: stagingURL.path) else { return [:] }
        let values = try stagingURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else {
            throw StoreError.invalidRelativePath(stagingURL.lastPathComponent)
        }
        var groups = [UUID: [URL]]()
        for item in try FileManager.default.contentsOfDirectory(at: stagingURL, includingPropertiesForKeys: nil) {
            guard let id = Self.bookID(fromStagedDeletionURL: item) else {
                Self.recoveryLogger.error("暂存项名称不明，保留现场")
                continue
            }
            groups[id, default: []].append(item)
        }
        return groups
    }

    // 已确认归属后才恢复。目标目录已经存在时，只有逐字节相同才可回收多余副本。
    func recoverStagedBook(_ staged: URL, id: UUID, fileSize: Int64, contentHash: String?) throws {
        let manager = FileManager.default
        func verifiedContent(in directory: URL) throws -> URL {
            let folder = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard folder.isDirectory == true, folder.isSymbolicLink == false else { throw StoreError.cannotRestoreContent }
            let content = directory.appendingPathComponent("content.txt")
            let values = try content.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false,
                  let size = values.fileSize, Int64(size) == fileSize else { throw StoreError.cannotRestoreContent }
            return content
        }
        let target = bookDirectoryURL(for: id)
        let source: URL
        do { source = try verifiedContent(in: staged) }
        catch {
            // 启动时还没有用户提供的原文，无法判定短文件是否为前缀，继续保留现场。
            if contentHash != nil, !manager.fileExists(atPath: target.path) {
                stagingLock.lock()
                interruptedDeletions[id] = staged
                stagingLock.unlock()
            }
            throw error
        }
        if let contentHash, try Data(contentsOf: source, options: .mappedIfSafe).bookContentHash != contentHash {
            throw StoreError.cannotRestoreContent
        }
        if manager.fileExists(atPath: target.path) {
            let destination = try verifiedContent(in: target)
            guard manager.contentsEqual(atPath: source.path, andPath: destination.path),
                  try manager.contentsOfDirectory(atPath: staged.path) == ["content.txt"] else {
                throw StoreError.cannotRestoreContent
            }
            try removeStagedBookFiles(staged)
        } else {
            try restoreStagedBookFiles(staged, id: id)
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

    private static func relativePathComponents(_ relativePath: String) throws -> [Substring] {
        let pathComponents = relativePath.split(separator: "/")
        guard !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !pathComponents.contains("..")
        else {
            throw StoreError.invalidRelativePath(relativePath)
        }
        return pathComponents
    }

    // 归属核对按文件系统等价路径计数，不访问磁盘，也不改写数据库中的原始路径。
    static func recoveryPathKey(for relativePath: String) throws -> String {
        try relativePathComponents(relativePath).lazy.filter { $0 != "." }.joined(separator: "/").lowercased()
    }

    func url(forRelativePath relativePath: String) throws -> URL {
        _ = try Self.relativePathComponents(relativePath)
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
        guard name.count == 73, name.dropFirst(36).first == "-",
              UUID(uuidString: String(name.suffix(36))) != nil else { return nil }
        return UUID(uuidString: String(name.prefix(36)))
    }
}
