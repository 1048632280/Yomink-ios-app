import Foundation

struct ReaderPageModel: Equatable, Sendable {
    var chapterCount: Int
    var chapterIndex: Int
    var pageCount: Int
    var pageIndex: Int
    var chapterProgress: Double
    var originalByteOffset: Int?
    var replacementOffset: Int

    init(
        chapterCount: Int,
        chapterIndex: Int,
        pageCount: Int,
        pageIndex: Int,
        chapterProgress: Double,
        originalByteOffset: Int? = nil,
        replacementOffset: Int = 0
    ) {
        self.chapterCount = max(0, chapterCount)
        self.chapterIndex = max(0, chapterIndex)
        self.pageCount = max(0, pageCount)
        self.pageIndex = max(0, pageIndex)
        self.chapterProgress = Self.clampedProgress(chapterProgress)
        self.replacementOffset = max(0, replacementOffset)
        self.originalByteOffset = originalByteOffset.map { max($0, 0) }
    }

    static func clampedProgress(_ value: Double) -> Double {
        guard value.isFinite else {
            return 0
        }
        return min(max(value, 0), 1)
    }
}
