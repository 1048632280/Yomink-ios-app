import Foundation
import XCTest
@testable import Yomink

final class ChapterIndexerTests: XCTestCase {
    func testSpecialTitlesAndShortNumberedListsPreserveNonEmptyChapterBoundaries() {
        let cases: [(String, [ChapterSource])] = [
            ("序章\n引子\n后记", [.pseudo]),
            ("序章\n第一章\n1. 列表\n2. 列表\n第二章\n后记", [.regex, .regex, .regex, .regex]),
            ("第一章\n1. 甲\n2. 乙\n3. 丙", [.regex, .regex, .regex, .regex]),
            ("1. 开头\n2. 结尾", [.regex, .regex])
        ]
        for (text, sources) in cases {
            let chapters = ChapterIndexer().indexChapters(for: text)
            XCTAssertEqual(chapters.map(\.source), sources)
            XCTAssertEqual(chapters.first?.startOffset, 0)
            XCTAssertEqual(chapters.last?.endOffset, text.utf8.count)
            XCTAssertTrue(chapters.allSatisfy { $0.endOffset > $0.startOffset })
            XCTAssertEqual(chapters.dropLast().map(\.endOffset), chapters.dropFirst().map(\.startOffset))
        }
    }

    func testEnglishChapterNumberMustEndBeforeTheTitle() {
        let first = "Chapter IV\nChapter divisions are arbitrary.\nChapter missing\nChapter oneiros\n"
        let text = first + "Chapter 1: A\n正文"
        let chapters = ChapterIndexer().indexChapters(for: text)
        XCTAssertEqual(chapters.map(\.title), ["Chapter IV", "Chapter 1: A"])
        XCTAssertEqual(chapters.map(\.startOffset), [0, first.utf8.count])
        XCTAssertEqual(chapters.map(\.endOffset), [first.utf8.count, text.utf8.count])
    }

    func testDecimalLinesDoNotSplitNumberedChapters() {
        let first = "1. 开场\n3.14\n2.5 分\n３．１４\n"
        let text = first + "2、结尾\n正文"
        let chapters = ChapterIndexer().indexChapters(for: text)
        XCTAssertEqual(chapters.map(\.title), ["1. 开场", "2、结尾"])
        XCTAssertEqual(chapters.map(\.startOffset), [0, first.utf8.count])
        XCTAssertEqual(chapters.map(\.endOffset), [first.utf8.count, text.utf8.count])
    }

    func testConsecutiveLineBreaksProduceOneBoundaryAndPreserveAllBytes() throws {
        for separator in ["\n", "\r\n", "\u{2028}"] {
            let gap = String(repeating: separator, count: 8_900 / separator.utf8.count)
            let prefix = "甲" + gap
            let text = prefix + String(repeating: "乙", count: 3_000)
            let chapters = ChapterIndexer().indexChapters(for: text)
            XCTAssertEqual(chapters.map(\.startOffset), [0, prefix.utf8.count])
            XCTAssertEqual(chapters.map(\.endOffset), [prefix.utf8.count, text.utf8.count])
        }
    }

    func testShortSingleChapterKeepsItsOriginalTitle() {
        let text = "第一章 序幕\n" + String(repeating: "正文。", count: 100)
        let chapters = ChapterIndexer().indexChapters(for: text)
        XCTAssertEqual(chapters.map(\.title), ["第一章 序幕"])
        XCTAssertEqual(chapters.map(\.source), [.regex])
        XCTAssertEqual(chapters.first?.startOffset, 0)
        XCTAssertEqual(chapters.first?.endOffset, text.utf8.count)
    }

    func testNarrativeSentencesDoNotBecomeChaptersAndQuestionTitlesSurvive() {
        let lines = ["第一章 谁来了？", "卷一卷袖子，他转身就走。", "第一节课下课了。", "第三回合他倒下了。",
            "番外的事情以后再说。", "「第一章我就看哭了。」", "卷一卷袖子", "番外的故事", "第二章 出发！", "正文。"]
        let chapters = ChapterIndexer().indexChapters(for: lines.joined(separator: "\n"))
        XCTAssertEqual(chapters.map(\.title), ["第一章 谁来了？", "第二章 出发！"])
    }

    func testCapitalChineseNumbersAndUnicodeNewlinesKeepByteOffsets() {
        let separators = ["\r\n", "\u{85}", "\u{2028}", "\u{2029}", "\r", "\n"]
        for separator in separators {
            let first = "第壹章 开始" + separator + "正文🙂" + separator
            let text = first + "第貳章 继续" + separator + "正文。"
            let chapters = ChapterIndexer().indexChapters(for: text)
            XCTAssertEqual(chapters.map(\.title), ["第壹章 开始", "第貳章 继续"])
            XCTAssertEqual(chapters.last?.startOffset, first.utf8.count)
            XCTAssertEqual(chapters.last?.endOffset, text.utf8.count)
        }
    }

