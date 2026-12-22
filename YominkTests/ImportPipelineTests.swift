import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

final class ImportPipelineTests: ReaderV2TestCase {
    func testRestartPreservesFilesClaimedThroughEquivalentRelativePaths() async throws {
        let store = try makeFileBackedBookFixture().fileStore
        let repository = GRDBLibraryRepository(database: try AppDatabase(fileStore: store))
        let data = Data("已被其他书籍使用的正文".utf8)
        let pending = UUID(), deleting = UUID(), cleanup = UUID()
        for id in [pending, deleting, cleanup] {
            try store.writePendingImport(id: id, data: data)
        }
        store.finishPendingImport(id: deleting, committed: true)
        for (id, alias) in [
            (pending, "./Books/\(pending.uuidString.lowercased())/./content.txt"),
            (deleting, "Books//\(deleting.uuidString.lowercased())//content.txt")
        ] {
            let canonical = try store.relativePath(for: store.contentURL(for: id))
            XCTAssertEqual(try Data(contentsOf: store.url(forRelativePath: alias)), data)
            XCTAssertEqual(try AppFileStore.recoveryPathKey(for: alias.uppercased()), canonical.lowercased())
            _ = try await repository.insertImportedBook(ImportedBookDraft(id: UUID(), title: "路径占用", author: nil,
                intro: nil, fileName: "路径占用.txt", fileSize: Int64(data.count), encoding: "utf-8", wordCount: 4,
                contentHash: id.uuidString, chapters: [], importedAt: Date(), sourcePath: alias))
        }
        let staged = try XCTUnwrap(store.stageBookFilesForDeletion(id: deleting))
        for invalid in ["", "/Books/content.txt", "Books/../content.txt"] {
            XCTAssertThrowsError(try store.url(forRelativePath: invalid))
            XCTAssertThrowsError(try AppFileStore.recoveryPathKey(for: invalid))
        }
        for _ in 0..<2 {
            _ = try AppDatabase(fileStore: store)
            XCTAssertEqual(try Data(contentsOf: store.contentURL(for: pending)), data)
            XCTAssertEqual(try Data(contentsOf: staged.appendingPathComponent("content.txt")), data)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.contentURL(for: deleting).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.contentURL(for: cleanup).path))
            XCTAssertEqual(Set(try store.pendingImports().keys), [pending])
        }
    }

    func testRestartRetainsConflictingDeletionCopiesAndRestoresUnambiguousBooks() async throws {
        let fixture = try makeFileBackedBookFixture()
        let store = fixture.fileStore
        let repository = GRDBLibraryRepository(database: try AppDatabase(fileStore: store))
        let service = ImportService(fileStore: store, libraryRepository: repository)
        var copies: [(url: URL, body: Data)] = []
        var destinations: [(url: URL, body: Data?)] = []
        var cleaned: [URL] = []
        for name in ["空目录", "短正文", "等长异文", "双暂存", "正常", "已恢复", "暂存损坏"] {
            let source = store.applicationSupportURL.appendingPathComponent(name + ".txt")
            let data = Data((name + " 原始正文").utf8)
            let other = Data(repeating: 65, count: data.count)
            try data.write(to: source)
            let book = try await service.importFixture(from: source)
            let target = store.contentURL(for: book.id)
            let staged = try XCTUnwrap(store.stageBookFilesForDeletion(id: book.id))
            let saved = staged.appendingPathComponent("content.txt")
            if name == "正常" {
                destinations.append((target, data))
                cleaned.append(staged)
                continue
            }
            if name == "暂存损坏" {
                try other.write(to: saved)
                copies.append((saved, other))
                destinations.append((target, nil))
                continue
            }
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if name == "已恢复" {
                try data.write(to: target)
                destinations.append((target, data))
                cleaned.append(staged)
                continue
            }
            copies.append((saved, data))
            if name == "双暂存" {
                try other.write(to: target)
                let second = try XCTUnwrap(store.stageBookFilesForDeletion(id: book.id))
                copies.append((second.appendingPathComponent("content.txt"), other))
                destinations.append((target, nil))
            } else {
                let body: Data? = name == "空目录" ? nil : (name == "短正文" ? Data(data.prefix(2)) : other)
                try body?.write(to: target)
                destinations.append((target, body))
            }
        }
        let unknown = store.booksURL.appendingPathComponent(".deleting", isDirectory: true)
            .appendingPathComponent("\(UUID().uuidString.lowercased())-\(UUID().uuidString)")
        let evidence = Data("名称符合暂存格式，实际为普通文件".utf8)
        try evidence.write(to: unknown)
        for _ in 0..<2 {
            _ = try AppDatabase(fileStore: store)
            XCTAssertEqual(try Data(contentsOf: unknown), evidence)
            for item in copies { XCTAssertEqual(try Data(contentsOf: item.url), item.body) }
            for item in destinations { XCTAssertEqual(try? Data(contentsOf: item.url), item.body) }
            for directory in cleaned { XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path)) }
        }
    }

    func testRestartReimportRepairsOnlyInterruptedMissingOrTruncatedBookAndKeepsReadingData() async throws {
        for missing in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try AppFileStore.preview(rootURL: root)
            let repository = GRDBLibraryRepository(database: try AppDatabase(fileStore: store))
            let service = ImportService(fileStore: store, libraryRepository: repository)
            let data = Data("第一章 开始\n原始书籍正文。".utf8)
            let source = root.appendingPathComponent("原书.txt")
            try data.write(to: source)
            let book = try await service.importFixture(from: source)
            let chapters = try await repository.fetchChapters(bookID: book.id)
            let chapter = try XCTUnwrap(chapters.first)
            let mark = try await repository.createBookmark(bookID: book.id, chapterID: chapter.id, offset: 3, preview: "开始")
            let progress = ReadingProgress(bookID: book.id, chapterID: chapter.id, chapterOffset: 3, globalProgress: 0.1)
            try await repository.saveReadingProgress(progress)
            let content = store.contentURL(for: book.id)
            if missing { try FileManager.default.removeItem(at: content) }
            else { try data.prefix(7).write(to: content) }
            let staged = try XCTUnwrap(store.stageBookFilesForDeletion(id: book.id))
            do {
                _ = try await service.importBookCheckingDuplicate(from: source)
                XCTFail("活跃删除未完成，不能恢复暂存书籍")
            } catch ImportService.ImportError.existingUnavailable {}

            let restarted = try AppFileStore.preview(rootURL: root)
            let reopened = GRDBLibraryRepository(database: try AppDatabase(fileStore: restarted))
            XCTAssertFalse(FileManager.default.fileExists(atPath: content.path))
            let importer = ImportService(fileStore: restarted, libraryRepository: reopened)
            guard case let .restored(restored) = try await importer.importBookCheckingDuplicate(from: source) else {
                return XCTFail("应在原书记录上补齐正文")
            }
            XCTAssertEqual(restored.id, book.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
            let verified = GRDBLibraryRepository(database: try AppDatabase(fileStore: restarted))
            let books = try await verified.fetchBooks()
            let bookmarks = try await verified.fetchBookmarks(bookID: book.id)
            let position = try await verified.fetchReadingProgress(bookID: book.id)
            XCTAssertEqual(books.map(\.id), [book.id])
            XCTAssertEqual(bookmarks.map(\.id), [mark.id])
            XCTAssertEqual(position, progress)
            XCTAssertEqual(try Data(contentsOf: content), data)
        }
    }

    func testRestartReimportLeavesUnrelatedShortFilesAndAmbiguousDeletionsUntouched() async throws {
        let store = try makeFileBackedBookFixture().fileStore
        let repository = GRDBLibraryRepository(database: try AppDatabase(fileStore: store))
        let service = ImportService(fileStore: store, libraryRepository: repository)
        for name in ["短异文", "多份暂存", "另有文件"] {
            let source = store.applicationSupportURL.appendingPathComponent(name + ".txt")
            let data = Data((name + " 的原始正文").utf8)
            try data.write(to: source)
            let book = try await service.importFixture(from: source)
            let target = store.contentURL(for: book.id)
            let fragment = name == "短异文" ? Data("异".utf8) : data.prefix(3)
            try fragment.write(to: target)
            let staged = try XCTUnwrap(store.stageBookFilesForDeletion(id: book.id))
            if name == "多份暂存" {
                try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                _ = try XCTUnwrap(store.stageBookFilesForDeletion(id: book.id))
            } else if name == "另有文件" {
                try data.write(to: staged.appendingPathComponent("其他.txt"))
            }
            let reopened = GRDBLibraryRepository(database: try AppDatabase(fileStore: store))
            let importer = ImportService(fileStore: store, libraryRepository: reopened)
            do {
                _ = try await importer.importBookCheckingDuplicate(from: source)
                XCTFail("暂存内容存在冲突，不能覆盖或移走")
            } catch ImportService.ImportError.existingUnavailable {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
            XCTAssertEqual(try Data(contentsOf: staged.appendingPathComponent("content.txt")), fragment)
            XCTAssertEqual(try store.stagedBookDeletions()[book.id]?.count, name == "多份暂存" ? 2 : 1)
        }
    }

    @MainActor
    func testWaitingFileOperationCanCancelBeforeHolderReleasesItsBook() async throws {
        let operations = BookFileOperations()
        let book = UUID()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let holder = Task { try await operations.withAccess(to: [book]) { await gate.wait() } }
        try await waitForReviewGate(gate)
        let started = expectation(description: "同书操作开始请求访问")
        let stopped = expectation(description: "取消等待不必等持有者完成")
        let waiting = Task {
            started.fulfill()
            do {
                try await operations.withAccess(to: [book]) { XCTFail("已取消的任务不能获得操作权") }
            } catch is CancellationError { stopped.fulfill() }
        }
        await fulfillment(of: [started], timeout: 2)
        try await operations.withAccess(to: [UUID()]) {}
        waiting.cancel()
        await fulfillment(of: [stopped], timeout: 2)
        await gate.release()
        try await holder.value
        try await waiting.value
        try await operations.withAccess(to: [book]) {}
    }

    @MainActor
    func testDuplicateLookupCannotRestoreBookAfterDeletionCommits() async throws {
        let fixture = try makeFileBackedBookFixture()
        let store = fixture.fileStore
        let source = store.contentURL(for: fixture.book.id)
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: store, libraryRepository: base).importFixture(from: source)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, duplicateLookupGate: gate)
        let service = ImportService(fileStore: store, libraryRepository: delayed)
        var restorations = 0
        let observer = base.bookInsertions.committed.sink { _ in restorations += 1 }
        defer { observer.cancel() }
        let task = Task { try await service.importBookCheckingDuplicate(from: source) }
        try await waitForReviewGate(gate)
        try await BookDeletionService.deleteBooks(ids: [book.id], scope: .all, fileStore: store, repository: base)
        await gate.release()
        do {
            _ = try await task.value
            XCTFail("不能使用已删除书籍的查重结果")
        } catch ImportService.ImportError.existingUnavailable {}
        let books = try await base.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertTrue(books.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.bookDirectoryURL(for: book.id).path))
        XCTAssertEqual(restorations, 0)
    }

    @MainActor
    func testDocumentPickerResetsDrawerAfterPresentationCompletion() throws {
        let presenter = DeferredDocumentPickerPresentationController()
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        var drawerIsOpen = true
        var didReadFile = false
        let picker = DocumentPickerPresenter(
            isPresented: .constant(true), allowedContentTypes: [.plainText],
            onPresented: { drawerIsOpen = false },
            onCompletion: { _ in didReadFile = true }
        )
        let coordinator = picker.makeCoordinator()
        coordinator.presentPickerIfNeeded(from: presenter)
        XCTAssertTrue(presenter.requestedController is UIDocumentPickerViewController)
        XCTAssertTrue(drawerIsOpen, "选择器转场开始前不能露出书架")
        presenter.presentationCompletion?()
        XCTAssertFalse(drawerIsOpen, "选择器完成呈现后才复位底层侧栏")
        XCTAssertFalse(didReadFile, "呈现回调不能影响原来的文件读取链路")
    }

    @MainActor
    func testPresentationReadinessWhenContainerIsMissingAndPresenterHasNotCleared() async throws {
        final class DetachedPage: UIViewController {
            var presenter: UIViewController?
            override var presentingViewController: UIViewController? { presenter }
            override var presentationController: UIPresentationController? { nil }
        }
        let readiness = LibraryPresentationReadiness()
        let page = DetachedPage()
        page.presenter = UIViewController()
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = page.presenter
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        window.addSubview(page.view)
        var events: [Int] = []
        readiness.afterDismissal(of: page) { events.append(1) }
        await Task.yield()
        XCTAssertTrue(events.isEmpty)
        page.view.removeFromSuperview()
        try await waitForImportUI { events == [1] }
        readiness.afterDismissal(of: page) { events.append(2) }
        readiness.afterDismissal(of: page) { events.append(3) }
        try await waitForImportUI { events == [1, 3] }
    }

    func testTextDecoderRecognizesUTF32BeforeUTF16AndLimitsDamagedUTF8() throws {
        let decoder = TXTTextDecoder()
        let little = Data([0xFF, 0xFE, 0, 0, 0xE0, 0x7A, 0, 0, 0, 0xF6, 1, 0])
        let big = Data([0, 0, 0xFE, 0xFF, 0, 0, 0x7A, 0xE0, 0, 1, 0xF6, 0])
        XCTAssertEqual(try decoder.decode(little), .init(text: "章😀", encodingName: "utf-32le", wordCount: 2, utf8Data: Data("章😀".utf8)))
        XCTAssertEqual(try decoder.decode(big), .init(text: "章😀", encodingName: "utf-32be", wordCount: 2, utf8Data: Data("章😀".utf8)))
        let body = String(repeating: "这是正常的正文。", count: 200)
        let damaged = Data([0xEF, 0xBB, 0xBF]) + Data(body.utf8) + Data([0xFF])
        let rescued = try decoder.decode(damaged)
        XCTAssertEqual(rescued.encodingName, "utf-8")
        XCTAssertEqual(rescued.text, body + "\u{FFFD}")
        XCTAssertThrowsError(try decoder.decode(Data([0xEF, 0xBB, 0xBF, 0xFF, 0xFF])))
        XCTAssertThrowsError(try decoder.decode(Data([0xFF, 0xFE, 0, 0, 0xE0])))
        XCTAssertThrowsError(try decoder.decode(Data(repeating: 1, count: 500)))
        XCTAssertEqual(try decoder.decode(Data("正文\0正文".utf8)).text, "正文正文")
    }

    func testLossyUTF8CountsCleanTextAndRejectsExactDamageThreshold() throws {
        let decoder = TXTTextDecoder()
        let prefix = Data([0xEF, 0xBB, 0xBF, 0xFF, 0])
        let accepted = try decoder.decode(prefix + Data(repeating: 65, count: 199))
        XCTAssertEqual(accepted.wordCount, 200)
        XCTAssertEqual(accepted.utf8Data, Data(("\u{FFFD}" + String(repeating: "A", count: 199)).utf8))
        XCTAssertThrowsError(try decoder.decode(prefix + Data(repeating: 65, count: 198)))
    }

    func testTextDecoderCleansSparseLegacyControlsWithoutAcceptingBinaryFiles() throws {
        let decoder = TXTTextDecoder()
        let line = String(repeating: "正常正文。", count: 20) + "\n"
        let dirty = String(repeating: line + "\0\u{001A}", count: 20)
        let clean = String(repeating: line, count: 20)
        XCTAssertEqual(try decoder.decode(Data(dirty.utf8)).text, clean)
        let utf16 = Data([0xFF, 0xFE]) + (try XCTUnwrap(dirty.data(using: .utf16LittleEndian)))
        XCTAssertEqual(try decoder.decode(utf16).text, clean)
        let binaryHeaders: [[UInt8]] = [[0, 5, 0x16, 7], [0x50, 0x4B, 3, 4], [0x25, 0x50, 0x44, 0x46, 0x2D]]
        for header in binaryHeaders {
            XCTAssertThrowsError(try decoder.decode(Data(header) + Data(String(repeating: line, count: 200).utf8)))
        }
        XCTAssertThrowsError(try decoder.decode(Data(repeating: 0, count: 200)))
        XCTAssertEqual(TXTTextDecoder.DecodeError.unsupportedEncoding.localizedDescription, "暂不支持该文件的编码")
    }

    func testTextDecoderRescuesSparseDamageInGB18030() throws {
        // 固定 GB18030 编码字节，避免用被测平台编码器构造输入。
        let phrase: [UInt8] = [0xD5, 0xE2, 0xCA, 0xC7, 0xD5, 0xFD, 0xB3, 0xA3, 0xB5, 0xC4, 0xD6, 0xD0,
            0xCE, 0xC4, 0xD5, 0xFD, 0xCE, 0xC4, 0xA1, 0xA3]
        let expected = String(repeating: "这是正常的中文正文。", count: 4_000)
        let bytes = Data((0..<4_000).flatMap { _ in phrase }) + Data([0x81])
        let result = try TXTTextDecoder().decode(bytes)
        XCTAssertEqual(result.encodingName, "gb18030")
        XCTAssertTrue(result.text.hasPrefix(expected))
        XCTAssertLessThanOrEqual(result.text.unicodeScalars.filter { $0.value == 0xFFFD }.count, 1)
    }

    func testTextDecoderHonorsUTF16BOMAndRejectsMalformedDeclaredUnicode() throws {
        let decoder = TXTTextDecoder()
        let expected = "第一章\n正文😀"
        // 固定 UTF-16 字节，包含换行和代理对，避免用被测平台编码器生成同源输入。
        let littleEndian = Data([0xFF, 0xFE, 0x2C, 0x7B, 0x00, 0x4E, 0xE0, 0x7A, 0x0A, 0x00,
                                 0x63, 0x6B, 0x87, 0x65, 0x3D, 0xD8, 0x00, 0xDE])
        let bigEndian = Data([0xFE, 0xFF, 0x7B, 0x2C, 0x4E, 0x00, 0x7A, 0xE0, 0x00, 0x0A,
                              0x6B, 0x63, 0x65, 0x87, 0xD8, 0x3D, 0xDE, 0x00])
        XCTAssertEqual(try decoder.decode(littleEndian), .init(text: expected, encodingName: "utf-16le", wordCount: 6, utf8Data: Data(expected.utf8)))
        XCTAssertEqual(try decoder.decode(bigEndian), .init(text: expected, encodingName: "utf-16be", wordCount: 6, utf8Data: Data(expected.utf8)))
        XCTAssertEqual(try decoder.decode(Data([0xEF, 0xBB, 0xBF]) + Data(expected.utf8)).text, expected)
        XCTAssertEqual(try decoder.decode(Data(expected.utf8)).encodingName, "utf-8")
        let malformed: [[UInt8]] = [[0xFF, 0xFE, 0x00], [0xFE, 0xFF, 0xD8, 0x3D], [0xEF, 0xBB, 0xBF, 0xFF]]
        for bytes in malformed {
            XCTAssertThrowsError(try decoder.decode(Data(bytes)), "损坏的 BOM 编码不得按其他编码误读")
        }
    }

    func testTextDecoderDistinguishesTraditionalBig5FromGB18030() throws {
        let fixtures: [(String, String, String)] = [
            ("gb18030", "第一章 山中的故事\n这是一本简体中文小说，讲述年轻人的冒险与成长。他离开家乡，经过城市、森林与河流，终于找到失散多年的朋友。\n第二章 新的旅程\n清晨阳光照在窗前，他决定继续出发，寻找属于自己的未来。",
             "b5dad2bbd5c220c9bdd6d0b5c4b9cacac20ad5e2cac7d2bbb1bebcf2cce5d6d0cec4d0a1cbb5a3acbdb2caf6c4eac7e1c8cbb5c4c3b0cfd5d3ebb3c9b3a4a1a3cbfbc0ebbfaabcd2cfe7a3acbeadb9fdb3c7cad0a1a2c9adc1d6d3ebbad3c1f7a3acd6d5d3dad5d2b5bdcaa7c9a2b6e0c4eab5c4c5f3d3d1a1a30ab5dab6fed5c220d0c2b5c4c2c3b3cc0ac7e5b3bfd1f4b9e2d5d5d4dab4b0c7b0a3accbfbbef6b6a8bcccd0f8b3f6b7a2a3acd1b0d5d2caf4d3dad7d4bcbab5c4ceb4c0b4a1a3"),
            ("big5", "第一章 山中的故事\n這是一本繁體中文小說，講述年輕人的冒險與成長。他離開家鄉，經過城市、森林與河流，終於找到失散多年的朋友。\n第二章 新的旅程\n清晨陽光照在窗前，他決定繼續出發，尋找屬於自己的未來。",
             "b2c4a440b3b920a473a4a4aabaac47a8c60ab36fac4fa440a5bbc163c5e9a4a4a4e5a470bba1a141c1bfad7aa67ebbb4a448aabaab5fc049bb50a6a8aaf8a143a54cc2f7b67dae61b66da141b867b94cabb0a5aba142b4cbaa4cbb50aa65ac79a141b2d7a9f3a7e4a8eca5a2b4b2a668a67eaabaaa42a4cda1430ab2c4a447b3b920b773aabaaec8b57b0ab24db1e1b6a7a5fab7d3a662b5a1ab65a141a54ca84da977c47ec4f2a558b56fa141b44da7e4c4dda9f3a6dba476aabaa5bca8d3a143")
        ]
        for (encoding, expected, hex) in fixtures {
            var bytes: [UInt8] = []
            var index = hex.startIndex
            while index < hex.endIndex {
                let end = hex.index(index, offsetBy: 2)
                bytes.append(try XCTUnwrap(UInt8(hex[index..<end], radix: 16)))
                index = end
            }
            let decoded = try TXTTextDecoder().decode(Data(bytes))
            XCTAssertEqual(decoded.text, expected, "重叠字节范围不能只按编码列表顺序选取")
            XCTAssertTrue(decoded.encodingName.hasPrefix(encoding))
        }
    }

    @MainActor
    func testSharedImportMatchesInternalFormAndShelfHasNoRefreshControl() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let model = LibraryViewModel()
        model.applyInitialSettings(LibrarySettings(viewMode: .list))
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        _ = try await service.importFixture(from: source)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let root = UIHostingController(rootView: LibraryView(viewModel: model).environmentObject(environment))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI {
            self.importNavigation(in: root) != nil
                && views(root.view).contains { $0 is UITableView || $0 is UICollectionView }
        }
        let scrollViews = views(root.view).compactMap { $0 as? UIScrollView }
        XCTAssertFalse(scrollViews.isEmpty)
        XCTAssertTrue(scrollViews.allSatisfy { $0.refreshControl == nil }, "本地书架不能挂接下拉刷新控件")
        let shelf = try XCTUnwrap(scrollViews.compactMap { $0 as? UITableView }.first)
        try await waitForImportUI { shelf.numberOfSections > 0 && shelf.numberOfRows(inSection: 0) > 0 }
        root.view.layoutIfNeeded()
        shelf.layoutIfNeeded()
        let firstRow = shelf.convert(shelf.rectForRow(at: IndexPath(row: 0, section: 0)), to: window)
        let shelfNavigation = try XCTUnwrap(self.importNavigation(in: root))
        let barBottom = shelfNavigation.navigationBar.convert(shelfNavigation.navigationBar.bounds, to: window).maxY
        XCTAssertGreaterThanOrEqual(firstRow.minY, barBottom - 1)
        XCTAssertLessThanOrEqual(firstRow.minY - barBottom, 24, "冷启动首行必须贴近导航栏下方，不能落在书架中部")
        XCTAssertLessThan(firstRow.height, window.bounds.height / 2)
        environment.cancelStartupReading()
        environment.localTextImport = LocalTextImportRoute(preview: try await service.previewImport(from: source), onImported: {}, onOpenExistingBook: { _ in }, onRemoved: {})
        try await waitForImportUI {
            guard let navigation = self.importNavigation(in: root), navigation.viewControllers.count == 2,
                  navigation.transitionCoordinator == nil, let top = navigation.topViewController else { return false }
            return self.importAction(in: navigation) != nil && top.viewIfLoaded?.window != nil
        }
        let navigation = try XCTUnwrap(importNavigation(in: root))
        let shared = try XCTUnwrap(navigation.topViewController)
        let sharedTitle = shared.navigationItem.title
        XCTAssertTrue(shared.navigationItem.leftBarButtonItems?.isEmpty != false)
        XCTAssertFalse(shared.navigationItem.hidesBackButton)
        XCTAssertNotNil(navigation.navigationBar.backItem)
        XCTAssertFalse(navigation.isNavigationBarHidden)
        let state = LibraryDrawerNavigationTestState()
        let preview = ImportBookPreview(sourceURL: source, fileName: source.lastPathComponent, title: "测试")
        let internalRoot = UIHostingController(rootView: NativeLibraryReturnTestPage(state: state, screen: AnyView(
            ImportBookEditPage(preview: preview, importService: service, repository: repository,
                               onCommitted: {}, onImported: {}, onOpenExistingBook: { _ in })
        )))
        let internalWindow = makeTestWindow(frame: UIScreen.main.bounds)
        internalWindow.rootViewController = internalRoot
        internalWindow.makeKeyAndVisible()
        defer { internalWindow.isHidden = true; internalWindow.rootViewController = nil }
        try await waitForImportUI { self.importNavigation(in: internalRoot)?.view.window != nil }
        state.isActive = true
        try await waitForImportUI {
            guard let navigation = self.importNavigation(in: internalRoot),
                  navigation.viewControllers.count == 2, navigation.transitionCoordinator == nil else { return false }
            return self.importAction(in: navigation) != nil
        }
        let internalNavigation = try XCTUnwrap(importNavigation(in: internalRoot))
        let internalPage = try XCTUnwrap(internalNavigation.topViewController)
        XCTAssertEqual(internalPage.navigationItem.title, sharedTitle)
        let sharedAction = try XCTUnwrap(importAction(in: navigation))
        let internalAction = try XCTUnwrap(importAction(in: internalNavigation))
        let importTitle = NSLocalizedString("import.action", comment: "")
        XCTAssertEqual((sharedAction as? UIBarButtonItem)?.title ?? sharedAction.accessibilityLabel, importTitle)
        XCTAssertEqual((internalAction as? UIBarButtonItem)?.title ?? internalAction.accessibilityLabel, importTitle)
        XCTAssertFalse(sharedAction.accessibilityTraits.contains(.notEnabled))
        XCTAssertFalse(internalAction.accessibilityTraits.contains(.notEnabled))
        XCTAssertTrue(internalPage.navigationItem.leftBarButtonItems?.isEmpty != false)
        environment.localTextImport = nil
    }

    @MainActor
    func testConfirmationWaitsForAlertThenUsesNativeImportNavigation() async throws {
        let (delegate, source) = try makeLocalImportDelegate()
        let window = try XCTUnwrap(delegate.window)
        let root = try XCTUnwrap(window.rootViewController)
        defer { root.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        delegate.application(UIApplication.shared, open: source)
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        let alert = try XCTUnwrap(root.presentedViewController as? UIAlertController)
        delegate.confirmLocalTextImport()
        XCTAssertTrue(delegate.environment.hasLocalTextImport)
        XCTAssertNotNil(delegate.environment.preparingLocalTextImport)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(root.presentedViewController === alert)
        XCTAssertNil(delegate.environment.localTextImport, "确认窗尚未离场不能交付路由")
        alert.dismiss(animated: true)
        try await waitForImportUI {
            guard let navigation = self.importNavigation(in: root), navigation.viewControllers.count == 2,
                  navigation.transitionCoordinator == nil else { return false }
            return self.importAction(in: navigation) != nil
        }
        let navigation = try XCTUnwrap(importNavigation(in: root))
        let page = try XCTUnwrap(navigation.topViewController)
        XCTAssertNil(root.presentedViewController, "导入不能另起一套模态导航")
        XCTAssertFalse(page.navigationItem.hidesBackButton)
        XCTAssertTrue(page.navigationItem.leftBarButtonItems?.isEmpty != false, "外部导入不能额外增加取消按钮")
        XCTAssertNotNil(navigation.navigationBar.backItem)
        let action = try XCTUnwrap(importAction(in: navigation))
        XCTAssertEqual((action as? UIBarButtonItem)?.title ?? action.accessibilityLabel, NSLocalizedString("import.action", comment: ""))
        XCTAssertFalse(action.accessibilityTraits.contains(.notEnabled))
        delegate.closeLocalTextImport()
        try await waitForImportUI { navigation.viewControllers.count == 1 && navigation.transitionCoordinator == nil }
    }

    @MainActor
    func testConsecutiveSharesWaitUntilCurrentImportPageCloses() async throws {
        let (delegate, source) = try makeLocalImportDelegate()
        let second = source.deletingLastPathComponent().appendingPathComponent("第二本.txt")
        try Data("第二本正文".utf8).write(to: second)
        let window = try XCTUnwrap(delegate.window)
        let root = try XCTUnwrap(window.rootViewController)
        defer { root.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        delegate.application(UIApplication.shared, open: source)
        delegate.application(UIApplication.shared, open: second)
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        let firstAlert = try XCTUnwrap(root.presentedViewController as? UIAlertController)
        XCTAssertTrue(firstAlert.message?.contains(source.lastPathComponent) == true)
        firstAlert.dismiss(animated: false)
        // 另一种系统顺序：确认窗已经离场，动作入口仍必须打开导入页。
        delegate.confirmLocalTextImport()
        try await waitForImportUI {
            self.importNavigation(in: root)?.viewControllers.count == 2
                && self.importNavigation(in: root)?.transitionCoordinator == nil
        }
        let page = try XCTUnwrap(importNavigation(in: root)?.topViewController)
        XCTAssertNil(page.presentedViewController, "第二本不能覆盖正在编辑的第一本")
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
        delegate.closeLocalTextImport()
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        let secondAlert = try XCTUnwrap(root.presentedViewController as? UIAlertController)
        XCTAssertTrue(secondAlert.message?.contains(second.lastPathComponent) == true)
        delegate.cancelLocalTextImport()
        secondAlert.dismiss(animated: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path), "取消不得删除外部原件")
    }

    @MainActor
    func testNextShareWaitsForExistingBookNavigationToBeAccepted() async throws {
        let (delegate, source) = try makeLocalImportDelegate()
        let second = source.deletingLastPathComponent().appendingPathComponent("下一本.txt")
        try Data("下一本正文".utf8).write(to: second)
        let window = try XCTUnwrap(delegate.window)
        let root = try XCTUnwrap(window.rootViewController)
        defer { root.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        var selection: LocalTextBookSelection?
        let subscription = delegate.environment.localTextBookSelections.sink { selection = $0 }
        defer { subscription.cancel() }
        delegate.application(UIApplication.shared, open: source)
        delegate.application(UIApplication.shared, open: second)
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        let alert = try XCTUnwrap(root.presentedViewController)
        alert.dismiss(animated: false)
        delegate.confirmLocalTextImport()
        try await waitForImportUI {
            self.importNavigation(in: root)?.viewControllers.count == 2
                && self.importNavigation(in: root)?.transitionCoordinator == nil
        }
        let book = makeBookFixture().book
        delegate.closeLocalTextImport(opening: book)
        try await waitForImportUI { selection != nil }
        XCTAssertNil(root.presentedViewController)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertNil(root.presentedViewController, "书架尚未接纳阅读导航时不能抢先展示下一份分享")
        let request = try XCTUnwrap(selection)
        XCTAssertEqual(request.book.id, book.id)
        request.onOpened()
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        let next = try XCTUnwrap(root.presentedViewController as? UIAlertController)
        XCTAssertTrue(next.message?.contains(second.lastPathComponent) == true)
        delegate.cancelLocalTextImport()
        next.dismiss(animated: false)
    }

    @MainActor
    func testExternalImportKeepsFieldNavigationAndReleasesDeliveryOnBack() async throws {
        let (delegate, _) = try makeLocalImportDelegate()
        let source = try makeDeliveredInboxFile(name: "编辑期间保留.txt", contents: Data("第一章\n正文".utf8))
        let window = try XCTUnwrap(delegate.window)
        let root = try XCTUnwrap(window.rootViewController)
        defer { root.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        delegate.application(UIApplication.shared, open: source)
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        root.presentedViewController?.dismiss(animated: false)
        delegate.confirmLocalTextImport()
        try await waitForImportUI {
            self.importNavigation(in: root)?.viewControllers.count == 2
                && self.importNavigation(in: root)?.transitionCoordinator == nil
        }
        let navigation = try XCTUnwrap(importNavigation(in: root))
        let route = try XCTUnwrap(delegate.environment.localTextImport)
        // 进入元信息子页不能释放交付，只有导入目的页真正退出导航栈才结束本次交付。
        navigation.pushViewController(UIViewController(), animated: true)
        try await waitForImportUI { navigation.viewControllers.count == 3 && navigation.transitionCoordinator == nil }
        XCTAssertEqual(delegate.environment.localTextImport?.id, route.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        navigation.popViewController(animated: true)
        try await waitForImportUI { navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil }
        XCTAssertEqual(delegate.environment.localTextImport?.id, route.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        navigation.popViewController(animated: true)
        try await waitForImportUI {
            navigation.viewControllers.count == 1 && delegate.environment.localTextImport == nil
                && !FileManager.default.fileExists(atPath: source.path)
        }
    }

    @MainActor
    func testImportWaitsForBootstrapAndKeepsInboxUntilExit() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository,
                                   importService: ImportService(fileStore: fixture.fileStore, libraryRepository: repository))
        let source = try makeDeliveredInboxFile(name: "等待启动.txt", contents: Data("第一章\n正文".utf8))
        let environment = AppEnvironment(bootstrapState: .bootstrapping, makeServices: { services })
        let delegate = AppDelegate(environment: environment)
        XCTAssertTrue(delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: nil))
        let window = try XCTUnwrap(delegate.window)
        let root = UIHostingController(rootView: LocalTextImportRouteTestPage().environmentObject(environment))
        window.rootViewController = root
        defer { window.isHidden = true; window.rootViewController = nil }
        delegate.application(UIApplication.shared, open: source)
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        root.presentedViewController?.dismiss(animated: false)
        delegate.confirmLocalTextImport()
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNil(environment.localTextImport, "服务就绪前不能交付导入页面")
        XCTAssertEqual(importNavigation(in: root)?.viewControllers.count, 1, "等待启动时停留在当前页面")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "启动尚未就绪不能读取并删除来源")
        environment.retryBootstrap()
        try await waitForImportUI {
            guard let navigation = self.importNavigation(in: root) else { return false }
            return navigation.viewControllers.count == 2 && self.importAction(in: navigation) != nil
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "打开表单不能提前清理导入来源")
        XCTAssertEqual(environment.localTextImport?.preview.sourceURL, source)
        delegate.closeLocalTextImport()
        try await waitForImportUI {
            self.importNavigation(in: root)?.viewControllers.count == 1
                && !FileManager.default.fileExists(atPath: source.path)
        }
    }

    @MainActor
    func testUnreadableSharedFileShowsErrorWithoutPushingIntermediatePage() async throws {
        let (delegate, _) = try makeLocalImportDelegate()
        let source = try makeDeliveredInboxFile(name: "空白.txt", contents: Data(" \n".utf8))
        let neighbor = try makeDeliveredInboxFile(name: "保留.txt", contents: Data("另一份交付".utf8))
        let window = try XCTUnwrap(delegate.window)
        let root = try XCTUnwrap(window.rootViewController)
        defer { root.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        delegate.application(UIApplication.shared, open: source)
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        root.presentedViewController?.dismiss(animated: false)
        try FileManager.default.removeItem(at: source)
        delegate.confirmLocalTextImport()
        try await waitForImportUI {
            (root.presentedViewController as? UIAlertController)?.title == NSLocalizedString("import.error.title", comment: "")
        }
        XCTAssertNil(delegate.environment.localTextImport)
        XCTAssertEqual(importNavigation(in: root)?.viewControllers.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: neighbor.path))
    }

    @MainActor
    func testUnsupportedSharedFileIsReportedAndInboxCopyRemoved() async throws {
        let (delegate, _) = try makeLocalImportDelegate()
        let source = try makeDeliveredInboxFile(name: "不支持.md", contents: Data("正文".utf8))
        let window = try XCTUnwrap(delegate.window)
        let root = try XCTUnwrap(window.rootViewController)
        defer { root.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        delegate.application(UIApplication.shared, open: source)
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        let alert = try XCTUnwrap(root.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.message, NSLocalizedString("import.error.unsupportedFileType", comment: ""))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    }

    func testImportPreviewDefersDecodingAndChapterIndexingUntilImport() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let directory = fixture.fileStore.contentURL(for: fixture.book.id).deletingLastPathComponent()
        let source = directory.appendingPathComponent("书名 空格 #1.TXT")
        let content = "第一章 开始\n正文内容。\n第二章 继续\n后续内容。"
        try Data(content.utf8).write(to: source)
        let preview = try await service.previewImport(from: source)
        XCTAssertEqual(preview.fileName, source.lastPathComponent)
        XCTAssertEqual(preview.title, "书名 空格 #1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        let metadata = ImportBookMetadata(title: "编辑后的书名", author: "作者", intro: "简介")
        guard case let .imported(book) = try await service.importBookCheckingDuplicate(from: preview.sourceURL, metadata: metadata) else {
            return XCTFail("首次导入应入库")
        }
        XCTAssertEqual(book.title, metadata.title)
        XCTAssertEqual(book.author, metadata.author)
        XCTAssertEqual(book.fileName, source.lastPathComponent)
        XCTAssertEqual(try String(contentsOf: fixture.fileStore.contentURL(for: book.id), encoding: .utf8), content)
        let chapters = try await repository.fetchChapters(bookID: book.id)
        XCTAssertEqual(chapters.map(\.title), ChapterIndexer().indexChapters(for: content).map(\.title))
        guard case let .duplicate(existing) = try await service.importBookCheckingDuplicate(from: preview.sourceURL, metadata: metadata) else {
            return XCTFail("相同正文再次导入应命中查重")
        }
        XCTAssertEqual(existing.id, book.id)

        // 预览应接受可读取的 TXT，正文错误留到用户确认导入后处理，不能在进入表单前扫描全文。
        for (name, data) in [("空白.txt", Data(" \n\t".utf8)), ("编码错误.txt", Data([0xEF, 0xBB, 0xBF, 0xFF]))] {
            let invalid = directory.appendingPathComponent(name)
            try data.write(to: invalid)
            let draft = try await service.previewImport(from: invalid)
            XCTAssertEqual(draft.sourceURL, invalid)
            do {
                _ = try await service.importBookCheckingDuplicate(from: draft.sourceURL)
                XCTFail("确认导入后必须报告正文错误")
            } catch {
                if name == "空白.txt" {
                    XCTAssertEqual(error as? ImportService.ImportError, .emptyContent)
                } else {
                    XCTAssertTrue(error is TXTTextDecoder.DecodeError)
                }
            }
            XCTAssertEqual(try Data(contentsOf: invalid), data, "导入失败不能删除来源")
        }
    }

    func testLocalTextCleanupCannotDeleteExternalFileOrNeighbor() throws {
        let fixture = try makeFileBackedBookFixture()
        let root = fixture.fileStore.contentURL(for: fixture.book.id).deletingLastPathComponent()
        let inbox = root.appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let delivered = inbox.appendingPathComponent("交付.txt")
        let neighbor = inbox.appendingPathComponent("保留.txt")
        let content = Data("正文".utf8)
        try content.write(to: delivered)
        try content.write(to: neighbor)
        let external = root.appendingPathComponent("外部.txt")
        try content.write(to: external)
        LocalTextImportFiles.removeInboxCopy(external, inboxDirectory: inbox)
        XCTAssertEqual(try Data(contentsOf: external), content)
        let link = inbox.appendingPathComponent("链接.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: external)
        LocalTextImportFiles.removeInboxCopy(link, inboxDirectory: inbox)
        XCTAssertEqual(try Data(contentsOf: external), content)
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path))
        LocalTextImportFiles.removeInboxCopy(delivered, inboxDirectory: inbox)
        XCTAssertFalse(FileManager.default.fileExists(atPath: delivered.path))
        XCTAssertEqual(try Data(contentsOf: neighbor), content)
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.path))
    }

    @MainActor
    func testLocalTextUsesAppDelegateCopyDelivery() throws {
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "UIApplicationSceneManifest"))
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "LSSupportsOpeningDocumentsInPlace") as? Bool, false)
        let types = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]])
        XCTAssertEqual(types.flatMap { $0["LSItemContentTypes"] as? [String] ?? [] }, [LibraryView.txtContentType.identifier])
        let delegate = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
        XCTAssertNotNil(delegate.window?.rootViewController)
        XCTAssertTrue(delegate.responds(to: NSSelectorFromString("application:openURL:options:")))
    }

    @MainActor
    func testNonFileURLDoesNotSuppressStartupReading() throws {
        let book = makeBookFixture().book
        let environment = AppEnvironment(bootstrapState: .bootstrapping)
        let delegate = AppDelegate(environment: environment)
        XCTAssertFalse(delegate.application(UIApplication.shared, open: try XCTUnwrap(URL(string: "https://example.org/book.txt"))))
        XCTAssertEqual(environment.consumeStartupReading(
            settings: LibrarySettings(resumesLastBookOnLaunch: true), latestBook: book)?.id, book.id)
    }

    @MainActor
    func testAppDelegateOpenCallbackPresentsConfirmationBeforeReading() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        // 确认窗不依赖书架服务状态，启动中与失败状态也必须先接收系统交付并询问用户。
        let states: [AppEnvironment.BootstrapState] = [.bootstrapping, .failed("测试错误"), .ready(services)]
        for state in states {
            let delegate = AppDelegate(environment: AppEnvironment(bootstrapState: state, makeServices: { services }))
            XCTAssertTrue(delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: nil))
            let window = try XCTUnwrap(delegate.window)
            defer { window.rootViewController?.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
            let remote = try XCTUnwrap(URL(string: "https://example.org/book.txt"))
            XCTAssertFalse(delegate.application(UIApplication.shared, open: remote))
            XCTAssertTrue(delegate.application(UIApplication.shared, open: source))
            XCTAssertNil(delegate.environment.consumeStartupReading(
                settings: LibrarySettings(resumesLastBookOnLaunch: true), latestBook: fixture.book))
            XCTAssertNil(window.rootViewController?.presentedViewController, "系统回调不能同步弹窗，应等待宿主就绪")
            var confirmation: UIAlertController?
            for _ in 0..<500 {
                confirmation = window.rootViewController?.presentedViewController as? UIAlertController
                if confirmation != nil { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let alert = try XCTUnwrap(confirmation, "启动、失败、就绪状态都必须出现原生确认窗")
            XCTAssertTrue(alert.message?.contains(source.lastPathComponent) == true)
            XCTAssertEqual(alert.actions.map(\.title), [
                NSLocalizedString("common.cancel", comment: ""), NSLocalizedString("common.confirm", comment: "")
            ])
            XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "确认前不得读取并清理投递文件")
            alert.dismiss(animated: false)
        }
    }

    @MainActor
    func testSharedImportOpensPreviewWithoutDecodingOrCloseButton() async throws {
        let (delegate, _) = try makeLocalImportDelegate()
        // 损坏的 BOM 正文若被提前解码就无法进入表单，可据此验证路径确实只做轻量预览。
        let bytes = Data([0xEF, 0xBB, 0xBF, 0xFF])
        let source = try makeDeliveredInboxFile(name: "暂不解码.txt", contents: bytes)
        let window = try XCTUnwrap(delegate.window)
        let root = try XCTUnwrap(window.rootViewController)
        defer { root.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        delegate.application(UIApplication.shared, open: source)
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        root.presentedViewController?.dismiss(animated: false)
        delegate.confirmLocalTextImport()
        try await waitForImportUI { delegate.environment.localTextImport != nil }
        let route = try XCTUnwrap(delegate.environment.localTextImport)
        XCTAssertEqual(route.preview.sourceURL, source)
        XCTAssertEqual(route.preview.fileName, source.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: source), bytes, "表单出现时不能删除交付副本")
        let navigation = try XCTUnwrap(importNavigation(in: root))
        try await waitForImportUI { navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil }
        let page = try XCTUnwrap(navigation.topViewController)
        XCTAssertTrue(page.navigationItem.leftBarButtonItems?.isEmpty != false)
        XCTAssertFalse(page.navigationItem.hidesBackButton)
        XCTAssertNotNil(importAction(in: navigation))
        delegate.closeLocalTextImport()
        try await waitForImportUI {
            navigation.viewControllers.count == 1 && !FileManager.default.fileExists(atPath: source.path)
        }
    }

    @MainActor
    func testExternalImportInvalidatesPendingReaderOpeningBeforeNavigationPush() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        let book = try await service.importFixture(from: source)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        let model = LibraryViewModel()
        let root = UIHostingController(rootView: LibraryView(viewModel: model).environmentObject(environment))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { self.importNavigation(in: root) != nil }
        let preview = try await service.previewImport(from: source)
        var released = 0
        model.prepareImportPreview(from: source, importService: service, targetGroupID: nil)
        environment.localTextBookSelections.send(LocalTextBookSelection(book: book) { released += 1 })
        environment.cancelStartupReading()
        environment.localTextImport = LocalTextImportRoute(preview: preview,
            onImported: {}, onOpenExistingBook: { _ in }, onRemoved: {})
        try await waitForImportUI {
            guard let navigation = self.importNavigation(in: root) else { return false }
            return released == 1 && navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil
                && self.importAction(in: navigation) != nil
        }
        XCTAssertNil(model.importPreview)
        XCTAssertFalse(model.isImporting)
        func readers(_ controller: UIViewController) -> [ReaderV2ViewController] {
            (controller as? ReaderV2ViewController).map { [$0] } ?? controller.children.flatMap { readers($0) }
        }
        XCTAssertTrue(readers(root).isEmpty, "外部导入与延迟开书不能同时推栈")
        XCTAssertNotNil(environment.localTextImport)
    }

    @MainActor
    func testBackgroundBatchImportUnlocksShelfAndDefersResultsWhileReading() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let originalService = ImportService(fileStore: fixture.fileStore, libraryRepository: base)
        let original = try await originalService.importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let target = try await base.createGroup(name: "导入目标")
        let moved = try await base.createGroup(name: "移动目标")
        let folder = fixture.fileStore.applicationSupportURL.appendingPathComponent("BatchInput", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<3 { try Data("第一章\n后台导入的独立正文 \(index)".utf8).write(to: folder.appendingPathComponent("\(index).txt")) }
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, importInsertGate: gate, gatedImportFileName: "1.txt")
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let model = LibraryViewModel()
        await model.loadBooks(repository: repository, scope: .all)
        model.startBatchImport(from: folder, importService: service, targetGroupID: target.id)
        try await waitForReviewGate(gate)
        XCTAssertTrue(model.isBatchImporting)
        XCTAssertFalse(model.isImporting)
        XCTAssertFalse(model.isBusy)
        XCTAssertTrue(model.showsBatchImportCard)
        model.minimizeBatchImport()
        XCTAssertFalse(model.showsBatchImportCard)
        model.startBatchImport(from: folder, importService: service, targetGroupID: nil)
        await model.loadBooks(repository: repository, scope: .all)
        XCTAssertEqual(model.books.count, 2, "导入中仍可刷新书架，已提交书籍应可见")
        model.beginSelection(with: original.id)
        model.moveSelectedBooks(to: moved.id, repository: repository)
        try await waitForImportUI { !model.isMutating }
        XCTAssertEqual(model.books.first { $0.id == original.id }?.groupID, moved.id)
        model.toggleBookPin(id: original.id, repository: repository)
        try await waitForImportUI { !model.isMutating }
        XCTAssertNotNil(model.books.first { $0.id == original.id }?.pinnedAt)
        model.setBookFavorite(id: original.id, isFavorite: true, repository: repository)
        try await waitForImportUI { !model.isMutating }
        XCTAssertTrue(model.books.first { $0.id == original.id }?.isFavorite == true)
        model.prepareImportPreview(from: folder.appendingPathComponent("2.txt"), importService: service, targetGroupID: nil)
        XCTAssertTrue(model.isImporting)
        try await waitForImportUI { !model.isImporting }
        XCTAssertNotNil(model.importPreview)
        XCTAssertNotNil(model.batchImportProgress, "单本预览不能清掉批量任务进度")
        model.clearImportPreview()
        model.beginSelection(with: original.id)
        var export: ExportPayload?
        model.exportSelection(fileStore: fixture.fileStore) { export = $0 }
        try await waitForImportUI { !model.isExporting }
        XCTAssertEqual(export?.urls.count, 1)
        export?.cleanup()
        model.deleteBooks(PendingBookDeletion(ids: [original.id], revision: model.scopeRevision),
                          repository: repository, fileStore: fixture.fileStore)
        try await waitForImportUI { !model.isMutating }
        XCTAssertFalse(model.books.contains { $0.id == original.id })
        await model.loadBooks(repository: repository, scope: .group(moved.id))
        model.setShelfVisible(false)
        let before = model.snapshot
        await gate.release()
        try await waitForImportUI { !model.isBatchImporting }
        XCTAssertEqual(model.batchImportOutcome?.summary.importedCount, 3)
        XCTAssertNil(model.importErrorMessage, "后台完成不能用 Alert 打断阅读或其他页面")
        XCTAssertFalse(model.showsBatchImportCard)
        XCTAssertEqual(model.snapshot, before, "离开书架后不反复刷新隐藏书架")
        model.setShelfVisible(true)
        try await waitForImportUI { model.counts.groups[target.id] == 3 }
        XCTAssertEqual(model.currentScope, .group(moved.id), "导入完成不能改变用户当前分组")
        let imported = try await base.fetchBooks(scope: .group(target.id), sortOrder: .importedAt)
        XCTAssertEqual(imported.count, 3, "导入目标不随用户切组或移动已有书而改变")
        model.dismissBatchImportOutcome()
        XCTAssertNil(model.batchImportOutcome)
    }

    @MainActor
    func testBatchNativeAlertKeepsStatusVisibleAndSuccessfulSummaryOnlyHasDone() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        _ = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let hashGate = ModuleReviewGate()
        let insertGate = ModuleReviewGate()
        addTeardownBlock { await hashGate.release(); await insertGate.release() }
        let repository = ModuleReviewRepository(base: base, importInsertGate: insertGate,
            gatedImportFileName: "New.txt", missingHashGate: hashGate)
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        let model = LibraryViewModel()
        model.applyInitialSettings(LibrarySettings(viewMode: .list))
        let root = UIHostingController(rootView: LibraryView(viewModel: model).environmentObject(environment)
            .environment(\.scenePhase, .background).environment(\.dynamicTypeSize, .large))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { model.cancelBatchImport(); root.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        func alert(in controller: UIViewController) -> UIAlertController? {
            if let found = controller.presentedViewController as? UIAlertController { return found }
            return controller.children.compactMap { alert(in: $0) }.first
        }
        try await waitForImportUI { model.hasLoadedInitialData && views(root.view).contains { $0 is UITableView } }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let shelf = try XCTUnwrap(views(root.view).compactMap { $0 as? UITableView }.first)
        let first = IndexPath(row: 0, section: 0)
        try await waitForImportUI { shelf.numberOfSections > 0 && shelf.numberOfRows(inSection: 0) > 0 }
        func rowTop() -> CGFloat {
            root.view.layoutIfNeeded()
            shelf.layoutIfNeeded()
            return shelf.convert(shelf.rectForRow(at: first), to: window).minY
        }
        let baselineTop = rowTop()
        let folder = fixture.fileStore.applicationSupportURL.appendingPathComponent("BatchInput", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("第一章\n真正原生的导入弹窗。".utf8).write(to: folder.appendingPathComponent("New.txt"))
        model.startBatchImport(from: folder, importService: service, targetGroupID: nil)
        try await waitForReviewGate(hashGate)
        try await waitForImportUI { alert(in: root) != nil && alert(in: root)?.isBeingPresented == false }
        let progressAlert = try XCTUnwrap(alert(in: root))
        XCTAssertEqual(progressAlert.preferredStyle, .alert)
        XCTAssertEqual(progressAlert.actions.map(\.title), [NSLocalizedString("common.cancel", comment: ""), NSLocalizedString("import.batch.background", comment: "")])
        let reservedTop = rowTop()
        XCTAssertEqual(reservedTop - baselineTop, 44, accuracy: 1, "弹窗显示时顶部进度条保持显示和相同高度")
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        let turn = expectation(description: "暂时失活后的界面更新")
        DispatchQueue.main.async { turn.fulfill() }
        await fulfillment(of: [turn], timeout: 2)
        XCTAssertTrue(model.showsBatchImportCard)
        XCTAssertTrue(alert(in: root) === progressAlert, "下拉控制中心不能关闭正在看的弹窗")
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        model.minimizeBatchImport()
        try await waitForImportUI { alert(in: root) == nil }
        let scanningTop = rowTop()
        XCTAssertEqual(scanningTop - baselineTop, 44, accuracy: 1)
        await hashGate.release()
        try await waitForReviewGate(insertGate)
        XCTAssertEqual(rowTop(), scanningTop, accuracy: 1, "扫描与导入状态条高度一致")
        model.presentBatchImportCard()
        try await waitForImportUI { alert(in: root)?.message?.contains("New.txt") == true }
        XCTAssertEqual(alert(in: root)?.title, NSLocalizedString("import.batch.alert.title", comment: ""))
        XCTAssertEqual(alert(in: root)?.message, "New.txt\n1/1", "正文仅两行，不能插入空行或正在导入字样")
        XCTAssertEqual(rowTop(), reservedTop, accuracy: 1)
        await insertGate.release()
        try await waitForImportUI {
            alert(in: root)?.actions.map(\.title) == [NSLocalizedString("common.done", comment: "")]
        }
        XCTAssertTrue(model.showsBatchImportCard)
        XCTAssertEqual(rowTop(), reservedTop, accuracy: 1)
        model.minimizeBatchImport()
        try await waitForImportUI { alert(in: root) == nil }
        XCTAssertEqual(rowTop(), scanningTop, accuracy: 1, "完成态与导入态状态条高度一致")
        model.dismissBatchImportOutcome()
        try await waitForImportUI { abs(rowTop() - baselineTop) < 1 }
    }

    @MainActor
    func testNativeImportAlertShortensLongFileNameAndKeepsTwoCompactLines() async throws {
        let host = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        let name = String(repeating: "很长的书名👩🏽‍💻", count: 30) + ".txt"
        let presenter = LibraryImportAlertPresenter(presentationID: UUID(),
            progress: ImportBatchProgress(phase: .importing, processedCount: 11, totalCount: 80, currentFileName: name),
            countText: "12/80", statusText: "正在导入", isCancelling: false, outcome: nil,
            onCancel: {}, onMinimize: {}, onDone: {})
        let coordinator = LibraryImportAlertPresenter.Coordinator(parent: presenter)
        defer { coordinator.tearDown(); window.isHidden = true; window.rootViewController = nil }
        coordinator.synchronize(from: host)
        try await waitForImportUI { host.presentedViewController is UIAlertController && host.presentedViewController?.isBeingPresented == false }
        let alert = try XCTUnwrap(host.presentedViewController as? UIAlertController)
        let lines = try XCTUnwrap(alert.message).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(try XCTUnwrap(lines.first).hasSuffix("…"))
        XCTAssertTrue(name.hasPrefix(String(try XCTUnwrap(lines.first).dropLast())), "省略不能拆分组合字形")
        XCTAssertEqual(lines.last, "12/80")
        XCTAssertEqual(alert.title, NSLocalizedString("import.batch.alert.title", comment: ""))
        XCTAssertEqual(alert.actions.first?.title, NSLocalizedString("common.cancel", comment: ""))
        XCTAssertTrue(alert.actions.first?.isEnabled == true)
        XCTAssertEqual(alert.view.tintAdjustmentMode, .normal)
        let downloading = LibraryImportAlertPresenter(presentationID: UUID(),
            progress: ImportBatchProgress(phase: .downloading, processedCount: 11, totalCount: 80, currentFileName: name),
            countText: "12/80", statusText: "正在导入", isCancelling: false, outcome: nil,
            onCancel: {}, onMinimize: {}, onDone: {})
        coordinator.parent = downloading
        coordinator.synchronize(from: host)
        XCTAssertEqual(alert.message, lines.joined(separator: "\n"), "下载和导入统一使用书名与计数两行")
    }

    @MainActor
    func testMinimizedAlertCannotBePresentedAgainByStaleProgress() async throws {
        let host = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        func card(_ id: UUID) -> LibraryImportAlertPresenter {
            LibraryImportAlertPresenter(presentationID: id,
                progress: ImportBatchProgress(phase: .importing, processedCount: 1, totalCount: 3, currentFileName: "A.txt"),
                countText: "2/3", statusText: "正在导入", isCancelling: false, outcome: nil,
                onCancel: {}, onMinimize: {}, onDone: {})
        }
        let id = UUID()
        let coordinator = LibraryImportAlertPresenter.Coordinator(parent: card(id))
        defer { coordinator.tearDown(); window.isHidden = true; window.rootViewController = nil }
        coordinator.synchronize(from: host)
        try await waitForImportUI { host.presentedViewController?.isBeingPresented == false }
        coordinator.waitForActionDismissal(from: host)
        host.dismiss(animated: false)
        try await waitForImportUI { host.presentedViewController == nil }
        for _ in 0..<3 {
            coordinator.parent = card(id)
            coordinator.synchronize(from: host)
            XCTAssertNil(host.presentedViewController)
        }
        coordinator.parent = card(UUID())
        coordinator.synchronize(from: host)
        try await waitForImportUI { host.presentedViewController is UIAlertController }
    }

    @MainActor
    func testScanningAndImportingShareSameNativeCancelActionAndTint() async throws {
        let host = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        let presenter = LibraryImportAlertPresenter(presentationID: UUID(),
            progress: ImportBatchProgress(phase: .scanning, processedCount: 0, totalCount: 0, currentFileName: nil),
            countText: nil, statusText: "正在扫描文件夹", isCancelling: false, outcome: nil,
            onCancel: {}, onMinimize: {}, onDone: {})
        let coordinator = LibraryImportAlertPresenter.Coordinator(parent: presenter)
        defer { coordinator.tearDown(); window.isHidden = true; window.rootViewController = nil }
        coordinator.synchronize(from: host)
        try await waitForImportUI { host.presentedViewController is UIAlertController && host.presentedViewController?.isBeingPresented == false }
        let alert = try XCTUnwrap(host.presentedViewController as? UIAlertController)
        let cancel = try XCTUnwrap(alert.actions.first)
        let color = try XCTUnwrap(alert.view.tintColor)
        for phase in [ImportBatchProgressPhase.importing, .downloading] {
            coordinator.parent = LibraryImportAlertPresenter(presentationID: UUID(),
                progress: ImportBatchProgress(phase: phase, processedCount: 1, totalCount: 3, currentFileName: "书名.txt"),
                countText: "2/3", statusText: "正在导入", isCancelling: false, outcome: nil,
                onCancel: {}, onMinimize: {}, onDone: {})
            coordinator.synchronize(from: host)
            XCTAssertTrue(host.presentedViewController === alert, "扫描转导入不能重建弹窗")
            XCTAssertTrue(alert.actions.first === cancel)
            XCTAssertEqual(cancel.style, .cancel)
            XCTAssertTrue(cancel.isEnabled)
            XCTAssertEqual(alert.view.tintColor, color)
            XCTAssertEqual(alert.view.tintAdjustmentMode, .normal)
            XCTAssertEqual(alert.message, "书名.txt\n2/3")
        }
    }

    @MainActor
    func testImportAlertClearsPreviousBatchNameWhenNextBatchSkipsScanningPresentation() async throws {
        let host = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        func presenter(_ visible: Bool, progress: ImportBatchProgress?, count: String?) -> LibraryImportAlertPresenter {
            LibraryImportAlertPresenter(presentationID: visible ? UUID() : nil, progress: progress,
                countText: count, statusText: "正在导入", isCancelling: false, outcome: nil,
                onCancel: {}, onMinimize: {}, onDone: {})
        }
        let coordinator = LibraryImportAlertPresenter.Coordinator(parent: presenter(true,
            progress: ImportBatchProgress(phase: .importing, processedCount: 0, totalCount: 2, currentFileName: "上一批.txt"), count: "1/2"))
        defer { coordinator.tearDown(); window.isHidden = true; window.rootViewController = nil }
        coordinator.synchronize(from: host)
        try await waitForImportUI { host.presentedViewController is UIAlertController && host.presentedViewController?.isBeingPresented == false }
        coordinator.parent = presenter(false, progress: nil, count: nil)
        coordinator.synchronize(from: host)
        try await waitForImportUI { host.presentedViewController == nil }
        coordinator.parent = presenter(true,
            progress: ImportBatchProgress(phase: .importing, processedCount: 0, totalCount: 3, currentFileName: nil), count: "0/3")
        coordinator.synchronize(from: host)
        try await waitForImportUI { host.presentedViewController is UIAlertController && host.presentedViewController?.isBeingPresented == false }
        let alert = try XCTUnwrap(host.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.message, "0/3")
    }

    @MainActor
    func testZeroFailureSummariesOnlyOfferDoneForSuccessDuplicatesAndMixedResults() async throws {
        let cases = [
            ImportBatchSummary(totalCount: 1, importedCount: 1, duplicateCount: 0, failures: []),
            ImportBatchSummary(totalCount: 1, importedCount: 0, duplicateCount: 1, failures: []),
            ImportBatchSummary(totalCount: 2, importedCount: 1, duplicateCount: 1, failures: [])
        ]
        for outcome in cases.flatMap({ [LibraryBatchImportOutcome(summary: $0), LibraryBatchImportOutcome(summary: $0, wasCancelled: true)] }) {
            let host = UIViewController()
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = host
            window.makeKeyAndVisible()
            XCTAssertFalse(outcome.hasDetails)
            let presenter = LibraryImportAlertPresenter(presentationID: UUID(), progress: nil, countText: nil,
                statusText: "", isCancelling: false, outcome: outcome, onCancel: {}, onMinimize: {}, onDone: {})
            let coordinator = LibraryImportAlertPresenter.Coordinator(parent: presenter)
            defer { coordinator.tearDown(); window.isHidden = true; window.rootViewController = nil }
            coordinator.synchronize(from: host)
            try await waitForImportUI { host.presentedViewController is UIAlertController && host.presentedViewController?.isBeingPresented == false }
            let alert = try XCTUnwrap(host.presentedViewController as? UIAlertController)
            XCTAssertEqual(alert.actions.map(\.title), [NSLocalizedString("common.done", comment: "")])
        }
        let cancelled = LibraryBatchImportOutcome(summary: cases[0], wasCancelled: true)
        XCTAssertFalse(cancelled.hasDetails)
        XCTAssertEqual(cancelled.summaryMessage, String(format: NSLocalizedString("import.batch.result.summary", comment: ""), 1, 1, 0, 0))
        XCTAssertFalse(cancelled.summaryMessage.contains("已保留"))
        XCTAssertFalse(cancelled.summaryMessage.hasPrefix("\n"))
    }

    @MainActor
    func testDirectoryScanFailuresRemainSeparateFromBookCounts() throws {
        let summary = ImportBatchSummary(totalCount: 1, importedCount: 1, duplicateCount: 0, failures: [],
            scanFailures: [.init(fileName: "不可读取的文件夹", errorDescription: "无权限")])
        let outcome = LibraryBatchImportOutcome(summary: summary)
        XCTAssertTrue(outcome.hasWarning)
        XCTAssertTrue(outcome.hasDetails)
        XCTAssertEqual(summary.failedCount, 0)
        XCTAssertEqual(outcome.title, NSLocalizedString("import.batch.scanIncomplete", comment: ""))
        let title = String(format: NSLocalizedString("import.batch.scanFailures", comment: ""), 1)
        XCTAssertTrue(outcome.summaryMessage.contains(title))
        let details = LibraryImportDetailsController(outcome: outcome)
        details.loadViewIfNeeded()
        XCTAssertEqual(details.tableView(details.tableView, titleForHeaderInSection: 1), title)
        let row = details.tableView(details.tableView, cellForRowAt: IndexPath(row: 0, section: 1))
        let text = try XCTUnwrap((row.contentConfiguration as? UIListContentConfiguration)?.text)
        XCTAssertTrue(text.contains("不可读取的文件夹"))
        XCTAssertTrue(text.contains("无权限"))
    }

    func testBatchReportsRestorationSeparatelyFromNewBooksAndDuplicates() {
        let summary = ImportBatchSummary(totalCount: 1, importedCount: 0, duplicateCount: 0, restoredCount: 1, failures: [])
        let outcome = LibraryBatchImportOutcome(summary: summary)
        let restored = String(format: NSLocalizedString("import.batch.result.restored", comment: ""), 1)
        XCTAssertTrue(outcome.compactMessage.contains(restored))
        XCTAssertTrue(outcome.summaryMessage.contains(restored))
        XCTAssertFalse(outcome.hasWarning)
    }

    func testEmptyBatchOnlyShowsStandardSummary() {
        let empty = ImportBatchSummary(totalCount: 0, importedCount: 0, duplicateCount: 0, failures: [])
        let summary = String(format: NSLocalizedString("import.batch.result.summary", comment: ""), 0, 0, 0, 0)
        XCTAssertEqual(LibraryBatchImportOutcome(summary: empty).summaryMessage, summary)
        XCTAssertEqual(LibraryBatchImportOutcome(summary: empty, wasCancelled: true).summaryMessage, summary)
        XCTAssertEqual(LibraryBatchImportOutcome(summary: empty, errorMessage: "无法读取目录").summaryMessage,
            "无法读取目录\n\n" + summary)
    }

    @MainActor
    func testCancelDuringScanDiscardsAllImportUIAndAllowsNextBatch() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let folder = fixture.fileStore.applicationSupportURL.appendingPathComponent("CancelledScan", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("第一章\n取消扫描后不应开始导入的正文".utf8).write(to: folder.appendingPathComponent("正文.txt"))
        let model = LibraryViewModel()
        let reads = LibraryBookReads()
        await model.loadBooks(repository: ModuleReviewRepository(base: repository, bookReads: reads), scope: .ungrouped)
        var completedFileNames: [String] = []
        let subscription = model.$batchImportProgress.sink { progress in
            if let progress, progress.phase == .importing, progress.processedCount > 0, progress.currentFileName == nil {
                if let name = model.batchImportFileName { completedFileNames.append(name) }
                else { XCTFail("单本处理结束时应保留顶部书名，不能闪回状态提示") }
            }
        }
        defer { subscription.cancel() }
        model.startBatchImport(from: folder, importService: service, targetGroupID: nil)
        XCTAssertEqual(model.batchImportProgress?.phase, .scanning)
        model.cancelBatchImport()
        XCTAssertFalse(model.showsBatchImportCard)
        XCTAssertNil(model.batchImportProgress, "立即移除顶部状态条")
        model.presentBatchImportCard()
        XCTAssertFalse(model.showsBatchImportCard, "取消扫描后不能被延迟点击重新弹出")
        try await waitForImportUI { !model.isBatchImporting }
        XCTAssertNil(model.batchImportOutcome)
        XCTAssertNil(model.importErrorMessage)
        let afterCancel = await reads.sorts.count
        XCTAssertEqual(afterCancel, 1, "取消扫描且无新增时仅有首次加载")
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertTrue(books.isEmpty)
        model.startBatchImport(from: folder, importService: service, targetGroupID: nil)
        try await waitForImportUI { !model.isBatchImporting }
        XCTAssertEqual(model.batchImportOutcome?.summary.importedCount, 1)
        try await waitForImportUI { model.books.count == 1 }
        let afterImport = await reads.sorts.count
        XCTAssertEqual(afterImport, 2)
        XCTAssertEqual(completedFileNames, ["正文.txt"])
        XCTAssertNil(model.batchImportFileName, "整批结束后清理书名，不能串到下一批")
        model.startBatchImport(from: folder, importService: service, targetGroupID: nil)
        try await waitForImportUI { !model.isBatchImporting }
        XCTAssertEqual(model.batchImportOutcome?.summary.duplicateCount, 1)
        let afterDuplicate = await reads.sorts.count
        XCTAssertEqual(afterDuplicate, afterImport, "全重复批次不必再刷新书架")
    }

    @MainActor
    func testNativeImportSummaryOpensScrollableDetailsWithEveryFailedName() async throws {
        let failures = (0..<60).map { ImportBatchFailure(fileName: "失败书籍 \($0).txt", errorDescription: $0.isMultiple(of: 2) ? "无法读取文件" : "文件内容为空") }
        let outcome = LibraryBatchImportOutcome(summary: ImportBatchSummary(totalCount: 60,
            importedCount: 0, duplicateCount: 0, failures: failures))
        let host = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        let presenter = LibraryImportAlertPresenter(presentationID: UUID(), progress: nil, countText: nil,
            statusText: "", isCancelling: false, outcome: outcome, onCancel: {}, onMinimize: {}, onDone: {})
        let coordinator = LibraryImportAlertPresenter.Coordinator(parent: presenter)
        defer { coordinator.tearDown(); window.isHidden = true; window.rootViewController = nil }
        coordinator.synchronize(from: host)
        try await waitForImportUI { host.presentedViewController is UIAlertController && host.presentedViewController?.isBeingPresented == false }
        let alert = try XCTUnwrap(host.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.preferredStyle, .alert)
        XCTAssertFalse(alert.presentationController?.delegate === coordinator, "系统 Alert 不允许替换呈现代理")
        XCTAssertFalse(alert.message?.contains("失败书籍") == true, "摘要保持简洁，文件名放在详情中")
        XCTAssertEqual(alert.actions.map(\.title), [NSLocalizedString("common.done", comment: ""), NSLocalizedString("import.batch.viewDetails", comment: "")])
        coordinator.showDetails(from: host)
        try await waitForImportUI { (host.presentedViewController as? UINavigationController)?.topViewController is LibraryImportDetailsController }
        let navigation = try XCTUnwrap(host.presentedViewController as? UINavigationController)
        XCTAssertTrue(navigation.presentationController?.delegate === coordinator, "只有详情 sheet 使用下拉关闭代理")
        let details = try XCTUnwrap(navigation.topViewController as? LibraryImportDetailsController)
        details.view.layoutIfNeeded()
        XCTAssertEqual(details.numberOfSections(in: details.tableView), 3)
        for section in 1...2 {
            let reason = section == 1 ? "无法读取文件" : "文件内容为空"
            XCTAssertEqual(details.tableView(details.tableView, titleForHeaderInSection: section), reason)
            let grouped = failures.filter { $0.errorDescription == reason }
            XCTAssertEqual(details.tableView.numberOfRows(inSection: section), grouped.count)
            for (row, failure) in grouped.enumerated() {
                let cell = details.tableView(details.tableView, cellForRowAt: IndexPath(row: row, section: section))
                let content = try XCTUnwrap(cell.contentConfiguration as? UIListContentConfiguration)
                XCTAssertEqual(content.text, failure.fileName)
                XCTAssertEqual(content.textProperties.numberOfLines, 0)
                XCTAssertNil(content.secondaryText, "原因只显示在组标题，不在每本书上重复")
            }
        }
        let last = IndexPath(row: 29, section: 2)
        details.tableView.scrollToRow(at: last, at: .bottom, animated: false)
        details.tableView.layoutIfNeeded()
        XCTAssertTrue(details.tableView.indexPathsForVisibleRows?.contains(last) == true)
    }

    @MainActor
    func testInactiveBatchKeepsOpenSummaryAndDefersShelfRefreshUntilActive() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let folder = fixture.fileStore.applicationSupportURL.appendingPathComponent("BatchInput", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("第一章\n暂时失活仍保留导入结果窗口。".utf8).write(to: folder.appendingPathComponent("One.txt"))
        let repository = ModuleReviewRepository(base: base, importInsertGate: gate, gatedImportFileName: "One.txt")
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let model = LibraryViewModel()
        await model.loadBooks(repository: repository, scope: .ungrouped)
        model.startBatchImport(from: folder, importService: service, targetGroupID: nil)
        try await waitForReviewGate(gate)
        model.batchImportWillResignActive()
        await gate.release()
        try await waitForImportUI { !model.isBatchImporting }
        XCTAssertTrue(model.showsBatchImportCard, "控制中心覆盖期间完成也保留正在看的汇总")
        XCTAssertTrue(model.books.isEmpty)
        model.resumeBatchImportIfNeeded()
        try await waitForImportUI { model.books.count == 1 }
        XCTAssertTrue(model.showsBatchImportCard)
        model.setShelfVisible(false)
        XCTAssertFalse(model.showsBatchImportCard, "真正导航离开书架才收起")
    }

    @MainActor
    func testBatchCancellationLeavesCommittedBookVisibleOnLiveShelf() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, importInsertGate: gate, gatedImportFileName: "1.txt")
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        let model = LibraryViewModel()
        let root = UIHostingController(rootView: LibraryView(viewModel: model).environmentObject(environment))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { model.cancelBatchImport(); root.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { model.hasLoadedInitialData }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let folder = fixture.fileStore.applicationSupportURL.appendingPathComponent("PartialBatch", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<2 {
            try Data("第一章\n真实书架部分成功回归 \(index)".utf8).write(to: folder.appendingPathComponent("\(index).txt"))
        }
        model.startBatchImport(from: folder, importService: service, targetGroupID: nil)
        model.minimizeBatchImport()
        try await waitForReviewGate(gate)
        try await waitForImportUI { model.books.count == 1 }
        let imported = try XCTUnwrap(model.books.first)
        XCTAssertEqual(imported.fileName, "0.txt")
        model.cancelBatchImport()
        await gate.release()
        try await waitForImportUI { !model.isBatchImporting && model.books.count == 1 }
        XCTAssertEqual(model.books.first?.id, imported.id)
        XCTAssertEqual(model.batchImportOutcome?.summary.importedCount, 1)
        XCTAssertEqual(model.batchImportOutcome?.summary.failedCount, 0)
        XCTAssertTrue(model.batchImportOutcome?.wasCancelled == true)
        let persisted = try await base.fetchBooks(scope: .ungrouped, sortOrder: .importedAt)
        XCTAssertEqual(persisted.map(\.id), [imported.id])
        let text = try String(contentsOf: fixture.fileStore.url(forRelativePath: imported.sourcePath), encoding: .utf8)
        XCTAssertTrue(text.contains("真实书架部分成功回归 0"))
    }

    @MainActor
    func testBatchPublishesPartialShelfUpdatesBeforeCompletion() async throws {
        for completedCount in [1, 5] {
            let fixture = try makeFileBackedBookFixture()
            let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
            let folder = fixture.fileStore.applicationSupportURL.appendingPathComponent("BatchInput", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 0...completedCount {
                try Data("第一章\n增量刷新正文 \(index)".utf8).write(to: folder.appendingPathComponent("\(index).txt"))
            }
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            let reads = LibraryBookReads()
            let repository = ModuleReviewRepository(base: base, bookReads: reads, importInsertGate: gate,
                gatedImportFileName: "\(completedCount).txt")
            let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            let model = LibraryViewModel()
            await model.loadBooks(repository: repository, scope: .all)
            model.startBatchImport(from: folder, importService: service, targetGroupID: nil)
            model.minimizeBatchImport()
            try await waitForReviewGate(gate)
            try await waitForImportUI { model.books.count == completedCount }
            let reloads = await reads.sorts.count - 1
            XCTAssertLessThanOrEqual(reloads, completedCount, "读取次数不得多于实际成功提交数")
            XCTAssertFalse(model.importProgressStatusText.contains("iCloud"))
            XCTAssertTrue(model.isBatchImporting, "不能等整批结束才刷新书架")
            model.cancelBatchImport()
            await gate.release()
            try await waitForImportUI { !model.isBatchImporting }
            XCTAssertEqual(model.batchImportOutcome?.summary.importedCount, completedCount)
        }
    }

    @MainActor
    func testDownloadIsReportedWhileNextMetadataCheckIsBlocked() async throws {
        let inspection = ModuleReviewGate()
        let downloading = ModuleReviewGate()
        addTeardownBlock { await inspection.release(); await downloading.release() }
        var reported: [Int] = []
        let worker = Task {
            try await ImportBatchPipeline.run(pendingIndexes: [0, 1], isAvailable: { index in
                if index == 1 { await inspection.wait() }
                return index == 1
            }, download: { _ in await downloading.wait() }, importFile: { _, _ in },
               waitingForDownload: { reported.append($0) })
        }
        try await waitForReviewGate(inspection)
        try await waitForReviewGate(downloading)
        try await waitForImportUI { reported == [0] }
        await downloading.release()
        await inspection.release()
        try await worker.value
    }

    @MainActor
    func testBatchExpirationResumesCheckpointAndCancelRetainsCompletedBooks() async throws {
        // 分别覆盖系统直接到期、提前暂停后到期，以及用户取消后到期。
        for (cancels, remaining) in [(false, 60.0), (false, 4.0), (true, 60.0)] {
            let fixture = try makeFileBackedBookFixture()
            let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
            let folder = fixture.fileStore.applicationSupportURL.appendingPathComponent("BatchInput", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 0..<3 { try Data("第一章\n暂停续导正文 \(index)".utf8).write(to: folder.appendingPathComponent("\(index).txt")) }
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            let repository = ModuleReviewRepository(base: base, importInsertGate: gate, gatedImportFileName: "1.txt")
            let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            var ended: [UIBackgroundTaskIdentifier] = []
            var expirations: [@MainActor () -> Void] = []
            let model = LibraryViewModel(beginBackgroundTask: { expiration in
                expirations.append(expiration)
                return UIBackgroundTaskIdentifier(rawValue: numericCast(expirations.count))
            }, endBackgroundTask: { ended.append($0) })
            model.startBatchImport(from: folder, importService: service, targetGroupID: nil)
            try await waitForReviewGate(gate)
            XCTAssertEqual(model.batchImportProgress?.importedCount, 1)
            model.setShelfVisible(false)
            model.batchImportDidEnterBackground(remaining: remaining)
            let expire = try XCTUnwrap(expirations.first)
            if cancels { model.cancelBatchImport() }
            XCTAssertTrue(ended.isEmpty, "提前暂停应留出清理时间")
            expire()
            expire()
            XCTAssertEqual(ended, [UIBackgroundTaskIdentifier(rawValue: 1)], "事务仍阻塞时必须归还一次后台时间")
            await gate.release()
            if !cancels {
                try await waitForImportUI { model.isBatchImportPaused }
                XCTAssertNil(model.batchImportOutcome)
                XCTAssertTrue(model.isBatchImporting)
                XCTAssertFalse(model.isBusy)
                XCTAssertEqual(model.batchImportProgress?.processedCount, 1)
                try FileManager.default.removeItem(at: folder.appendingPathComponent("0.txt"))
                try Data("不属于本批队列的文件".utf8).write(to: folder.appendingPathComponent("Later.txt"))
                model.resumeBatchImportIfNeeded()
                XCTAssertEqual(expirations.count, 2)
                expire()
                XCTAssertEqual(ended.count, 1, "旧回调不得终止已恢复的新会话")
            }
            try await waitForImportUI { !model.isBatchImporting }
            XCTAssertEqual(ended.map(\.rawValue), cancels ? [1] : [1, 2])
            XCTAssertEqual(model.batchImportOutcome?.wasCancelled, cancels)
            XCTAssertEqual(model.batchImportOutcome?.summary.importedCount, cancels ? 1 : 3)
            XCTAssertEqual(model.batchImportOutcome?.summary.duplicateCount, 0)
            XCTAssertEqual(model.batchImportOutcome?.summary.failedCount, 0)
            XCTAssertNil(model.importErrorMessage)
            let books = try await base.fetchBooks(scope: .all, sortOrder: .importedAt)
            XCTAssertEqual(books.count, cancels ? 1 : 3)
            let attempts = await gate.entries
            XCTAssertEqual(attempts, cancels ? 1 : 2, "只重试被暂停的当前文件，不重导已提交文件")
        }
    }

    @MainActor
    func testHashPreparationSkipsUnrelatedSizesAndUsesCanonicalUTF8Length() async throws {
        let fixture = try makeFileBackedBookFixture()
        let store = fixture.fileStore
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let source = store.applicationSupportURL.appendingPathComponent("中文.txt")
        let text = "第一章\n中文正文与表情🙂"
        try Data(text.utf8).write(to: source)
        let book = try await ImportService(fileStore: store, libraryRepository: repository).importFixture(from: source)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET contentHash = NULL WHERE id = ?", arguments: [book.id.uuidString])
        }
        let service = ImportService(fileStore: store, libraryRepository: repository)
        try Data("无关".utf8).write(to: source)
        _ = try await service.importBookCheckingDuplicate(from: source)
        let missing = try await repository.fetchBooksMissingContentHash()
        XCTAssertEqual(missing.map(\.id), [book.id])
        let unicode = try XCTUnwrap(text.data(using: .utf16LittleEndian))
        try (Data([0xFF, 0xFE]) + unicode).write(to: source)
        guard case let .duplicate(found) = try await service.importBookCheckingDuplicate(from: source) else {
            return XCTFail("去重使用规范化字节长度，不能用原始编码的文件大小")
        }
        XCTAssertEqual(found.id, book.id)
    }

    func testHashRetryQueriesOnlyUnreadableCandidatesOfEachSize() async throws {
        let store = try makeFileBackedBookFixture().fileStore
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let initial = ImportService(fileStore: store, libraryRepository: repository)
        let folder = store.applicationSupportURL.appendingPathComponent("本批输入", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let count = 6
        var oldIDs: [UUID] = []
        for index in 1...count {
            let url = folder.appendingPathComponent("\(index).txt")
            try Data(String(repeating: "旧", count: index).utf8).write(to: url)
            let book = try await initial.importFixture(from: url)
            oldIDs.append(book.id)
            try FileManager.default.removeItem(at: store.contentURL(for: book.id))
            try Data(String(repeating: "新", count: index).utf8).write(to: url)
        }
        try await database.writer.write { db in try db.execute(sql: "UPDATE books SET contentHash = NULL") }
        let reads = ImportHashReads()
        let observed = ModuleReviewRepository(base: repository, missingHashReads: reads)
        let service = ImportService(fileStore: store, libraryRepository: observed)
        let first = try await service.importBooks(in: folder)
        let second = try await service.importBooks(in: folder)
        XCTAssertEqual(first.importedCount, count)
        XCTAssertEqual(second.duplicateCount, count)
        let rows = await reads.rowCounts
        XCTAssertEqual(rows, [count] + Array(repeating: 1, count: count), "首批全读一次，重试每组只返回本组候选")

        let complete = try await repository.saveBookContentHash(id: oldIDs[0], contentHash: Data("旧".utf8).bookContentHash)
        XCTAssertTrue(complete)
        let keys = (0..<499).map { _ in UUID() } + [oldIDs[0], oldIDs[1]]
        let subset = try await repository.fetchBooksMissingContentHash(ids: keys)
        let empty = try await repository.fetchBooksMissingContentHash(ids: [])
        XCTAssertEqual(subset.map(\.id), [oldIDs[1]], "跨批查询仍应忽略已补齐和不存在的候选")
        XCTAssertTrue(empty.isEmpty)
    }

    @MainActor
    func testHashRetryDropsDeletedUnreadableBook() async throws {
        let fixture = try makeFileBackedBookFixture()
        let store = fixture.fileStore
        let database = try AppDatabase.inMemory()
        let base = GRDBLibraryRepository(database: database)
        let source = store.applicationSupportURL.appendingPathComponent("未能读取.txt")
        try Data("原始正文".utf8).write(to: source)
        let book = try await ImportService(fileStore: store, libraryRepository: base).importFixture(from: source)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET contentHash = NULL WHERE id = ?", arguments: [book.id.uuidString])
        }
        try FileManager.default.removeItem(at: store.contentURL(for: book.id))
        let scans = ModuleReviewGate()
        await scans.release()
        let service = ImportService(fileStore: store, libraryRepository: ModuleReviewRepository(base: base, missingHashGate: scans))
        try Data("等长异文".utf8).write(to: source)
        _ = try await service.importBookCheckingDuplicate(from: source)
        try await BookDeletionService.deleteBooks(ids: [book.id], scope: .all, fileStore: store, repository: base)
        for _ in 0..<2 {
            guard case .duplicate = try await service.importBookCheckingDuplicate(from: source) else {
                return XCTFail("删除失效候选不能影响其余书籍查重")
            }
        }
        let count = await scans.entries
        XCTAssertEqual(count, 2, "首次读取和重试各一次，删书后不再反复查询")
    }

    @MainActor
    func testCancellingSingleImportDoesNotCancelSharedHashPreparationForBatch() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let base = GRDBLibraryRepository(database: database)
        let initialService = ImportService(fileStore: fixture.fileStore, libraryRepository: base)
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        let original = try await initialService.importFixture(from: source)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET contentHash = NULL WHERE id = ?", arguments: [original.id.uuidString])
        }
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, missingHashGate: gate)
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let cancelled = expectation(description: "取消的单本等待及时结束")
        let single = Task {
            do { _ = try await service.importBookCheckingDuplicate(from: source); XCTFail("应取消当前等待") }
            catch { XCTAssertTrue(error is CancellationError) }
            cancelled.fulfill()
        }
        try await waitForReviewGate(gate)
        let folder = fixture.fileStore.applicationSupportURL.appendingPathComponent("BatchInput", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: source, to: folder.appendingPathComponent("Same.txt"))
        let batch = Task { try await service.importBooks(in: folder) }
        single.cancel()
        await fulfillment(of: [cancelled], timeout: 2)
        await gate.release()
        let summary = try await batch.value
        XCTAssertEqual(summary.duplicateCount, 1)
        XCTAssertEqual(summary.importedCount, 0)
        XCTAssertEqual(summary.failedCount, 0)
        let scans = await gate.entries
        XCTAssertEqual(scans, 1, "回填任务不因单个等待者取消而重启")
        let missing = try await base.fetchBooksMissingContentHash()
        XCTAssertTrue(missing.isEmpty)
    }

    @MainActor
    func testCloudAliasLookupCoalescesUpdatesAndStopsBeforeReleasingAccess() async throws {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        let path = source.resolvingSymlinksInPath().standardizedFileURL.path
        let alias = fixture.fileStore.applicationSupportURL.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: source)

        let active = UbiquitousDownloadProgressMonitor(sourcePath: path)
        active.record(alias, percent: 10)
        let first = try XCTUnwrap(active.aliasLookup)
        active.record(alias, percent: 35)
        XCTAssertEqual(active.aliasLookup, first)
        await first.value
        XCTAssertEqual(active.percentDownloaded, 35)
        active.record(alias, percent: 60)
        XCTAssertNil(active.aliasLookup)
        XCTAssertEqual(active.percentDownloaded, 60)
        await active.stop()

        let cancelled = UbiquitousDownloadProgressMonitor(sourcePath: path)
        cancelled.record(alias, percent: 70)
        let pending = try XCTUnwrap(cancelled.aliasLookup)
        await cancelled.stop()
        XCTAssertTrue(pending.isCancelled)
        XCTAssertNil(cancelled.aliasLookup, "停止返回时别名解析必须已经退出")
        cancelled.record(source, percent: 100)
        XCTAssertNil(cancelled.percentDownloaded, "停止后的通知不得重新唤醒下载")
    }

    @MainActor
    func testCloudWaitStopsOnFailureTimesOutWithoutProgressAndHonorsCancellation() async throws {
        do {
            try await ImportService.waitForDownloadProgress(timeout: 1, pollInterval: 0.005) {
                throw NSError(domain: "云端下载测试", code: 7)
            }
            XCTFail("下载错误必须立即传递")
        } catch {
            XCTAssertEqual((error as NSError).domain, "云端下载测试")
            XCTAssertEqual((error as NSError).code, 7)
        }
        do {
            try await ImportService.waitForDownloadProgress(timeout: 0.03, pollInterval: 0.005) {
                ImportService.UbiquitousDownloadState(isAvailable: false)
            }
            XCTFail("无进展不能一直等待")
        } catch { XCTAssertEqual(error as? ImportService.ImportError, .downloadTimedOut) }
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let waiting = Task {
            try await ImportService.waitForDownloadProgress(timeout: 1, pollInterval: 0.005) {
                await gate.wait()
                return ImportService.UbiquitousDownloadState(isAvailable: false)
            }
        }
        try await waitForReviewGate(gate)
        waiting.cancel()
        await gate.release()
        do { try await waiting.value; XCTFail("取消应终止等待") }
        catch { XCTAssertTrue(error is CancellationError) }
        // 前一个失败不影响下一个文件的就绪判断。
        try await ImportService.waitForDownloadProgress(timeout: 0) {
            ImportService.UbiquitousDownloadState(isAvailable: true)
        }
    }

    @MainActor
    func testCloudRetryIgnoresCachedFailureButReportsNewAndRecurringErrors() async throws {
        let old = NSError(domain: "云端下载测试", code: 7)
        var reads = 0
        try await ImportService.waitForDownloadProgress(timeout: 1, pollInterval: 0.001, previousDownloadError: old) {
            reads += 1
            return ImportService.UbiquitousDownloadState(isAvailable: reads == 2, downloadingError: old)
        }
        XCTAssertEqual(reads, 2, "历史错误不能让新下载请求立即失败")
        for clearsError in [false, true] {
            reads = 0
            do {
                try await ImportService.waitForDownloadProgress(timeout: 1, pollInterval: 0.001, previousDownloadError: old) {
                    reads += 1
                    let error: NSError? = reads == 1 ? old : (clearsError && reads == 2 ? nil :
                        NSError(domain: old.domain, code: clearsError ? old.code : 8))
                    return ImportService.UbiquitousDownloadState(isAvailable: false, downloadingError: error)
                }
                XCTFail("本次下载错误必须上报")
            } catch {
                XCTAssertEqual((error as NSError).code, clearsError ? 7 : 8)
                XCTAssertEqual(reads, clearsError ? 3 : 2)
            }
        }
    }

    @MainActor
    func testCloudWaitAllowsLargeFileWhileDownloadProgressAdvances() async throws {
        var reads = 0
        let started = ProcessInfo.processInfo.systemUptime
        try await ImportService.waitForDownloadProgress(timeout: 0.2, pollInterval: 0.01) {
            reads += 1
            try await Task.sleep(nanoseconds: 40_000_000)
            return ImportService.UbiquitousDownloadState(isAvailable: reads >= 8, percentDownloaded: Double(reads * 10))
        }
        XCTAssertEqual(reads, 8)
        XCTAssertGreaterThan(ProcessInfo.processInfo.systemUptime - started, 0.2)
    }

    func testGeneratedIntroSkipsOnlyMatchingChapterTitleAndAvoidsDecimalAndDotRuns() {
        let body = String(repeating: "文", count: 99) + "。后文继续。"
        let titled = "　第一章　重逢\r\n　\n" + body
        XCTAssertEqual(ImportService.generatedIntro(from: titled[...], chapterTitle: "第一章 重逢"), String(repeating: "文", count: 99) + "。")
        let notTitle = "正文首行\n" + body
        XCTAssertTrue(ImportService.generatedIntro(from: notTitle[...], chapterTitle: "第一章 重逢")?.hasPrefix("正文首行") == true)
        for punctuation in ["3.14", "......"] {
            let prefix = String(repeating: "字", count: 96) + punctuation + String(repeating: "后", count: 12) + "。"
            let text = prefix + String(repeating: "余", count: 100)
            XCTAssertEqual(ImportService.generatedIntro(from: text[...], chapterTitle: "伪章节"), prefix)
        }
        let english = String(repeating: "a", count: 99) + "." + String(repeating: "b", count: 80)
        XCTAssertEqual(ImportService.generatedIntro(from: english[...], chapterTitle: "伪章节"), String(repeating: "a", count: 99) + ".")
    }

    func testGeneratedIntroSafelyHandlesInvalidUTF8OffsetsAndValidEmojiChapter() {
        let text = "🙂正文\r\n"
        func chapter(_ start: Int, _ end: Int) -> ImportedChapterDraft {
            ImportedChapterDraft(id: UUID(), title: "伪章节", startOffset: start, endOffset: end, sortOrder: 0, source: .pseudo)
        }
        XCTAssertNil(ImportService.generatedIntro(from: text, chapter: chapter(1, text.utf8.count)))
        XCTAssertNil(ImportService.generatedIntro(from: text, chapter: chapter(0, 2)))
        XCTAssertNil(ImportService.generatedIntro(from: text, chapter: chapter(0, text.utf8.count + 10)))
        XCTAssertEqual(ImportService.generatedIntro(from: text, chapter: chapter(0, text.utf8.count)), "🙂正文")
    }

    func testGeneratedIntroUsesNaturalBoundaryAndOnlyBoundedPrefix() {
        func intro(_ text: String) -> String? { ImportService.generatedIntro(from: text[...], chapterTitle: "章节名") }
        XCTAssertNil(intro(" \n　\r\n"))
        XCTAssertEqual(intro("　\n短简介。  "), "短简介。")
        let sentence = String(repeating: "文", count: 98) + "。”"
        XCTAssertEqual(intro(sentence + String(repeating: "后", count: 200)), sentence)
        let paragraph = String(repeating: "字", count: 99)
        XCTAssertEqual(intro(paragraph + "\r\n" + String(repeating: "后", count: 100)), paragraph)
        XCTAssertEqual(intro(String(repeating: "🙂", count: 200)), String(repeating: "🙂", count: 160) + "…")
        XCTAssertEqual(intro(String(repeating: "e\u{301}", count: 120)), String(repeating: "e\u{301}", count: 120))
    }

    @MainActor
    func testImportPersistsGeneratedIntroOnceAndPreservesUserIntro() async throws {
        let fixture = try makeFileBackedBookFixture()
        let text = "　\n" + String(repeating: "首", count: 99) + "。\n" + String(repeating: "后", count: 300)
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        try Data(text.utf8).write(to: source)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let imported = try await service.importFixture(from: source)
        XCTAssertEqual(imported.intro, String(repeating: "首", count: 99) + "。")
        let loaded = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertEqual(loaded.first?.intro, imported.intro)
        let manualSource = source.deletingLastPathComponent().appendingPathComponent("manual.txt")
        try Data((text + "不同正文").utf8).write(to: manualSource)
        let manual = try await service.importFixture(from: manualSource,
            metadata: ImportBookMetadata(title: "手填", author: nil, intro: "我的完整简介"))
        XCTAssertEqual(manual.intro, "我的完整简介")
    }
}

private final class DeferredDocumentPickerPresentationController: UIViewController {
    var requestedController: UIViewController?
    var presentationCompletion: (() -> Void)?

    override func present(_ controller: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {
        requestedController = controller
        presentationCompletion = completion
    }
}
