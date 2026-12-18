import Foundation

enum ReaderPageCalculator {
    // 保留前后各两章，并保护同屏可见的短章节。
    static func cachedChapterIndexes(
        around chapterIndex: Int,
        chapterCount: Int,
        visibleIndexes: Set<Int> = []
    ) -> Set<Int> {
        guard chapterCount > 0 else {
            return []
        }
        let center = min(max(chapterIndex, 0), chapterCount - 1)
        var retained = Set(max(0, center - 2)...min(chapterCount - 1, center + 2))
        for index in visibleIndexes where index >= 0 && index < chapterCount {
            retained.formUnion(max(0, index - 2)...min(chapterCount - 1, index + 2))
        }
        return retained
    }
}
