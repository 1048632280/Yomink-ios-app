import Foundation
import XCTest
@testable import Yomink

final class ChapterIndexerTests: XCTestCase {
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
