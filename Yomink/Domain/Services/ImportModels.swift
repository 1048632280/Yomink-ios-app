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
}

struct ImportHashCandidate: Hashable, Sendable {
    let id: UUID
    let sourcePath: String
    let fileSize: Int64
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
    var importedCount: Int
    var duplicateCount: Int
    var restoredCount: Int = 0
    var failures: [ImportBatchFailure]
    // 目录枚举错误不代表单本失败，未知的子项数也不计入总书数。
    var scanFailures: [ImportBatchFailure] = []

    var failedCount: Int {
        failures.count
    }
}

/// 同一批次在暂停后保留文件队列和已提交结果；不持有打开的文件或安全访问范围。
actor ImportBatchCheckpoint {
    private var sourceURLs: [URL]?
    private var completedIndexes = Set<Int>()
    private var summary = ImportBatchSummary(totalCount: 0, importedCount: 0, duplicateCount: 0, failures: [])

    var counts: (processedCount: Int, importedCount: Int) {
        (completedIndexes.count, summary.importedCount)
    }

    typealias Snapshot = (urls: [URL]?, completedIndexes: Set<Int>, processedCount: Int, summary: ImportBatchSummary)

    func snapshot() -> Snapshot {
        (sourceURLs, completedIndexes, completedIndexes.count, summary)
    }

    func initialize(_ urls: [URL], scanFailures: [ImportBatchFailure] = []) {
        guard sourceURLs == nil else { return }
        sourceURLs = urls
        summary.totalCount = urls.count
        summary.scanFailures = scanFailures
    }

    func record(_ result: ImportService.ImportResult?, failure: ImportBatchFailure?, at index: Int) -> (processedCount: Int, importedCount: Int) {
        guard let sourceURLs, sourceURLs.indices.contains(index), !completedIndexes.contains(index) else {
            return counts
        }
        if let result {
            switch result {
            case .imported: summary.importedCount += 1
            case .duplicate: summary.duplicateCount += 1
            case .restored: summary.restoredCount += 1
            }
        }
        if let failure { summary.failures.append(failure) }
        completedIndexes.insert(index)
        return counts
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
