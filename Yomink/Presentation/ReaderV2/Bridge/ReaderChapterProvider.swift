import Foundation

enum ReaderChapterProviderError: LocalizedError, Equatable {
    case missingChapter

    var errorDescription: String? {
        switch self {
        case .missingChapter:
            return NSLocalizedString("reader.error.bookNotFound", comment: "")
        }
    }
}

struct ReaderChapterProvider: Sendable {
    let book: Book
    let chapters: [Chapter]
    let fileStore: AppFileStore

    var chapterCount: Int {
        chapters.count
    }

    func chapter(at index: Int) -> Chapter? {
        guard chapters.indices.contains(index) else {
            return nil
        }
        return chapters[index]
    }

    func text(forChapterAt index: Int) throws -> String {
        guard let chapter = chapter(at: index) else {
            throw ReaderChapterProviderError.missingChapter
        }
        return try ChapterTextReader.readText(book: book, chapter: chapter, fileStore: fileStore)
    }

    func textAsync(forChapterAt index: Int) async throws -> String {
        guard let chapter = chapter(at: index) else {
            throw ReaderChapterProviderError.missingChapter
        }
        return try await ChapterTextReader.readTextAsync(
            book: book, chapter: chapter, fileStore: fileStore, priority: .userInitiated
        )
    }
}
