import Foundation

struct ReaderRecord: Equatable, Sendable {
    let chapterIndex: Int
    // nil 为章首，明确的 0 仍可携带替换内偏移。
    let originalByteOffset: Int?
    let replacementOffset: Int

    init(chapterIndex: Int, originalByteOffset: Int? = nil, replacementOffset: Int = 0) {
        self.chapterIndex = max(0, chapterIndex)
        self.replacementOffset = max(0, replacementOffset)
        self.originalByteOffset = originalByteOffset.map { max($0, 0) }
    }
}