    func testPseudoChaptersNeverSplitCombiningCharactersOrJoinedEmoji() {
        let text = "x" + String(repeating: "e\u{301}👨‍👩‍👧‍👦", count: 1_200)
        let bytes = text.utf8
        let chapters = ChapterIndexer().indexChapters(for: text)
        XCTAssertGreaterThan(chapters.count, 1)
        for chapter in chapters {
            let start = bytes.index(bytes.startIndex, offsetBy: chapter.startOffset)
            let end = bytes.index(bytes.startIndex, offsetBy: chapter.endOffset)
            XCTAssertNotNil(String.Index(start, within: text))
            XCTAssertNotNil(String.Index(end, within: text))
        }
        XCTAssertEqual(chapters.last?.endOffset, bytes.count)
    }


    func testUnindexedTextFallsBackToApproximateChineseLengthPseudoChapters() {
        let text = String(repeating: "\u{4F60}", count: 9_000)
        let chapters = ChapterIndexer().indexChapters(for: text)

        XCTAssertEqual(chapters.map(\.title), pseudoTitles(count: 3))
        XCTAssertTrue(chapters.allSatisfy { $0.endOffset > $0.startOffset })
        XCTAssertEqual(chapters.map { $0.endOffset - $0.startOffset }, [9_000, 9_000, 9_000])
        XCTAssertEqual(chapters.map(\.sortOrder), Array(chapters.indices))
    }

    func testSingleRecognizedBodyChapterFallsBackToNumberedPseudoChapters() {
        let body = String(repeating: "\u{4F60}", count: 6_000)
        let text = "Chapter 1\n" + body
        let chapters = ChapterIndexer().indexChapters(for: text)

        XCTAssertEqual(chapters.map(\.title), pseudoTitles(count: 2))
        XCTAssertEqual(chapters.map(\.source), [.pseudo, .pseudo])
        XCTAssertEqual(chapters.map(\.sortOrder), Array(chapters.indices))
        XCTAssertEqual(chapters.first?.startOffset, 0)
        XCTAssertEqual(chapters.last?.endOffset, text.utf8.count)
    }

    func testPrefaceAndSingleRecognizedBodyKeepsPrefaceThenFallsBack() {
        let preface = "Preface text.\n"
        let body = String(repeating: "\u{4F60}", count: 6_000)
        let text = preface + "Chapter 1\n" + body
        let chapters = ChapterIndexer().indexChapters(for: text)

        XCTAssertEqual(chapters.map(\.title), [prefaceTitle] + pseudoTitles(count: 2))
        XCTAssertEqual(chapters.map(\.source), [.regex, .pseudo, .pseudo])
        XCTAssertEqual(chapters.map(\.sortOrder), Array(chapters.indices))
        XCTAssertEqual(chapters[1].startOffset, preface.utf8.count)
        XCTAssertEqual(chapters.last?.endOffset, text.utf8.count)
    }

    func testLongBodyKeepsSpecialChaptersAndPrefaceInOriginalOrder() {
        let preface = "作者说明。\n"
        let beginning = preface + "序章\n前情。\n"
        let main = "第一章\n" + String(repeating: "你", count: 6_000) + "\n"
        let text = beginning + main + "后记\n完。"
        let chapters = ChapterIndexer().indexChapters(for: text)
        XCTAssertEqual(chapters.map(\.title), [prefaceTitle, "序章"] + pseudoTitles(count: 2) + ["后记"])
        XCTAssertEqual(chapters.map(\.source), [.regex, .regex, .pseudo, .pseudo, .regex])
        XCTAssertEqual(chapters.map(\.sortOrder), Array(chapters.indices))
        XCTAssertEqual(chapters.dropFirst().first?.startOffset, preface.utf8.count)
        XCTAssertEqual(chapters.dropFirst(2).first?.startOffset, beginning.utf8.count)
        XCTAssertEqual(chapters.last?.startOffset, beginning.utf8.count + main.utf8.count)
        XCTAssertEqual(chapters.last?.endOffset, text.utf8.count)
    }

