import Foundation

struct ReaderRecord: Equatable, Sendable {
    let chapterIndex: Int
    let progress: Double
    let originalByteOffset: Int?
    let replacementOffset: Int

    init(chapterIndex: Int, progress: Double = 0, originalByteOffset: Int? = nil, replacementOffset: Int = 0) {
        self.chapterIndex = max(0, chapterIndex)
        self.progress = ReaderPageModel.clampedProgress(progress)
        self.replacementOffset = max(0, replacementOffset)
        self.originalByteOffset = originalByteOffset.map { max($0, 0) }
    }
}
