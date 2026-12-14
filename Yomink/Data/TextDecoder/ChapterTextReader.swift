import Foundation

enum ChapterTextReaderError: LocalizedError {
    case invalidUTF8Content

    var errorDescription: String? {
        switch self {
        case .invalidUTF8Content:
            return NSLocalizedString("reader.error.invalidUTF8Content", comment: "")
        }
    }
}

enum ChapterTextReader {
    static func readText(
        book: Book,
        chapter: Chapter,
        fileStore: AppFileStore
    ) throws -> String {
        let url = try fileStore.url(forRelativePath: book.sourcePath)
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            try? handle.close()
        }
        return try readText(chapter: chapter, using: handle)
    }

    // 批量扫描由调用方持有句柄，逐章复用读取与 UTF-8 解码，不重复开关文件。
    static func readText(chapter: Chapter, using handle: FileHandle) throws -> String {
        try handle.seek(toOffset: UInt64(chapter.startOffset))
        let data = try handle.read(upToCount: chapter.byteLength) ?? Data()
        guard let text = String(data: data, encoding: .utf8) else {
            throw ChapterTextReaderError.invalidUTF8Content
        }
        return text
    }

    static func readTextAsync(
        book: Book,
        chapter: Chapter,
        fileStore: AppFileStore,
        priority: TaskPriority = .utility
    ) async throws -> String {
        let task = Task.detached(priority: priority) {
            try Task.checkCancellation()
            let text = try readText(
                book: book,
                chapter: chapter,
                fileStore: fileStore
            )
            try Task.checkCancellation()
            return text
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

