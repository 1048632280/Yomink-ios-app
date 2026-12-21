import Foundation

struct ReaderContentTarget: Sendable {
    let chapterID: UUID
    let offset: Int
    let replacementOffset: Int

    init(chapterID: UUID, offset: Int, replacementOffset: Int = 0) {
        self.chapterID = chapterID
        self.offset = offset
        self.replacementOffset = replacementOffset
    }
}
