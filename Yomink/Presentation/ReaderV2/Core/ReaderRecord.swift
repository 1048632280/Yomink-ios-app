import Foundation

struct ReaderRecord: Equatable, Sendable {
    let chapterIndex: Int
    let progress: Double
    let originalByteOffset: Int?

    init(chapterIndex: Int, progress: Double = 0, originalByteOffset: Int? = nil) {
        self.chapterIndex = max(0, chapterIndex)
        self.progress = ReaderPageModel.clampedProgress(progress)
        self.originalByteOffset = originalByteOffset.map { max($0, 0) }
    }
}
