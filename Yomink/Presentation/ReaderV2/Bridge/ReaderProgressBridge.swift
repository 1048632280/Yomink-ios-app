import Foundation

struct ReaderProgressBridge: Sendable {
    let book: Book
    let chapters: [Chapter]

    func record(from progress: ReadingProgress?) -> ReaderRecord {
        guard let progress,
              progress.bookID == book.id else {
            let title = chapters.first?.title ?? ""
            return ReaderRecord(chapterIndex: 0, progress: 0, chapterTitle: title)
        }

        guard let chapterID = progress.chapterID,
              let index = chapters.firstIndex(where: { $0.id == chapterID })
        else {
            return recordFromGlobalProgress(progress.globalProgress)
        }

        let chapter = chapters[index]
        let chapterProgress = Self.progress(
            offset: Int(progress.chapterOffset),
            byteLength: chapter.byteLength
        )
        return ReaderRecord(
            chapterIndex: index,
            progress: chapterProgress,
            chapterTitle: chapter.title,
            pageIndex: progress.pageIndex,
            pageCount: progress.pageCount,
            usesPageIndex: progress.usesPageIndex,
            paginationSignature: progress.paginationSignature,
            originalByteOffset: Int(progress.chapterOffset)
        )
    }

    private func recordFromGlobalProgress(_ globalProgress: Double) -> ReaderRecord {
        guard chapters.isEmpty == false else {
            return ReaderRecord(chapterIndex: 0, progress: 0, chapterTitle: "")
        }

        let totalByteLength = max(chapters.last?.endOffset ?? 1, 1)
        let absoluteOffset = min(
            max(Int((Double(totalByteLength) * ReaderPageModel.clampedProgress(globalProgress)).rounded(.down)), 0),
            max(totalByteLength - 1, 0)
        )
        let index = chapters.lastIndex { chapter in
            absoluteOffset >= chapter.startOffset
        } ?? 0
        let chapter = chapters[index]
        let chapterOffset = max(absoluteOffset - chapter.startOffset, 0)
        return ReaderRecord(
            chapterIndex: index,
            progress: Self.progress(
                offset: chapterOffset,
                byteLength: chapter.byteLength
            ),
            chapterTitle: chapter.title,
            originalByteOffset: chapterOffset
        )
    }

    func chapterProgress(from pageModel: ReaderPageModel) -> Double {
        if chapters.indices.contains(pageModel.chapterIndex), let offset = pageModel.originalByteOffset {
            let length = chapters[pageModel.chapterIndex].byteLength
            return Self.progress(offset: min(max(offset, 0), max(length - 1, 0)), byteLength: length)
        }
        return ReaderPageCalculator.pageProgress(
            pageCount: pageModel.pageCount,
            pageIndex: pageModel.pageIndex,
            progress: pageModel.chapterProgress,
            usesPageIndex: pageModel.usesPageIndex
        )
    }

    func readingProgress(from pageModel: ReaderPageModel) -> ReadingProgress? {
        guard pageModel.isNormal,
              chapters.indices.contains(pageModel.chapterIndex) else {
            return nil
        }
        let chapter = chapters[pageModel.chapterIndex]
        let normalizedProgress = ReaderPageCalculator.pageProgress(
            pageCount: pageModel.pageCount,
            pageIndex: pageModel.pageIndex,
            progress: pageModel.chapterProgress,
            usesPageIndex: pageModel.usesPageIndex
        )
        // 新版页面始终使用原文锚点；旧页面模型保留兼容回退。
        let offset = pageModel.originalByteOffset.map {
            min(max($0, 0), max(chapter.byteLength - 1, 0))
        } ?? Self.offset(
            progress: normalizedProgress,
            byteLength: chapter.byteLength
        )
        let totalByteLength = max(chapters.last?.endOffset ?? chapter.endOffset, 1)
        let absoluteOffset = chapter.startOffset + offset
        let globalProgress = min(max(Double(absoluteOffset) / Double(totalByteLength), 0), 1)
        return ReadingProgress(
            bookID: book.id,
            chapterID: chapter.id,
            chapterOffset: Int64(offset),
            globalProgress: globalProgress,
            pageIndex: pageModel.pageIndex,
            pageCount: pageModel.pageCount,
            usesPageIndex: pageModel.usesPageIndex,
            paginationSignature: nil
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


/// 正在写入的快照完成后只保存最新待写进度；退出等待整轮落盘，首次打开登记仅在成功后确认。
@MainActor
final class ReaderProgressWriter {
    private let repository: any LibraryRepository
    private let openedAt: Date
    private var lastSavedProgress: ReadingProgress?
    private var didRecordOpenHistory = false
    private var pending: Task<Void, Error>?
    private var latestProgress: ReadingProgress?

    init(repository: any LibraryRepository, openedAt: Date) {
        self.repository = repository
        self.openedAt = openedAt
    }

    @discardableResult
    func save(_ progress: ReadingProgress) -> Task<Void, Error> {
        latestProgress = progress
        // 所有调用者等待同一个写入任务，被覆盖的快照不提前报告完成。
        if let pending { return pending }
        let writing = Task {
            defer { pending = nil }
            while let progress = latestProgress {
                latestProgress = nil
                do {
                    if lastSavedProgress != progress {
                        try await repository.saveReadingProgress(progress)
                        lastSavedProgress = progress
                    }
                    if !didRecordOpenHistory {
                        try await repository.markBookOpened(id: progress.bookID, at: openedAt)
                        didRecordOpenHistory = true
                    }
                } catch {
                    // 新快照仍可继续尝试；最后一次失败交给全部等待者，后续保存可重新发起。
                    if latestProgress == nil { throw error }
                }
            }
        }
        pending = writing
        return writing
    }
}
