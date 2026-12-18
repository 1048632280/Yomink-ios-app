import Foundation

struct ImportedBookDraft: Equatable, Sendable {
    let id: UUID
    let title: String
    let author: String?
    let intro: String?
    let fileName: String
    let fileSize: Int64
    let encoding: String
    let wordCount: Int
    let contentHash: String
    let chapters: [ImportedChapterDraft]
    let importedAt: Date
    let sourcePath: String
    let groupID: UUID?
    let tagIDs: Set<UUID>

    init(
        id: UUID,
        title: String,
        author: String?,
        intro: String?,
        fileName: String,
        fileSize: Int64,
        encoding: String,
        wordCount: Int,
        contentHash: String,
        chapters: [ImportedChapterDraft],
        importedAt: Date,
        sourcePath: String,
        groupID: UUID? = nil,
        tagIDs: Set<UUID> = []
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.intro = intro
        self.fileName = fileName
        self.fileSize = max(fileSize, 0)
        self.encoding = encoding
        self.wordCount = max(wordCount, 0)
        self.contentHash = contentHash
        self.chapters = chapters
        self.importedAt = importedAt
        self.sourcePath = sourcePath
        self.groupID = groupID
        self.tagIDs = tagIDs
    }
}

struct ImportedChapterDraft: Equatable, Sendable {
    let id: UUID
    let title: String
    /// UTF-8 byte offset in the canonical content file, inclusive.
    let startOffset: Int
    /// UTF-8 byte offset in the canonical content file, exclusive.
    let endOffset: Int
    let sortOrder: Int
    let source: ChapterSource

    init(
        id: UUID,
        title: String,
        startOffset: Int,
        endOffset: Int,
        sortOrder: Int,
        source: ChapterSource
    ) {
        let normalizedStartOffset = max(startOffset, 0)
        self.id = id
        self.title = title
        self.startOffset = normalizedStartOffset
        self.endOffset = max(endOffset, normalizedStartOffset)
        self.sortOrder = max(sortOrder, 0)
        self.source = source
    }
}
