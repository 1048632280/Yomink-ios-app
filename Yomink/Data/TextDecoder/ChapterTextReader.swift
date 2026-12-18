import Foundation

enum ChapterTextReaderError: LocalizedError {
    case invalidUTF8Content
    case incompleteContent

    var errorDescription: String? {
        switch self {
        case .invalidUTF8Content:
            return NSLocalizedString("reader.error.invalidUTF8Content", comment: "")
        case .incompleteContent:
            return NSLocalizedString("reader.error.incompleteContent", comment: "")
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

    // 批量扫描复用同一文件句柄。短读后继续读取，索引范围内提前遇到 EOF 属于正文损坏。
    static func readText(chapter: Chapter, using handle: FileHandle) throws -> String {
        guard chapter.byteLength > 0 else { return "" }
        try handle.seek(toOffset: UInt64(chapter.startOffset))
        var data = Data()
        while data.count < chapter.byteLength {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: min(chapter.byteLength - data.count, 1_048_576)),
                  !chunk.isEmpty else { throw ChapterTextReaderError.incompleteContent }
            if data.isEmpty { data = chunk }
            else { data.append(chunk) }
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ChapterTextReaderError.invalidUTF8Content
        }
        return text
    }
}
