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
