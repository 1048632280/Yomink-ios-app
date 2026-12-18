import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

class ReaderV2TestCase: XCTestCase {

    @MainActor
    func waitForReviewGate(_ gate: ModuleReviewGate) async throws {
        for _ in 0..<500 {
            let entered = await gate.entered
            if entered { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("测试任务未进入预期检查点")
        throw NSError(domain: "ReviewGate", code: 1)
    }

    @MainActor
    func importNavigation(in root: UIViewController) -> UINavigationController? {
        if let navigation = root as? UINavigationController { return navigation }
        return root.children.compactMap { importNavigation(in: $0) }.first
    }

    @MainActor
    func importAction(in navigation: UINavigationController) -> NSObject? {
        // SwiftUI 工具栏可能使用 customView，不能用 UIBarButtonItem.title 判断按钮是否存在。
        let title = NSLocalizedString("import.action", comment: "")
        var visited = Set<ObjectIdentifier>()
        func find(_ object: NSObject) -> NSObject? {
            guard visited.insert(ObjectIdentifier(object)).inserted else { return nil }
            if let identified = object as? UIAccessibilityIdentification,
               identified.accessibilityIdentifier == "import.confirm" {
                return object
            }
            // 单元测试宿主未必实例化 SwiftUI 的辅助功能标识，也核对实际按钮文字。
            if let item = object as? UIBarButtonItem, item.title == title { return item }
            if let button = object as? UIButton,
               button.currentTitle == title || button.titleLabel?.text == title
                || button.configuration?.title == title { return button }
            if object.accessibilityLabel == title, object.accessibilityTraits.contains(.button) {
                return object
            }
            var children: [NSObject] = []
            if let view = object as? UIView { children.append(contentsOf: view.subviews) }
            if let item = object as? UIBarButtonItem, let custom = item.customView { children.append(custom) }
            if let elements = object.accessibilityElements {
                children.append(contentsOf: elements.compactMap { $0 as? NSObject })
            } else {
                let count = object.accessibilityElementCount()
                if count > 0, count < 1_000 {
                    children.append(contentsOf: (0..<count).compactMap {
                        object.accessibilityElement(at: $0) as? NSObject
                    })
                }
            }
            for child in children {
                if let found = find(child) { return found }
            }
            return nil
        }
        let navigationItem = navigation.navigationBar.topItem ?? navigation.topViewController?.navigationItem
        var items = navigationItem?.rightBarButtonItems ?? []
        if #available(iOS 16.0, *) {
            // 新系统 SwiftUI 工具栏使用分组导航项，旧 rightBarButtonItems 可以为空。
            items += (navigationItem?.trailingItemGroups ?? []).flatMap(\.barButtonItems)
        }
        for item in items {
            if let found = find(item) { return found }
        }
        return find(navigation.navigationBar)
    }

    @MainActor
    func makeLocalImportDelegate() throws -> (AppDelegate, URL) {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository,
                                   importService: ImportService(fileStore: fixture.fileStore, libraryRepository: repository))
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        let delegate = AppDelegate(environment: environment)
        XCTAssertTrue(delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: nil))
        delegate.window?.rootViewController = UIHostingController(rootView: LocalTextImportRouteTestPage().environmentObject(environment))
        return (delegate, fixture.fileStore.contentURL(for: fixture.book.id))
    }

    func makeDeliveredInboxFile(name: String, contents: Data) throws -> URL {
        let inbox = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
            .appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let url = inbox.appendingPathComponent("test-\(UUID().uuidString)-\(name)")
        try contents.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @MainActor
    func waitForImportUI(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        func describe(_ view: UIView, depth: Int = 0) {
            let title = (view as? UILabel)?.text ?? (view as? UIButton)?.currentTitle ?? ""
            print("UI等待超时 depth=\(depth) type=\(type(of: view)) title=\(title) id=\(view.accessibilityIdentifier ?? "") label=\(view.accessibilityLabel ?? "") hidden=\(view.isHidden) alpha=\(view.alpha)")
            for child in view.subviews { describe(child, depth: depth + 1) }
        }
        for window in UIApplication.shared.windows where !window.isHidden {
            describe(window)
            if let root = window.rootViewController, let navigation = importNavigation(in: root) {
                print("导航等待超时 stack=\(navigation.viewControllers.count) top=\(String(describing: navigation.topViewController))")
                let item = navigation.navigationBar.topItem ?? navigation.topViewController?.navigationItem
                var buttons = item?.rightBarButtonItems ?? []
                if #available(iOS 16.0, *) {
                    buttons += (item?.trailingItemGroups ?? []).flatMap(\.barButtonItems)
                }
                for button in buttons {
                    print("导航右项 title=\(button.title ?? "") label=\(button.accessibilityLabel ?? "") custom=\(String(describing: button.customView)) enabled=\(button.isEnabled)")
                }
            }
        }
        XCTFail("界面未在预期时间内达到等待条件", file: file, line: line)
        throw NSError(domain: "ImportUITest", code: 1)
    }

    @MainActor
    func makeReadyAutoReadReader(mode: ReaderSettings.PageMode, endingText: String? = nil,
        databaseOverride: AppDatabase? = nil, onImported: ((Book, AppFileStore) -> Void)? = nil) async throws -> (ReaderV2ViewController, UIWindow) {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        let body = "第一章 开始\n" + String(repeating: "这是验证自动阅读位置与容器切换的正文。\n", count: 140)
            + "第二章 结束\n" + (endingText ?? String(repeating: "最后一章的正文。\n", count: 100))
        try body.write(to: source, atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try (databaseOverride ?? AppDatabase.inMemory()))
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository).importFixture(from: source)
        onImported?(book, fixture.fileStore)
        let settings = ReaderSettings(pageMode: mode)
        try await repository.saveReaderSettings(settings)
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = reader
        window.makeKeyAndVisible()
        reader.beginAppearanceTransition(true, animated: false)
        reader.endAppearanceTransition()
        do {
            try await waitForImportUI {
                reader.view.frame = window.bounds
                reader.view.setNeedsLayout()
                reader.view.layoutIfNeeded()
                return reader.children.contains { ($0 as? any ReaderContainerProtocol)?.currentPageModel != nil }
            }
        } catch {
            window.isHidden = true
            window.rootViewController = nil
            throw error
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        return (reader, window)
    }

    func readerV2LongText(repeating count: Int) -> String {
        Array(
            repeating: "这是一段用于 ReaderV2 分页验证的正文，包含足够多的中文字符和标点，方便 CoreText 稳定换行。",
            count: count
        )
        .joined(separator: "\n")
    }

    func readerV2MeasuredTextHeight(
        _ attributedText: NSAttributedString,
        fittingWidth: CGFloat,
        fallback: CGFloat
    ) -> CGFloat {
        guard attributedText.length > 0 else {
            return max(1, fallback)
        }
        let frameRange = CFRange(location: 0, length: attributedText.length)
        let framesetter = CTFramesetterCreateWithAttributedString(attributedText)
        return readerV2MeasuredLineHeight(
            framesetter: framesetter,
            frameRange: frameRange,
            fittingWidth: fittingWidth,
            fallback: fallback
        )
    }

    private func readerV2MeasuredLineHeight(
        framesetter: CTFramesetter,
        frameRange: CFRange,
        fittingWidth: CGFloat,
        fallback: CGFloat
    ) -> CGFloat {
        let path = CGMutablePath()
        path.addRect(
            CGRect(
                x: 0,
                y: 0,
                width: max(1, fittingWidth),
                height: max(fallback * 2, 1_000)
            )
        )
        let frame = CTFramesetterCreateFrame(framesetter, frameRange, path, nil)
        let lines = CTFrameGetLines(frame)
        let lineCount = CFArrayGetCount(lines)
        guard lineCount > 0 else {
            return fallback
        }

        var origins = Array(repeating: CGPoint.zero, count: lineCount)
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 0), &origins)
        var minY = CGFloat.greatestFiniteMagnitude
        var maxY = -CGFloat.greatestFiniteMagnitude
        for index in 0..<lineCount {
            let line = unsafeBitCast(
                CFArrayGetValueAtIndex(lines, index),
                to: CTLine.self
            )
            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            CTLineGetTypographicBounds(line, &ascent, &descent, &leading)
            let baselineY = origins[index].y
            minY = min(minY, baselineY - descent)
            maxY = max(maxY, baselineY + ascent + leading)
        }
        guard minY.isFinite,
              maxY.isFinite,
              maxY >= minY else {
            return fallback
        }
        return max(1, maxY - minY)
    }

    func styledText(_ manager: PaibanManager, text: String, chapterTitle: String) throws -> NSAttributedString {
        let source = try ReaderTextFilter.readingFilteredText(rules: [], to: text)
        let result = try try manager.divideText(ReaderTextFilter.readingFilteredText(rules: [], to: source), chapterTitle: chapterTitle, pageSize: CGSize(width: 480, height: 800))
        let styled = NSMutableAttributedString(string: "")
        for page in result.pages { styled.append(page.attributedText) }
        return styled
    }

    func readerV2PageModel(
        pageIndex: Int,
        pageCount: Int,
        chapterIndex: Int = 0
    ) -> ReaderPageModel {
        ReaderPageModel(
            chapterCount: max(chapterIndex + 1, 1),
            chapterIndex: chapterIndex,
            pageCount: pageCount,
            pageIndex: pageIndex,
            chapterProgress: Double(pageIndex) / Double(max(pageCount - 1, 1))
        )
    }

    @MainActor
    func readerV2PageController(pageModel: ReaderPageModel) -> ReaderPageViewController {
        let controller = ReaderPageViewController()
        let text = "第 \(pageModel.pageIndex + 1) 页"
        controller.configure(
            page: ReaderDivisionPage(
                attributedText: NSAttributedString(string: text),
                displayRange: NSRange(location: 0, length: (text as NSString).length),
                usedHeight: 120
            ),
            pageModel: pageModel,
            layout: .phone,
            theme: .standard
        )
        return controller
    }

    func readerV2ScrollSection(
        chapterIndex: Int,
        model: ReaderPageModel,
        height: CGFloat = 120
    ) -> ReaderScrollSection {
        let text = "Chapter \(chapterIndex)"
        let attributed = NSAttributedString(string: text)
        return ReaderScrollSection(
            chapterIndex: chapterIndex,
            title: text,
            rows: [.init(page: ReaderDivisionPage(attributedText: attributed,
                displayRange: NSRange(location: 0, length: attributed.length), usedHeight: height),
                model: model, fullProgress: 0)]
        )
    }

    func makeBookFixture() -> (book: Book, chapters: [Chapter]) {
        let bookID = UUID()
        let firstChapterID = UUID()
        let secondChapterID = UUID()
        let book = Book(
            id: bookID,
            title: "Book",
            author: nil,
            intro: nil,
            fileName: "book.txt",
            fileSize: 300,
            encoding: "utf-8",
            wordCount: 100,
            importedAt: Date(timeIntervalSince1970: 0),
            lastReadAt: nil,
            groupID: nil,
            progressPercentage: 0,
            contentHash: nil,
            sourcePath: "Books/\(bookID.uuidString.lowercased())/content.txt"
        )
        let chapters = [
            Chapter(
                id: firstChapterID,
                bookID: bookID,
                title: "第一章",
                startOffset: 0,
                endOffset: 100,
                sortOrder: 0,
                source: .regex
            ),
            Chapter(
                id: secondChapterID,
                bookID: bookID,
                title: "第二章",
                startOffset: 100,
                endOffset: 300,
                sortOrder: 1,
                source: .regex
            )
        ]
        return (book, chapters)
    }

    @MainActor
    func makeTestWindow(frame: CGRect) -> UIWindow {
        UIWindow(frame: frame)
    }

    func makeSearchFixture(texts: [String]) throws -> (book: Book, chapters: [Chapter], fileStore: AppFileStore) {
        let fixture = try makeFileBackedBookFixture()
        try Data(texts.joined().utf8).write(to: fixture.fileStore.contentURL(for: fixture.book.id))
        var offset = 0
        let chapters = texts.enumerated().map { index, text in
            let start = offset
            offset += text.utf8.count
            return Chapter(id: UUID(), bookID: fixture.book.id, title: "第\(index + 1)章",
                           startOffset: start, endOffset: offset, sortOrder: index, source: .regex)
        }
        return (fixture.book, chapters, fixture.fileStore)
    }

    func makeFileBackedBookFixture() throws -> (
        book: Book,
        chapters: [Chapter],
        fileStore: AppFileStore,
        firstText: String,
        secondText: String
    ) {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReaderV2CoreTests-\(UUID().uuidString)", isDirectory: true)
        let fileStore = try AppFileStore.preview(rootURL: rootURL)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: rootURL)
        }

        let bookID = UUID()
        let firstChapterID = UUID()
        let secondChapterID = UUID()
        let firstText = "Chapter one line.\n第二行。\n"
        let secondText = "Chapter two line.\n下一页。\n"
        let content = firstText + secondText
        let contentURL = fileStore.contentURL(for: bookID)
        try FileManager.default.createDirectory(
            at: contentURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data(content.utf8).write(to: contentURL, options: .atomic)

        let firstEndOffset = firstText.utf8.count
        let book = Book(
            id: bookID,
            title: "File Backed Book",
            author: nil,
            intro: nil,
            fileName: "content.txt",
            fileSize: Int64(content.utf8.count),
            encoding: "utf-8",
            wordCount: 0,
            importedAt: Date(timeIntervalSince1970: 0),
            lastReadAt: nil,
            groupID: nil,
            progressPercentage: 0,
            contentHash: nil,
            sourcePath: try fileStore.relativePath(for: contentURL)
        )
        let chapters = [
            Chapter(
                id: firstChapterID,
                bookID: bookID,
                title: "Chapter One",
                startOffset: 0,
                endOffset: firstEndOffset,
                sortOrder: 0,
                source: .regex
            ),
            Chapter(
                id: secondChapterID,
                bookID: bookID,
                title: "Chapter Two",
                startOffset: firstEndOffset,
                endOffset: content.utf8.count,
                sortOrder: 1,
                source: .regex
            )
        ]
        return (book, chapters, fileStore, firstText, secondText)
    }
}
