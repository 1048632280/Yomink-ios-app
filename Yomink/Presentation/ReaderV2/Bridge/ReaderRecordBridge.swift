import Foundation

struct ReaderRecordBridge: Sendable {
    let chapters: [Chapter]

    func record(chapterID: UUID, offset: Int, replacementOffset: Int = 0) -> ReaderRecord? {
        guard let index = chapters.firstIndex(where: { $0.id == chapterID }) else {
            return nil
        }
        return ReaderRecord(
            chapterIndex: index,
            progress: Self.progress(
                offset: offset,
                byteLength: chapters[index].byteLength
            ),
            originalByteOffset: offset, replacementOffset: replacementOffset
        )
    }

    func record(from target: ReaderContentTarget) -> ReaderRecord? {
        record(chapterID: target.chapterID, offset: target.offset, replacementOffset: target.replacementOffset)
    }

    private static func progress(offset: Int, byteLength: Int) -> Double {
        guard byteLength > 0 else {
            return 0
        }
        return min(max(Double(max(offset, 0)) / Double(byteLength), 0), 1)
    }
}
