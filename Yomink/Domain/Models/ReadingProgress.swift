import Foundation

struct ReadingProgress: Equatable, Sendable {
    let bookID: UUID
    let chapterID: UUID?
    let chapterOffset: Int64
    let replacementOffset: Int
    let globalProgress: Double

    init(bookID: UUID, chapterID: UUID?, chapterOffset: Int64, globalProgress: Double, replacementOffset: Int = 0) {
        self.bookID = bookID
        self.chapterID = chapterID
        self.chapterOffset = max(chapterOffset, 0)
        self.replacementOffset = max(0, replacementOffset)
        self.globalProgress = globalProgress.isFinite ? min(max(globalProgress, 0), 1) : 0
    }
}
