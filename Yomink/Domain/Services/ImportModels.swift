import Foundation

struct ImportBookMetadata: Equatable, Sendable {
    var title: String
    var author: String?
    var intro: String?
}

struct ImportBookPreview: Equatable, Sendable {
    var sourceURL: URL
    var fileName: String
    var title: String
    var author: String?
    var intro: String?
}

/// 只清理已结束交付的系统 Inbox 副本，导入表单打开期间保留来源。
enum LocalTextImportFiles {
    static func removeInboxCopy(_ url: URL, inboxDirectory: URL? = nil) {
        guard url.isFileURL,
              let inbox = inboxDirectory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
                .appendingPathComponent("Inbox", isDirectory: true),
              let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey]),
              values.isSymbolicLink != true, values.isRegularFile == true else { return }
        let parent = url.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent()
        guard parent == inbox.standardizedFileURL.resolvingSymlinksInPath() else { return }
        try? FileManager.default.removeItem(at: url)
    }
}

enum ImportBatchProgressPhase: Equatable, Sendable {
    case scanning
    case downloading
    case importing
}

struct ImportBatchProgress: Equatable, Sendable {
    var phase: ImportBatchProgressPhase
    var processedCount: Int
    var totalCount: Int
    var currentFileName: String?
    var importedCount: Int = 0
}

struct ImportBatchFailure: Equatable, Sendable {
    var fileName: String
    var errorDescription: String
}

struct ImportBatchSummary: Equatable, Sendable {
    var totalCount: Int
    var importedBooks: [Book]
    var duplicateBooks: [Book]
    var failures: [ImportBatchFailure]

    var importedCount: Int {
        importedBooks.count
    }

    var duplicateCount: Int {
        duplicateBooks.count
    }

    var failedCount: Int {
        failures.count
    }
}

/// 同一批次在暂停后保留文件队列和已提交结果；不持有打开的文件或安全访问范围。
actor ImportBatchCheckpoint {
    private var sourceURLs: [URL]?
    private var completedIndexes = Set<Int>()
    private var summary = ImportBatchSummary(totalCount: 0, importedBooks: [], duplicateBooks: [], failures: [])

    func snapshot() -> (urls: [URL]?, completedIndexes: Set<Int>, processedCount: Int, summary: ImportBatchSummary) {
        (sourceURLs, completedIndexes, completedIndexes.count, summary)
    }

    func initialize(_ urls: [URL]) {
        guard sourceURLs == nil else { return }
        sourceURLs = urls
        summary.totalCount = urls.count
    }

    func record(_ result: ImportService.ImportResult?, failure: ImportBatchFailure?, at index: Int) -> (processedCount: Int, importedCount: Int) {
        guard let sourceURLs, sourceURLs.indices.contains(index), !completedIndexes.contains(index) else {
            return (completedIndexes.count, summary.importedCount)
        }
        if let result {
            switch result {
            case let .imported(book): summary.importedBooks.append(book)
            case let .duplicate(book): summary.duplicateBooks.append(book)
            }
        }
        if let failure { summary.failures.append(failure) }
        completedIndexes.insert(index)
        return (completedIndexes.count, summary.importedCount)
    }
}

/// 在系统文件选择器交付目录时立即持有权限，直到整批结束或取消后最后一个任务释放。
final class ImportDirectoryAccess: Sendable {
    let url: URL
    private let isAccessing: Bool

    init(url: URL) {
        self.url = url
        isAccessing = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if isAccessing { url.stopAccessingSecurityScopedResource() }
    }
}