    func testMultipleRecognizedBodyChaptersAreNotFallbackSplit() {
        let firstBody = String(repeating: "\u{4F60}", count: 6_000)
        let secondBody = String(repeating: "\u{597D}", count: 6_000)
        let text = "Chapter 1\n" + firstBody + "\nChapter 2\n" + secondBody
        let chapters = ChapterIndexer().indexChapters(for: text)

        XCTAssertEqual(chapters.map(\.title), ["Chapter 1", "Chapter 2"])
        XCTAssertEqual(chapters.map(\.source), [.regex, .regex])
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters.last?.endOffset, text.utf8.count)
    }

    func testMultipleRecognizedBodyChaptersAreNotSplitByLegacyByteLimit() {
        let firstBody = String(repeating: "a", count: 300 * 1_024)
        let secondBody = String(repeating: "b", count: 300 * 1_024)
        let text = "Chapter 1\n" + firstBody + "\nChapter 2\n" + secondBody
        let chapters = ChapterIndexer().indexChapters(for: text)

        XCTAssertEqual(chapters.map(\.title), ["Chapter 1", "Chapter 2"])
        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters.last?.endOffset, text.utf8.count)
    }

    func testFallbackPrefersNearestLineBreakAroundTarget() {
        let left = String(repeating: "\u{4F60}", count: 2_950)
        let right = String(repeating: "\u{597D}", count: 3_050)
        let text = left + "\n" + right
        let chapters = ChapterIndexer().indexChapters(for: text)

        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters.first?.endOffset, left.utf8.count + "\n".utf8.count)
    }

    func testFallbackUsesSentencePunctuationWhenNoLineBreakExists() {
        let left = String(repeating: "\u{4F60}", count: 2_950)
        let right = String(repeating: "\u{597D}", count: 3_050)
        let text = left + "\u{3002}" + right
        let chapters = ChapterIndexer().indexChapters(for: text)

        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters.first?.endOffset, left.utf8.count + "\u{3002}".utf8.count)
    }

    func testFallbackDoesNotSplitCarriageReturnLineFeed() {
        let left = String(repeating: "\u{4F60}", count: 2_950)
        let right = String(repeating: "\u{597D}", count: 3_050)
        let text = left + "\r\n" + right
        let chapters = ChapterIndexer().indexChapters(for: text)

        XCTAssertEqual(chapters.count, 2)
        XCTAssertEqual(chapters.first?.endOffset, left.utf8.count + "\r\n".utf8.count)
    }

    func testFallbackChaptersSplitOnlyAtUTF8Boundaries() {
        let body = String(repeating: "\u{4F60}\u{597D}", count: 80 * 1_024)
        let text = body + String(repeating: "\u{1F642}", count: 100)
        let bytes = Array(text.utf8)
        let chapters = ChapterIndexer().indexChapters(for: text)

        XCTAssertGreaterThan(chapters.count, 1)
        for chapter in chapters {
            let data = Data(bytes[chapter.startOffset..<chapter.endOffset])
            XCTAssertNotNil(String(data: data, encoding: .utf8))
        }
    }

    private func pseudoTitles(count: Int) -> [String] {
        (1...count).map {
            String(
                format: NSLocalizedString("chapter.pseudo.numbered", comment: ""),
                $0
            )
        }
    }

    private var prefaceTitle: String {
        NSLocalizedString("chapter.preface", comment: "")
    }
}

