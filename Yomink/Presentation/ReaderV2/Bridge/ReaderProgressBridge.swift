import Combine
import Foundation

struct ReaderProgressBridge: Sendable {
    let book: Book
    let chapters: [Chapter]

    func record(from progress: ReadingProgress?) -> ReaderRecord {
        guard let progress,
              progress.bookID == book.id else {
            return ReaderRecord(chapterIndex: 0)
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
            originalByteOffset: Int(progress.chapterOffset), replacementOffset: progress.replacementOffset
        )
    }

    private func recordFromGlobalProgress(_ globalProgress: Double) -> ReaderRecord {
        guard chapters.isEmpty == false else {
            return ReaderRecord(chapterIndex: 0)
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
            originalByteOffset: chapterOffset
        )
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

@MainActor
final class GlobalReaderSettingsModel: ObservableObject {
    @Published private(set) var settings = ReaderSettings.default
    @Published private(set) var isLoaded = false
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    @Published var saveError: String?
    private let repository: any ReadingRepository
    var onSaveFailure: ((ReaderSettings?, String) -> Void)?

    init(repository: any ReadingRepository, initialSettings: ReaderSettings? = nil) {
        self.repository = repository
        if let initialSettings {
            settings = initialSettings
            isLoaded = true
        }
    }

    func load() async {
        guard !isLoaded, !isLoading else { return }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            await waitForPendingSaves()
            let value = try await repository.fetchReaderSettings()
            try Task.checkCancellation()
            settings = value
            isLoaded = true
        } catch is CancellationError {
        } catch { loadError = error.localizedDescription }
    }

    func change(_ value: ReaderSettings) {
        changeNormalized(value.normalized)
    }

    func changeNormalized(_ snapshot: ReaderSettings) {
        guard isLoaded, snapshot != settings else { return }
        let baseline = settings
        settings = snapshot
        repository.readerWrites.saveSettings(snapshot, baseline: baseline, repository: repository) { [self] restored, message in
            if let restored { settings = restored }
            saveError = message
            onSaveFailure?(restored, message)
        }
    }

    static func waitForPendingSaves(repository: any ReadingRepository) async {
        await repository.readerWrites.waitForSettings()
    }

    func waitForPendingSaves() async { await Self.waitForPendingSaves(repository: repository) }
}
