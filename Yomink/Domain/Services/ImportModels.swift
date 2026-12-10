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

/// 外部交付的 TXT 读取后保留内存内容，编辑与入库不再依赖分享文件的寿命。
struct LocalTextDocument: Sendable {
    let sourceURL: URL
    let decodedText: TXTTextDecoder.DecodedText
    let chapters: [ImportedChapterDraft]

    var preview: ImportBookPreview {
        ImportBookPreview(sourceURL: sourceURL, fileName: sourceURL.lastPathComponent,
                          title: sourceURL.deletingPathExtension().lastPathComponent, author: nil, intro: nil)
    }

    /// 系统已按副本方式交付；这里只读本地文件，不申请外部作用域或主动下载。
    static func read(from url: URL) throws -> LocalTextDocument {
        guard url.isFileURL, url.pathExtension.lowercased() == "txt" else {
            throw ImportService.ImportError.unsupportedFileType
        }
        try Task.checkCancellation()
        let data = try Data(contentsOf: url)
        try Task.checkCancellation()
        let decoded = try TXTTextDecoder().decode(data)
        guard decoded.text.unicodeScalars.contains(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            throw ImportService.ImportError.emptyContent
        }
        // 参考实现先在导入页完成解码和分章，确认入库时直接使用已准备好的正文与目录。
        try Task.checkCancellation()
        let chapters = ChapterIndexer().indexChapters(for: decoded.text)
        let document = LocalTextDocument(sourceURL: url, decodedText: decoded, chapters: chapters)
        try Task.checkCancellation()
        return document
    }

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