final class ImportFileIntegrityTests: XCTestCase {
    func testPreviewReleasesOnlyItsOwnFiles() throws {
        let other = try AppFileStore.preview()
        let retainedFile = other.applicationSupportURL.appendingPathComponent("保留.txt")
        let text = Data("示例正文".utf8)
        try text.write(to: retainedFile)
        for _ in 0..<3 {
            let root: URL
            do {
                let preview = try AppFileStore.preview()
                root = preview.applicationSupportURL.deletingLastPathComponent().deletingLastPathComponent()
                let id = UUID()
                try preview.writePendingImport(id: id, data: text)
                preview.finishPendingImport(id: id, committed: true)
                XCTAssertEqual(try Data(contentsOf: preview.contentURL(for: id)), text)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
            XCTAssertEqual(try Data(contentsOf: retainedFile), text)
        }
        let sharedRoot = other.applicationSupportURL
        let sharedFile = try AppFileStore.preview(rootURL: sharedRoot).booksURL.appendingPathComponent("跨实例.txt")
        try text.write(to: sharedFile)
        let reopened = try AppFileStore.preview(rootURL: sharedRoot)
        XCTAssertEqual(try Data(contentsOf: reopened.booksURL.appendingPathComponent("跨实例.txt")), text)
        withExtendedLifetime(other) {}
    }

    private func temporaryStore() throws -> AppFileStore {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try AppFileStore.preview(rootURL: root)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return store
    }

    func testChapterReadRejectsEarlyEOFAndReadsAcrossChunks() throws {
        let store = try temporaryStore()
        let url = store.applicationSupportURL.appendingPathComponent("短读.txt")
        let text = "甲" + String(repeating: "乙", count: 350_000)
        let data = Data(text.utf8)
        try data.write(to: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        func read(_ start: Int, _ end: Int) throws -> String {
            let chapter = Chapter(id: UUID(), bookID: UUID(), title: "正文", startOffset: start,
                endOffset: end, sortOrder: 0, source: .regex)
            return try ChapterTextReader.readText(chapter: chapter, using: handle)
        }
        XCTAssertEqual(try read(0, data.count), text)
        XCTAssertEqual(try read(data.count, data.count), "")
        for start in [data.count - 3, data.count] {
            XCTAssertThrowsError(try read(start, data.count + 3)) { error in
                XCTAssertEqual(error as? ChapterTextReaderError, .incompleteContent)
            }
        }
    }

    func testDecodedBytesAndWordCountMatchCanonicalContent() throws {
        let decoder = TXTTextDecoder()
        let text = " 甲\n乙 👨‍👩‍👧‍👦"
        let bytes = Data(text.utf8)
        for source in [bytes, Data([0xEF, 0xBB, 0xBF]) + bytes, bytes + Data([0, 1]),
                       Data([0xFF, 0xFE]) + (try XCTUnwrap(text.data(using: .utf16LittleEndian)))] {
            let result = try decoder.decode(source)
            XCTAssertEqual(result.text, text)
            XCTAssertEqual(result.utf8Data, bytes)
            XCTAssertEqual(result.wordCount, text.unicodeScalars.filter { !$0.properties.isWhitespace }.count)
        }
    }

    func testRestartReconcilesOnlyMarkedFilesWithKnownOwnership() async throws {
        let store = try temporaryStore()
        let repository = GRDBLibraryRepository(database: try AppDatabase(fileStore: store))
        let pending = UUID(), committed = UUID(), missing = UUID(), unrelated = UUID(), mismatch = UUID()
        let data = Data("私有正文".utf8)
        for id in [pending, committed, missing, mismatch] {
            try store.writePendingImport(id: id, data: data)
        }
        try FileManager.default.createDirectory(at: store.bookDirectoryURL(for: unrelated), withIntermediateDirectories: true)
        try data.write(to: store.contentURL(for: unrelated))
        for id in [committed, missing, mismatch] {
            let path = try store.relativePath(for: store.contentURL(for: id == mismatch ? unrelated : id))
            _ = try await repository.insertImportedBook(ImportedBookDraft(id: id, title: "恢复", author: nil,
                intro: nil, fileName: "恢复.txt", fileSize: Int64(data.count), encoding: "utf-8", wordCount: 4,
                contentHash: id.uuidString, chapters: [], importedAt: Date(), sourcePath: path))
        }
        try FileManager.default.removeItem(at: store.contentURL(for: missing))
        _ = try AppDatabase(fileStore: store)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.bookDirectoryURL(for: pending).path))
        for id in [committed, unrelated, mismatch] {
            XCTAssertEqual(try Data(contentsOf: store.contentURL(for: id)), data)
        }
        XCTAssertEqual(Set(try store.pendingImports().keys), [missing, mismatch])
    }

    func testScanErrorsSurviveCheckpointWithoutCountingUnknownFiles() async {
        let checkpoint = ImportBatchCheckpoint()
        let error = ImportBatchFailure(fileName: "无权限子目录", errorDescription: "无法枚举")
        await checkpoint.initialize([URL(fileURLWithPath: "/单本.txt")], scanFailures: [error])
        await checkpoint.initialize([])
        let saved = await checkpoint.snapshot()
        XCTAssertEqual(saved.summary.totalCount, 1)
        XCTAssertEqual(saved.summary.failedCount, 0)
        XCTAssertEqual(saved.summary.scanFailures, [error])
    }

    func testPrefetchRefillsWhileSingleImporterIsBusy() async throws {
        let probe = DownloadRefillProbe()
        let batch = Task {
            try await ImportBatchPipeline.run(pendingIndexes: Array(0...4), isAvailable: { $0 == 4 },
                download: { index in try await probe.download(index) },
                importFile: { index, _ in try await probe.consume(index) },
                waitingForDownload: { _ in })
        }
        defer { batch.cancel() }
        let limit = ProcessInfo.processInfo.systemUptime + 3
        while await !probe.didRefill, ProcessInfo.processInfo.systemUptime < limit {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let refilled = await probe.didRefill
        XCTAssertTrue(refilled, "本地导入被阻塞时应补入第四个云文件")
        await probe.release()
        try await batch.value
        let imported = await probe.imported
        XCTAssertEqual(imported.first, 4)
        XCTAssertEqual(imported.sorted(), Array(0...4))
    }
}

private actor DownloadRefillProbe {
    private var released = false
    private(set) var imported: [Int] = []
    private(set) var didRefill = false

    func release() { released = true }

    func download(_ index: Int) async throws {
        if index == 3 { didRefill = !released }
        while !released, index != 0 || imported.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
    }

    func consume(_ index: Int) async throws {
        imported.append(index)
        while !released { try await Task.sleep(nanoseconds: 5_000_000) }
    }
}
