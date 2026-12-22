import Foundation

struct ReaderProgressBridge: Sendable {
    let book: Book
    let chapters: [Chapter]

    func record(chapterID: UUID, offset: Int, replacementOffset: Int = 0) -> ReaderRecord? {
        guard let index = chapters.firstIndex(where: { $0.id == chapterID }) else { return nil }
        return ReaderRecord(chapterIndex: index, originalByteOffset: offset, replacementOffset: replacementOffset)
    }

    func record(from target: ReaderContentTarget) -> ReaderRecord? {
        record(chapterID: target.chapterID, offset: target.offset, replacementOffset: target.replacementOffset)
    }

    func record(from progress: ReadingProgress?) -> ReaderRecord {
        guard let progress, progress.bookID == book.id else { return ReaderRecord(chapterIndex: 0) }
        if let chapterID = progress.chapterID,
           let record = record(chapterID: chapterID, offset: Int(progress.chapterOffset),
                               replacementOffset: progress.replacementOffset) {
            return record
        }
        // 仅在持久化章节已经不存在时按全书比例找回原文字节。
        guard let last = chapters.last else { return ReaderRecord(chapterIndex: 0) }
        let absolute = min(Int(Double(last.endOffset) * progress.globalProgress), max(last.endOffset - 1, 0))
        let index = chapters.lastIndex { absolute >= $0.startOffset } ?? 0
        return ReaderRecord(chapterIndex: index, originalByteOffset: absolute - chapters[index].startOffset)
    }

    func chapterProgress(from pageModel: ReaderPageModel) -> Double {
        if chapters.indices.contains(pageModel.chapterIndex), let offset = pageModel.originalByteOffset {
            let length = chapters[pageModel.chapterIndex].byteLength
            return Self.progress(offset: min(max(offset, 0), max(length - 1, 0)), byteLength: length)
        }
        return pageModel.chapterProgress
    }

    func readingProgress(from pageModel: ReaderPageModel) -> ReadingProgress? {
        guard chapters.indices.contains(pageModel.chapterIndex) else { return nil }
        let chapter = chapters[pageModel.chapterIndex]
        let offset = pageModel.originalByteOffset.map {
            min(max($0, 0), max(chapter.byteLength - 1, 0))
        } ?? Self.offset(
            progress: pageModel.chapterProgress,
            byteLength: chapter.byteLength
        )
        let totalByteLength = max(chapters.last?.endOffset ?? chapter.endOffset, 1)
        let absoluteOffset = chapter.startOffset + offset
        return ReadingProgress(
            bookID: book.id, chapterID: chapter.id, chapterOffset: Int64(offset),
            globalProgress: Double(absoluteOffset) / Double(totalByteLength),
            replacementOffset: pageModel.replacementOffset
        )
    }

    private static func progress(offset: Int, byteLength: Int) -> Double {
        guard byteLength > 0 else {
            return 0
        }
        return min(max(Double(offset) / Double(byteLength), 0), 1)
    }

    private static func offset(progress: Double, byteLength: Int) -> Int {
        guard byteLength > 0 else {
            return 0
        }
        let clamped = ReaderPageModel.clampedProgress(progress)
        return min(max(Int((Double(byteLength) * clamped).rounded(.down)), 0), max(byteLength - 1, 0))
    }
}
