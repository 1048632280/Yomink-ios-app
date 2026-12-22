import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

final class LibraryShelfTests: ReaderV2TestCase {

    @MainActor
    func testSelectionLongPressPreservesExistingChoicesAndMutationLocksSelection() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let book = try await service.importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let source = fixture.fileStore.applicationSupportURL.appendingPathComponent("另一本.txt")
        try Data("第一章\n另一本可供长按的书。".utf8).write(to: source)
        let other = try await service.importFixture(from: source)
        let group = try await repository.createGroup(name: "目标分组")
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, moveGate: gate)
        let model = LibraryViewModel()
        await model.loadBooks(repository: delayed, scope: .ungrouped)
        model.beginSelection(with: book.id)
        model.beginSelection(with: other.id)
        XCTAssertEqual(model.selectedBookIDs, [book.id])
        XCTAssertFalse(model.moveTargets.ungrouped)
        XCTAssertEqual(model.moveTargets.groups.map(\.id), [group.id])
        model.moveSelectedBooks(to: group.id, repository: delayed)
        XCTAssertTrue(model.isMutating)
        try await waitForReviewGate(gate)
        model.invertSelection()
        model.toggleSelection(for: book.id)
        model.setBookFavorite(id: book.id, isFavorite: true, repository: delayed)
        XCTAssertEqual(model.selectedBookIDs, [book.id])
        await gate.release()
        for _ in 0..<200 {
            if !model.isMutating { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(model.isMutating)
        let saved = try await repository.fetchBooks(scope: .group(group.id), sortOrder: .lastReadAt)
        XCTAssertEqual(saved.map(\.id), [book.id])
        XCTAssertFalse(try XCTUnwrap(saved.first).isFavorite)
        await model.loadBooks(repository: delayed, scope: .all)
        model.beginSelection(with: book.id)
        XCTAssertTrue(model.moveTargets.ungrouped)
        XCTAssertTrue(model.moveTargets.groups.isEmpty)
        model.toggleSelection(for: other.id)
        XCTAssertTrue(model.moveTargets.ungrouped)
        XCTAssertEqual(model.moveTargets.groups.map(\.id), [group.id])
    }

    @MainActor
    func testShelfCoalescesCommitsDuringReadAndPublishesLatestSnapshot() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let reads = StartupSettingsReads()
        let repository = ModuleReviewRepository(base: base, storageReadGate: gate, storageReadAttempts: reads)
        let model = LibraryViewModel()
        let first = Task { await model.loadBooks(repository: repository, scope: .all) }
        try await waitForReviewGate(gate)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        for _ in 0..<5 { base.bookInsertions.publish(book) }
        let duringRead = await reads.count
        XCTAssertEqual(duringRead, 1)
        await gate.release()
        await first.value
        try await waitForImportUI { model.books.map(\.id) == [book.id] }
        let afterRead = await reads.count
        XCTAssertEqual(afterRead, 2, "在途读取结束后只补读一次")
    }

    @MainActor
    func testFailedScopeChangeKeepsCommittedBatchInsertionUntilShelfRefresh() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let group = try await base.createGroup(name: "其他分组")
        let folder = fixture.fileStore.applicationSupportURL.appendingPathComponent("批量", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("第一章\n已提交的正文".utf8).write(to: folder.appendingPathComponent("0.txt"))
        try Data("第二章\n等待取消的正文".utf8).write(to: folder.appendingPathComponent("1.txt"))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let reads = StartupSettingsReads()
        let repository = ModuleReviewRepository(base: base, groupReadAttempts: reads,
                                                importInsertGate: gate, gatedImportFileName: "1.txt")
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let model = LibraryViewModel()
        await model.loadBooks(repository: repository, scope: .ungrouped)
        model.startBatchImport(from: folder, importService: service, targetGroupID: nil)
        model.minimizeBatchImport()
        // 暂停计时刷新，稳定停在第一本已提交、书架尚未刷新时，不依赖 400 毫秒窗口。
        model.batchImportWillResignActive()
        try await waitForReviewGate(gate)
        let committed = try await base.fetchBooks(scope: .ungrouped, sortOrder: .lastReadAt)
        XCTAssertEqual(committed.count, 1)
        await reads.failNextRead()
        await model.loadBooks(repository: repository, scope: .group(group.id))
        XCTAssertNotNil(model.importErrorMessage)
        XCTAssertEqual(model.currentScope, .ungrouped)
        XCTAssertTrue(model.books.isEmpty)
        model.clearError()
        model.cancelBatchImport()
        await gate.release()
        try await waitForImportUI { !model.isBatchImporting }
        model.resumeBatchImportIfNeeded()
        try await waitForImportUI { model.books.map(\.id) == committed.map(\.id) }
        XCTAssertEqual(model.currentScope, .ungrouped)
        let count = await reads.count
        XCTAssertEqual(count, 3, "切组读取失败后只补读一次原分组")
    }

    @MainActor
    func testCancellingExportLeavesNextShareSessionIntact() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let model = LibraryViewModel()
        await model.reloadCurrentBooks(repository: repository)
        model.beginSelection(with: book.id)
        model.exportSelection(fileStore: fixture.fileStore) { _ in XCTFail("取消的导出不能再交付") }
        XCTAssertTrue(model.isExporting)
        model.cancelExport()
        XCTAssertFalse(model.isExporting)
        var shared: ExportPayload?
        model.exportSelection(fileStore: fixture.fileStore) { shared = $0 }
        try await waitForImportUI { !model.isExporting }
        XCTAssertNil(model.importErrorMessage)
        let payload = try XCTUnwrap(shared)
        defer { payload.cleanup() }
        let copy = try XCTUnwrap(payload.urls.first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
    }

    @MainActor
    func testExportPayloadCleansUnpresentedSessionAndRepeatedCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var payload: ExportPayload? = ExportPayload(urls: [], directoryURL: root)
        weak var session = payload
        payload = nil
        XCTAssertNil(session)
        try await waitForImportUI { !FileManager.default.fileExists(atPath: root.path) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let completed = ExportPayload(urls: [], directoryURL: root)
        completed.cleanup()
        try await waitForImportUI { !FileManager.default.fileExists(atPath: root.path) }
        // 重复回调不能误清理后续同路径目录。
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        completed.cleanup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    @MainActor
    func testShelfListUsesNativeSelectionAndDisablesSwipeWhileEditing() throws {
        let book = makeBookFixture().book
        let controller = BookShelfListController()
        func content(selecting: Bool, selected: Set<UUID>) -> BookShelfList {
            BookShelfList(books: [book], isSelecting: selecting, selectedIDs: selected,
                isBusy: false, allowsSelection: true, isFavorites: false,
                rowContent: { AnyView(BookRowView(book: $0, isSelecting: selecting,
                    isSelected: selected.contains($0.id)).fixedSize(horizontal: false, vertical: true)) },
                onOpen: { _ in }, onToggleSelection: { _ in }, onBeginSelection: { _ in },
                onDelete: { _ in }, onPin: { _ in })
        }
        controller.render(content(selecting: false, selected: []))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        let table = try XCTUnwrap(controller.tableView)
        let path = IndexPath(row: 0, section: 0)
        XCTAssertEqual(table.contentInsetAdjustmentBehavior, .never)
        XCTAssertTrue(table.allowsMultipleSelectionDuringEditing)
        XCTAssertTrue(table.gestureRecognizers?.compactMap { $0 as? UILongPressGestureRecognizer }
            .contains { $0.minimumPressDuration == BookShelfInteraction.selectionPressDuration } == true)
        let actions = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path))
        XCTAssertFalse(actions.performsFirstActionWithFullSwipe)
        XCTAssertTrue(actions.actions.allSatisfy { $0.style == .normal })
        XCTAssertEqual(actions.actions.map(\.title), [NSLocalizedString("library.delete", comment: ""), NSLocalizedString("library.pin", comment: "")])
        controller.render(content(selecting: true, selected: [book.id]))
        XCTAssertTrue(table.isEditing)
        XCTAssertEqual(table.indexPathsForSelectedRows, [path])
        controller.view.layoutIfNeeded()
        let selectedCell = try XCTUnwrap(table.cellForRow(at: path))
        let background = try XCTUnwrap(selectedCell.selectedBackgroundView)
        XCTAssertGreaterThan(try XCTUnwrap(background.backgroundColor).resolvedColor(with: selectedCell.traitCollection).cgColor.alpha, 0)
        XCTAssertEqual(background.frame.minX, 0, accuracy: 1)
        XCTAssertEqual(background.frame.width, selectedCell.bounds.width, accuracy: 1)
        XCTAssertNil(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path))
        controller.render(content(selecting: false, selected: []))
        XCTAssertTrue(controller.tableView === table)
        XCTAssertFalse(table.isEditing)
        XCTAssertNil(table.indexPathsForSelectedRows)
    }

    @MainActor
    func testFavoriteShelfPinWaitsForSwipeClosureAndCapturesBookAcrossReorder() async throws {
        var first = makeBookFixture().book
        var second = Book(id: UUID(), title: "另一本收藏", author: nil, intro: nil,
            fileName: "second.txt", fileSize: 0, encoding: "utf-8", wordCount: 0,
            importedAt: Date(), lastReadAt: nil, groupID: nil, progressPercentage: 0,
            contentHash: nil, sourcePath: "second.txt")
        first.favoriteAt = Date()
        second.favoriteAt = Date()
        let controller = BookShelfListController()
        var removed: [UUID] = []
        var pinned: [UUID] = []
        func render(_ books: [Book], favorites: Bool = true) {
            controller.render(BookShelfList(books: books, isSelecting: false, selectedIDs: [],
                isBusy: false, allowsSelection: !favorites, isFavorites: favorites,
                rowContent: { AnyView(Text($0.title)) }, onOpen: { _ in },
                onToggleSelection: { _ in }, onBeginSelection: { _ in },
                onDelete: { removed.append($0) }, onPin: { pinned.append($0.id) }))
        }
        render([first, second])
        let table = try XCTUnwrap(controller.tableView)
        let path = IndexPath(row: 0, section: 0)
        let config = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path))
        XCTAssertFalse(config.performsFirstActionWithFullSwipe)
        XCTAssertEqual(config.actions.map(\.title), [NSLocalizedString("library.favorite.cancel", comment: ""), NSLocalizedString("library.pin", comment: "")])
        XCTAssertTrue(config.actions.allSatisfy { $0.style == .normal })
        let pin = config.actions[1]
        controller.tableView(table, willBeginEditingRowAt: path)
        render([second, first])
        pin.handler(pin, UIView()) { XCTAssertTrue($0) }
        XCTAssertTrue(pinned.isEmpty, "侧滑按钮收起前不能重排")
        controller.tableView(table, didEndEditingRowAt: path)
        try await waitForImportUI { pinned.count == 1 }
        XCTAssertEqual(pinned, [first.id], "重排后仍操作捕获的书籍")
        first.pinnedAt = Date()
        render([first, second])
        let source = try XCTUnwrap(table.dataSource as? UITableViewDiffableDataSource<Int, UUID>)
        try await waitForImportUI { source.snapshot().itemIdentifiers == [first.id, second.id] }
        let unpinConfig = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path))
        let unpin = unpinConfig.actions[1]
        XCTAssertEqual(unpin.title, NSLocalizedString("library.unpin", comment: ""))
        controller.tableView(table, willBeginEditingRowAt: path)
        unpin.handler(unpin, UIView()) { XCTAssertTrue($0) }
        XCTAssertEqual(pinned, [first.id], "取消置顶也应等待按钮收起")
        controller.tableView(table, didEndEditingRowAt: path)
        try await waitForImportUI { pinned.count == 2 }
        XCTAssertEqual(pinned, [first.id, first.id])
        let cancel = config.actions[0]
        controller.tableView(table, willBeginEditingRowAt: path)
        cancel.handler(cancel, UIView()) { XCTAssertTrue($0) }
        XCTAssertTrue(removed.isEmpty)
        controller.tableView(table, didEndEditingRowAt: path)
        try await waitForImportUI { removed.count == 1 }
        XCTAssertEqual(removed, [first.id])
    }

    @MainActor
    func testShelfInsertionUsesFullSortedSnapshotWithoutBookAnchor() async throws {
        var books = (0..<30).map { index in
            Book(id: UUID(), title: "原有书籍 \(index)", author: nil, intro: nil,
                fileName: "\(index).txt", fileSize: 10, encoding: "utf-8", wordCount: 10,
                importedAt: Date(timeIntervalSince1970: Double(index)), lastReadAt: nil,
                groupID: nil, progressPercentage: 0, contentHash: nil, sourcePath: "test.txt")
        }
        books[0].pinnedAt = Date()
        books[1].pinnedAt = Date()
        let controller = BookShelfListController()
        func render(_ books: [Book], context: String = "all") {
            controller.render(BookShelfList(books: books, isSelecting: false, selectedIDs: [],
                isBusy: false, allowsSelection: true, isFavorites: false,
                rowContent: { AnyView(Text($0.title).frame(height: 72)) }, onOpen: { _ in },
                onToggleSelection: { _ in }, onBeginSelection: { _ in }, onDelete: { _ in },
                onPin: { _ in }, positionContext: context))
        }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        render(books)
        let table = try XCTUnwrap(controller.tableView)
        try await waitForImportUI { table.numberOfRows(inSection: 0) == books.count }
        table.layoutIfNeeded()
        table.setContentOffset(CGPoint(x: 0, y: table.rectForRow(at: IndexPath(row: 8, section: 0)).minY + 13), animated: false)
        table.layoutIfNeeded()
        let inserted = Array(books.suffix(3)).map { old in
            Book(id: UUID(), title: "新书 " + old.title, author: nil, intro: nil, fileName: old.fileName,
                fileSize: 10, encoding: "utf-8", wordCount: 10, importedAt: Date(), lastReadAt: nil,
                groupID: nil, progressPercentage: 0, contentHash: nil, sourcePath: "new.txt")
        }
        let sorted = Array(books.prefix(2)) + inserted + Array(books.dropFirst(2))
        render(sorted)
        try await waitForImportUI { table.numberOfRows(inSection: 0) == sorted.count }
        let source = try XCTUnwrap(table.dataSource as? UITableViewDiffableDataSource<Int, UUID>)
        XCTAssertEqual(source.snapshot().itemIdentifiers, sorted.map(\.id), "导入后直接采用完整排序结果，不根据可见书重新排列")
        table.setContentOffset(.zero, animated: false)
        var newest = makeBookFixture().book
        newest.title = "最新导入"
        render(Array(sorted.prefix(2)) + [newest] + Array(sorted.dropFirst(2)))
        XCTAssertEqual(Array(source.snapshot().itemIdentifiers.prefix(2)), books.prefix(2).map { $0.id }, "置顶书始终留在新导入书之前")
        // 顶部保持正常滚动位置，不自动滚过新书。
        XCTAssertEqual(table.contentOffset.y, 0, accuracy: 1)
    }

    @MainActor
    func testListAndGridApplyPendingInsertionWhenTouchEndsWithoutDragging() async throws {
        let list = ShelfInteractionTestListController()
        let grid = ShelfInteractionTestGridController()
        let first = makeBookFixture().book
        let second = makeBookFixture().book
        func render(_ books: [Book]) {
            list.render(BookShelfList(books: books, isSelecting: false, selectedIDs: [], isBusy: false,
                allowsSelection: true, isFavorites: false, rowContent: { AnyView(Text($0.title)) },
                onOpen: { _ in }, onToggleSelection: { _ in }, onBeginSelection: { _ in },
                onDelete: { _ in }, onPin: { _ in }, positionContext: "all"))
            grid.render(BookShelfGrid(books: books, positionContext: "all"))
        }
        render([first])
        let table = try XCTUnwrap(list.tableView as? ShelfInteractionTestTable)
        let collection = try XCTUnwrap(grid.collectionView as? ShelfGridInteractionTestCollection)
        let listTouch = try XCTUnwrap(table.gestureRecognizers?.compactMap { $0 as? BookShelfTouchObserver }.first)
        let gridTouch = try XCTUnwrap(collection.gestureRecognizers?.compactMap { $0 as? BookShelfTouchObserver }.first)
        try await waitForImportUI { table.numberOfRows(inSection: 0) == 1 && collection.numberOfItems(inSection: 0) == 1 }
        table.simulatesTracking = true
        collection.simulatesTracking = true
        render([second, first])
        // 初次快照的完成回调也会唤醒更新，先确认这批插入确实在等待触摸结束。
        try await waitForImportUI { listTouch.onFinish != nil && gridTouch.onFinish != nil }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
        XCTAssertEqual(collection.numberOfItems(inSection: 0), 1)
        // 仅模拟触摸复位，不再发出滚动、减速结束或重新渲染信号。
        table.simulatesTracking = false
        collection.simulatesTracking = false
        listTouch.reset()
        gridTouch.reset()
        try await waitForImportUI { table.numberOfRows(inSection: 0) == 2 && collection.numberOfItems(inSection: 0) == 2 }
    }

    @MainActor
    func testShelfUpdatesWaitForDraggingDecelerationAndSwipeAndKeepNewestContext() async throws {
        let first = makeBookFixture().book
        let second = Book(id: UUID(), title: "第二本", author: nil, intro: nil, fileName: "second.txt",
            fileSize: 10, encoding: "utf-8", wordCount: 10, importedAt: Date(), lastReadAt: nil,
            groupID: nil, progressPercentage: 0, contentHash: nil, sourcePath: "second.txt")
        let third = Book(id: UUID(), title: "第三本", author: nil, intro: nil, fileName: "third.txt",
            fileSize: 10, encoding: "utf-8", wordCount: 10, importedAt: Date(), lastReadAt: nil,
            groupID: nil, progressPercentage: 0, contentHash: nil, sourcePath: "third.txt")
        let controller = ShelfInteractionTestListController()
        controller.loadViewIfNeeded()
        let interactionTable = try XCTUnwrap(controller.tableView as? ShelfInteractionTestTable)
        var opened: [UUID] = []
        func render(_ books: [Book], busy: Bool = false, context: String = "all") {
            controller.render(BookShelfList(books: books, isSelecting: false, selectedIDs: [], isBusy: busy,
                allowsSelection: true, isFavorites: false, rowContent: { AnyView(Text($0.title)) },
                onOpen: { opened.append($0.id) }, onToggleSelection: { _ in }, onBeginSelection: { _ in },
                onDelete: { _ in }, onPin: { _ in }, positionContext: context))
        }
        render([first])
        let table = try XCTUnwrap(controller.tableView)
        let path = IndexPath(row: 0, section: 0)
        try await waitForImportUI { table.numberOfRows(inSection: 0) == 1 }
        interactionTable.simulatesDragging = true
        render([second, first], busy: true)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
        XCTAssertNil(controller.tableView(table, willSelectRowAt: path), "快照延迟不能冻结忙碌保护")
        interactionTable.simulatesDragging = false
        interactionTable.simulatesDecelerating = true
        controller.scrollViewDidEndDragging(table, willDecelerate: true)
        render([third, second, first])
        XCTAssertEqual(table.numberOfRows(inSection: 0), 1, "惯性期间也不能提交插入")
        interactionTable.simulatesDecelerating = false
        controller.scrollViewDidEndDecelerating(table)
        try await waitForImportUI { table.numberOfRows(inSection: 0) == 3 }
        let source = try XCTUnwrap(table.dataSource as? UITableViewDiffableDataSource<Int, UUID>)
        XCTAssertEqual(source.snapshot().itemIdentifiers, [third.id, second.id, first.id])
        controller.tableView(table, willBeginEditingRowAt: path)
        render([first, second])
        let retainedCell = try XCTUnwrap(table.dataSource?.tableView(table, cellForRowAt: path))
        XCTAssertFalse(retainedCell.contentView.subviews.isEmpty, "延迟删除期间旧快照仍须有对应的渲染数据")
        controller.tableView(table, didSelectRowAt: path)
        XCTAssertTrue(opened.isEmpty, "旧快照中已删除的书不能被打开")
        render([second, first])
        XCTAssertEqual(source.snapshot().itemIdentifiers, [third.id, second.id, first.id], "左滑菜单展开期间不更新快照")
        controller.tableView(table, didEndEditingRowAt: path)
        try await waitForImportUI { source.snapshot().itemIdentifiers == [second.id, first.id] }
        interactionTable.simulatesDragging = true
        render([third, second, first])
        render([third], context: "other-group")
        interactionTable.simulatesDragging = false
        controller.scrollViewDidEndDragging(table, willDecelerate: false)
        try await waitForImportUI { source.snapshot().itemIdentifiers == [third.id] }
        controller.tableView(table, didSelectRowAt: path)
        XCTAssertEqual(opened, [third.id], "换分组后不能重新应用旧分组的排队快照")
        interactionTable.simulatesDecelerating = true
        render([first, third], context: "other-group")
        XCTAssertEqual(source.snapshot().itemIdentifiers, [third.id])
        // 进入阅读页中断惯性时没有结束回调，返回书架仍须依据 UIKit 当前状态恢复刷新。
        interactionTable.simulatesDecelerating = false
        controller.viewDidAppear(false)
        try await waitForImportUI { source.snapshot().itemIdentifiers == [first.id, third.id] }
        interactionTable.simulatesDecelerating = true
        render([second, first, third], context: "other-group")
        interactionTable.simulatesDecelerating = false
        controller.scrollViewDidScrollToTop(table)
        try await waitForImportUI { source.snapshot().itemIdentifiers == [second.id, first.id, third.id] }
    }

    @MainActor
    func testNativeGridDefersInsertionsDuringScrollAndKeepsLatestContext() async throws {
        let controller = ShelfInteractionTestGridController()
        controller.loadViewIfNeeded()
        let interactionCollection = try XCTUnwrap(controller.collectionView as? ShelfGridInteractionTestCollection)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let books = (0..<36).map { index in
            Book(id: UUID(), title: "网格顺序测试 \(index)", author: nil, intro: nil, fileName: "\(index).txt",
                fileSize: 10, encoding: "utf-8", wordCount: 10, importedAt: Date(), lastReadAt: nil,
                groupID: nil, progressPercentage: 0, contentHash: nil, sourcePath: "\(index).txt")
        }
        func render(_ displayed: [Book], context: String = "all") {
            controller.render(BookShelfGrid(books: displayed, positionContext: context))
        }
        render(Array(books[6...]))
        controller.view.layoutIfNeeded()
        let collection = try XCTUnwrap(controller.collectionView)
        let source = try XCTUnwrap(collection.dataSource as? UICollectionViewDiffableDataSource<Int, UUID>)
        try await waitForImportUI { collection.numberOfItems(inSection: 0) == 30 }
        collection.setContentOffset(CGPoint(x: 0, y: 700), animated: false)
        interactionCollection.simulatesTracking = true
        render(Array(books[5...]))
        render(Array(books[4...]))
        render(books)
        XCTAssertTrue(collection.isScrollEnabled)
        XCTAssertTrue(collection.panGestureRecognizer.isEnabled)
        // 新书等待提交期间允许继续滚动，停稳后直接应用完整快照。
        collection.setContentOffset(CGPoint(x: 0, y: 950), animated: false)
        XCTAssertEqual(source.snapshot().itemIdentifiers, Array(books[6...]).map(\.id), "触摸追踪期间只合并模型，不刷新网格")
        XCTAssertEqual(collection.contentOffset.y, 950, accuracy: 1)
        interactionCollection.simulatesTracking = false
        interactionCollection.simulatesDecelerating = true
        controller.scrollViewDidEndDragging(collection, willDecelerate: true)
        XCTAssertEqual(source.snapshot().itemIdentifiers.count, 30, "惯性阶段继续等待")
        collection.layoutIfNeeded()
        interactionCollection.simulatesDecelerating = false
        controller.scrollViewDidEndDecelerating(collection)
        try await waitForImportUI { source.snapshot().itemIdentifiers == books.map(\.id) }
        XCTAssertTrue(collection.isScrollEnabled)
        render(Array(books[1...]))
        render([books[0]], context: "new-group")
        try await waitForImportUI { source.snapshot().itemIdentifiers == [books[0].id] }
        XCTAssertEqual(collection.numberOfItems(inSection: 0), 1, "旧分组排队更新不得覆盖最新分组")
    }

    @MainActor
    func testGridPendingUpdateRecoversOnAppearanceScrollToTopAndHonorsLatestContext() async throws {
        let first = makeBookFixture().book
        let second = makeBookFixture().book
        let controller = ShelfInteractionTestGridController()
        controller.loadViewIfNeeded()
        let collection = try XCTUnwrap(controller.collectionView as? ShelfGridInteractionTestCollection)
        controller.render(BookShelfGrid(books: [first], positionContext: "all"))
        let source = try XCTUnwrap(collection.dataSource as? UICollectionViewDiffableDataSource<Int, UUID>)
        try await waitForImportUI { source.snapshot().itemIdentifiers == [first.id] }
        collection.simulatesTracking = true
        controller.render(BookShelfGrid(books: [second, first], positionContext: "all"))
        XCTAssertEqual(source.snapshot().itemIdentifiers, [first.id])
        // 进入其他页面打断滚动，没有结束惯性的回调也应在返回时恢复。
        collection.simulatesTracking = false
        controller.viewDidAppear(false)
        try await waitForImportUI { source.snapshot().itemIdentifiers == [second.id, first.id] }
        collection.simulatesDecelerating = true
        controller.render(BookShelfGrid(books: [first], positionContext: "all"))
        XCTAssertEqual(source.snapshot().itemIdentifiers, [second.id, first.id])
        collection.simulatesDecelerating = false
        controller.scrollViewDidScrollToTop(collection)
        try await waitForImportUI { source.snapshot().itemIdentifiers == [first.id] }
        collection.simulatesTracking = true
        controller.render(BookShelfGrid(books: [second, first], positionContext: "all"))
        controller.render(BookShelfGrid(books: [second], positionContext: "other"))
        try await waitForImportUI { source.snapshot().itemIdentifiers == [second.id] }
        collection.simulatesTracking = false
        controller.scrollViewDidEndDragging(collection, willDecelerate: false)
        XCTAssertEqual(source.snapshot().itemIdentifiers, [second.id])
    }

    @MainActor
    func testNativeGridInteractionRefreshesBusyFavoritesAndSelectionWithoutChangingBooks() async throws {
        let book = makeBookFixture().book
        let controller = BookShelfGridController()
        var opened: [UUID] = []
        var toggled: [UUID] = []
        func render(busy: Bool = false, favorites: Bool = false, selecting: Bool = false) {
            controller.render(BookShelfGrid(books: [book], positionContext: "same",
                isSelecting: selecting, selectedIDs: selecting ? [book.id] : [], isBusy: busy, isFavorites: favorites,
                onOpen: { opened.append($0.id) }, onToggleSelection: { toggled.append($0) }))
        }
        render()
        let collection = try XCTUnwrap(controller.collectionView)
        try await waitForImportUI { collection.numberOfItems(inSection: 0) == 1 }
        let path = IndexPath(item: 0, section: 0)
        controller.collectionView(collection, didSelectItemAt: path)
        XCTAssertEqual(opened, [book.id])
        render(busy: true, favorites: true)
        XCTAssertFalse(controller.collectionView(collection, shouldSelectItemAt: path))
        XCTAssertNil(controller.collectionView(collection, contextMenuConfigurationForItemAt: path, point: .zero))
        controller.collectionView(collection, didSelectItemAt: path)
        XCTAssertEqual(opened, [book.id])
        render(favorites: true)
        XCTAssertNotNil(controller.collectionView(collection, contextMenuConfigurationForItemAt: path, point: .zero))
        render(selecting: true)
        XCTAssertNil(controller.collectionView(collection, contextMenuConfigurationForItemAt: path, point: .zero))
        controller.collectionView(collection, didSelectItemAt: path)
        XCTAssertEqual(toggled, [book.id])
        let press = collection.gestureRecognizers?.compactMap { $0 as? UILongPressGestureRecognizer }
            .first { $0.minimumPressDuration == BookShelfInteraction.selectionPressDuration }
        XCTAssertFalse(try XCTUnwrap(press).isEnabled)
        render()
        XCTAssertTrue(try XCTUnwrap(press).isEnabled)
    }

    @MainActor
    func testNativeGridCellMeasuresChineseTextAndTopAlignsSingleLineAtAllFontSizes() throws {
        for category in [UIContentSizeCategory.large, .extraExtraExtraLarge, .accessibilityExtraExtraExtraLarge] {
            let parent = UIViewController()
            let child = UIViewController()
            parent.addChild(child)
            parent.setOverrideTraitCollection(UITraitCollection(preferredContentSizeCategory: category), forChild: child)
            let width: CGFloat = 150
            let cell = BookShelfGridCell(frame: CGRect(x: 0, y: 0, width: width, height: 600))
            child.view.addSubview(cell)
            var book = makeBookFixture().book
            book.title = String(repeating: "中文标题需要完整显示两行", count: 4)
            cell.configure(book: book, isSelecting: true, isSelected: true, hasSelection: true, isBusy: false)
            cell.layoutIfNeeded()
            let labels = cell.contentView.subviews.compactMap { $0 as? UILabel }
            let title = try XCTUnwrap(labels.first { $0.numberOfLines == 2 })
            let progress = try XCTUnwrap(labels.first { $0.text?.contains("%") == true })
            let measureWidth = title.bounds.width
            let twoLines = ceil(("中\n中" as NSString).boundingRect(
                with: CGSize(width: measureWidth, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: try XCTUnwrap(title.font)], context: nil).height)
            XCTAssertGreaterThanOrEqual(title.bounds.height, twoLines, "真实中文两行不能只按西文 lineHeight 验证")
            let progressHeight = ceil(("中" as NSString).boundingRect(
                with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: try XCTUnwrap(progress.font)], context: nil).height)
            XCTAssertGreaterThanOrEqual(progress.bounds.height, progressHeight)
            let titleTop = title.frame.minY
            let twoLineHeight = title.frame.height
            XCTAssertEqual(progress.frame.minY - title.frame.maxY, 6, accuracy: 0.1)
            XCTAssertTrue(cell.accessibilityTraits.contains(.selected))
            let selectedBottoms = cell.contentView.subviews.filter {
                !($0 is UILabel) && !($0 is UIImageView) && $0.layer.borderWidth > 0
            }
            let ring = try XCTUnwrap(selectedBottoms.first)
            XCTAssertFalse(ring.isHidden)
            XCTAssertEqual(ring.backgroundColor, .white)
            XCTAssertGreaterThan(ring.layer.borderWidth, 0)
            book.title = "书"
            cell.configure(book: book, isSelecting: false, isSelected: false, hasSelection: false, isBusy: false)
            cell.layoutIfNeeded()
            XCTAssertEqual(title.frame.minY, titleTop, accuracy: 0.1, "单行和两行标题必须从同一顶边开始")
            XCTAssertLessThan(title.frame.height, twoLineHeight)
            XCTAssertEqual(progress.frame.minY - title.frame.maxY, 6, accuracy: 0.1)
            XCTAssertTrue(ring.isHidden, "复用到非多选态不能残留白底环")
            XCTAssertEqual(cell.accessibilityValue, progress.text)
            XCTAssertTrue(cell.containsBookContent(CGPoint(x: 10, y: progress.frame.midY)))
            XCTAssertFalse(cell.containsBookContent(CGPoint(x: 10, y: progress.frame.maxY + 5)), "短标题下方同排补高区域不应点开书籍")
            XCTAssertTrue(child.children.isEmpty, "原生 cell 不能嵌套 UIHostingController")
            XCTAssertTrue(cell.gestureRecognizers?.isEmpty ?? true)
            book.pinnedAt = Date()
            cell.configure(book: book, isSelecting: true, isSelected: false, hasSelection: true, isBusy: false)
            cell.layoutIfNeeded()
            XCTAssertEqual(cell.contentView.alpha, 1)
            XCTAssertEqual(title.alpha, 0.82, accuracy: 0.001)
            XCTAssertTrue(cell.contentView.subviews.compactMap { $0 as? UIImageView }.allSatisfy { $0.alpha == 1 })
            XCTAssertTrue(cell.accessibilityLabel?.contains(NSLocalizedString("library.pin", comment: "")) == true)
        }
    }

    @MainActor
    func testGridPreparedCellClearsSelectionWhenDisplayedAfterExitAndReuse() async throws {
        let book = makeBookFixture().book
        let controller = BookShelfGridController()
        controller.render(BookShelfGrid(books: [book], positionContext: "all", isSelecting: true, selectedIDs: [book.id]))
        let collection = try XCTUnwrap(controller.collectionView)
        try await waitForImportUI { collection.numberOfItems(inSection: 0) == 1 }
        let cell = BookShelfGridCell(frame: CGRect(x: 0, y: 0, width: 110, height: 240))
        cell.configure(book: book, isSelecting: true, isSelected: true, hasSelection: true, isBusy: false)
        controller.render(BookShelfGrid(books: [book], positionContext: "all"))
        controller.collectionView(collection, willDisplay: cell, forItemAt: IndexPath(item: 0, section: 0))
        XCTAssertFalse(cell.accessibilityTraits.contains(.selected))
        XCTAssertTrue(cell.contentView.subviews.compactMap { $0 as? UIImageView }.allSatisfy(\.isHidden),
            "预配置后才取消多选的格子在显示时必须清除旧标记")
        cell.configure(book: book, isSelecting: true, isSelected: true, hasSelection: true, isBusy: false)
        cell.prepareForReuse()
        XCTAssertTrue(cell.contentView.subviews.compactMap { $0 as? UIImageView }.allSatisfy(\.isHidden))
        XCTAssertEqual(cell.contentView.alpha, 1)
    }

    @MainActor
    func testGridRowsFollowActualTitleHeightAndLargeImportHasNoReplayQueue() async throws {
        let books = (0..<200).map { index in
            Book(id: UUID(), title: index < 3 ? "短书名" : String(repeating: "两行中文标题", count: 5),
                author: nil, intro: nil, fileName: "\(index).txt", fileSize: 10, encoding: "utf-8", wordCount: 10,
                importedAt: Date(), lastReadAt: nil, groupID: nil, progressPercentage: 0, contentHash: nil, sourcePath: "\(index).txt")
        }
        let controller = BookShelfGridController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.render(BookShelfGrid(books: Array(books.prefix(6)), positionContext: "all"))
        controller.view.layoutIfNeeded()
        let collection = try XCTUnwrap(controller.collectionView)
        try await waitForImportUI { collection.numberOfItems(inSection: 0) == 6 }
        let first = controller.collectionView(collection, layout: collection.collectionViewLayout, sizeForItemAt: IndexPath(item: 0, section: 0))
        let second = controller.collectionView(collection, layout: collection.collectionViewLayout, sizeForItemAt: IndexPath(item: 3, section: 0))
        XCTAssertLessThan(first.height, second.height, "整行单行标题不能仍预留两行空间")
        controller.render(BookShelfGrid(books: books, positionContext: "all"))
        let source = try XCTUnwrap(collection.dataSource as? UICollectionViewDiffableDataSource<Int, UUID>)
        try await waitForImportUI { source.snapshot().itemIdentifiers.count == 200 }
        XCTAssertEqual(source.snapshot().itemIdentifiers, books.map(\.id), "整批直接跟上实际数据，不补播200本")
        XCTAssertEqual(controller.view.backgroundColor, .systemGray6)
        XCTAssertEqual(collection.backgroundView?.backgroundColor, .systemGray6)
    }

    @MainActor
    func testGridKeepsThreeColumnsAtPhoneWidthsIncluding430Points() async throws {
        let books = (0..<6).map { index in
            Book(id: UUID(), title: "书名", author: nil, intro: nil, fileName: "\(index).txt",
                fileSize: 10, encoding: "utf-8", wordCount: 10, importedAt: Date(), lastReadAt: nil,
                groupID: nil, progressPercentage: 0, contentHash: nil, sourcePath: "\(index).txt")
        }
        for width in [CGFloat(375), 390, 414, 428, 430] {
            let controller = BookShelfGridController()
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 844))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            controller.render(BookShelfGrid(books: books, positionContext: "all"))
            let collection = try XCTUnwrap(controller.collectionView)
            try await waitForImportUI { collection.numberOfItems(inSection: 0) == 6 }
            collection.layoutIfNeeded()
            let frames = try (0..<4).map {
                try XCTUnwrap(collection.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))).frame
            }
            XCTAssertEqual(frames[0].minY, frames[1].minY, accuracy: 0.1)
            XCTAssertEqual(frames[0].minY, frames[2].minY, accuracy: 0.1, "\(width)pt 必须保持三列")
            XCTAssertGreaterThan(frames[3].minY, frames[0].maxY)
            XCTAssertLessThanOrEqual(frames[2].maxX, collection.bounds.width - 20 + 0.01)
        }
    }

    @MainActor
    func testGridRenameRelayoutsRowsAndDeletingLastRowKeepsRealFallbackSize() async throws {
        var books = (0..<4).map { index in
            Book(id: UUID(), title: "短名", author: nil, intro: nil, fileName: "\(index).txt",
                fileSize: 10, encoding: "utf-8", wordCount: 10, importedAt: Date(), lastReadAt: nil,
                groupID: nil, progressPercentage: 0, contentHash: nil, sourcePath: "\(index).txt")
        }
        let controller = BookShelfGridController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let collection = try XCTUnwrap(controller.collectionView)
        controller.render(BookShelfGrid(books: books, positionContext: "all"))
        try await waitForImportUI { collection.numberOfItems(inSection: 0) == 4 }
        collection.layoutIfNeeded()
        let first = IndexPath(item: 0, section: 0)
        let shortHeight = try XCTUnwrap(collection.layoutAttributesForItem(at: first)).frame.height
        books[0].title = String(repeating: "改名后需要显示两行中文", count: 4)
        controller.render(BookShelfGrid(books: books, positionContext: "all"))
        try await waitForImportUI {
            collection.layoutIfNeeded()
            return (collection.layoutAttributesForItem(at: first)?.frame.height ?? 0) > shortHeight + 1
        }
        let source = try XCTUnwrap(collection.dataSource as? UICollectionViewDiffableDataSource<Int, UUID>)
        XCTAssertEqual(source.snapshot().itemIdentifiers, books.map(\.id), "同一快照改名也必须重算格高")
        let layout = try XCTUnwrap(collection.collectionViewLayout as? UICollectionViewFlowLayout)
        let metrics = BookShelfGridTextMetrics(width: layout.itemSize.width - 12, traits: controller.traitCollection)
        XCTAssertGreaterThan(layout.itemSize.height, metrics.maximumTitleHeight + metrics.progressHeight)
        controller.render(BookShelfGrid(books: Array(books.prefix(3)), positionContext: "all"))
        try await waitForImportUI { collection.numberOfItems(inSection: 0) == 3 }
        let departingSize = controller.collectionView(collection, layout: layout,
            sizeForItemAt: IndexPath(item: 3, section: 0))
        XCTAssertEqual(departingSize.height, layout.itemSize.height)
        XCTAssertGreaterThan(departingSize.height, shortHeight, "删除末行时兜底仍是完整两行标题的格高")
    }

    @MainActor
    func testShelfScrollViewportReachesScreenBottomAndProtectsLastRow() async throws {
        for mode in [LibrarySettings.ViewMode.grid, .list] {
            let fixture = try makeFileBackedBookFixture()
            let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
            let model = LibraryViewModel()
            model.applyInitialSettings(LibrarySettings(viewMode: mode))
            let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            _ = try await service.importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
            let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
            let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
            let host = UIHostingController(rootView: LibraryView(viewModel: model).environmentObject(environment))
            host.additionalSafeAreaInsets.bottom = 20
            let window = makeTestWindow(frame: UIScreen.main.bounds)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            @MainActor func controllers(_ controller: UIViewController) -> [UIViewController] {
                [controller] + controller.children.flatMap { controllers($0) }
            }
            @MainActor func shelfScrollView() -> UIScrollView? {
                if mode == .grid { return controllers(host).compactMap { ($0 as? BookShelfGridController)?.collectionView }.first }
                return controllers(host).compactMap { ($0 as? BookShelfListController)?.tableView }.first
            }
            try await waitForImportUI { shelfScrollView() != nil && (shelfScrollView()?.contentInset.bottom ?? 0) >= 20 }
            host.view.layoutIfNeeded()
            let viewport = try XCTUnwrap(shelfScrollView())
            XCTAssertEqual(viewport.convert(viewport.bounds, to: window).maxY, window.bounds.maxY, accuracy: 1,
                "真实滚动视口必须延伸到底部，不能只给截断区域补背景")
            XCTAssertGreaterThanOrEqual(viewport.contentInset.bottom, 20)
            XCTAssertEqual(viewport.verticalScrollIndicatorInsets.bottom, viewport.contentInset.bottom)
        }
    }

    @MainActor
    func testShelfSelectionLongPressHasPointThreeSecondThresholdWithoutMenuDelay() async throws {
        let book = makeBookFixture().book
        let controller = BookShelfGridController()
        var selected: UUID?
        controller.render(BookShelfGrid(books: [book], positionContext: "all", onBeginSelection: { selected = $0 }))
        let collection = try XCTUnwrap(controller.collectionView)
        let press = try XCTUnwrap(collection.gestureRecognizers?.compactMap { $0 as? BookShelfSelectionPressRecognizer }.first)
        XCTAssertEqual(press.minimumPressDuration, 0.3, accuracy: 0.001)
        XCTAssertFalse(press.delaysTouchesBegan)
        XCTAssertFalse(press.delaysTouchesEnded)
        XCTAssertFalse(press.canBePrevented(by: UILongPressGestureRecognizer()), "不能再等系统菜单长按结束才进入多选")
        XCTAssertNil(selected)
    }

    @MainActor
    func testShelfSelectionBarResizesViewportAndLastRowCanScrollAboveIt() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let model = LibraryViewModel()
        model.applyInitialSettings(LibrarySettings(viewMode: .list))
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        for index in 0..<16 {
            _ = try await repository.insertImportedBook(ImportedBookDraft(
                id: UUID(), title: "书架布局测试 \(index)", author: nil, intro: nil,
                fileName: "\(index).txt", fileSize: 10, encoding: "utf-8", wordCount: 10,
                contentHash: UUID().uuidString, chapters: [], importedAt: Date(timeIntervalSince1970: Double(index)),
                sourcePath: fixture.book.sourcePath))
        }
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        let root = UIHostingController(rootView: LibraryView(viewModel: model).environmentObject(environment))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func descendants(_ controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap { descendants($0) }
        }
        try await waitForImportUI {
            descendants(root).compactMap { $0 as? BookShelfListController }.first?.tableView.numberOfRows(inSection: 0) == 16
        }
        let shelf = try XCTUnwrap(descendants(root).compactMap { $0 as? BookShelfListController }.first)
        root.view.layoutIfNeeded()
        let table = try XCTUnwrap(shelf.tableView)
        let originalHeight = table.bounds.height
        let press = ReaderSelectionLongPressTestGesture()
        press.testPoint = CGPoint(x: 30, y: table.rectForRow(at: IndexPath(row: 0, section: 0)).midY)
        shelf.perform(NSSelectorFromString("beginSelection:"), with: press)
        try await waitForImportUI {
            root.view.layoutIfNeeded()
            guard table.isEditing, table.bounds.height <= originalHeight - 54 else { return false }
            let viewport = table.convert(table.bounds, to: window)
            let safeBottom = root.view.convert(root.view.safeAreaLayoutGuide.layoutFrame, to: window).maxY
            return viewport.maxY + 54 <= safeBottom + 1
        }
        root.view.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(originalHeight - table.bounds.height, 54)
        let last = IndexPath(row: 15, section: 0)
        table.scrollToRow(at: last, at: .bottom, animated: false)
        table.layoutIfNeeded()
        let visibleBottom = table.contentOffset.y + table.bounds.height
        XCTAssertLessThanOrEqual(table.rectForRow(at: last).maxY, visibleBottom + 1)
        let viewport = table.convert(table.bounds, to: window)
        let safeBottom = root.view.convert(root.view.safeAreaLayoutGuide.layoutFrame, to: window).maxY
        XCTAssertLessThanOrEqual(viewport.maxY + 54, safeBottom + 1)
    }

    @MainActor
    func testUnreadableExternalShareKeepsCurrentImportFormAndTargetGroup() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let group = try await repository.createGroup(name: "当前分组")
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        let delegate = AppDelegate(environment: environment)
        let model = LibraryViewModel()
        let root = UIHostingController(rootView: LibraryView(viewModel: model).environmentObject(environment))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        delegate.window = window
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { root.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { model.hasLoadedInitialData && self.importNavigation(in: root) != nil }
        let navigation = try XCTUnwrap(importNavigation(in: root))
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        model.prepareImportPreview(from: source, importService: service, targetGroupID: group.id)
        try await waitForImportUI {
            navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil
                && self.importAction(in: navigation) != nil
        }
        let form = try XCTUnwrap(navigation.topViewController)
        let missing = source.deletingLastPathComponent().appendingPathComponent("已移除.txt")
        delegate.application(UIApplication.shared, open: missing)
        try await waitForImportUI { root.presentedViewController is UIAlertController }
        root.presentedViewController?.dismiss(animated: false)
        delegate.confirmLocalTextImport()
        try await waitForImportUI {
            (root.presentedViewController as? UIAlertController)?.title == NSLocalizedString("import.error.title", comment: "")
        }
        XCTAssertTrue(navigation.topViewController === form)
        XCTAssertNotNil(importAction(in: navigation))
        XCTAssertEqual(model.importPreview?.sourceURL, source)
        XCTAssertEqual(model.importTargetGroupID, group.id)
    }

    @MainActor
    func testStartupReadingIsOnceOnlyAndExternalShareTakesPriority() {
        let environment = AppEnvironment(bootstrapState: .bootstrapping)
        var latest = makeBookFixture().book
        latest.lastReadAt = Date(timeIntervalSince1970: 20)
        let settings = LibrarySettings(resumesLastBookOnLaunch: true)
        XCTAssertEqual(environment.consumeStartupReading(settings: settings, latestBook: latest)?.id, latest.id)
        XCTAssertNil(environment.consumeStartupReading(settings: settings, latestBook: latest))
        let shareLaunch = AppEnvironment(bootstrapState: .bootstrapping)
        shareLaunch.cancelStartupReading()
        XCTAssertNil(shareLaunch.consumeStartupReading(settings: settings, latestBook: latest))
        let disabled = AppEnvironment(bootstrapState: .bootstrapping)
        XCTAssertNil(disabled.consumeStartupReading(settings: .default, latestBook: latest))
        XCTAssertNil(disabled.consumeStartupReading(settings: settings, latestBook: latest), "稍后打开开关不应冒充新的冷启动")
        let empty = AppEnvironment(bootstrapState: .bootstrapping)
        XCTAssertNil(empty.consumeStartupReading(settings: settings, latestBook: nil))
    }

    @MainActor
    func testManualShelfInteractionCancelsStartupReadingPermanentlyForThisLaunch() {
        let environment = AppEnvironment(bootstrapState: .bootstrapping)
        var book = makeBookFixture().book
        book.lastReadAt = Date()
        let settings = LibrarySettings(resumesLastBookOnLaunch: true)
        environment.cancelStartupReading()
        environment.cancelStartupReading()
        XCTAssertNil(environment.consumeStartupReading(settings: settings, latestBook: book))
        XCTAssertNil(environment.consumeStartupReading(settings: settings, latestBook: book))
    }

    @MainActor
    func testReaderPopNotifiesShelfOnlyAfterHostingControllerLeavesNavigationStack() async throws {
        let fixture = try makeFileBackedBookFixture()
        var closes = 0
        final class ReaderHost: UIHostingController<ReaderV2HostView> {
            var appearances = 0
            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                appearances += 1
            }
        }
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let host = ReaderHost(rootView: ReaderV2HostView(book: book, fileStore: fixture.fileStore,
            repository: repository, onClose: { closes += 1 }))
        let shelf = UIViewController()
        let navigation = UINavigationController(rootViewController: shelf)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func hasMountedReader(_ controller: UIViewController) -> Bool {
            if let reader = controller as? ReaderV2ViewController {
                return reader.viewIfLoaded?.window === window && reader.currentPageModel != nil
            }
            return controller.children.contains { hasMountedReader($0) }
        }
        try await waitForImportUI { shelf.viewIfLoaded?.window === window && navigation.transitionCoordinator == nil }
        navigation.pushViewController(host, animated: false)
        try await waitForImportUI {
            host.view.layoutIfNeeded()
            return host.appearances >= 1 && hasMountedReader(host) && navigation.transitionCoordinator == nil
        }
        let detail = UIViewController()
        navigation.pushViewController(detail, animated: false)
        try await waitForImportUI {
            navigation.topViewController === detail && detail.viewIfLoaded?.window != nil && navigation.transitionCoordinator == nil
        }
        XCTAssertEqual(closes, 0, "阅读器只是被子页覆盖，不能关闭阅读路由")
        let appearancesBeforeReturn = host.appearances
        navigation.popViewController(animated: false)
        try await waitForImportUI {
            navigation.topViewController === host && host.appearances > appearancesBeforeReturn
                && hasMountedReader(host) && navigation.transitionCoordinator == nil
        }
        navigation.popViewController(animated: false)
        try await waitForImportUI { closes == 1 }
        XCTAssertTrue(navigation.topViewController === shelf)
    }

    @MainActor
    func testShelfTapAfterReaderPopSupersedesDeferredOpenAndReleasesDelivery() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let book = try await service.importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let source = fixture.fileStore.applicationSupportURL.appendingPathComponent("手动打开.txt")
        try Data("第一章\n用户从书架打开了这本书。".utf8).write(to: source)
        let tapped = try await service.importFixture(from: source)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        let model = LibraryViewModel()
        model.applyInitialSettings(LibrarySettings(viewMode: .list))
        let root = UIHostingController(rootView: LibraryView(viewModel: model).environmentObject(environment))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        let animationsEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { UIView.setAnimationsEnabled(animationsEnabled); window.isHidden = true; window.rootViewController = nil }
        func firstController<T: UIViewController>(_ type: T.Type, in controller: UIViewController) -> T? {
            if let match = controller as? T { return match }
            for child in controller.children {
                if let match = firstController(type, in: child) { return match }
            }
            return nil
        }
        func reader() -> ReaderV2ViewController? { firstController(ReaderV2ViewController.self, in: root) }
        func shelfRow() -> (BookShelfListController, IndexPath)? {
            guard let shelf = firstController(BookShelfListController.self, in: root),
                  let data = shelf.tableView.dataSource as? UITableViewDiffableDataSource<Int, UUID>,
                  let path = data.indexPath(for: tapped.id) else { return nil }
            return (shelf, path)
        }
        func hasVisiblePage(_ controller: UIViewController) -> Bool {
            if let page = controller as? ReaderPageViewController,
               page.pageModel != nil, page.viewIfLoaded?.window != nil { return true }
            return controller.children.contains { hasVisiblePage($0) }
        }
        try await waitForImportUI { shelfRow() != nil }
        let navigation = try XCTUnwrap(importNavigation(in: root))
        var delivered: [UUID] = []
        let previous = makeBookFixture().book
        for selected in [previous, book] {
            environment.localTextBookSelections.send(LocalTextBookSelection(book: selected) { delivered.append(selected.id) })
        }
        try await waitForImportUI {
            root.view.layoutIfNeeded()
            return navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil && hasVisiblePage(root)
        }
        XCTAssertEqual(delivered, [previous.id, book.id], "被替代与真正打开的请求都应各释放一次")
        XCTAssertEqual(reader()?.book.id, book.id)
        navigation.popViewController(animated: false)
        try await waitForImportUI { navigation.viewControllers.count == 1 && reader() == nil && shelfRow() != nil }

        // 同一轮事件内，书架点选必须取代尚未推栈的旧书，并且只释放一次原交付。
        let (shelf, path) = try XCTUnwrap(shelfRow())
        var releases = 0
        environment.localTextBookSelections.send(LocalTextBookSelection(book: book) { releases += 1 })
        shelf.tableView(shelf.tableView, didSelectRowAt: path)
        try await waitForImportUI {
            root.view.layoutIfNeeded()
            return navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil && hasVisiblePage(root)
        }
        XCTAssertEqual(releases, 1)
        let opened = try XCTUnwrap(reader())
        XCTAssertEqual(opened.book.id, tapped.id)
        opened.closeReader()
        try await waitForImportUI { navigation.viewControllers.count == 1 && reader() == nil }
        XCTAssertNil(navigation.presentedViewController)
        XCTAssertEqual(delivered, [previous.id, book.id], "旧会话离栈不能重复释放交付")
        XCTAssertEqual(releases, 1)
    }

    @MainActor
    func testStorageDeletionInvalidatesShelfEvenWhenReloadFails() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        _ = try await repository.setBookFavorite(id: book.id, isFavorite: true)
        let shelf = LibraryViewModel()
        await shelf.loadBooks(repository: repository, scope: .favorites)
        XCTAssertEqual(shelf.books.map(\.id), [book.id])
        let revision = shelf.scopeRevision
        let storage = StorageManagementModel(repository: repository, fileStore: fixture.fileStore)
        try await storage.deleteBook(book)
        let failing = ModuleReviewRepository(base: repository, groupReadAttempts: StartupSettingsReads(failsFirst: true))
        shelf.didDeleteBookInStorage(repository: failing)
        XCTAssertNil(shelf.snapshot)
        XCTAssertNotEqual(shelf.scopeRevision, revision)
        try await waitForImportUI { shelf.initialLoadError != nil }
        XCTAssertTrue(shelf.books.isEmpty)
        XCTAssertEqual(shelf.currentScope, .favorites)
        await shelf.reloadCurrentBooks(repository: repository)
        XCTAssertEqual(shelf.snapshot?.counts.favorites, 0)
        XCTAssertNil(shelf.initialLoadError)
    }

    @MainActor
    func testRevisionMoveAndGroupDeletionInvalidateFailedShelf() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let a = try await base.createGroup(name: "A")
        let b = try await base.createGroup(name: "B")
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: base)
        let book = try await service.importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id), targetGroupID: a.id)
        let model = LibraryViewModel()
        await model.loadBooks(repository: base, scope: .group(a.id))
        let stale = PendingBookDeletion(ids: [book.id], revision: model.scopeRevision)
        model.beginSelection(with: book.id)
        let failing = ModuleReviewRepository(base: base, groupReadAttempts: StartupSettingsReads(failsFirst: true))
        model.moveSelectedBooks(to: b.id, repository: failing)
        try await waitForImportUI { !model.isMutating }
        XCTAssertNotNil(model.initialLoadError)
        XCTAssertTrue(model.books.isEmpty)
        XCTAssertFalse(model.isSelecting)
        XCTAssertNotEqual(model.scopeRevision, stale.revision)
        model.deleteBooks(stale, repository: base, fileStore: fixture.fileStore)
        XCTAssertFalse(model.isMutating)
        do {
            try await BookDeletionService.deleteBooks(ids: [book.id], scope: .group(a.id),
                                                       fileStore: fixture.fileStore, repository: base)
            XCTFail("事务必须拒绝删除已移出分组的书籍")
        } catch LibraryRepositoryError.staleBookSelection {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.fileStore.contentURL(for: book.id).path))
        await model.reloadCurrentBooks(repository: base)
        XCTAssertEqual(model.currentScope, .group(a.id))
        XCTAssertTrue(model.books.isEmpty)
        await model.loadBooks(repository: base, scope: .group(b.id))
        XCTAssertEqual(model.books.map(\.id), [book.id])
        try await base.deleteGroup(id: b.id)
        model.didDeleteGroup(b.id, repository: ModuleReviewRepository(base: base, groupReadAttempts: StartupSettingsReads(failsFirst: true)))
        try await waitForImportUI { model.initialLoadError != nil }
        XCTAssertEqual(model.currentScope, .ungrouped)
        await model.reloadCurrentBooks(repository: base)
        XCTAssertEqual(model.books.map(\.id), [book.id])
        let missing = try await base.fetchShelf(scope: .group(b.id), sortOrder: .lastReadAt, includeLatest: false)
        XCTAssertEqual(missing.scope, .ungrouped)
        XCTAssertEqual(missing.books.map(\.id), [book.id])
    }

    @MainActor
    func testFailedAndSupersededScopeLoadsKeepDeleteBoundToTheCommittedSnapshot() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let group = try await base.createGroup(name: "收藏切换")
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        _ = try await base.setBookFavorite(id: book.id, isFavorite: true)
        let model = LibraryViewModel()
        await model.loadBooks(repository: base, scope: .all)
        let original = PendingBookDeletion(ids: [book.id], revision: model.scopeRevision)
        await model.loadBooks(repository: base, scope: .favorites)
        let failing = ModuleReviewRepository(base: base, groupReadAttempts: StartupSettingsReads(failsFirst: true))
        await model.loadBooks(repository: failing, scope: .group(group.id))
        XCTAssertNotNil(model.importErrorMessage)
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(model.currentScope, .favorites)
        XCTAssertEqual(model.books.map(\.id), [book.id])
        model.invertSelection()
        XCTAssertFalse(model.isSelecting)
        model.deleteBooks(PendingBookDeletion(ids: [book.id], revision: model.scopeRevision),
                          repository: base, fileStore: fixture.fileStore)
        XCTAssertFalse(model.isMutating, "收藏上下文不能触发文件删除")

        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, storageReadGate: gate)
        let stale = Task { await model.loadBooks(repository: delayed, scope: .group(group.id)) }
        try await waitForReviewGate(gate)
        XCTAssertTrue(model.isBusy)
        XCTAssertEqual(model.currentScope, .favorites)
        model.beginSelection(with: book.id)
        XCTAssertFalse(model.isSelecting)
        model.selectScope(.all, repository: base)
        await gate.release()
        await stale.value
        try await waitForImportUI { model.currentScope == .all }
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(model.books.map(\.id), [book.id])
        model.deleteBooks(original, repository: base, fileStore: fixture.fileStore)
        XCTAssertFalse(model.isMutating, "回到相同范围也不能复用切换前的确认")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.fileStore.contentURL(for: book.id).path))

        // 重试成功后，旧列表的长按、勾选和滑动操作不能修改新分组之外的书。
        model.clearError()
        let source = fixture.fileStore.applicationSupportURL.appendingPathComponent("分组书籍.txt")
        try Data("第一章\n另一个分组的书籍。".utf8).write(to: source)
        let target = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importFixture(from: source, targetGroupID: group.id)
        await model.loadBooks(repository: failing, scope: .group(group.id))
        XCTAssertNil(model.importErrorMessage)
        XCTAssertEqual(model.books.map(\.id), [target.id])
        model.beginSelection(with: book.id)
        XCTAssertFalse(model.isSelecting)
        model.toggleBookPin(id: book.id, repository: base)
        model.setBookFavorite(id: book.id, isFavorite: false, repository: base)
        XCTAssertFalse(model.isMutating)
        model.beginSelection(with: target.id)
        model.toggleSelection(for: book.id)
        XCTAssertEqual(model.selectedBookIDs, [target.id])
        model.invertSelection()
        XCTAssertTrue(model.selectedBookIDs.isEmpty)
    }

    func testShelfUpdateOnlyRecomputesRowsWithChangedTitlesOrMembers() {
        let books = (0..<6).map { _ in makeBookFixture().book }
        let lookup = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        var updated = books
        updated[0].progressPercentage = 0.7
        XCTAssertTrue(ShelfBookUpdate(previous: books, lookup: lookup, next: updated, gridColumns: 3).changedRows.isEmpty)
        updated[3].title += "改名"
        XCTAssertEqual(ShelfBookUpdate(previous: books, lookup: lookup, next: updated, gridColumns: 3).changedRows, IndexSet(integer: 1))
        XCTAssertTrue(ShelfBookUpdate(previous: books, lookup: lookup, next: updated).changedRows.isEmpty, "列表不应计算网格行高")
        let shorter = Array(books.dropLast())
        let removed = ShelfBookUpdate(previous: books, lookup: lookup, next: shorter, gridColumns: 3)
        XCTAssertEqual(removed.changedRows, IndexSet(integer: 1))
        XCTAssertFalse(removed.isInsertion)
        let insertion = ShelfBookUpdate(previous: shorter, lookup: removed.lookup, next: books, gridColumns: 3)
        XCTAssertTrue(insertion.isInsertion)
        XCTAssertEqual(insertion.changedRows, IndexSet(integer: 1))
    }

    @MainActor
    func testDelayedMoveRefreshesCurrentScopeInsteadOfCapturedScope() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let groupA = try await repository.createGroup(name: "A")
        let groupB = try await repository.createGroup(name: "B")
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id), targetGroupID: groupA.id)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, moveGate: gate)
        let model = LibraryViewModel()
        await model.loadBooks(repository: delayed, scope: .group(groupA.id))
        model.beginSelection(with: book.id)
        model.moveSelectedBooks(to: groupB.id, repository: delayed)
        for _ in 0..<200 {
            let entered = await gate.entered
            if entered { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await model.loadBooks(repository: delayed, scope: .group(groupB.id))
        XCTAssertTrue(model.books.isEmpty)
        await gate.release()
        for _ in 0..<200 {
            if model.books.map(\.id) == [book.id] && !model.isSelecting { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(model.isSelecting)
        XCTAssertEqual(model.currentScope, .group(groupB.id))
        XCTAssertEqual(model.books.map(\.id), [book.id])
    }

    @MainActor
    func testDelayedFavoriteRemovalRefreshesCurrentScope() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let group = try await repository.createGroup(name: "切换目标分组")
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        _ = try await repository.setBookFavorite(id: book.id, isFavorite: true)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, favoriteGate: gate)
        let model = LibraryViewModel()
        await model.loadBooks(repository: delayed, scope: .favorites)
        XCTAssertEqual(model.books.map(\.id), [book.id])
        model.setBookFavorite(id: book.id, isFavorite: false, repository: delayed)
        var didEnter = false
        for _ in 0..<200 {
            didEnter = await gate.entered
            if didEnter { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(didEnter)
        await model.loadBooks(repository: delayed, scope: .group(group.id))
        await gate.release()
        try await waitForImportUI { !model.isMutating && model.counts.favorites == 0 }
        XCTAssertEqual(model.currentScope, .group(group.id))
        XCTAssertTrue(model.books.isEmpty)
        XCTAssertEqual(model.counts.favorites, 0)
    }
}

@MainActor
private final class ShelfInteractionTestListController: BookShelfListController {
    override func loadView() {
        super.loadView()
        tableView = ShelfInteractionTestTable(frame: .zero, style: .plain)
    }
}

@MainActor
private final class ShelfInteractionTestGridController: BookShelfGridController {
    override func loadView() {
        super.loadView()
        collectionView = ShelfGridInteractionTestCollection(frame: .zero, collectionViewLayout: collectionViewLayout)
    }
}

@MainActor
private final class ShelfInteractionTestTable: UITableView {
    var simulatesTracking = false
    override var isTracking: Bool { simulatesTracking || super.isTracking }
    var simulatesDragging = false
    var simulatesDecelerating = false
    override var isDragging: Bool { simulatesDragging || super.isDragging }
    override var isDecelerating: Bool { simulatesDecelerating || super.isDecelerating }
}

@MainActor
private final class ShelfGridInteractionTestCollection: UICollectionView {
    var simulatesTracking = false
    var simulatesDecelerating = false
    override var isTracking: Bool { simulatesTracking || super.isTracking }
    override var isDecelerating: Bool { simulatesDecelerating || super.isDecelerating }
}
