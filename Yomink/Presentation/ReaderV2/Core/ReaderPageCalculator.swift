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

    static func pageIndex(
        pageCount: Int,
        pageIndex: Int,
        progress: Double,
        usesPageIndex: Bool
    ) -> Int {
        guard pageCount > 0 else {
            return 0
        }
        let index = usesPageIndex
            ? pageIndex
            : Int(ReaderPageModel.clampedProgress(progress) * Double(pageCount))
        return min(max(index, 0), pageCount - 1)
    }

    static func pageProgress(
        pageCount: Int,
        pageIndex: Int,
        progress: Double,
        usesPageIndex: Bool
    ) -> Double {
        guard pageCount > 0, usesPageIndex else {
            return ReaderPageModel.clampedProgress(progress)
        }

        let last = pageCount - 1
        if pageIndex < 1 {
            return 0
        }
        if pageIndex >= last {
            return 1
        }
        return Double(pageIndex) / Double(last)
    }
}

