import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

final class ReaderV2CoreTests: XCTestCase {
    @MainActor
    func testStorageLoadingAndLoadedContentKeepSameNativeListAndNavigation() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, storageReadGate: gate)
        let host = UIHostingController(rootView: StorageManagementPage(repository: repository, fileStore: fixture.fileStore,
            onOpenBook: { _ in }, onLibraryChanged: {}))
        let navigation = UINavigationController(rootViewController: host)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func lists(_ view: UIView) -> [UIScrollView] {
            if view is UITableView || view is UICollectionView { return [view as! UIScrollView] }
            return view.subviews.flatMap { lists($0) }
        }
        try await waitForReviewGate(gate)
        try await waitForImportUI { !lists(host.view).isEmpty }
        let list = try XCTUnwrap(lists(host.view).first)
        if let table = list as? UITableView {
            XCTAssertEqual(table.numberOfSections, 3, "尚未统计完也必须直接展示管理页三个区域")
        } else if let collection = list as? UICollectionView {
            XCTAssertEqual(collection.numberOfSections, 3, "不能先显示单独加载页")
        }
        await gate.release()
        try await waitForImportUI {
            if let table = list as? UITableView { return table.numberOfSections >= 3 }
            return ((list as? UICollectionView)?.numberOfSections ?? 0) >= 3
        }
        XCTAssertTrue(lists(host.view).contains { $0 === list }, "统计完成应在原列表内展示，不能更换整个页面")
        XCTAssertEqual(navigation.viewControllers.count, 1)
        XCTAssertTrue(navigation.topViewController === host)
    }

    @MainActor
    func testStorageLoadFailureCanRetryAndStaleGroupFilterResets() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads(failsFirst: true)
        let delayed = ModuleReviewRepository(base: repository, storageReadAttempts: attempts)
        let model = StorageManagementModel(repository: delayed, fileStore: fixture.fileStore)
        await model.reloadStorage()
        XCTAssertNil(model.snapshot)
        XCTAssertNotNil(model.loadError)
        XCTAssertNil(model.refreshError)
        XCTAssertFalse(model.isLoading)
        model.filter = .group(UUID())
        await model.reloadStorage()
        XCTAssertNotNil(model.snapshot)
        XCTAssertNil(model.loadError)
        XCTAssertEqual(model.filter, .all)
    }

    @MainActor
    func testStorageOlderReloadCannotReplaceNewSnapshotAndCancellationStaysSilent() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let attempts = StartupSettingsReads()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, storageReadGate: gate, storageReadAttempts: attempts)
        let model = StorageManagementModel(repository: delayed, fileStore: fixture.fileStore)
        let old = Task { await model.reloadStorage() }
        try await waitForReviewGate(gate)
        _ = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        await model.reloadStorage()
        XCTAssertEqual(model.snapshot?.bookCount, 1)
        await gate.release()
        await old.value
        XCTAssertEqual(model.snapshot?.bookCount, 1, "旧扫描不能覆盖新快照")
        let cancelled = Task { await model.reloadStorage() }
        cancelled.cancel()
        await cancelled.value
        XCTAssertNil(model.refreshError)
        XCTAssertNil(model.loadError)
        XCTAssertEqual(model.snapshot?.bookCount, 1)
    }

    @MainActor
    func testStorageDeletionLocksReentryAndRemovesRowOnlyAfterCommit() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, deletionGate: gate)
        let model = StorageManagementModel(repository: delayed, fileStore: fixture.fileStore)
        await model.reloadStorage()
        let deleting = Task { try await model.deleteBook(book) }
        try await waitForReviewGate(gate)
        XCTAssertTrue(model.isDeleting)
        XCTAssertEqual(model.snapshot?.bookCount, 1)
        do { try await model.deleteBook(book); XCTFail("删除中不得重复进入") }
        catch is CancellationError { }
        await gate.release()
        try await deleting.value
        XCTAssertFalse(model.isDeleting)
        XCTAssertEqual(model.snapshot?.bookCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.fileStore.contentURL(for: book.id).path))
    }

    @MainActor
    func testSelectionLongPressPreservesExistingChoicesAndMutationLocksSelection() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let group = try await repository.createGroup(name: "目标分组")
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, moveGate: gate)
        let model = LibraryViewModel()
        await model.loadBooks(repository: delayed, scope: .ungrouped)
        model.beginSelection(with: book.id)
        model.beginSelection(with: UUID())
        XCTAssertEqual(model.selectedBookIDs, [book.id])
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
    }

    func testExportPayloadCleansUnpresentedSessionAndRepeatedCompletion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var payload: ExportPayload? = ExportPayload(urls: [], directoryURL: root)
        weak var session = payload
        payload = nil
        XCTAssertNil(session)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let completed = ExportPayload(urls: [], directoryURL: root)
        completed.cleanup()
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
            try await repository.saveLibrarySettings(LibrarySettings(viewMode: mode))
            let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            _ = try await service.importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
            let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
            let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
            let host = UIHostingController(rootView: LibraryView().environmentObject(environment))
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
        try await repository.saveLibrarySettings(LibrarySettings(viewMode: .list))
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        for index in 0..<16 {
            _ = try await repository.insertImportedBook(ImportedBookDraft(
                id: UUID(), title: "书架布局测试 \(index)", author: nil, intro: nil,
                fileName: "\(index).txt", fileSize: 10, encoding: "utf-8", wordCount: 10,
                contentHash: UUID().uuidString, chapters: [], importedAt: Date(timeIntervalSince1970: Double(index)),
                importSourceDisplayPath: nil, sourcePath: fixture.book.sourcePath))
        }
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        let root = UIHostingController(rootView: LibraryView().environmentObject(environment))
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
    func testProgressWriterFinishesOpenRegistrationAfterOwnerAndWaiterExit() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await repository.fetchChapters(bookID: book.id)
        let chapter = try XCTUnwrap(chapters.first)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, progressSaveGate: gate)
        var writer: ReaderProgressWriter? = ReaderProgressWriter(repository: delayed, openedAt: Date(timeIntervalSince1970: 1234))
        let first = try XCTUnwrap(writer).save(ReadingProgress(bookID: book.id, chapterID: chapter.id, chapterOffset: 0, globalProgress: 0))
        try await waitForReviewGate(gate)
        let final = try XCTUnwrap(writer).save(ReadingProgress(bookID: book.id, chapterID: chapter.id, chapterOffset: 9, globalProgress: 0.5))
        let waiter = Task { try await first.value }
        waiter.cancel()
        writer = nil
        await gate.release()
        try await final.value
        _ = await waiter.result
        let progress = try await repository.fetchReadingProgress(bookID: book.id)
        let history = try await repository.fetchReadingHistory(limit: 30)
        XCTAssertEqual(progress?.chapterOffset, 9, "退出保存必须排在旧快照后面")
        XCTAssertEqual(history.first?.book.id, book.id)
        XCTAssertEqual(history.first?.readAt, Date(timeIntervalSince1970: 1234))
    }

    @MainActor
    func testProgressWriterRetriesFailedOpenRegistrationWithoutDuplicateHistory() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let progress = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 0, globalProgress: 0)
        let writer = ReaderProgressWriter(repository: repository, openedAt: Date())
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_open BEFORE INSERT ON reading_history BEGIN SELECT RAISE(ABORT, '测试登记失败'); END")
        }
        do {
            try await writer.save(progress).value
            XCTFail("首次登记必须失败")
        } catch {}
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER reject_open") }
        try await writer.save(progress).value
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_duplicate_open BEFORE INSERT ON reading_history BEGIN SELECT RAISE(ABORT, '不能重复登记'); END")
        }
        try await writer.save(progress).value
        let history = try await repository.fetchReadingHistory(limit: 30)
        XCTAssertEqual(history.first?.book.id, book.id)
    }

    @MainActor
    func testProgressWriterSkipsUnchangedSuccessfulSavesAndRetriesFailedSave() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let writer = ReaderProgressWriter(repository: repository, openedAt: Date())
        let initial = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 0, globalProgress: 0)
        try await writer.save(initial).value
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_progress BEFORE UPDATE ON reading_progress BEGIN SELECT RAISE(ABORT, '测试重复或失败写入'); END")
        }
        // 已成功的同一位置不应再触发任何更新。
        try await writer.save(initial).value
        let moved = ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 5, globalProgress: 0.5)
        do { try await writer.save(moved).value; XCTFail("变化的位置应尝试写入并报告失败") }
        catch { }
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER reject_progress") }
        try await writer.save(moved).value
        let saved = try await repository.fetchReadingProgress(bookID: book.id)
        XCTAssertEqual(saved?.chapterOffset, 5, "失败的请求不能被当成已经保存")
    }

    @MainActor
    func testProgressWriterCoalescesQueuedSnapshotsAndReportsLatestFailureToAllWaiters() async throws {
        for failsFinalSave in [false, true] {
            let fixture = try makeFileBackedBookFixture()
            let database = try AppDatabase.inMemory()
            let repository = GRDBLibraryRepository(database: database)
            let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
                .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            let delayed = ModuleReviewRepository(base: repository, progressSaveGate: gate)
            let writer = ReaderProgressWriter(repository: delayed, openedAt: Date())
            let rejectedOffset = failsFinalSave ? 9 : 0
            try await database.writer.write { db in
                try db.execute(sql: "CREATE TRIGGER reject_snapshot BEFORE UPDATE ON reading_progress WHEN NEW.chapterOffset = \(rejectedOffset) BEGIN SELECT RAISE(ABORT, '测试进度失败'); END")
            }
            let first = writer.save(ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 0, globalProgress: 0))
            try await waitForReviewGate(gate)
            var waiters = [first]
            for offset in 1...9 {
                waiters.append(writer.save(ReadingProgress(bookID: book.id, chapterID: nil,
                    chapterOffset: Int64(offset), globalProgress: Double(offset) / 10)))
            }
            await gate.release()
            // 连最早的等待者也必须等最新快照落盘，不得在被覆盖的中间位置提前完成。
            for waiter in waiters {
                do {
                    try await waiter.value
                    XCTAssertFalse(failsFinalSave, "最新写入失败必须传递给所有等待者")
                } catch {
                    XCTAssertTrue(failsFinalSave, "旧快照失败不能阻止已排队的最新快照")
                }
                let stored = try await repository.fetchReadingProgress(bookID: book.id)
                XCTAssertEqual(stored?.chapterOffset, failsFinalSave ? 0 : 9)
            }
            let entries = await gate.entries
            XCTAssertEqual(entries, 2, "只应尝试在途快照和最后一份快照，不逐条写入中间进度")
            try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER reject_snapshot") }
            try await writer.save(ReadingProgress(bookID: book.id, chapterID: nil, chapterOffset: 9, globalProgress: 0.9)).value
            let stored = try await repository.fetchReadingProgress(bookID: book.id)
            XCTAssertEqual(stored?.chapterOffset, 9)
            let finalEntries = await gate.entries
            XCTAssertEqual(finalEntries, failsFinalSave ? 3 : 2, "失败可重试，成功快照不重复写入")
            let history = try await repository.fetchReadingHistory(limit: 30)
            XCTAssertEqual(history.filter { $0.book.id == book.id }.count, 1)
        }
    }

    @MainActor
    func testAutoReadPaginationPauseDoesNotResumeInBackgroundOrAfterStop() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scroll.contentSize = CGSize(width: 100, height: 1000)
        let controller = ReaderAutoReadController()
        controller.start(scrollView: scroll, speed: 60)
        controller.pauseForPagination()
        controller.pauseForBackground()
        controller.resumeAfterPaginationIfNeeded(scrollView: scroll)
        XCTAssertFalse(controller.hasDisplayLink)
        controller.advance()
        XCTAssertEqual(scroll.contentOffset.y, 0)
        controller.resumeAfterBackgroundIfNeeded(scrollView: scroll)
        XCTAssertTrue(controller.hasDisplayLink)
        controller.pauseForPagination()
        controller.stop()
        controller.resumeAfterPaginationIfNeeded(scrollView: scroll)
        XCTAssertFalse(controller.hasDisplayLink)
        XCTAssertFalse(controller.isReading)
    }

    @MainActor
    func testAutoReadWaitsForNativeTouchAndStartupDelayAndRechecksAppendedContent() async throws {
        let scroll = AutoReadTrackingTestScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scroll.contentSize = CGSize(width: 100, height: 1000)
        let controller = ReaderAutoReadController()
        defer { controller.stop() }
        controller.start(scrollView: scroll, speed: 60)
        scroll.simulatedTracking = true
        controller.advance()
        XCTAssertEqual(scroll.contentOffset.y, 0)
        scroll.simulatedTracking = false
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(controller.hasDisplayLink, "轻触结束不能跳过剩余启动延时")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(controller.hasDisplayLink)
        controller.pauseForPagination()
        controller.resumeAfterPaginationIfNeeded(scrollView: scroll)
        scroll.contentOffset.y = 900
        var reachedEnd = false
        controller.onScrollTick = { scroll.contentSize.height = 2000 }
        controller.onReachedEnd = { reachedEnd = true }
        controller.advance()
        XCTAssertFalse(reachedEnd, "追加章节后必须按新的最大偏移判断触底")
        scroll.simulatedTracking = true
        let offset = scroll.contentOffset
        controller.advance()
        XCTAssertEqual(scroll.contentOffset, offset)
    }

    @MainActor
    func testAutoReadUsesPointsPerSecondAtThirtySixtyAnd120FramesPerSecond() {
        func distance(frames: Int, speed: Double) -> CGFloat {
            let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
            scroll.contentSize = CGSize(width: 100, height: 10000)
            let controller = ReaderAutoReadController()
            controller.start(scrollView: scroll, speed: speed)
            defer { controller.stop() }
            for _ in 0..<frames { controller.advance(elapsedTime: 1.0 / Double(frames)) }
            return scroll.contentOffset.y
        }
        for speed in [20.0, 30, 60, ReaderSettings.maximumAutoReadSpeed] {
            for frames in [30, 60, 120] {
                XCTAssertEqual(distance(frames: frames, speed: speed), CGFloat(speed), accuracy: 1 / max(UIScreen.main.scale, 1) + 0.000_001)
            }
        }
    }

    @MainActor
    func testAutoReadNearestPixelDiffusionAvoidsZeroDoubleStepAtIntegerPixelSpeeds() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scroll.contentSize = CGSize(width: 100, height: 10000)
        let controller = ReaderAutoReadController()
        defer { controller.stop() }
        controller.start(scrollView: scroll, speed: 60)
        for frame in 0..<300 {
            let before = scroll.contentOffset.y
            controller.advance(elapsedTime: 1.0 / 60 + (frame.isMultiple(of: 2) ? 0.00008 : -0.00008))
            XCTAssertEqual(scroll.contentOffset.y - before, 1, accuracy: 0.000_001)
        }
    }

    @MainActor
    func testAutoReadOffsetsStayOnPhysicalPixelsWithoutSpeedDriftOrEndOverscroll() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scroll.contentSize = CGSize(width: 100, height: 10000)
        let controller = ReaderAutoReadController()
        defer { controller.stop() }
        let scale = max(UIScreen.main.scale, 1)
        controller.start(scrollView: scroll, speed: 31)
        for _ in 0..<1200 {
            controller.advance(elapsedTime: 1.0 / 120)
            let pixels = scroll.contentOffset.y * scale
            XCTAssertEqual(pixels, pixels.rounded(), accuracy: 0.000_001)
        }
        XCTAssertEqual(scroll.contentOffset.y, 310, accuracy: 1 / scale + 0.000_001)
        scroll.contentSize.height = scroll.bounds.height + 1.17
        // 非整像素尺寸和偏移可能被 UIKit 对齐；以原生滚动视图实际接受的末尾偏移为准。
        let bottom = max(-scroll.adjustedContentInset.top,
            scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        XCTAssertGreaterThan(bottom, 1)
        XCTAssertLessThan(bottom, 2)
        scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        let nativeBottom = scroll.contentOffset.y
        XCTAssertEqual(nativeBottom, bottom, accuracy: 0.5 / scale + 0.000_001)
        scroll.contentOffset.y = 1
        for _ in 0..<10 {
            controller.advance()
            XCTAssertEqual(scroll.contentOffset.y, nativeBottom, accuracy: 0.000_001, "到达原生末尾偏移后应保持停住，不得继续前进")
        }
    }

    @MainActor
    func testAutoReadCapsLongFrameGapAndHonorsBackgroundPause() {
        let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scroll.contentSize = CGSize(width: 100, height: 10000)
        let controller = ReaderAutoReadController()
        controller.start(scrollView: scroll, speed: 60)
        defer { controller.stop() }
        controller.advance(elapsedTime: 10)
        XCTAssertEqual(scroll.contentOffset.y, 2, accuracy: 0.001)
        let before = scroll.contentOffset.y
        controller.advance(elapsedTime: .nan)
        controller.pauseForBackground()
        controller.advance(elapsedTime: 1.0 / 30)
        XCTAssertEqual(scroll.contentOffset.y, before)
        controller.resumeAfterBackgroundIfNeeded(scrollView: scroll)
        controller.advance(elapsedTime: 1.0 / 60)
        XCTAssertEqual(scroll.contentOffset.y - before, 1, accuracy: 0.001)
        controller.pauseForPagination()
        controller.advance(elapsedTime: 1)
        XCTAssertEqual(scroll.contentOffset.y, before + 1, accuracy: 0.001)
        controller.resumeAfterPaginationIfNeeded(scrollView: scroll)
        controller.updateSpeed(120)
        controller.advance(elapsedTime: 1.0 / 60)
        XCTAssertEqual(scroll.contentOffset.y, before + 3, accuracy: 0.001)
    }

    @MainActor
    func testSearchSnippetFontScalesOnlyOnceAtAccessibilitySize() throws {
        for category in [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge] {
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            let snippet = ReaderContentSearchViewController.highlightedSnippet("中文正文匹配测试", keyword: "匹配", compatibleWith: traits)
            let font = try XCTUnwrap(snippet.attribute(.font, at: 0, effectiveRange: nil) as? UIFont)
            let expected = UIFontMetrics(forTextStyle: .headline).scaledFont(for: .systemFont(ofSize: 17), compatibleWith: traits)
            XCTAssertEqual(font.pointSize, expected.pointSize, accuracy: 0.01)
            XCTAssertEqual(snippet.attribute(.foregroundColor, at: 4, effectiveRange: nil) as? UIColor, .systemRed)
        }
    }

    @MainActor
    func testReaderMenuSaveFailureRollsBackFontAndPresentsError() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        try await repository.saveReaderSettings(.default)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository, onClose: {}, onStatusBarHiddenChange: { _ in })
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = reader
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2SettingsPanelView }.first)
        try await waitForImportUI { reader.view.subviews.contains { $0 is ReaderV2SettingsPanelView } && panel.fontValueButton.currentTitle == String(Int(ReaderSettings.default.fontSize)) }
        // 等待初次正文落地，保证正在测试的是实际读取后的阅读设置。
        for _ in 0..<500 {
            if try await repository.fetchReadingHistory(limit: 1).isEmpty == false { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_menu_setting BEFORE UPDATE ON app_settings WHEN NEW.key = 'reader.settings' BEGIN SELECT RAISE(ABORT, '测试菜单保存失败'); END")
        }
        panel.fontIncreaseButton.sendActions(for: .touchUpInside)
        try await waitForImportUI { reader.presentedViewController is UIAlertController }
        XCTAssertEqual(panel.fontValueButton.currentTitle, String(Int(ReaderSettings.default.fontSize)))
        let alert = try XCTUnwrap(reader.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.title, NSLocalizedString("settings.save.error", comment: ""))
        let persisted = try await repository.fetchReaderSettings()
        XCTAssertEqual(persisted, .default)
        alert.dismiss(animated: false)
    }

    @MainActor
    func testSettingsWritesStayOrderedAfterOwnerReleasesModel() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, readerSettingsSaveGate: gate)
        var model: GlobalReaderSettingsModel? = GlobalReaderSettingsModel(repository: delayed, initialSettings: .default)
        var next = ReaderSettings.default
        next.fontSize = 20
        model?.change(next)
        try await waitForReviewGate(gate)
        next.fontSize = 24
        model?.change(next)
        model = nil
        await gate.release()
        // 最后一次已交付的编辑即使没有页面持有，也必须最终写入。
        for _ in 0..<500 {
            if try await repository.fetchReaderSettings().fontSize == 24 { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("最后一次阅读设置没有保存")
    }

    @MainActor
    func testEarlierSettingsFailureDoesNotRollbackLaterEdit() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        try await repository.saveReaderSettings(.default)
        try await database.writer.write { db in
            try db.execute(sql: #"CREATE TRIGGER reject_font_twenty BEFORE UPDATE ON app_settings WHEN NEW.key = 'reader.settings' AND instr(NEW.value, '"fontSize":20') > 0 BEGIN SELECT RAISE(ABORT, '测试旧设置失败'); END"#)
        }
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, readerSettingsSaveGate: gate)
        let model = GlobalReaderSettingsModel(repository: delayed, initialSettings: .default)
        var restoredValues: [ReaderSettings] = []
        model.onSaveFailure = { restored, _ in
            if let restored { restoredValues.append(restored) }
        }
        var next = ReaderSettings.default
        next.fontSize = 20
        model.change(next)
        try await waitForReviewGate(gate)
        next.fontSize = 24
        model.change(next)
        await gate.release()
        await model.waitForPendingSaves()
        let persisted = try await repository.fetchReaderSettings()
        XCTAssertEqual(persisted.fontSize, 24)
        XCTAssertEqual(model.settings.fontSize, 24)
        XCTAssertTrue(restoredValues.isEmpty, "旧失败不能把较新的编辑回退")
        XCTAssertNotNil(model.saveError)
        XCTAssertNil(model.loadError)
    }

    @MainActor
    func testHistoryDeleteFailureCannotRestoreRowsAfterClear() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        try await repository.markBookOpened(id: book.id, at: Date())
        let secondSource = fixture.fileStore.contentURL(for: fixture.book.id).deletingLastPathComponent().appendingPathComponent("另一本.txt")
        try "第一章\n另一本书的正文。".write(to: secondSource, atomically: true, encoding: .utf8)
        let secondBook = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository).importBook(from: secondSource)
        try await repository.markBookOpened(id: secondBook.id, at: Date())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, historyDeleteGate: gate, failsHistoryDelete: true)
        let model = ReadingHistoryModel(repository: delayed)
        await model.reload()
        XCTAssertEqual(model.items.count, 2)
        let item = try XCTUnwrap(model.items.first)
        model.delete(item)
        try await waitForReviewGate(gate)
        model.clear()
        await gate.release()
        await model.waitForPendingMutations()
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertNotNil(model.errorMessage)
        let history = try await repository.fetchReadingHistory(limit: 30)
        XCTAssertTrue(history.isEmpty)
    }

    @MainActor
    func testHistoryFirstLoadFailureRetriesAndCancellationDoesNotBecomeError() async throws {
        let reads = StartupSettingsReads(failsFirst: true)
        let model = ReadingHistoryModel(repository: ModuleReviewRepository(base: PreviewLibraryRepository(), historyReads: reads))
        await model.reload()
        XCTAssertFalse(model.hasLoadedData)
        XCTAssertFalse(model.isLoading)
        XCTAssertNotNil(model.loadError)
        XCTAssertNil(model.errorMessage)
        await model.reload()
        XCTAssertTrue(model.hasLoadedData)
        XCTAssertNil(model.loadError)
        let cancelled = ReadingHistoryModel(repository: ModuleReviewRepository(base: PreviewLibraryRepository(), cancelsHistoryRead: true))
        await cancelled.reload()
        XCTAssertFalse(cancelled.hasLoadedData)
        XCTAssertFalse(cancelled.isLoading)
        XCTAssertNil(cancelled.loadError)
        XCTAssertNil(cancelled.errorMessage)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let suspended = ReadingHistoryModel(repository: ModuleReviewRepository(base: PreviewLibraryRepository(), historyReadGate: gate))
        let load = Task { await suspended.reload() }
        try await waitForReviewGate(gate)
        XCTAssertTrue(suspended.isLoading)
        load.cancel()
        await gate.release()
        await load.value
        XCTAssertFalse(suspended.hasLoadedData, "仓储未抛取消也不能发布离场结果")
        XCTAssertFalse(suspended.isLoading)
        XCTAssertNil(suspended.loadError)
    }

    @MainActor
    func testHistoryRejectsDuplicateDeleteAndClearWhileWritesArePending() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        try await base.markBookOpened(id: book.id, at: Date())
        let deleteGate = ModuleReviewGate()
        let clearGate = ModuleReviewGate()
        addTeardownBlock { await deleteGate.release(); await clearGate.release() }
        let deletes = StartupSettingsReads()
        let clears = StartupSettingsReads()
        let model = ReadingHistoryModel(repository: ModuleReviewRepository(base: base, historyDeleteGate: deleteGate,
            historyClearGate: clearGate, historyClearCalls: clears, historyDeleteCalls: deletes))
        await model.reload()
        let item = try XCTUnwrap(model.items.first)
        model.delete(item)
        model.delete(item)
        try await waitForReviewGate(deleteGate)
        XCTAssertTrue(model.isMutating)
        XCTAssertTrue(model.items.isEmpty, "模型立即删除，表无需等待写库才能完成左滑")
        model.clear()
        model.clear()
        await deleteGate.release()
        try await waitForReviewGate(clearGate)
        XCTAssertTrue(model.isClearing)
        model.delete(item)
        await clearGate.release()
        await model.waitForPendingMutations()
        let deleteCount = await deletes.count
        let clearCount = await clears.count
        XCTAssertEqual(deleteCount, 1)
        XCTAssertEqual(clearCount, 1)
        XCTAssertFalse(model.isMutating)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.hasLoadedData)
    }

    @MainActor
    func testHistoryNativeSwipeCapturesBookAndKeepsTableWhenLastRowIsDeleted() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        try await repository.markBookOpened(id: book.id, at: Date())
        let model = ReadingHistoryModel(repository: repository)
        await model.reload()
        let controller = ReadingHistoryTableController()
        func render() {
            UIView.performWithoutAnimation {
                controller.render(items: model.items, isClearing: model.isClearing, onOpenBook: { _ in }, onDelete: { model.delete($0) })
                controller.tableView.layoutIfNeeded()
            }
        }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        render()
        let table = try XCTUnwrap(controller.tableView)
        let configuration = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: IndexPath(row: 0, section: 0)))
        XCTAssertTrue(configuration.performsFirstActionWithFullSwipe)
        let action = try XCTUnwrap(configuration.actions.first)
        XCTAssertEqual(action.style, .destructive)
        XCTAssertEqual(action.backgroundColor, .systemRed)
        XCTAssertNil(action.image)
        action.handler(action, UIView()) { XCTAssertTrue($0) }
        XCTAssertTrue(model.items.isEmpty, "无需等待数据库即可完成滑动删除")
        XCTAssertEqual(table.numberOfRows(inSection: 0), 0, "原生动作内已同步删行，无需桥接再触发一次折叠")
        render()
        XCTAssertTrue(controller.tableView === table)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 0)
        await model.waitForPendingMutations()
        render()
        action.handler(action, UIView()) { XCTAssertFalse($0) }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 0)
    }

    @MainActor
    func testHistoryLongTitleIsDisplayOnlyAndLeavesTimeVisibleOnNarrowScreen() throws {
        var book = makeBookFixture().book
        book.title = String(repeating: "超长小说书名🙂", count: 12)
        let item = ReadingHistoryItem(id: UUID(), book: book, chapterTitle: nil, offset: 0, readAt: Date())
        let cell = ReadingHistoryCell(style: .default, reuseIdentifier: nil)
        cell.configure(item: item, dateText: "3分钟前")
        cell.frame = CGRect(x: 0, y: 0, width: 320, height: 60)
        cell.setNeedsLayout()
        cell.layoutIfNeeded()
        let labels = cell.contentView.subviews.compactMap { $0 as? UILabel }
        let title = try XCTUnwrap(labels.first { $0.text?.hasSuffix("…") == true })
        let time = try XCTUnwrap(labels.first { $0.text == "3分钟前" })
        XCTAssertEqual(title.text, String(book.title.prefix(16)) + "…")
        XCTAssertGreaterThan(time.bounds.width, 0)
        XCTAssertLessThanOrEqual(title.frame.maxX + 12, time.frame.minX + 1)
        XCTAssertLessThanOrEqual(time.frame.maxX, cell.contentView.bounds.maxX - 15)
        XCTAssertTrue(cell.accessibilityLabel?.contains(book.title) == true)
        XCTAssertEqual(ReadingHistoryCell.displayTitle("短书名"), "短书名")
    }

    @MainActor
    func testHistoryOptimisticDeleteFailureRestoresOnlyDatabaseState() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        try await repository.markBookOpened(id: book.id, at: Date())
        let model = ReadingHistoryModel(repository: ModuleReviewRepository(base: repository, failsHistoryDelete: true))
        await model.reload()
        let item = try XCTUnwrap(model.items.first)
        model.delete(item)
        XCTAssertTrue(model.items.isEmpty)
        await model.waitForPendingMutations()
        XCTAssertEqual(model.items.map(\.book.id), [book.id])
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isMutating)
    }

    @MainActor
    private func waitForReviewGate(_ gate: ModuleReviewGate) async throws {
        for _ in 0..<500 {
            let entered = await gate.entered
            if entered { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTFail("测试任务未进入预期检查点")
        throw NSError(domain: "ReviewGate", code: 1)
    }

    @MainActor
    func testTouchAreaEditorPreventsDuplicateSheetsAndExplainsLastMenuArea() async throws {
        var settings = ReaderSettings.default
        settings.touchAreaMap = Array(repeating: .nextPage, count: 9)
        settings.touchAreaMap[4] = .menu
        let editor = ReaderPageTouchAreasViewController(settings: settings, onSave: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = editor
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        editor.view.layoutIfNeeded()
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { descendants($0) } }
        let buttons = descendants(editor.view).compactMap { $0 as? UIButton }.sorted { $0.tag < $1.tag }
        XCTAssertEqual(buttons.count, 9)
        XCTAssertTrue(buttons.allSatisfy(\.isExclusiveTouch))
        XCTAssertEqual(buttons[4].accessibilityLabel, NSLocalizedString("reader.touchAreas.position.center", comment: ""))
        XCTAssertEqual(buttons[4].accessibilityValue, NSLocalizedString("reader.touchAreas.menu", comment: ""))
        let hint = try XCTUnwrap(descendants(editor.view).compactMap { $0 as? UILabel }.first { $0.text?.contains("\n") == true })
        XCTAssertFalse(hint.isAccessibilityElement)
        buttons[4].sendActions(for: .touchUpInside)
        let first = try XCTUnwrap(editor.presentedViewController as? UIAlertController)
        buttons[0].sendActions(for: .touchUpInside)
        XCTAssertTrue(editor.presentedViewController === first)
        XCTAssertEqual(first.message, NSLocalizedString("reader.touchAreas.requiresMenu", comment: ""))
        XCTAssertEqual(first.actions.filter { !$0.isEnabled }.count, ReaderSettings.TouchAreaAction.allCases.count - 1)
        XCTAssertTrue(first.actions.contains { $0.title == "✓ " + NSLocalizedString("reader.touchAreas.menu", comment: "") })
        try await waitForImportUI { !first.isBeingPresented }
        first.dismiss(animated: false)
    }

    @MainActor
    func testHostingBridgeStopsAtRealReaderEvenWithInternalPageChildren() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        let root = YominkHostingController(rootView: NavigationView {
            StatusBarReaderTestHost(controller: reader).navigationBarHidden(true)
        }.navigationViewStyle(.stack))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI {
            reader.view.frame = window.bounds
            reader.view.layoutIfNeeded()
            return reader.children.contains { ($0 as? any ReaderContainerProtocol)?.currentPageModel?.isNormal == true }
        }
        XCTAssertFalse(reader.children.isEmpty)
        for _ in 0..<10 { HostingControllerHomeIndicatorBridge.install(in: reader) }
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, .bottom)
        let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2SettingsPanelView }.first)
        panel.homeIndicatorSwitch.isOn = false
        panel.homeIndicatorSwitch.sendActions(for: .valueChanged)
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, [])
        panel.homeIndicatorSwitch.isOn = true
        panel.homeIndicatorSwitch.sendActions(for: .valueChanged)
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, .bottom)
        reader.beginAppearanceTransition(false, animated: false)
        reader.endAppearanceTransition()
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, [])
    }

    @MainActor
    func testHostingBridgeHonorsSeparateUIKitChildPolicies() {
        let root = UIHostingController(rootView: Text("桥接策略测试"))
        root.loadViewIfNeeded()
        let container = SeparateSystemGesturePolicyTestController()
        root.addChild(container)
        root.view.addSubview(container.view)
        container.didMove(toParent: root)
        HostingControllerHomeIndicatorBridge.install(in: container)
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, .bottom)
        XCTAssertTrue(root.childForHomeIndicatorAutoHidden === container)
        XCTAssertTrue(container.childForHomeIndicatorAutoHidden === container.homeChild)
        XCTAssertNil(container.childForScreenEdgesDeferringSystemGestures)
    }

    @MainActor
    func testReaderDestructionClearsRootStyleWithoutDisappearanceCallback() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        try await repository.saveReaderSettings(ReaderSettings(theme: .dark))
        let root = StatusBarCleanupTestHost()
        var reader: ReaderV2ViewController? = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        weak var weakReader = reader
        root.addChild(try XCTUnwrap(reader))
        root.view.addSubview(try XCTUnwrap(reader).view)
        reader?.didMove(toParent: root)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        reader?.beginAppearanceTransition(true, animated: false)
        reader?.endAppearanceTransition()
        try await waitForImportUI {
            reader?.view.frame = window.bounds
            reader?.view.layoutIfNeeded()
            return reader?.children.contains { ($0 as? any ReaderContainerProtocol)?.currentPageModel?.isNormal == true } == true
                && root.readerStyle == .lightContent
        }
        // 不派发离场回调，模拟路由直接拆卸后销毁，根宿主仍在窗口上。
        reader?.view.removeFromSuperview()
        reader?.removeFromParent()
        reader = nil
        try await waitForImportUI { weakReader == nil }
        XCTAssertNil(root.readerStyle)
    }

    @MainActor
    func testAppearanceClearsCachedRootStyleAfterReaderLeavesWindowAndOnReset() {
        let host = StatusBarCleanupTestHost()
        let child = UIViewController()
        host.addChild(child)
        host.view.addSubview(child.view)
        child.didMove(toParent: host)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let appearance = ReaderSystemAppearanceController(hostViewController: child)
        func update(_ visible: Bool) {
            appearance.update(settings: .default, theme: .dark, isViewVisible: visible,
                isTopBarVisible: false, isSettingsPanelVisible: false, isAutoReadPanelVisible: false, isAutoReading: false)
        }
        update(true)
        XCTAssertEqual(host.readerStyle, .lightContent)
        child.willMove(toParent: nil)
        child.view.removeFromSuperview()
        child.removeFromParent()
        XCTAssertNil(child.view.window)
        update(false)
        XCTAssertNil(host.readerStyle, "没有 window 后仍必须清理上次接管的根宿主")
        host.addChild(child)
        host.view.addSubview(child.view)
        child.didMove(toParent: host)
        update(true)
        XCTAssertEqual(host.readerStyle, .lightContent)
        child.view.removeFromSuperview()
        appearance.reset()
        XCTAssertNil(host.readerStyle)
    }

    @MainActor
    func testTouchAreaEditorRemainsFullscreenAndRestoresPopDelegateOnExit() async throws {
        final class AppearanceTrackingViewController: UIViewController {
            var appearanceCount = 0

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                appearanceCount += 1
            }
        }

        let root = AppearanceTrackingViewController()
        let navigation = UINavigationController(rootViewController: root)
        var saves = 0
        let editor = ReaderPageTouchAreasViewController(settings: .default) { _ in saves += 1 }
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        // 窗口完成首次显示后再执行导航，确保 UIKit 实际派发生命周期回调。
        try await waitForImportUI { root.appearanceCount == 1 }
        let systemDelegate = navigation.interactivePopGestureRecognizer?.delegate
        navigation.pushViewController(editor, animated: false)
        try await waitForImportUI { editor.viewIfLoaded?.window != nil && navigation.transitionCoordinator == nil }
        editor.view.layoutIfNeeded()
        XCTAssertTrue(navigation.isNavigationBarHidden)
        XCTAssertTrue(editor.prefersStatusBarHidden)
        XCTAssertNil(editor.navigationItem.leftBarButtonItem)
        XCTAssertEqual(editor.view.subviews.first?.frame, editor.view.bounds)
        XCTAssertTrue(navigation.interactivePopGestureRecognizer?.delegate === editor)
        navigation.popViewController(animated: false)
        try await waitForImportUI { root.appearanceCount == 2 && navigation.transitionCoordinator == nil }
        XCTAssertTrue(navigation.interactivePopGestureRecognizer?.delegate === systemDelegate)
        XCTAssertEqual(saves, 1)
    }

    @MainActor
    func testIndependentLibraryPagesUseSystemBackAndAllowEdgeSwipe() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let screens: [(String, AnyView)] = [
            ("设置", AnyView(LibrarySettingsPage(repository: repository, fileStore: fixture.fileStore, settings: .default,
                                                onOpenBook: { _ in }, onLibraryChanged: {}, onChange: { _ in }))),
            ("阅读设置", AnyView(GlobalReaderSettingsPage(repository: repository))),
            ("存储管理", AnyView(StorageManagementPage(repository: repository, fileStore: fixture.fileStore,
                                                    onOpenBook: { _ in }, onLibraryChanged: {}))),
            ("标签", AnyView(LibraryTagsPage(repository: repository, sortOrder: .lastReadAt, onOpenBook: { _ in }))),
            ("标签选择", AnyView(BookTagPickerPage(repository: repository, selectedTagIDs: .constant([])))),
            ("足迹", AnyView(ReadingHistoryPage(repository: repository, onOpenBook: { _ in }))),
            ("分组", AnyView(LibraryGroupsPage(repository: repository, onGroupsChanged: { _ in }))),
            ("随机抽取", AnyView(RandomBookPickerPage(repository: repository, onOpenBook: { _ in }))),
            ("统计", AnyView(RandomPickerStatsPage(books: [], pickerState: .default, onOpenBook: { _ in }))),
            ("书架视图", AnyView(SettingsViewModePage(selection: .constant(.list)))),
            ("关于", AnyView(SettingsAboutPage())),
            ("搜索", AnyView(GlobalBookSearchView(repository: repository, sortOrder: .lastReadAt, onOpenBook: { _ in }))),
            ("导入编辑", AnyView(ImportBookEditPage(preview: ImportBookPreview(sourceURL: fixture.fileStore.contentURL(for: fixture.book.id),
                                                                             fileName: "测试.txt", title: "测试", author: nil, intro: nil),
                                                 importService: service, repository: repository, onImported: {}, onOpenExistingBook: { _ in })))
        ]
        func descendants(_ controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap { descendants($0) }
        }
        for (name, screen) in screens {
            let state = LibraryDrawerNavigationTestState()
            let root = UIHostingController(rootView: NativeLibraryReturnTestPage(state: state, screen: screen))
            let window = makeTestWindow(frame: UIScreen.main.bounds)
            window.rootViewController = root
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            try await waitForImportUI {
                descendants(root).compactMap { $0 as? UINavigationController }
                    .contains { $0.delegate is LibraryNavigationTransitions && $0.view.window != nil }
            }
            let navigation = try XCTUnwrap(descendants(root).compactMap { $0 as? UINavigationController }.first)
            let gesture = try XCTUnwrap(navigation.interactivePopGestureRecognizer)
            let transitions = try XCTUnwrap(navigation.delegate as? LibraryNavigationTransitions)
            let systemDelegate = gesture.delegate
            let shelf = try XCTUnwrap(navigation.viewControllers.first)
            XCTAssertEqual(shelf.navigationItem.backButtonTitle, NSLocalizedString("common.back", comment: ""))
            XCTAssertFalse(transitions.gestureRecognizerShouldBegin(gesture), "书架根页不能侧滑出空导航栈")
            state.isActive = true
            try await waitForImportUI { navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil }
            let top = try XCTUnwrap(navigation.topViewController)
            XCTAssertFalse(top.navigationItem.hidesBackButton, name)
            XCTAssertTrue(top.navigationItem.leftBarButtonItems?.isEmpty != false, "\(name)不能用左工具栏替换系统返回")
            XCTAssertNotNil(navigation.navigationBar.backItem, name)
            XCTAssertFalse(navigation.isNavigationBarHidden, name)
            XCTAssertTrue(gesture.isEnabled, name)
            XCTAssertTrue(navigation.interactivePopGestureRecognizer === gesture, "\(name)必须复用系统识别器")
            XCTAssertTrue(gesture.delegate === transitions, "\(name)需要接入共用的侧滑启动判断")
            XCTAssertTrue(gesture.delegate?.gestureRecognizerShouldBegin?(gesture) == true, "\(name)侧滑必须允许启动")
            if name == "设置" || name == "随机抽取" {
                let nested: UIViewController = name == "设置"
                    ? UIHostingController(rootView: SettingsViewModePage(selection: .constant(.list)))
                    : UIHostingController(rootView: RandomPickerStatsPage(books: [], pickerState: .default, onOpenBook: { _ in }))
                navigation.pushViewController(nested, animated: true)
                try await waitForImportUI { navigation.topViewController === nested && navigation.transitionCoordinator == nil }
                let expectedBackTitle = NSLocalizedString(name == "设置" ? "settings.title" : "randomPicker.title", comment: "")
                let backItem = try XCTUnwrap(navigation.navigationBar.backItem)
                XCTAssertEqual(backItem.backButtonTitle ?? backItem.title, expectedBackTitle,
                               "二级页面返回文字应继续由上一页标题决定")
                XCTAssertTrue(gesture.delegate?.gestureRecognizerShouldBegin?(gesture) == true, "二级页面也必须允许侧滑")
                navigation.popViewController(animated: true)
                try await waitForImportUI { navigation.topViewController === top && navigation.transitionCoordinator == nil }
            }
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.viewControllers.count == 1 && navigation.transitionCoordinator == nil }
            XCTAssertTrue(gesture.delegate === systemDelegate, "回到书架后交还原代理")
            XCTAssertFalse(transitions.gestureRecognizerShouldBegin(gesture))
        }
    }

    @MainActor
    func testSettingsSiblingLabelRemainsReadableWhenNavigationRowIsDisabled() async throws {
        func darkPixelCount(in view: UIView) throws -> Int {
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { context in
                view.layer.render(in: context.cgContext)
            }
            let cgImage = try XCTUnwrap(image.cgImage)
            let width = cgImage.width
            let height = cgImage.height
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            try rgba.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: height,
                                                     bitsPerComponent: 8, bytesPerRow: width * 4,
                                                     space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            }
            return stride(from: 0, to: rgba.count, by: 4).filter {
                rgba[$0] < 60 && rgba[$0 + 1] < 60 && rgba[$0 + 2] < 60 && rgba[$0 + 3] > 240
            }.count
        }
        func render(disabled: Bool) async throws -> Int {
            let host = UIHostingController(rootView: NavigationView {
                LibraryGroupedList {
                    SettingsNavigationRow {
                        Text("目标页")
                    } label: {
                        SettingsListRow(title: "settings.sortOrder", value: "common.back")
                    }
                    .disabled(disabled)
                }
                .navigationBarHidden(true)
            }.navigationViewStyle(.stack))
            host.overrideUserInterfaceStyle = .light
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 200))
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            try await Task.sleep(nanoseconds: 200_000_000)
            host.view.layoutIfNeeded()
            return try darkPixelCount(in: host.view)
        }
        let normal = try await render(disabled: false)
        let disabled = try await render(disabled: true)
        XCTAssertGreaterThan(normal, 100)
        XCTAssertEqual(Double(disabled), Double(normal), accuracy: Double(normal) * 0.08,
                       "并列可见内容保持可读，透明 NavigationLink 继续遵守禁用状态")
    }

    @MainActor
    func testSettingsNavigationLabelKeepsContrastDuringInteractiveReturn() async throws {
        func darkPixelCount(in view: UIView) throws -> Int {
            let image = UIGraphicsImageRenderer(bounds: view.bounds).image { context in
                view.layer.render(in: context.cgContext)
            }
            let cgImage = try XCTUnwrap(image.cgImage)
            let width = cgImage.width
            let height = cgImage.height
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            try rgba.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: width, height: height,
                                                     bitsPerComponent: 8, bytesPerRow: width * 4,
                                                     space: CGColorSpaceCreateDeviceRGB(),
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(cgImage, in: CGRect(x: 0, y: 0, width: CGFloat(width), height: CGFloat(height)))
            }
            return stride(from: 0, to: rgba.count, by: 4).filter {
                rgba[$0] < 60 && rgba[$0 + 1] < 60 && rgba[$0 + 2] < 60 && rgba[$0 + 3] > 240
            }.count
        }
        let state = LibraryDrawerNavigationTestState()
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let root = UIHostingController(rootView: SettingsNavigationReturnTestPage(state: state, repository: repository, fileStore: fixture.fileStore))
        root.overrideUserInterfaceStyle = .light
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 667))
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func descendants(_ controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap { descendants($0) }
        }
        try await waitForImportUI { descendants(root).contains { $0 is UINavigationController } }
        let navigation = try XCTUnwrap(descendants(root).compactMap { $0 as? UINavigationController }.first)
        state.isActive = true
        try await waitForImportUI { navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil }
        let page = try XCTUnwrap(navigation.topViewController)
        try await Task.sleep(nanoseconds: 200_000_000)
        let before = try darkPixelCount(in: page.view)
        XCTAssertGreaterThan(before, 100)
        let driver = ReaderAuxiliaryReturnTestDriver()
        let originalDelegate = navigation.delegate
        driver.previousDelegate = originalDelegate
        navigation.delegate = driver
        defer { navigation.delegate = originalDelegate }
        for cancel in [true, false] {
            driver.interaction = UIPercentDrivenInteractiveTransition()
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
            driver.interaction?.update(0.3)
            try await Task.sleep(nanoseconds: 50_000_000)
            let during = try darkPixelCount(in: page.view)
            let screenshot = XCTAttachment(image: UIGraphicsImageRenderer(bounds: page.view.bounds).image { context in
                page.view.layer.render(in: context.cgContext)
            })
            screenshot.name = "settings_native_rows_\(cancel ? "cancel" : "finish")"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            XCTAssertEqual(Double(during), Double(before), accuracy: Double(before) * 0.08,
                           "交互式返回期间可见设置行不能变灰")
            if cancel { driver.interaction?.cancel() }
            else { driver.interaction?.finish() }
            try await waitForImportUI { navigation.transitionCoordinator == nil }
            XCTAssertEqual(navigation.viewControllers.count, cancel ? 2 : 1)
            driver.interaction = nil
        }
    }

    @MainActor
    func testSharedTouchAreaEditorSavesOnlyWhenRemovedAndOnlyOnce() async throws {
        var saves: [ReaderSettings] = []
        let state = LibraryDrawerNavigationTestState()
        state.isActive = true
        let expected = ReaderSettings(touchAreaMap: [.nextPage, .none, .previousPage, .menu, .nextPage, .none, .previousPage, .menu, .nextPage])
        let root = UIHostingController(rootView: TouchAreaEditorLifetimeTestPage(state: state, settings: expected, onSave: { saves.append($0) }))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func descendants(_ controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap { descendants($0) }
        }
        try await waitForImportUI { descendants(root).contains { $0 is ReaderPageTouchAreasViewController } }
        let editor = try XCTUnwrap(descendants(root).compactMap { $0 as? ReaderPageTouchAreasViewController }.first)
        // 子控制器会经历可取消的离场，只有真正移出 SwiftUI 视图树才提交。
        editor.beginAppearanceTransition(false, animated: false)
        editor.endAppearanceTransition()
        editor.beginAppearanceTransition(true, animated: false)
        editor.endAppearanceTransition()
        XCTAssertTrue(saves.isEmpty)
        state.isActive = false
        try await waitForImportUI { saves.count == 1 }
        XCTAssertEqual(saves.first?.touchAreaMap, expected.touchAreaMap)
        editor.saveSettingsIfNeeded()
        XCTAssertEqual(saves.count, 1, "显式退出与拆卸不能重复提交")
    }

    @MainActor
    func testStartupReadingIsOnceOnlyAndExternalShareTakesPriority() {
        let environment = AppEnvironment(bootstrapState: .bootstrapping)
        var earlier = makeBookFixture().book
        earlier.lastReadAt = Date(timeIntervalSince1970: 10)
        var latest = makeBookFixture().book
        latest.lastReadAt = Date(timeIntervalSince1970: 20)
        let settings = LibrarySettings(resumesLastBookOnLaunch: true)
        XCTAssertEqual(environment.consumeStartupReading(settings: settings, books: [latest, earlier])?.id, latest.id)
        XCTAssertNil(environment.consumeStartupReading(settings: settings, books: [latest]))
        let shareLaunch = AppEnvironment(bootstrapState: .bootstrapping)
        shareLaunch.receivedDocument()
        XCTAssertNil(shareLaunch.consumeStartupReading(settings: settings, books: [latest]))
        let disabled = AppEnvironment(bootstrapState: .bootstrapping)
        XCTAssertNil(disabled.consumeStartupReading(settings: .default, books: [latest]))
        XCTAssertNil(disabled.consumeStartupReading(settings: settings, books: [latest]), "稍后打开开关不应冒充新的冷启动")
        let empty = AppEnvironment(bootstrapState: .bootstrapping)
        XCTAssertNil(empty.consumeStartupReading(settings: settings, books: []))
    }

    @MainActor
    func testManualShelfInteractionCancelsStartupReadingPermanentlyForThisLaunch() {
        let environment = AppEnvironment(bootstrapState: .bootstrapping)
        var book = makeBookFixture().book
        book.lastReadAt = Date()
        let settings = LibrarySettings(resumesLastBookOnLaunch: true)
        environment.cancelStartupReading()
        environment.cancelStartupReading()
        XCTAssertNil(environment.consumeStartupReading(settings: settings, books: [book]))
        XCTAssertNil(environment.consumeStartupReading(settings: settings, books: [book]))
    }

    @MainActor
    func testBookSearchDebouncesInputAndRejectsStaleResultAfterNewQuery() async throws {
        let requests = BookSearchRequests()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: PreviewLibraryRepository(), searchRequests: requests,
            delayedSearchKeyword: "旧查询", bookSearchGate: gate)
        let model = GlobalBookSearchModel(repository: repository, sortOrder: .lastReadAt)
        model.changeKeyword("d")
        model.changeKeyword("do")
        model.changeKeyword("douluo")
        XCTAssertTrue(model.isSearching)
        XCTAssertNil(model.settledKeyword, "查询完成前不能显示未找到")
        try await waitForImportUI { model.settledKeyword == "douluo" }
        let firstRequests = await requests.values
        XCTAssertEqual(firstRequests, ["douluo"])
        model.changeKeyword("旧查询")
        model.submit()
        try await waitForReviewGate(gate)
        model.changeKeyword("新查询")
        try await waitForImportUI { model.settledKeyword == "新查询" }
        await gate.release()
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(model.settledKeyword, "新查询")
        XCTAssertFalse(model.isSearching)
        model.changeKeyword("离场前的输入")
        model.stopSearching()
        try await Task.sleep(nanoseconds: 180_000_000)
        let finalRequests = await requests.values
        XCTAssertFalse(finalRequests.contains("离场前的输入"))
        model.changeKeyword("")
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertNil(model.settledKeyword)
    }

    @MainActor
    func testSearchHistoryFailureOrDelayedWriteDoesNotBlockBookSearch() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, searchHistoryGate: gate, failsSearchHistorySave: true)
        let model = GlobalBookSearchModel(repository: delayed, sortOrder: .lastReadAt)
        model.changeKeyword(book.title)
        model.submit()
        try await waitForReviewGate(gate)
        try await waitForImportUI { model.hasCurrentResults }
        XCTAssertEqual(model.results.map(\.id), [book.id])
        XCTAssertNil(model.errorMessage)
        await gate.release()
        await model.waitForPendingHistory()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.results.map(\.id), [book.id])
    }

    @MainActor
    func testOpeningLiveSearchResultSavesSelectedTitleAfterLeavingAndClearIsOrdered() async throws {
        let fixture = try makeFileBackedBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id),
                metadata: ImportBookMetadata(title: "斗罗大陆", author: nil, intro: nil))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, searchHistoryGate: gate)
        let model = GlobalBookSearchModel(repository: repository, sortOrder: .lastReadAt)
        let query = "dldl"
        model.changeKeyword(query)
        try await waitForImportUI { model.hasCurrentResults }
        model.recordResultOpening(book)
        try await waitForReviewGate(gate)
        model.stopSearching()
        await gate.release()
        await model.waitForPendingHistory()
        let saved = try await base.fetchSearchHistory()
        XCTAssertEqual(saved.map(\.keyword), [book.title])
        XCTAssertFalse(saved.contains { $0.keyword == query })
        model.changeKeyword("另一个关键词")
        model.recordResultOpening(book)
        await model.waitForPendingHistory()
        let unchanged = try await base.fetchSearchHistory()
        XCTAssertFalse(unchanged.contains { $0.keyword == "另一个关键词" }, "新词尚未查询完成不能对应旧结果记历史")
        model.submit()
        model.clearHistory()
        await model.waitForPendingHistory()
        let cleared = try await base.fetchSearchHistory()
        XCTAssertTrue(cleared.isEmpty)
    }

    @MainActor
    func testBookSearchTextFieldPreservesMarkedTextAndCancelsPendingFocus() async throws {
        var draft = ""
        var submittedKeywords: [String] = []
        let controller = UIHostingController(rootView: FocusableSearchTextField(
            text: Binding(get: { draft }, set: { draft = $0 }), placeholder: "搜索书籍", focusToken: 0,
            isActive: true, onSubmit: { submittedKeywords.append(draft) }).frame(height: 44))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { controller.view.endEditing(true); window.isHidden = true; window.rootViewController = nil }
        func fields(_ view: UIView) -> [FocusableSearchTextField.SearchTextField] {
            (view as? FocusableSearchTextField.SearchTextField).map { [$0] } ?? view.subviews.flatMap { fields($0) }
        }
        try await waitForImportUI { !fields(controller.view).isEmpty }
        let field = try XCTUnwrap(fields(controller.view).first)
        let coordinator = try XCTUnwrap(field.delegate as? FocusableSearchTextField.Coordinator)
        XCTAssertTrue(field.adjustsFontForContentSizeCategory)
        XCTAssertEqual(field.tintColor, UIColor(named: "AccentColor"))
        XCTAssertTrue(field.becomeFirstResponder())
        field.setMarkedText("nvdi", selectedRange: NSRange(location: 4, length: 0))
        XCTAssertNotNil(field.markedTextRange)
        coordinator.textDidChange(field)
        field.synchronizeText("历史加载导致重绘")
        XCTAssertEqual(field.text, "nvdi")
        XCTAssertEqual(draft, "")
        XCTAssertTrue(coordinator.textFieldShouldReturn(field))
        XCTAssertNil(field.markedTextRange)
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertEqual(draft, "nvdi")
        XCTAssertEqual(submittedKeywords, ["nvdi"], "组字中直接按搜索也必须先同步关键词再提交")
        XCTAssertTrue(field.becomeFirstResponder())
        field.text = "女帝"
        coordinator.textDidChange(field)
        XCTAssertEqual(draft, "女帝")
        XCTAssertTrue(coordinator.textFieldShouldReturn(field))
        XCTAssertFalse(field.isFirstResponder)
        XCTAssertEqual(submittedKeywords, ["nvdi", "女帝"])
        field.focusWhenReady()
        field.isSearchActive = false
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(field.isFirstResponder, "离场后不得被队列内的聚焦回调唤起")
    }

    @MainActor
    func testNativeGroupLongPressDropPreservesRowsAndAutomaticallySavesOrder() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        for name in ["A", "B", "C"] { _ = try await repository.createGroup(name: name) }
        let events = GroupWriteEvents()
        let model = LibraryGroupsModel(repository: ModuleReviewRepository(base: repository, groupWriteEvents: events), onGroupsChanged: { _ in })
        await model.load()
        let original = model.groups
        let controller = LibraryGroupsTableController(model: model)
        var requestedDeletion: BookGroup?
        func render() {
            UIView.performWithoutAnimation {
                controller.render(onRename: { _ in }, onDelete: { requestedDeletion = $0 })
                controller.tableView.layoutIfNeeded()
            }
        }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        render()
        let table = try XCTUnwrap(controller.tableView)
        let firstPath = IndexPath(row: 0, section: 1)
        let lastPath = IndexPath(row: 2, section: 1)
        let firstCell = try XCTUnwrap(table.cellForRow(at: firstPath))
        let ungrouped = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 0, section: 0)))
        XCTAssertTrue(table.dragInteractionEnabled)
        XCTAssertTrue(table.dragDelegate === controller)
        XCTAssertTrue(table.dropDelegate === controller)
        XCTAssertFalse(table.isEditing)
        XCTAssertFalse(firstCell.showsReorderControl, "不再显示编辑态手柄")
        XCTAssertNil(controller.draggableGroup(at: IndexPath(row: 0, section: 0)))
        XCTAssertEqual(controller.draggableGroup(at: firstPath)?.id, original[0].id)
        XCTAssertEqual(controller.tableView(table, titleForFooterInSection: 1), NSLocalizedString("groups.reorder.hint", comment: ""))
        XCTAssertNil(controller.tableView(table, titleForFooterInSection: 0))
        XCTAssertFalse(controller.moveGroup(id: original[0].id, to: IndexPath(row: 0, section: 0)))
        let actions = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: firstPath))
        let delete = try XCTUnwrap(actions.actions.first)
        XCTAssertEqual(delete.style, .normal)
        XCTAssertEqual(delete.backgroundColor, .systemRed)
        XCTAssertFalse(actions.performsFirstActionWithFullSwipe)
        let beforeDrop = await events.values
        XCTAssertTrue(beforeDrop.isEmpty, "开始拖动或拒绝非法落点不能提交排序")
        UIView.performWithoutAnimation {
            XCTAssertTrue(controller.moveGroup(id: original[0].id, to: lastPath))
            table.layoutIfNeeded()
        }
        XCTAssertEqual(model.groups.map(\.id), [original[1].id, original[2].id, original[0].id])
        render()
        XCTAssertTrue(table.cellForRow(at: lastPath) === firstCell, "放下后同步更新不能刷新可见行")
        XCTAssertTrue(table.cellForRow(at: IndexPath(row: 0, section: 0)) === ungrouped)
        await model.waitForPendingWrites()
        render()
        let persisted = try await repository.fetchGroups()
        XCTAssertEqual(persisted.map(\.id), model.groups.map(\.id), "放下后无需完成按钮即可保存")
        XCTAssertTrue(table.cellForRow(at: lastPath) === firstCell, "排序落盘不应重新加载行")
        XCTAssertTrue(controller.moveGroup(id: original[0].id, to: lastPath))
        await model.waitForPendingWrites()
        let afterNoOp = await events.values
        XCTAssertEqual(afterNoOp, ["reorder"], "原位放下不重复写库")
        // 动作捕获的是拖动前的 A，即使行号变化也不能误删现在位于首行的 B。
        delete.handler(delete, UIView()) { XCTAssertTrue($0) }
        XCTAssertEqual(requestedDeletion?.id, original[0].id)
        XCTAssertEqual(model.groups.count, 3, "弹确认前不删除数据或可见行")
        XCTAssertEqual(table.numberOfRows(inSection: 1), 3)
        UIView.performWithoutAnimation {
            XCTAssertTrue(controller.moveGroup(id: original[0].id, to: firstPath))
            table.layoutIfNeeded()
        }
        await model.waitForPendingWrites()
        render()
        let reversed = try await repository.fetchGroups()
        XCTAssertEqual(reversed.map(\.id), original.map(\.id), "向上拖回也按目标行保存")
        XCTAssertTrue(table.cellForRow(at: firstPath) === firstCell)
    }

    @MainActor
    func testFirstAndLastGroupUseFadeInsteadOfHorizontalAutomaticAnimation() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let model = LibraryGroupsModel(repository: repository, initialSnapshot: ([], []), onGroupsChanged: { _ in })
        let controller = GroupAnimationTestController(model: model)
        controller.loadViewIfNeeded()
        let table = try XCTUnwrap(controller.tableView as? GroupAnimationTestTable)
        controller.render(onRename: { _ in }, onDelete: { _ in })
        model.saveName("首个分组", groupID: nil)
        await model.waitForPendingWrites()
        UIView.performWithoutAnimation { controller.render(onRename: { _ in }, onDelete: { _ in }) }
        let expected: UITableView.RowAnimation = UIAccessibility.isReduceMotionEnabled ? .none : .fade
        XCTAssertEqual(table.insertAnimations, [expected])
        XCTAssertEqual(table.deleteAnimations, [expected])
        let group = try XCTUnwrap(model.groups.first)
        model.delete(group)
        await model.waitForPendingWrites()
        UIView.performWithoutAnimation { controller.render(onRename: { _ in }, onDelete: { _ in }) }
        XCTAssertEqual(table.insertAnimations, [expected, expected])
        XCTAssertEqual(table.deleteAnimations, [expected, expected])
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
    }

    @MainActor
    func testDeletingFirstOfSeveralGroupsNeverUsesUpwardRowAnimation() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let first = try await repository.createGroup(name: "第一行")
        _ = try await repository.createGroup(name: "第二行")
        let model = LibraryGroupsModel(repository: repository, onGroupsChanged: { _ in })
        await model.load()
        let controller = GroupAnimationTestController(model: model)
        controller.loadViewIfNeeded()
        let table = try XCTUnwrap(controller.tableView as? GroupAnimationTestTable)
        controller.render(onRename: { _ in }, onDelete: { _ in })
        model.delete(first)
        await model.waitForPendingWrites()
        UIView.performWithoutAnimation { controller.render(onRename: { _ in }, onDelete: { _ in }) }
        let expected: UITableView.RowAnimation = UIAccessibility.isReduceMotionEnabled ? .none : .fade
        XCTAssertEqual(table.deleteAnimations.last, expected)
        XCTAssertFalse(table.deleteAnimations.contains(.top))
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
    }

    @MainActor
    func testNativeGroupInsertRenameAndDeleteKeepOtherRowsAndHandleEmptyPlaceholder() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let model = LibraryGroupsModel(repository: repository, onGroupsChanged: { _ in })
        await model.load()
        let controller = LibraryGroupsTableController(model: model)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func render() {
            UIView.performWithoutAnimation {
                controller.render(onRename: { _ in }, onDelete: { _ in })
                controller.tableView.layoutIfNeeded()
            }
        }
        render()
        let table = try XCTUnwrap(controller.tableView)
        let firstPath = IndexPath(row: 0, section: 1)
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
        XCTAssertEqual(table.cellForRow(at: firstPath)?.textLabel?.text, NSLocalizedString("groups.empty.message", comment: ""))
        model.saveName("A", groupID: nil)
        await model.waitForPendingWrites()
        render()
        let first = try XCTUnwrap(table.cellForRow(at: firstPath))
        XCTAssertEqual(first.textLabel?.text, "A")
        let firstGroup = try XCTUnwrap(model.groups.first)
        XCTAssertNotNil(first.backgroundConfiguration, "分组背景由系统状态配置负责，不能用整块 cell 底色覆盖")
        model.saveName("B", groupID: nil)
        await model.waitForPendingWrites()
        render()
        XCTAssertEqual(table.numberOfRows(inSection: 1), 2)
        XCTAssertTrue(table.cellForRow(at: firstPath) === first, "新增只插入新行，已有行不重建")
        let secondPath = IndexPath(row: 1, section: 1)
        let second = try XCTUnwrap(table.cellForRow(at: secondPath))
        model.saveName("改名后的 A", groupID: firstGroup.id)
        await model.waitForPendingWrites()
        render()
        XCTAssertEqual(first.textLabel?.text, "改名后的 A")
        XCTAssertTrue(table.cellForRow(at: secondPath) === second, "改名不刷新其他行")
        let secondGroup = try XCTUnwrap(model.groups.last)
        model.delete(secondGroup)
        await model.waitForPendingWrites()
        render()
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
        XCTAssertTrue(table.cellForRow(at: firstPath) === first, "删除只移除目标行")
        model.delete(firstGroup)
        await model.waitForPendingWrites()
        render()
        XCTAssertEqual(table.numberOfRows(inSection: 1), 1)
        XCTAssertEqual(table.cellForRow(at: firstPath)?.textLabel?.text, NSLocalizedString("groups.empty.message", comment: ""))
    }

    @MainActor
    func testGroupPageStartsWithLibrarySnapshotAndRetainsItDuringFailedRefresh() async throws {
        let fixture = makeBookFixture()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let first = try await base.createGroup(name: "A")
        let second = try await base.createGroup(name: "B")
        var groupedBook = fixture.book
        groupedBook.groupID = first.id
        let initialBooks = [groupedBook, makeBookFixture().book]
        let attempts = StartupSettingsReads(failsFirst: true)
        let delayed = ModuleReviewRepository(base: base, groupReadAttempts: attempts)
        let model = LibraryGroupsModel(repository: delayed, initialSnapshot: ([first, second], initialBooks),
            onGroupsChanged: { _ in })
        XCTAssertTrue(model.hasLoadedData, "入场前已有完整快照，加号和列表无需等待重查")
        XCTAssertEqual(model.groups.map(\.id), [first.id, second.id])
        XCTAssertEqual(model.groupCounts[first.id], 1)
        XCTAssertEqual(model.ungroupedCount, 1)
        await model.load()
        XCTAssertTrue(model.hasLoadedData)
        XCTAssertNotNil(model.loadError)
        XCTAssertEqual(model.groups.map(\.id), [first.id, second.id])
        XCTAssertEqual(model.groupCounts[first.id], 1, "刷新失败保留入场快照和数量")
        await model.load()
        XCTAssertNil(model.loadError)
        XCTAssertEqual(model.groups.map(\.id), [first.id, second.id])
        XCTAssertTrue(model.groupCounts.isEmpty)
        XCTAssertEqual(model.ungroupedCount, 0, "后台刷新仍应反映数据库最新数据")
    }

    @MainActor
    func testGroupsInitialLoadFailureCanRetryWithoutPublishingPartialCounts() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        _ = try await repository.createGroup(name: "A")
        _ = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let delayed = ModuleReviewRepository(base: repository, groupReadAttempts: StartupSettingsReads(failsFirst: true))
        let model = LibraryGroupsModel(repository: delayed, onGroupsChanged: { _ in })
        await model.load()
        XCTAssertFalse(model.hasLoadedData)
        XCTAssertNotNil(model.loadError)
        XCTAssertTrue(model.groups.isEmpty)
        await model.load()
        XCTAssertTrue(model.hasLoadedData)
        XCTAssertNil(model.loadError)
        XCTAssertEqual(model.groups.map(\.name), ["A"])
        XCTAssertEqual(model.ungroupedCount, 1)
    }

    @MainActor
    func testGroupWritesSerializeSortingCreationRenameAndDeletion() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let a = try await repository.createGroup(name: "A")
        let b = try await repository.createGroup(name: "B")
        _ = try await repository.createGroup(name: "C")
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let events = GroupWriteEvents()
        let delayed = ModuleReviewRepository(base: repository, groupOrderGate: gate, groupWriteEvents: events)
        var changes: [UUID?] = []
        let model = LibraryGroupsModel(repository: delayed, onGroupsChanged: { changes.append($0) })
        await model.load()
        model.move(from: IndexSet(integer: 0), to: 3)
        try await waitForReviewGate(gate)
        model.move(from: IndexSet(integer: 1), to: 0)
        model.saveName("D", groupID: nil)
        model.saveName("重复提交应被忽略", groupID: nil)
        XCTAssertTrue(model.isSaving)
        let blockedEvents = await events.values
        XCTAssertEqual(blockedEvents, ["reorder"], "新建必须等前面的排序写入结束")
        await gate.release()
        await model.waitForPendingWrites()
        XCTAssertEqual(model.groups.map(\.name), ["C", "B", "A", "D"])
        let firstEvents = await events.values
        XCTAssertEqual(firstEvents, ["reorder", "reorder", "create"])
        model.move(from: IndexSet(integer: 0), to: 4)
        model.saveName("改名A", groupID: a.id)
        await model.waitForPendingWrites()
        XCTAssertEqual(model.groups.map(\.name), ["B", "改名A", "D", "C"])
        model.move(from: IndexSet(integer: 0), to: 4)
        model.delete(b)
        await model.waitForPendingWrites()
        XCTAssertEqual(model.groups.map(\.name), ["改名A", "D", "C"])
        XCTAssertEqual(changes.compactMap { $0 }, [b.id])
        XCTAssertFalse(model.isSaving)
        let persisted = try await repository.fetchGroups()
        XCTAssertEqual(persisted.map(\.id), model.groups.map(\.id))
    }

    @MainActor
    func testOlderGroupOrderFailureDoesNotOverwriteLaterQueuedOrder() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        for name in ["A", "B", "C"] { _ = try await repository.createGroup(name: name) }
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, groupOrderGate: gate, groupOrderAttempts: StartupSettingsReads(failsFirst: true))
        let model = LibraryGroupsModel(repository: delayed, onGroupsChanged: { _ in })
        await model.load()
        model.move(from: IndexSet(integer: 0), to: 3)
        try await waitForReviewGate(gate)
        model.move(from: IndexSet(integer: 1), to: 0)
        await gate.release()
        await model.waitForPendingWrites()
        XCTAssertEqual(model.groups.map(\.name), ["C", "B", "A"])
        XCTAssertNotNil(model.errorMessage)
        let persisted = try await repository.fetchGroups()
        XCTAssertEqual(persisted.map(\.id), model.groups.map(\.id))
    }

    @MainActor
    func testSettingsStorageRescansWhenPageAppearsAgain() async throws {
        let fixture = try makeFileBackedBookFixture()
        let reads = LibraryBookReads()
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let repository = ModuleReviewRepository(base: base, bookReads: reads)
        let state = LibraryDrawerNavigationTestState()
        state.isActive = true
        let host = UIHostingController(rootView: SettingsStorageLifetimeTestPage(state: state, repository: repository, fileStore: fixture.fileStore))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for _ in 0..<500 {
            let count = await reads.sorts.count
            if count >= 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let firstCount = await reads.sorts.count
        XCTAssertEqual(firstCount, 1)
        state.isActive = false
        try await waitForImportUI {
            func containsList(_ view: UIView) -> Bool {
                view is UITableView || view is UICollectionView || view.subviews.contains(where: containsList)
            }
            return !containsList(host.view)
        }
        state.isActive = true
        for _ in 0..<500 {
            let count = await reads.sorts.count
            if count >= 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let secondCount = await reads.sorts.count
        XCTAssertEqual(secondCount, 2)
    }

    @MainActor
    func testGlobalReaderSettingsLoadErrorIsSeparateAndRetryClearsIt() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let reads = StartupSettingsReads(failsFirst: true)
        let repository = ModuleReviewRepository(base: base, readerSettingsReads: reads)
        let model = GlobalReaderSettingsModel(repository: repository)
        await model.load()
        XCTAssertFalse(model.isLoaded)
        XCTAssertFalse(model.isLoading)
        XCTAssertNotNil(model.loadError)
        XCTAssertNil(model.saveError, "加载失败不应触发保存失败弹窗")
        await model.load()
        XCTAssertTrue(model.isLoaded)
        XCTAssertNil(model.loadError)
        XCTAssertNil(model.saveError)
        var next = model.settings
        next.fontSize = 24
        model.change(next)
        await model.waitForPendingSaves()
        let persisted = try await base.fetchReaderSettings()
        XCTAssertEqual(persisted.fontSize, 24)
    }

    @MainActor
    func testLayoutAdjustmentsUseNormalizedBoundsAndExplicitGroups() {
        typealias Adjustment = ReaderV2SettingsPanelView.LayoutAdjustment
        XCTAssertEqual(Set(Adjustment.allCases.filter { $0.group == .body }), Set([
            .bodyKern, .bodyLineSpacing, .bodyParagraphSpacing, .bodyTopMargin, .bodyBottomMargin,
            .bodyLeftMargin, .bodyRightMargin, .bodyFontWeight, .firstLineIndent
        ]))
        XCTAssertEqual(Set(Adjustment.allCases.filter { $0.group == .title }), Set([
            .titleKern, .titleLineSpacing, .titleParagraphSpacing, .titleFontWeight, .titleFontSizeDelta
        ]))
        XCTAssertEqual(Set(Adjustment.allCases.filter { $0.group == .widget }), Set([
            .widgetHorizontalMargin, .widgetBottomMargin, .widgetTitleTopMargin, .widgetTitleLeftMargin
        ]))
        for adjustment in Adjustment.allCases {
            var values = ReaderSettings.LayoutValues.standard
            adjustment.apply(delta: -10_000, to: &values)
            XCTAssertEqual(adjustment.value(in: values), adjustment.range.lowerBound)
            adjustment.apply(delta: -adjustment.step, to: &values)
            XCTAssertEqual(adjustment.value(in: values), adjustment.range.lowerBound)
            adjustment.apply(delta: 10_000, to: &values)
            XCTAssertEqual(adjustment.value(in: values), adjustment.range.upperBound)
            adjustment.apply(delta: adjustment.step, to: &values)
            XCTAssertEqual(adjustment.value(in: values), adjustment.range.upperBound)
        }
    }

    @MainActor
    func testSettingsTouchAreasStatusBarStaysHiddenWhenReturnIsCancelled() async throws {
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        let driver = ReaderAuxiliaryReturnTestDriver()
        navigation.delegate = driver
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { navigation.delegate = nil; window.isHidden = true; window.rootViewController = nil }
        var hidden = false
        let editor = ReaderPageTouchAreasViewController(settings: .default, onClose: {},
            onStatusBarHiddenChange: { hidden = $0 }, onSave: { _ in })
        navigation.pushViewController(editor, animated: false)
        try await waitForImportUI { navigation.topViewController === editor && editor.viewIfLoaded?.window != nil }
        XCTAssertTrue(hidden)
        for cancels in [true, false] {
            driver.interaction = UIPercentDrivenInteractiveTransition()
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
            driver.interaction?.update(0.3)
            XCTAssertTrue(hidden, "侧滑途中不能提前显示状态栏")
            if cancels { driver.interaction?.cancel() } else { driver.interaction?.finish() }
            try await waitForImportUI { navigation.transitionCoordinator == nil }
            XCTAssertEqual(hidden, cancels)
            XCTAssertTrue(navigation.topViewController === (cancels ? editor : root))
            driver.interaction = nil
        }
    }

    @MainActor
    func testReaderTouchAreasHidesOuterStatusBarAndKeepsItHiddenOnCancelledReturn() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        var settings = ReaderSettings.default
        settings.autoHideStatusBar = false
        try await repository.saveReaderSettings(settings)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        var hidden = false
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { hidden = $0 })
        let navigation = UINavigationController(rootViewController: reader)
        let driver = ReaderAuxiliaryReturnTestDriver()
        navigation.delegate = driver
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        let idleTimer = UIApplication.shared.isIdleTimerDisabled
        window.makeKeyAndVisible()
        defer {
            navigation.delegate = nil
            window.isHidden = true
            window.rootViewController = nil
            UIApplication.shared.isIdleTimerDisabled = idleTimer
        }
        try await waitForImportUI {
            reader.view.layoutIfNeeded()
            return reader.children.contains { ($0 as? any ReaderContainerProtocol)?.currentPageModel?.isNormal == true }
        }
        XCTAssertFalse(hidden)
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        menu.morePageTouchAreasButton.sendActions(for: .touchUpInside)
        try await waitForImportUI {
            navigation.topViewController is ReaderPageTouchAreasViewController && navigation.transitionCoordinator == nil
        }
        let editor = try XCTUnwrap(navigation.topViewController as? ReaderPageTouchAreasViewController)
        XCTAssertTrue(hidden, "阅读页入口也必须通知外层隐藏状态栏")
        XCTAssertTrue(reader.prefersStatusBarHidden)
        XCTAssertTrue(editor.prefersStatusBarHidden)
        for cancels in [true, false] {
            driver.interaction = UIPercentDrivenInteractiveTransition()
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
            driver.interaction?.update(0.3)
            XCTAssertTrue(hidden)
            if cancels { driver.interaction?.cancel() } else { driver.interaction?.finish() }
            try await waitForImportUI { navigation.transitionCoordinator == nil }
            XCTAssertEqual(hidden, cancels, "取消返回继续全屏；完成返回后恢复阅读设置")
            XCTAssertTrue(navigation.topViewController === (cancels ? editor : reader))
            driver.interaction = nil
        }
    }

    @MainActor
    func testDisplayOnlySettingsAvoidBookReloadAndQueuedSortStillReloads() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let reads = LibraryBookReads()
        let writes = LibrarySettingsWrites()
        let repository = ModuleReviewRepository(base: base, bookReads: reads, librarySettingsWrites: writes)
        let model = LibraryViewModel()
        await model.loadBooks(repository: repository, scope: .all)
        let initialReads = await reads.sorts.count
        var preferences = model.settings
        preferences.appearance = .dark
        preferences.viewMode = .grid
        preferences.resumesLastBookOnLaunch.toggle()
        model.updateLibrarySettings(preferences, repository: repository)
        for _ in 0..<500 {
            let count = await writes.count
            if count == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let displayReads = await reads.sorts.count
        XCTAssertEqual(displayReads, initialReads)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, settingsSaveGate: gate, bookReads: reads, librarySettingsWrites: writes)
        preferences.sortOrder = .importedAt
        model.updateLibrarySettings(preferences, repository: delayed)
        try await waitForReviewGate(gate)
        preferences.appearance = .light
        model.updateLibrarySettings(preferences, repository: delayed)
        await gate.release()
        for _ in 0..<500 {
            let sorts = await reads.sorts
            let count = await writes.count
            if count == 3, sorts.count == initialReads + 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let sorts = await reads.sorts
        XCTAssertEqual(sorts.count, initialReads + 2, "排序变更只重读当前列表和全书列表，后续外观修改不能漏掉它")
        XCTAssertEqual(Array(sorts.suffix(2)), [.importedAt, .importedAt])
        let stored = try await base.fetchLibrarySettings()
        XCTAssertEqual(stored, preferences)
    }

    @MainActor
    func testLastSettingsFailureStillAppliesEarlierSavedSort() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let reads = LibraryBookReads()
        let initialRepository = ModuleReviewRepository(base: base, bookReads: reads)
        let model = LibraryViewModel()
        await model.loadBooks(repository: initialRepository, scope: .all)
        let initialReads = await reads.sorts.count
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: base, settingsSaveGate: gate, bookReads: reads, failedLibraryAppearance: .dark)
        var preferences = model.settings
        preferences.sortOrder = .importedAt
        model.updateLibrarySettings(preferences, repository: delayed)
        try await waitForReviewGate(gate)
        preferences.appearance = .dark
        model.updateLibrarySettings(preferences, repository: delayed)
        await gate.release()
        try await waitForImportUI { model.importErrorMessage != nil }
        XCTAssertEqual(model.settings.sortOrder, .importedAt)
        XCTAssertEqual(model.settings.appearance, .system)
        let sorts = await reads.sorts
        XCTAssertEqual(sorts.count, initialReads + 2)
        XCTAssertEqual(Array(sorts.suffix(2)), [.importedAt, .importedAt])
        let stored = try await base.fetchLibrarySettings()
        XCTAssertEqual(stored, model.settings)
    }

    @MainActor
    func testGlobalReaderSettingsSaveInOrderAndResetWithoutTouchingBooks() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let preferences = LibrarySettings(viewMode: .grid, appearance: .dark, resumesLastBookOnLaunch: true)
        try await repository.saveLibrarySettings(preferences)
        let model = GlobalReaderSettingsModel(repository: repository)
        await model.load()
        XCTAssertTrue(model.isLoaded)
        for size in [20.0, 22, 24] {
            var next = model.settings
            next.fontSize = size
            next.keepScreenAwake = true
            next.theme = .paper
            model.change(next)
        }
        await model.waitForPendingSaves()
        let saved = try await repository.fetchReaderSettings()
        XCTAssertEqual(saved.fontSize, 24)
        XCTAssertTrue(saved.keepScreenAwake)
        XCTAssertEqual(saved.theme, .paper)
        model.change(.default)
        await model.waitForPendingSaves()
        let reset = try await repository.fetchReaderSettings()
        let shelf = try await repository.fetchLibrarySettings()
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertEqual(reset, .default)
        XCTAssertEqual(shelf, preferences, "恢复阅读默认不应改变 App 外观、启动或书架偏好")
        XCTAssertEqual(books.map(\.id), [book.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.fileStore.contentURL(for: book.id).path))
    }

    @MainActor
    func testGlobalReaderSettingsFailedWriteRestoresPersistedValues() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let model = GlobalReaderSettingsModel(repository: repository)
        await model.load()
        var initial = model.settings
        initial.fontSize = 20
        model.change(initial)
        await model.waitForPendingSaves()
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_reader_setting BEFORE UPDATE ON app_settings WHEN NEW.key = 'reader.settings' BEGIN SELECT RAISE(ABORT, '测试设置保存失败'); END")
        }
        var next = model.settings
        next.fontSize = 26
        model.change(next)
        await model.waitForPendingSaves()
        XCTAssertEqual(model.settings.fontSize, 20)
        XCTAssertNotNil(model.saveError)
        XCTAssertNil(model.loadError)
        let persisted = try await repository.fetchReaderSettings()
        XCTAssertEqual(persisted.fontSize, 20)
    }

    @MainActor
    func testAppAppearanceUsesWindowOverrideAndPreservesReadingTheme() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        try await repository.saveLibrarySettings(LibrarySettings(appearance: .dark))
        var reading = ReaderSettings.default
        reading.theme = .paper
        try await repository.saveReaderSettings(reading)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository,
                                   importService: ImportService(fileStore: fixture.fileStore, libraryRepository: repository))
        _ = try await services.importService.importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let environment = AppEnvironment(bootstrapState: .bootstrapping, makeServices: { services })
        let delegate = AppDelegate(environment: environment)
        XCTAssertTrue(delegate.application(UIApplication.shared, didFinishLaunchingWithOptions: nil))
        let window = try XCTUnwrap(delegate.window)
        defer { window.isHidden = true; window.rootViewController = nil }
        environment.retryBootstrap()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        // 服务 ready 后书架仍会读取自身设置，等可操作书架显示再模拟用户切换外观。
        try await waitForImportUI {
            if case .ready = environment.bootstrapState {
                return window.overrideUserInterfaceStyle == .dark
                    && views(window.rootViewController!.view).contains { $0 is UITableView || $0 is UICollectionView }
            }
            return false
        }
        XCTAssertEqual(environment.appearance, .dark)
        for (appearance, style) in [(LibrarySettings.Appearance.light, UIUserInterfaceStyle.light), (.system, .unspecified)] {
            environment.setAppearance(appearance)
            try await waitForImportUI { window.overrideUserInterfaceStyle == style }
        }
        let readerSettings = try await repository.fetchReaderSettings()
        XCTAssertEqual(readerSettings.theme, .paper)
    }

    @MainActor
    func testDrawerPagePushUsesSingleNavigationAndPreservesBarOnReturn() async throws {
        let widths: [CGFloat] = [375, 812]
        let sides: [CGFloat] = [-1, 1]
        for width in widths {
            for side in sides {
                let state = LibraryDrawerNavigationTestState()
                let root = UIHostingController(rootView: LibraryDrawerNavigationTestPage(state: state, offset: side * 280))
                let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: 812))
                window.rootViewController = root
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                func descendants(_ controller: UIViewController) -> [UIViewController] {
                    [controller] + controller.children.flatMap { descendants($0) }
                }
                try await waitForImportUI {
                    let controllers = descendants(root).compactMap { $0 as? UINavigationController }
                    return controllers.count == 1 && controllers.first?.isNavigationBarHidden == false
                        && abs((controllers.first?.navigationBar.transform.tx ?? 0) - side * 280) < 1
                        && state.navigationBarHeight > 0
                }
                let navigations = descendants(root).compactMap { $0 as? UINavigationController }
                let outer = try XCTUnwrap(navigations.first)
                XCTAssertFalse(outer.isNavigationBarHidden, "侧栏不能通过切换导航栏显隐实现")
                XCTAssertEqual(outer.navigationBar.transform.tx, side * 280, accuracy: 1)
                XCTAssertEqual(state.navigationBarHeight, outer.navigationBar.bounds.height, accuracy: 0.5,
                               "菜单顶部留白必须获取实际导航栏高度")
                XCTAssertTrue(state.drawerIsOpen)
                XCTAssertEqual(state.coveredCount, 0)
                state.isActive = true
                XCTAssertTrue(state.drawerIsOpen, "点击跳转不能先收回侧栏露出书架")
                try await waitForImportUI {
                    outer.viewControllers.count == 2 && outer.transitionCoordinator == nil && state.coveredCount == 1
                }
                XCTAssertEqual(descendants(root).compactMap { $0 as? UINavigationController }.count, 1,
                               "书架与子页面必须共用同一条原生导航栏")
                XCTAssertFalse(state.drawerIsOpen)
                XCTAssertFalse(outer.isNavigationBarHidden)
                XCTAssertLessThan(outer.navigationBar.bounds.height, CGFloat(80), "导航栏实际布局应保持小标题高度")
                let page = try XCTUnwrap(outer.topViewController)
                page.view.layoutIfNeeded()
                let frame = page.view.convert(page.view.bounds, to: window)
                XCTAssertEqual(frame.minX, window.bounds.minX, accuracy: 1)
                XCTAssertEqual(frame.width, window.bounds.width, accuracy: 1, "目标页应覆盖完整窗口，不受侧栏偏移影响")
                let barFrame = outer.navigationBar.convert(outer.navigationBar.bounds, to: window)
                let transitions = try XCTUnwrap(outer.delegate as? LibraryNavigationTransitions)
                XCTAssertFalse(transitions.navigationController(outer, animationControllerFor: .pop,
                                                                from: page, to: outer.viewControllers[0]) is LibraryDrawerPagePushAnimator,
                               "左右菜单进入的页面都不能接管系统返回转场")
                XCTAssertTrue(outer.interactivePopGestureRecognizer?.isEnabled == true)
                let gesture = try XCTUnwrap(outer.interactivePopGestureRecognizer)
                XCTAssertTrue(gesture.delegate?.gestureRecognizerShouldBegin?(gesture) == true,
                              "左右菜单进入后不仅要启用手势，还必须允许系统边缘返回启动")
                let extraRightEdges = outer.view.gestureRecognizers?.compactMap { $0 as? UIScreenEdgePanGestureRecognizer }
                    .filter { $0.edges == .right } ?? []
                XCTAssertTrue(extraRightEdges.isEmpty, "不能给右菜单增加右侧返回手势")
                outer.popViewController(animated: true)
                try await waitForImportUI { outer.viewControllers.count == 1 && outer.transitionCoordinator == nil && !state.isActive }
                XCTAssertEqual(outer.navigationBar.convert(outer.navigationBar.bounds, to: window), barFrame,
                               "返回时导航栏保持原位，由 UIKit 处理标题淡入淡出")
                XCTAssertFalse(outer.isNavigationBarHidden)
                XCTAssertFalse(state.drawerIsOpen, "返回书架不能重新弹出原侧栏")
                XCTAssertFalse(state.isActive)
            }
        }
    }

    @MainActor
    func testDrawerNavigationBarAndContentShareEveryAnimationSample() async throws {
        let state = LibraryDrawerNavigationTestState()
        state.drawerIsOpen = false
        let root = UIHostingController(rootView: LibraryDrawerNavigationTestPage(state: state, offset: 280))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func descendants(_ controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap { descendants($0) }
        }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        try await waitForImportUI { state.navigationBarHeight > 0 }
        let navigation = try XCTUnwrap(descendants(root).compactMap { $0 as? UINavigationController }.first)
        let marker = try XCTUnwrap(views(root.view).first { $0.accessibilityIdentifier == "drawer-frame-marker" })
        let baseX = marker.convert(marker.bounds, to: window).minX
        var intermediateSamples = 0
        for opens in [true, false] {
            withAnimation(.linear(duration: 0.4)) { state.drawerIsOpen = opens }
            for _ in 0..<50 {
                try await Task.sleep(nanoseconds: 10_000_000)
                root.view.layoutIfNeeded()
                let bodyOffset = marker.convert(marker.bounds, to: window).minX - baseX
                let barOffset = navigation.navigationBar.transform.tx
                XCTAssertEqual(bodyOffset, barOffset, accuracy: 2, "正文与导航栏必须使用同一帧的位移，不能各自计算弹簧")
                if bodyOffset > 5 && bodyOffset < 275 { intermediateSamples += 1 }
            }
        }
        XCTAssertGreaterThan(intermediateSamples, 0, "必须检查动画中间帧，不能只比较终点")
    }

    @MainActor
    func testMenuPagePushMovesSourceNavigationBarWithShelfOnBothSides() async throws {
        let sides: [CGFloat] = [1, -1]
        for side in sides {
            let state = LibraryDrawerNavigationTestState()
            let root = UIHostingController(rootView: LibraryDrawerNavigationTestPage(state: state, offset: side * 280))
            let window = makeTestWindow(frame: UIScreen.main.bounds)
            window.rootViewController = root
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            func descendants(_ controller: UIViewController) -> [UIViewController] {
                [controller] + controller.children.flatMap { descendants($0) }
            }
            func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
            try await waitForImportUI { state.navigationBarHeight > 0 }
            let navigation = try XCTUnwrap(descendants(root).compactMap { $0 as? UINavigationController }.first)
            let source = try XCTUnwrap(navigation.topViewController)
            let marker = try XCTUnwrap(views(source.view).first { $0.accessibilityIdentifier == "drawer-frame-marker" })
            let markerStart = marker.convert(marker.bounds, to: source.view).minX
            state.isActive = true
            try await waitForImportUI {
                navigation.view.subviews.contains { $0.accessibilityIdentifier == "drawer-push-source-bar" }
            }
            let sourceBar = try XCTUnwrap(navigation.view.subviews.first { $0.accessibilityIdentifier == "drawer-push-source-bar" })
            var samples = 0
            // 直接比较同一转场内两层的呈现变换，覆盖进入页面的中间帧，而非侧栏开合。
            for _ in 0..<40 {
                try await Task.sleep(nanoseconds: 5_000_000)
                if navigation.transitionCoordinator == nil { break }
                guard let bodyLayer = source.view.layer.presentation(), let barLayer = sourceBar.layer.presentation() else { continue }
                XCTAssertEqual(bodyLayer.transform.m41, barLayer.transform.m41, accuracy: 2,
                               "离场书架和离场导航栏必须同方向、同速度")
                XCTAssertEqual(navigation.navigationBar.transform.tx, 0, accuracy: 0.5,
                               "目标栏应留在原位淡入，不能继续单独回中")
                XCTAssertEqual(marker.convert(marker.bounds, to: source.view).minX, markerStart, accuracy: 1,
                               "push 期间不能先复位底层侧栏")
                if abs(bodyLayer.transform.m41) > 2 { samples += 1 }
            }
            try await waitForImportUI { navigation.transitionCoordinator == nil && !state.drawerIsOpen }
            if !UIAccessibility.isReduceMotionEnabled { XCTAssertGreaterThan(samples, 0) }
            XCTAssertNil(sourceBar.superview, "完成后必须移除转场快照")
            XCTAssertEqual(navigation.navigationBar.alpha, 1, accuracy: 0.01)
            XCTAssertTrue(navigation.interactivePopGestureRecognizer?.isEnabled == true)
        }
    }

    @MainActor
    func testLeftSidebarButtonBackgroundDoesNotPaintTopSafeArea() async throws {
        let root = UIHostingController(rootView: LibrarySidebarView(settings: .default))
        root.additionalSafeAreaInsets.top = 44
        root.view.backgroundColor = .black
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        root.view.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        root.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: root.view.bounds).image { context in
            root.view.layer.render(in: context.cgContext)
        }
        let cgImage = try XCTUnwrap(image.cgImage)
        // 取最近阅读按钮上方、位于安全区内的像素；旧背景会将这里涂成按钮的深灰色。
        let point = CGPoint(x: root.view.bounds.midX, y: root.view.safeAreaInsets.top - 12)
        let pixel = try XCTUnwrap(cgImage.cropping(to: CGRect(x: point.x * image.scale, y: point.y * image.scale, width: 1, height: 1)))
        var rgba = [UInt8](repeating: 0, count: 4)
        try rgba.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                                 bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        XCTAssertLessThan(rgba[0], 5)
        XCTAssertLessThan(rgba[1], 5)
        XCTAssertLessThan(rgba[2], 5)
    }

    @MainActor
    func testRightMenuChangesPushOnlyAndPreservesSystemPop() async throws {
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        let transitions = LibraryNavigationTransitions()
        transitions.install(on: navigation, root: root)
        transitions.opensFromLeft = true
        transitions.rootDrawerOffset = -280
        navigation.navigationBar.transform = CGAffineTransform(translationX: -280, y: 0)
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { navigation.delegate = nil; window.isHidden = true; window.rootViewController = nil }
        let first = UIViewController()
        let animator = try XCTUnwrap(transitions.navigationController(navigation, animationControllerFor: .push, from: root, to: first) as? LibraryDrawerPagePushAnimator)
        XCTAssertTrue(animator.opensFromLeft)
        // 方向由转场对象核对；等待可靠的落地状态，不能把短暂的呈现层帧当作导航完成条件。
        // 同文件的双侧 push 中间帧用例单独验证导航栏与正文的运动一致性。
        navigation.pushViewController(first, animated: true)
        try await waitForImportUI { navigation.topViewController === first && navigation.transitionCoordinator == nil }
        transitions.rootDrawerOffset = 0
        let systemPopGesture = try XCTUnwrap(navigation.interactivePopGestureRecognizer)
        XCTAssertTrue(systemPopGesture.isEnabled)
        XCTAssertNil(transitions.navigationController(navigation, animationControllerFor: .pop, from: first, to: root),
                     "从左侧进入只改变 push，pop 必须继续交给系统")
        let nested = UIViewController()
        XCTAssertNil(transitions.navigationController(navigation, animationControllerFor: .push, from: first, to: nested),
                     "右侧首层页面的二级页面应继续使用系统转场")
        navigation.pushViewController(nested, animated: true)
        try await waitForImportUI { navigation.topViewController === nested && navigation.transitionCoordinator == nil }
        XCTAssertTrue(navigation.interactivePopGestureRecognizer?.isEnabled == true)
        navigation.popViewController(animated: true)
        try await waitForImportUI { navigation.topViewController === first && navigation.transitionCoordinator == nil }
        XCTAssertTrue(navigation.interactivePopGestureRecognizer === systemPopGesture)
        XCTAssertTrue(systemPopGesture.isEnabled)
        XCTAssertNil(transitions.navigationController(navigation, animationControllerFor: .pop, from: first, to: root))
    }

    @MainActor
    func testLibraryEdgeSwipeGateRecoversAfterCancelledReturn() async throws {
        final class AppearanceTrackingViewController: UIViewController {
            var hasAppeared = false

            override func viewDidAppear(_ animated: Bool) {
                super.viewDidAppear(animated)
                hasAppeared = true
            }
        }
        let root = AppearanceTrackingViewController()
        let navigation = UINavigationController(rootViewController: root)
        let driver = ReaderAuxiliaryReturnTestDriver()
        navigation.delegate = driver
        let transitions = LibraryNavigationTransitions()
        transitions.install(on: navigation, root: root)
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { navigation.delegate = nil; window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { root.hasAppeared }
        let page = UIViewController()
        navigation.pushViewController(page, animated: true)
        try await waitForImportUI { navigation.topViewController === page && navigation.transitionCoordinator == nil }
        let gesture = try XCTUnwrap(navigation.interactivePopGestureRecognizer)
        XCTAssertTrue(gesture.delegate?.gestureRecognizerShouldBegin?(gesture) == true)
        for cancelled in [true, false] {
            driver.interaction = UIPercentDrivenInteractiveTransition()
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
            XCTAssertFalse(transitions.gestureRecognizerShouldBegin(gesture), "转场中不能重复启动返回")
            driver.interaction?.update(0.3)
            if cancelled { driver.interaction?.cancel() }
            else { driver.interaction?.finish() }
            try await waitForImportUI { navigation.transitionCoordinator == nil }
            driver.interaction = nil
            XCTAssertTrue(navigation.topViewController === (cancelled ? page : root))
            XCTAssertEqual(transitions.gestureRecognizerShouldBegin(gesture), cancelled)
            if cancelled {
                XCTAssertTrue(gesture.delegate === transitions, "取消返回后必须能重新侧滑")
            }
        }
    }

    @MainActor
    func testReaderMenuTopDoesNotFollowAddedNavigationSafeArea() throws {
        let controller = UIViewController()
        controller.extendedLayoutIncludesOpaqueBars = true
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let menu = ReaderV2MenuView(frame: controller.view.bounds)
        menu.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.view.addSubview(menu)
        menu.setMenuVisible(true, animated: false)
        controller.view.layoutIfNeeded()
        menu.layoutIfNeeded()
        let top = menu.closeButton.convert(menu.closeButton.bounds, to: window).minY
        controller.additionalSafeAreaInsets.top = 60
        controller.view.layoutIfNeeded()
        menu.layoutIfNeeded()
        XCTAssertEqual(menu.closeButton.convert(menu.closeButton.bounds, to: window).minY, top, accuracy: 1,
                       "导航栏新增的安全区不应改变阅读菜单顶部按钮的位置")
        controller.additionalSafeAreaInsets.top = 0
        controller.view.layoutIfNeeded()
        menu.layoutIfNeeded()
        XCTAssertEqual(menu.closeButton.convert(menu.closeButton.bounds, to: window).minY, top, accuracy: 1)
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

    func testTextDecoderRecognizesUTF32BeforeUTF16AndLimitsDamagedUTF8() throws {
        let decoder = TXTTextDecoder()
        let little = Data([0xFF, 0xFE, 0, 0, 0xE0, 0x7A, 0, 0, 0, 0xF6, 1, 0])
        let big = Data([0, 0, 0xFE, 0xFF, 0, 0, 0x7A, 0xE0, 0, 1, 0xF6, 0])
        XCTAssertEqual(try decoder.decode(little), .init(text: "章😀", encodingName: "utf-32le"))
        XCTAssertEqual(try decoder.decode(big), .init(text: "章😀", encodingName: "utf-32be"))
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
        XCTAssertEqual(try decoder.decode(littleEndian), .init(text: expected, encodingName: "utf-16le"))
        XCTAssertEqual(try decoder.decode(bigEndian), .init(text: expected, encodingName: "utf-16be"))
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
        try await repository.saveLibrarySettings(LibrarySettings(viewMode: .list))
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        _ = try await service.importBook(from: source)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let root = UIHostingController(rootView: LibraryView().environmentObject(environment))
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
        environment.receivedDocument()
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
        let preview = ImportBookPreview(sourceURL: source, fileName: source.lastPathComponent, title: "测试", author: nil, intro: nil)
        let internalRoot = UIHostingController(rootView: NativeLibraryReturnTestPage(state: state, screen: AnyView(
            ImportBookEditPage(preview: preview, importService: service, repository: repository,
                               onImported: {}, onOpenExistingBook: { _ in })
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
        let observer = NotificationCenter.default.addObserver(forName: .localTextBookSelected, object: nil, queue: .main) {
            selection = $0.object as? LocalTextBookSelection
        }
        defer { NotificationCenter.default.removeObserver(observer) }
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

    @MainActor
    private func importNavigation(in root: UIViewController) -> UINavigationController? {
        if let navigation = root as? UINavigationController { return navigation }
        return root.children.compactMap { importNavigation(in: $0) }.first
    }

    @MainActor
    private func importAction(in navigation: UINavigationController) -> NSObject? {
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
    private func makeLocalImportDelegate() throws -> (AppDelegate, URL) {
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

    private func makeDeliveredInboxFile(name: String, contents: Data) throws -> URL {
        let inbox = try XCTUnwrap(FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first)
            .appendingPathComponent("Inbox", isDirectory: true)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        let url = inbox.appendingPathComponent("test-\(UUID().uuidString)-\(name)")
        try contents.write(to: url)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    @MainActor
    private func waitForImportUI(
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
        let delegate = try XCTUnwrap(UIApplication.shared.delegate as? AppDelegate)
        XCTAssertNotNil(delegate.window?.rootViewController)
        XCTAssertTrue(delegate.responds(to: NSSelectorFromString("application:openURL:options:")))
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
            XCTAssertTrue(delegate.application(UIApplication.shared, open: source))
            XCTAssertNil(window.rootViewController?.presentedViewController, "系统回调不能同步弹窗，应先延迟")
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
    func testGroupedLibraryScreensRenderWithoutEstimatedHeightClipping() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let snapshot = StorageUsageSnapshot(
            categories: [
                StorageUsageCategory(kind: .txt, bytes: 0),
                StorageUsageCategory(kind: .database, bytes: 705 * 1024),
                StorageUsageCategory(kind: .temporaryExport, bytes: 0),
                StorageUsageCategory(kind: .indexCache, bytes: 0),
                StorageUsageCategory(kind: .other, bytes: 0)
            ], books: [], groups: []
        )
        let rankedBooks = ["剑来", "诡秘之主", "凡人修仙传", "雪中悍刀行"].map { title in
            var book = makeBookFixture().book
            book.title = title
            return book
        }
        let rankedState = RandomPickerState(drawCounts: Dictionary(uniqueKeysWithValues:
            zip(rankedBooks, [28, 21, 16, 12]).map { ($0.0.id, $0.1) }
        ))
        let readerModel = GlobalReaderSettingsModel(repository: repository)
        await readerModel.load()
        let customReaderModel = GlobalReaderSettingsModel(repository: repository)
        await customReaderModel.load()
        var customSettings = customReaderModel.settings
        customSettings.layoutPreset = .custom
        customReaderModel.change(customSettings)
        await customReaderModel.waitForPendingSaves()
        let screens: [(String, AnyView)] = [
            ("global_reader_settings", AnyView(GlobalReaderSettingsPage(repository: repository))),
            ("reader_page_mode", AnyView(ReaderSettingsChoicePage(title: "reader.settings.pageTurn", selection: .constant(ReaderSettings.PageMode.paged), titleForValue: { $0.readerV2Title }))),
            ("reader_theme", AnyView(ReaderSettingsChoicePage(title: "reader.settings.theme", selection: .constant(ReaderSettings.Theme.paper), titleForValue: { $0.readerV2Title }))),
            ("reader_layout_presets", AnyView(GlobalReaderLayoutPage(model: readerModel))),
            ("reader_layout_custom", AnyView(GlobalReaderLayoutPage(model: customReaderModel))),
            ("view_mode_list", AnyView(SettingsViewModePage(selection: .constant(.list)))),
            ("view_mode_grid", AnyView(SettingsViewModePage(selection: .constant(.grid)))),
            ("about", AnyView(SettingsAboutPage())),
            ("random_picker_stats", AnyView(RandomPickerStatsPage(
                books: rankedBooks, pickerState: rankedState, onOpenBook: { _ in }
            ))),
            ("settings", AnyView(LibrarySettingsPage(
                repository: repository, fileStore: fixture.fileStore, settings: .default,
                onOpenBook: { _ in }, onLibraryChanged: {}, onChange: { _ in }
            ))),
            ("tag_picker_empty", AnyView(BookTagPickerPage(repository: repository, selectedTagIDs: .constant([])))),
            ("storage_empty", AnyView(StorageBookManagementCard(
                repository: repository, fileStore: fixture.fileStore, snapshot: snapshot, sort: .constant(.size), filter: .constant(.all),
                onOpenBook: { _ in }, onDeleteBook: { _ in }
            ).navigationTitle("storage.title"))),
            ("import", AnyView(ImportBookEditPage(
                preview: ImportBookPreview(sourceURL: fixture.fileStore.contentURL(for: fixture.book.id),
                                           fileName: "测试书籍.txt", title: "测试书籍", author: "作者", intro: "简介"),
                importService: service, repository: repository, onImported: {}, onOpenExistingBook: { _ in }
            ))),
            ("sort_options", AnyView(LibraryGroupedList {
                Section {
                    Button {} label: {
                        HStack { Text("导入时间"); Spacer() }.foregroundColor(.primary)
                    }.libraryGroupedRow()
                    Button {} label: {
                        HStack { Text("最近阅读").foregroundColor(.primary); Spacer(); Image(systemName: "checkmark") }
                    }.libraryGroupedRow()
                }
            }.navigationTitle("书架排序")))
        ]
        let variants: [(String, CGSize, UIUserInterfaceStyle, ContentSizeCategory)] = [
            ("portrait", CGSize(width: 390, height: 844), .light, .large),
            ("small_dark_large_text", CGSize(width: 375, height: 667), .dark, .accessibilityExtraExtraExtraLarge),
            ("landscape", CGSize(width: 667, height: 375), .light, .large)
        ]
        func descendants(of view: UIView) -> [UIView] {
            [view] + view.subviews.flatMap { descendants(of: $0) }
        }
        for (name, content) in screens {
            for (variant, size, style, textSize) in variants {
                let root = NavigationView { content.navigationBarTitleDisplayMode(.inline) }.navigationViewStyle(.stack)
                    .environment(\.sizeCategory, textSize)
                    .environment(\.locale, Locale(identifier: "zh_Hans"))
                let controller = UIHostingController(rootView: root)
                controller.overrideUserInterfaceStyle = style
                let window = makeTestWindow(frame: CGRect(origin: .zero, size: size))
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.frame = window.bounds
                controller.view.setNeedsLayout()
                controller.view.layoutIfNeeded()
                try await Task.sleep(nanoseconds: 350_000_000)
                controller.view.layoutIfNeeded()
                let scrolls = descendants(of: controller.view).compactMap { $0 as? UIScrollView }
                XCTAssertTrue(scrolls.contains { $0.bounds.height > 0 && $0.contentSize.height > 0 }, "\(name)-\(variant)没有列表内容")
                let renderer = UIGraphicsImageRenderer(bounds: window.bounds)
                let screenshot = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                let attachment = XCTAttachment(image: screenshot)
                attachment.name = "library_\(name)_\(variant)"
                attachment.lifetime = .keepAlways
                add(attachment)
                if let scroll = scrolls.max(by: { $0.contentSize.height < $1.contentSize.height }) {
                    // 系统列表滚动后会修正预估行高，重复定位末行以覆盖真实底部。
                    for _ in 0..<4 {
                        if let collection = scroll as? UICollectionView,
                           let section = (0..<collection.numberOfSections).last(where: { collection.numberOfItems(inSection: $0) > 0 }) {
                            collection.scrollToItem(at: IndexPath(item: collection.numberOfItems(inSection: section) - 1, section: section),
                                                    at: .bottom, animated: false)
                        } else if let table = scroll as? UITableView,
                                  let section = (0..<table.numberOfSections).last(where: { table.numberOfRows(inSection: $0) > 0 }) {
                            table.scrollToRow(at: IndexPath(row: table.numberOfRows(inSection: section) - 1, section: section),
                                              at: .bottom, animated: false)
                        }
                        try await Task.sleep(nanoseconds: 100_000_000)
                        window.layoutIfNeeded()
                    }
                    if let collection = scroll as? UICollectionView,
                       let section = (0..<collection.numberOfSections).last(where: { collection.numberOfItems(inSection: $0) > 0 }) {
                        let last = IndexPath(item: collection.numberOfItems(inSection: section) - 1, section: section)
                        XCTAssertTrue(collection.indexPathsForVisibleItems.contains(last), "\(name)-\(variant)末行不可见")
                    } else if let table = scroll as? UITableView,
                              let section = (0..<table.numberOfSections).last(where: { table.numberOfRows(inSection: $0) > 0 }) {
                        let last = IndexPath(row: table.numberOfRows(inSection: section) - 1, section: section)
                        XCTAssertTrue(table.indexPathsForVisibleRows?.contains(last) == true, "\(name)-\(variant)末行不可见")
                    }
                    let bottom = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
                    let bottomAttachment = XCTAttachment(image: bottom)
                    bottomAttachment.name = "library_\(name)_\(variant)_bottom"
                    bottomAttachment.lifetime = .keepAlways
                    add(bottomAttachment)
                }
                window.isHidden = true
                window.rootViewController = nil
            }
        }
    }

    @MainActor
    func testNativeTextPromptValidatesInputAndUpdatesDraft() async throws {
        var draft = ""
        let prompt = LibraryTextPrompt(
            titleKey: "tags.new", messageKey: "tags.name.message",
            text: Binding(get: { draft }, set: { draft = $0 }), placeholder: "标签名",
            confirmAction: {}, cancelAction: {}
        )
        let coordinator = LibraryTextPrompt.Coordinator(parent: prompt)
        let controller = LibraryTextPrompt.Controller()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { controller.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        coordinator.present(from: controller)
        let alert = try XCTUnwrap(controller.presentedViewController as? UIAlertController)
        XCTAssertEqual(alert.preferredStyle, .alert)
        let save = try XCTUnwrap(alert.actions.last)
        XCTAssertFalse(save.isEnabled)
        let field = try XCTUnwrap(alert.textFields?.first)
        field.text = "   "
        field.sendActions(for: .editingChanged)
        XCTAssertFalse(save.isEnabled)
        field.text = "新标签"
        field.sendActions(for: .editingChanged)
        XCTAssertTrue(save.isEnabled)
        XCTAssertEqual(draft, "新标签")
        coordinator.present(from: controller)
        XCTAssertTrue(controller.presentedViewController === alert)
    }

    @MainActor
    func testNativeTextPromptConfirmsThenClearsWithoutPresentedAlert() async {
        var draft = "新标签"
        var events: [String] = []
        let completed = expectation(description: "保存并清理名称输入状态")
        let prompt = LibraryTextPrompt(
            titleKey: "tags.new", messageKey: "tags.name.message",
            text: Binding(get: { draft }, set: { draft = $0 }), placeholder: "标签名",
            confirmAction: { events.append("保存:" + draft) },
            cancelAction: { draft = ""; events.append("清理"); completed.fulfill() }
        )
        let coordinator = LibraryTextPrompt.Coordinator(parent: prompt)
        // 没有任何弹窗可供 dismiss 时，也必须执行保存，再清理草稿。
        coordinator.confirm()
        XCTAssertTrue(events.isEmpty)
        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(events, ["保存:新标签", "清理"])
        XCTAssertEqual(draft, "")
    }

    @MainActor
    func testEmptyTagsPageKeepsWordCloudCardInsteadOfReplacingEntirePage() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let host = UIHostingController(rootView: LibraryTagsPage(repository: repository, sortOrder: .importedAt, onOpenBook: { _ in }))
        let navigation = UINavigationController(rootViewController: host)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        @MainActor func clouds(_ view: UIView) -> [TagWordCloudUIKitView] {
            (view as? TagWordCloudUIKitView).map { [$0] } ?? view.subviews.flatMap { clouds($0) }
        }
        try await waitForImportUI {
            navigation.view.layoutIfNeeded()
            host.view.layoutIfNeeded()
            guard let cloud = clouds(host.view).first else { return false }
            return abs(cloud.bounds.height - 200) < 0.5 && cloud.bounds.width > 0
        }
        let cloud = try XCTUnwrap(clouds(host.view).first)
        @MainActor func descendantsForTags(_ view: UIView) -> [UIView] {
            [view] + view.subviews.flatMap { descendantsForTags($0) }
        }
        let table = try XCTUnwrap(descendantsForTags(host.view).compactMap { $0 as? UITableView }.first)
        XCTAssertGreaterThan(table.rectForRow(at: IndexPath(row: 0, section: 0)).minY, 1,
            "词云卡片上方保留系统分组列表的默认留白")
        XCTAssertTrue(cloud.subviews.compactMap { $0 as? UILabel }.isEmpty, "空标签提示保留在词云内部，空态不创建文字标签")
        XCTAssertEqual(navigation.viewControllers.count, 1)
        let frame = cloud.frame
        let tag = BookTag(id: UUID(), name: "第一个标签", createdAt: Date())
        cloud.configure(tagUsages: [BookTagUsage(tag: tag, bookCount: 0)], onSelect: { _ in })
        cloud.layoutIfNeeded()
        XCTAssertEqual(cloud.frame, frame, "词云增删只更新内部文字，不移动卡片")
        cloud.configure(tagUsages: [], onSelect: { _ in })
        cloud.layoutIfNeeded()
        XCTAssertEqual(cloud.frame, frame)
        XCTAssertTrue(cloud.subviews.compactMap { $0 as? UILabel }.isEmpty)
    }

    @MainActor
    func testTagInitialLoadingOnlyShowsSpinnerAndKeepsErrorAndEmptyStatesSeparate() async throws {
        let controller = LibraryTagsTableController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        @MainActor func render(loaded: Bool, loading: Bool, error: String? = nil) {
            controller.render(LibraryTagsTable(tagUsages: [], hasLoadedData: loaded, isLoading: loading,
                isSaving: false, loadError: error, onSelect: { _ in }, onCreate: {}, onRename: { _ in },
                onDelete: { _ in }, onRetry: {}))
            controller.tableView.layoutIfNeeded()
        }
        @MainActor func descendants(_ view: UIView) -> [UIView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        render(loaded: false, loading: true)
        try await waitForImportUI { controller.tableView.cellForRow(at: IndexPath(row: 0, section: 0)) != nil }
        let stack = try XCTUnwrap(descendants(controller.view).compactMap { $0 as? UIStackView }.first)
        let visible = stack.arrangedSubviews.filter { !$0.isHidden }
        let spinner = try XCTUnwrap(visible.first as? UIActivityIndicatorView)
        XCTAssertEqual(visible.count, 1)
        XCTAssertTrue(spinner.isAnimating)
        let label = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UILabel }.first)
        XCTAssertNotEqual(label.text, NSLocalizedString("import.progress.message", comment: ""))
        render(loaded: false, loading: false, error: "无法读取标签")
        XCTAssertFalse(label.isHidden)
        XCTAssertEqual(label.text, "无法读取标签")
        XCTAssertFalse(spinner.isAnimating)
        XCTAssertTrue(stack.arrangedSubviews.compactMap { $0 as? UIImageView }.allSatisfy(\.isHidden))
        render(loaded: false, loading: true, error: "无法读取标签")
        XCTAssertEqual(stack.arrangedSubviews.filter { !$0.isHidden }, [spinner], "重试期间只显示转圈")
        XCTAssertTrue(spinner.isAnimating)
        render(loaded: true, loading: false)
        XCTAssertEqual(label.text, NSLocalizedString("tags.empty.message", comment: ""))
        XCTAssertFalse(label.isHidden)
        XCTAssertFalse(spinner.isAnimating)
    }

    @MainActor
    func testNativeTagRowsAndCloudKeepCardInPlaceAcrossFirstInsertAndLastDelete() async throws {
        let controller = LibraryTagsTableController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        @MainActor func render(_ usages: [BookTagUsage]) {
            controller.render(LibraryTagsTable(tagUsages: usages, hasLoadedData: true, isLoading: false,
                isSaving: false, loadError: nil, onSelect: { _ in }, onCreate: {}, onRename: { _ in },
                onDelete: { _ in }, onRetry: {}))
        }
        render([])
        let table = try XCTUnwrap(controller.tableView)
        try await waitForImportUI { table.numberOfSections == 2 }
        table.layoutIfNeeded()
        let cloudCell = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 0, section: 0)))
        let cloud = try XCTUnwrap(cloudCell.contentView.subviews.compactMap { $0 as? TagWordCloudUIKitView }.first)
        let frame = cloud.frame
        let usage = BookTagUsage(tag: BookTag(id: UUID(), name: "第一个标签", createdAt: Date()), bookCount: 0)
        render([usage])
        let label = try XCTUnwrap(cloud.subviews.compactMap { $0 as? UILabel }.first)
        XCTAssertEqual(label.frame.midX, cloud.bounds.midX, accuracy: 1)
        XCTAssertEqual(label.frame.midY, cloud.bounds.midY, accuracy: 1)
        XCTAssertFalse(label.layer.animationKeys()?.contains { $0.contains("position") || $0.contains("bounds") } == true,
            "新文字不能从左上角做frame插值")
        try await waitForImportUI { table.numberOfRows(inSection: 1) == 1 }
        let settled = expectation(description: "等待标签行淡入完成")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { settled.fulfill() }
        await fulfillment(of: [settled], timeout: 2)
        let header = try XCTUnwrap(table.headerView(forSection: 1) as? LibraryTagsSectionHeader)
        XCTAssertEqual(header.titleLabel.alpha, 1)
        XCTAssertFalse(header.accessibilityElementsHidden)
        render([])
        XCTAssertEqual(header.titleLabel.alpha, 0, "标题须在删除开始时淡出，不能等行删除完成后再开始")
        XCTAssertTrue(header.accessibilityElementsHidden)
        try await waitForImportUI { table.numberOfRows(inSection: 1) == 0 }
        let faded = expectation(description: "检查系统删行结束后标题保持隐藏")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { faded.fulfill() }
        await fulfillment(of: [faded], timeout: 2)
        table.layoutIfNeeded()
        let emptyHeader = try XCTUnwrap(table.headerView(forSection: 1) as? LibraryTagsSectionHeader)
        XCTAssertEqual(emptyHeader.titleLabel.alpha, 0, "不能仅在删除开始时短暂写入 alpha")
        XCTAssertTrue(emptyHeader.accessibilityElementsHidden)
        render([usage])
        try await waitForImportUI { table.numberOfRows(inSection: 1) == 1 }
        XCTAssertEqual(header.titleLabel.alpha, 1)
        XCTAssertFalse(header.accessibilityElementsHidden)
        render([])
        try await waitForImportUI { table.numberOfRows(inSection: 1) == 0 }
        XCTAssertTrue(table.cellForRow(at: IndexPath(row: 0, section: 0)) === cloudCell)
        XCTAssertEqual(cloud.frame, frame)
        XCTAssertFalse(cloud.emptyContentView?.isHidden ?? true)
    }

    @MainActor
    func testTagCreationDuringOldSnapshotLoadQueuesRefreshAndBlocksDuplicateCreation() async throws {
        let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let snapshotGate = ModuleReviewGate()
        let createGate = ModuleReviewGate()
        addTeardownBlock { await snapshotGate.release(); await createGate.release() }
        let repository = ModuleReviewRepository(base: base, tagCatalogSnapshotGate: snapshotGate, tagCreateGate: createGate)
        let actions = BookTagPickerNavigationActions()
        var selected = Set<UUID>()
        var changed = 0
        let host = UIHostingController(rootView: BookTagPickerPage(repository: repository,
            selectedTagIDs: Binding(get: { selected }, set: { selected = $0 }),
            onCatalogChanged: { changed += 1 }, navigationChrome: .system, navigationActions: actions))
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { host.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        try await waitForReviewGate(snapshotGate)
        try await waitForImportUI { actions.beginCreatingTag != nil }
        actions.createTagButtonTapped()
        func presentedAlert(_ controller: UIViewController) -> UIAlertController? {
            if let alert = controller.presentedViewController as? UIAlertController { return alert }
            for child in controller.children { if let alert = presentedAlert(child) { return alert } }
            return nil
        }
        try await waitForImportUI { presentedAlert(host) != nil && presentedAlert(host)?.isBeingPresented == false }
        let alert = try XCTUnwrap(presentedAlert(host))
        let field = try XCTUnwrap(alert.textFields?.first)
        field.text = "并发创建标签"
        field.sendActions(for: .editingChanged)
        let prompt = try XCTUnwrap(field.allTargets.compactMap { $0.base as? LibraryTextPrompt.Coordinator }.first)
        // 直接调用协调器不包含 UIKit 点击 UIAlertAction 时的自动关闭，显式模拟该生命周期。
        alert.dismiss(animated: false)
        prompt.confirm()
        try await waitForReviewGate(createGate)
        XCTAssertTrue(actions.isSaving)
        actions.createTagButtonTapped()
        let attempts = await createGate.entries
        XCTAssertEqual(attempts, 1)
        await createGate.release()
        try await waitForImportUI { !selected.isEmpty }
        XCTAssertEqual(changed, 0, "旧读取尚未返回时不能提前报告目录已刷新")
        XCTAssertTrue(actions.isSaving)
        await snapshotGate.release()
        try await waitForImportUI { changed == 1 && !actions.isSaving }
        let reads = await snapshotGate.entries
        XCTAssertEqual(reads, 2, "旧快照完成后必须补刷一次")
        let tags = try await base.fetchTagsWithUsage()
        XCTAssertEqual(tags.map { $0.tag.name }, ["并发创建标签"])
        try await waitForImportUI { actions.beginCreatingTag != nil }
        actions.createTagButtonTapped()
        try await waitForImportUI { presentedAlert(host) != nil && presentedAlert(host) !== alert }
        XCTAssertEqual(presentedAlert(host)?.textFields?.first?.text, "")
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
        let host = ReaderHost(rootView: ReaderV2HostView(book: fixture.book, fileStore: fixture.fileStore,
            repository: PreviewLibraryRepository(), onClose: { closes += 1 }))
        let shelf = UIViewController()
        let navigation = UINavigationController(rootViewController: shelf)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func hasMountedReader(_ controller: UIViewController) -> Bool {
            if let reader = controller as? ReaderV2ViewController { return reader.viewIfLoaded?.window != nil }
            return controller.children.contains { hasMountedReader($0) }
        }
        navigation.pushViewController(host, animated: false)
        try await waitForImportUI {
            host.view.layoutIfNeeded()
            return host.appearances >= 1 && hasMountedReader(host)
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
            navigation.topViewController === host && host.appearances > appearancesBeforeReturn && hasMountedReader(host)
        }
        navigation.popViewController(animated: false)
        try await waitForImportUI { closes == 1 }
        XCTAssertTrue(navigation.topViewController === shelf)
    }

    @MainActor
    func testEarlyReaderPopAfterDeferredOpenAllowsOpeningAnotherReader() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let book = try await service.importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        // 冻结保护窗口的时钟，验证真正出栈能绕过保护；不能用模拟器加载耗时判断是否覆盖窗口。
        let now = Date(timeIntervalSince1970: 1_000)
        let root = UIHostingController(rootView: LibraryView(viewModel: LibraryViewModel(), navigationDate: { now })
            .environmentObject(environment))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        let animationsEnabled = UIView.areAnimationsEnabled
        UIView.setAnimationsEnabled(false)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { UIView.setAnimationsEnabled(animationsEnabled); window.isHidden = true; window.rootViewController = nil }
        func readers(_ controller: UIViewController) -> [ReaderV2ViewController] {
            (controller as? ReaderV2ViewController).map { [$0] } ?? controller.children.flatMap { readers($0) }
        }
        func hasVisiblePage(_ controller: UIViewController) -> Bool {
            if let page = controller as? ReaderPageViewController,
               page.pageModel != nil, page.viewIfLoaded?.window != nil { return true }
            return controller.children.contains { hasVisiblePage($0) }
        }
        try await waitForImportUI { self.importNavigation(in: root) != nil }
        let navigation = try XCTUnwrap(importNavigation(in: root))
        var delivered = false
        NotificationCenter.default.post(name: .localTextBookSelected, object: LocalTextBookSelection(book: book,
            onOpened: { delivered = true }))
        try await waitForImportUI {
            root.view.layoutIfNeeded()
            return navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil && hasVisiblePage(root)
        }
        XCTAssertTrue(delivered)
        navigation.popViewController(animated: false)
        try await waitForImportUI { navigation.viewControllers.count == 1 && readers(root).isEmpty }
        NotificationCenter.default.post(name: .localTextBookSelected,
            object: LocalTextBookSelection(book: book, onOpened: {}))
        try await waitForImportUI { navigation.viewControllers.count == 2 && !readers(root).isEmpty }
        XCTAssertNil(navigation.presentedViewController)
    }

    @MainActor
    func testExternalImportInvalidatesDelayedReaderOpeningBeforeNavigationPush() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        let book = try await service.importBook(from: source)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        let root = UIHostingController(rootView: LibraryView().environmentObject(environment))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { self.importNavigation(in: root) != nil }
        let preview = try await service.previewImport(from: source)
        var released = false
        NotificationCenter.default.post(name: .localTextBookSelected,
            object: LocalTextBookSelection(book: book, onOpened: { released = true }))
        environment.receivedDocument()
        environment.localTextImport = LocalTextImportRoute(preview: preview,
            onImported: {}, onOpenExistingBook: { _ in }, onRemoved: {})
        try await waitForImportUI { released && self.importNavigation(in: root)?.viewControllers.count == 2 }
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
        let original = try await originalService.importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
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
        var completed = 0
        model.handleBatchImportResult(.success([folder]), importService: service, targetGroupID: target.id) { completed += 1 }
        try await waitForReviewGate(gate)
        XCTAssertTrue(model.isBatchImporting)
        XCTAssertFalse(model.isImporting)
        XCTAssertFalse(model.isBusy)
        XCTAssertTrue(model.showsBatchImportCard)
        model.minimizeBatchImport()
        XCTAssertFalse(model.showsBatchImportCard)
        model.handleBatchImportResult(.success([folder]), importService: service, targetGroupID: nil) { XCTFail("不能同时启动第二批") }
        await model.loadBooks(repository: repository, scope: .all)
        XCTAssertEqual(model.books.count, 2, "导入中仍可刷新书架，已提交书籍应可见")
        model.beginSelection(with: original.id)
        model.moveSelectedBooks(to: moved.id, repository: repository)
        try await waitForImportUI { !model.isMutating }
        XCTAssertEqual(model.books.first { $0.id == original.id }?.groupID, moved.id)
        model.toggleBookPin(original, repository: repository)
        try await waitForImportUI { !model.isMutating }
        XCTAssertNotNil(model.books.first { $0.id == original.id }?.pinnedAt)
        model.setBookFavorite(id: original.id, isFavorite: true, repository: repository)
        try await waitForImportUI { !model.isMutating }
        XCTAssertTrue(model.books.first { $0.id == original.id }?.isFavorite == true)
        XCTAssertTrue(model.prepareImportPreview(from: folder.appendingPathComponent("2.txt"), importService: service, targetGroupID: nil))
        try await waitForImportUI { !model.isImporting }
        XCTAssertNotNil(model.importPreview)
        XCTAssertNotNil(model.batchImportProgress, "单本预览不能清掉批量任务进度")
        model.clearImportPreview()
        model.beginSelection(with: original.id)
        let export = try await model.exportURLs(fileStore: fixture.fileStore)
        defer { try? FileManager.default.removeItem(at: export.directoryURL) }
        XCTAssertEqual(export.urls.count, 1)
        model.deleteBooks(ids: [original.id], repository: repository, fileStore: fixture.fileStore)
        try await waitForImportUI { !model.isMutating }
        XCTAssertFalse(model.books.contains { $0.id == original.id })
        await model.loadBooks(repository: repository, scope: .group(moved.id))
        model.setShelfVisible(false)
        let revision = model.batchRefreshRevision
        await gate.release()
        try await waitForImportUI { !model.isBatchImporting }
        XCTAssertEqual(completed, 1)
        XCTAssertEqual(model.batchImportOutcome?.summary.importedCount, 3)
        XCTAssertNil(model.importErrorMessage, "后台完成不能用 Alert 打断阅读或其他页面")
        XCTAssertFalse(model.showsBatchImportCard)
        XCTAssertEqual(model.batchRefreshRevision, revision, "离开书架后不反复刷新隐藏书架")
        model.setShelfVisible(true)
        XCTAssertGreaterThan(model.batchRefreshRevision, revision)
        await model.loadBooks(repository: repository, scope: model.currentScope)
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
        try await base.saveLibrarySettings(LibrarySettings(viewMode: .list))
        _ = try await ImportService(fileStore: fixture.fileStore, libraryRepository: base)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let hashGate = ModuleReviewGate()
        let insertGate = ModuleReviewGate()
        addTeardownBlock { await hashGate.release(); await insertGate.release() }
        let repository = ModuleReviewRepository(base: base, importInsertGate: insertGate,
            gatedImportFileName: "New.txt", missingHashGate: hashGate)
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let services = AppServices(fileStore: fixture.fileStore, libraryRepository: repository, importService: service)
        let environment = AppEnvironment(bootstrapState: .ready(services), makeServices: { services })
        let model = LibraryViewModel()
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
        model.handleBatchImportResult(.success([folder]), importService: service, targetGroupID: nil) {}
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
        let presenter = LibraryImportAlertPresenter(isPresented: true,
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
        let downloading = LibraryImportAlertPresenter(isPresented: true,
            progress: ImportBatchProgress(phase: .downloading, processedCount: 11, totalCount: 80, currentFileName: name),
            countText: "12/80", statusText: "正在导入", isCancelling: false, outcome: nil,
            onCancel: {}, onMinimize: {}, onDone: {})
        coordinator.parent = downloading
        coordinator.synchronize(from: host)
        XCTAssertEqual(alert.message, lines.joined(separator: "\n"), "下载和导入统一使用书名与计数两行")
    }

    @MainActor
    func testScanningAndImportingShareSameNativeCancelActionAndTint() async throws {
        let host = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        let presenter = LibraryImportAlertPresenter(isPresented: true,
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
            coordinator.parent = LibraryImportAlertPresenter(isPresented: true,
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
            LibraryImportAlertPresenter(isPresented: visible, progress: progress,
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
        let book = makeBookFixture().book
        let cases = [
            ImportBatchSummary(totalCount: 1, importedBooks: [book], duplicateBooks: [], failures: []),
            ImportBatchSummary(totalCount: 1, importedBooks: [], duplicateBooks: [book], failures: []),
            ImportBatchSummary(totalCount: 2, importedBooks: [book], duplicateBooks: [book], failures: [])
        ]
        for outcome in cases.flatMap({ [LibraryBatchImportOutcome(summary: $0), LibraryBatchImportOutcome(summary: $0, wasCancelled: true)] }) {
            let host = UIViewController()
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = host
            window.makeKeyAndVisible()
            XCTAssertFalse(outcome.hasDetails)
            let presenter = LibraryImportAlertPresenter(isPresented: true, progress: nil, countText: nil,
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

    func testEmptyBatchOnlyShowsStandardSummary() {
        let empty = ImportBatchSummary(totalCount: 0, importedBooks: [], duplicateBooks: [], failures: [])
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
        var completed = 0
        var completedFileNames: [String] = []
        let subscription = model.$batchImportProgress.sink { progress in
            if let progress, progress.phase == .importing, progress.processedCount > 0, progress.currentFileName == nil {
                if let name = model.batchImportFileName { completedFileNames.append(name) }
                else { XCTFail("单本处理结束时应保留顶部书名，不能闪回状态提示") }
            }
        }
        defer { subscription.cancel() }
        model.handleBatchImportResult(.success([folder]), importService: service, targetGroupID: nil) { completed += 1 }
        XCTAssertEqual(model.batchImportProgress?.phase, .scanning)
        model.cancelBatchImport()
        XCTAssertFalse(model.showsBatchImportCard)
        XCTAssertNil(model.batchImportProgress, "立即移除顶部状态条")
        model.presentBatchImportCard()
        XCTAssertFalse(model.showsBatchImportCard, "取消扫描后不能被延迟点击重新弹出")
        try await waitForImportUI { !model.isBatchImporting }
        XCTAssertNil(model.batchImportOutcome)
        XCTAssertNil(model.importErrorMessage)
        XCTAssertEqual(completed, 1, "即使没有结果，取消清理结束也必须完成外层回调")
        XCTAssertGreaterThan(model.batchRefreshRevision, 0)
        let books = try await repository.fetchBooks(scope: .all, sortOrder: .importedAt)
        XCTAssertTrue(books.isEmpty)
        model.handleBatchImportResult(.success([folder]), importService: service, targetGroupID: nil) { completed += 1 }
        try await waitForImportUI { !model.isBatchImporting }
        XCTAssertEqual(model.batchImportOutcome?.summary.importedCount, 1)
        XCTAssertEqual(completed, 2)
        XCTAssertEqual(completedFileNames, ["正文.txt"])
        XCTAssertNil(model.batchImportFileName, "整批结束后清理书名，不能串到下一批")
    }

    @MainActor
    func testNativeImportSummaryOpensScrollableDetailsWithEveryFailedName() async throws {
        let failures = (0..<60).map { ImportBatchFailure(fileName: "失败书籍 \($0).txt", errorDescription: $0.isMultiple(of: 2) ? "无法读取文件" : "文件内容为空") }
        let outcome = LibraryBatchImportOutcome(summary: ImportBatchSummary(totalCount: 60,
            importedBooks: [], duplicateBooks: [], failures: failures))
        let host = UIViewController()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        let presenter = LibraryImportAlertPresenter(isPresented: true, progress: nil, countText: nil,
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
        model.handleBatchImportResult(.success([folder]), importService: service, targetGroupID: nil) {}
        try await waitForReviewGate(gate)
        model.batchImportWillResignActive()
        let revision = model.batchRefreshRevision
        await gate.release()
        try await waitForImportUI { !model.isBatchImporting }
        XCTAssertTrue(model.showsBatchImportCard, "控制中心覆盖期间完成也保留正在看的汇总")
        XCTAssertEqual(model.batchRefreshRevision, revision)
        model.resumeBatchImportIfNeeded()
        XCTAssertGreaterThan(model.batchRefreshRevision, revision)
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
        model.handleBatchImportResult(.success([folder]), importService: service, targetGroupID: nil) {}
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
            let repository = ModuleReviewRepository(base: base, importInsertGate: gate,
                gatedImportFileName: "\(completedCount).txt")
            let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            let model = LibraryViewModel()
            await model.loadBooks(repository: repository, scope: .all)
            model.handleBatchImportResult(.success([folder]), importService: service, targetGroupID: nil) {}
            model.minimizeBatchImport()
            try await waitForReviewGate(gate)
            try await waitForImportUI { model.batchRefreshRevision > 0 }
            XCTAssertLessThanOrEqual(model.batchRefreshRevision, completedCount, "刷新通知不得多于实际成功提交数")
            XCTAssertFalse(model.importProgressStatusText.contains("iCloud"))
            XCTAssertTrue(model.isBatchImporting, "不能等整批结束才刷新书架")
            await model.loadBooks(repository: repository, scope: model.currentScope)
            XCTAssertEqual(model.books.count, completedCount)
            model.cancelBatchImport()
            await gate.release()
            try await waitForImportUI { !model.isBatchImporting }
            XCTAssertEqual(model.batchImportOutcome?.summary.importedCount, completedCount)
        }
    }

    @MainActor
    func testBatchExpirationResumesCheckpointAndCancelRetainsCompletedBooks() async throws {
        for cancels in [false, true] {
            let fixture = try makeFileBackedBookFixture()
            let base = GRDBLibraryRepository(database: try AppDatabase.inMemory())
            let folder = fixture.fileStore.applicationSupportURL.appendingPathComponent("BatchInput", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for index in 0..<3 { try Data("第一章\n暂停续导正文 \(index)".utf8).write(to: folder.appendingPathComponent("\(index).txt")) }
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            let repository = ModuleReviewRepository(base: base, importInsertGate: gate, gatedImportFileName: "1.txt")
            let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            let model = LibraryViewModel()
            var completed = 0
            model.handleBatchImportResult(.success([folder]), importService: service, targetGroupID: nil) { completed += 1 }
            try await waitForReviewGate(gate)
            XCTAssertEqual(model.batchImportProgress?.importedCount, 1)
            model.setShelfVisible(false)
            model.batchImportDidEnterBackground()
            if cancels { model.cancelBatchImport() }
            else { model.pauseBatchImportForBackgroundExpiration() }
            await gate.release()
            if !cancels {
                try await waitForImportUI { model.isBatchImportPaused }
                XCTAssertEqual(completed, 0)
                XCTAssertTrue(model.isBatchImporting)
                XCTAssertFalse(model.isBusy)
                XCTAssertEqual(model.batchImportProgress?.processedCount, 1)
                try FileManager.default.removeItem(at: folder.appendingPathComponent("0.txt"))
                try Data("不属于本批队列的文件".utf8).write(to: folder.appendingPathComponent("Later.txt"))
                model.resumeBatchImportIfNeeded()
            }
            try await waitForImportUI { !model.isBatchImporting }
            XCTAssertEqual(completed, 1)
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
    func testCancellingSingleImportDoesNotCancelSharedHashPreparationForBatch() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let base = GRDBLibraryRepository(database: database)
        let initialService = ImportService(fileStore: fixture.fileStore, libraryRepository: base)
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        let original = try await initialService.importBook(from: source)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE books SET contentHash = NULL WHERE id = ?", arguments: [original.id.uuidString])
        }
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let repository = ModuleReviewRepository(base: base, missingHashGate: gate)
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let cancelled = expectation(description: "取消的单本等待及时结束")
        let single = Task {
            do { _ = try await service.findExistingBook(for: source); XCTFail("应取消当前等待") }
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

    @MainActor
    func testScopeSheetReopensAfterDismissalAndIgnoresOldDismissalOrOwnerRemoval() async throws {
        var presented = true
        let sheet = LibrarySelectionSheet(isPresented: Binding(get: { presented }, set: { presented = $0 })) { Text("范围") }
        let coordinator = LibrarySelectionSheet<Text>.Coordinator(parent: sheet)
        let controller = LibraryTextPrompt.Controller()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { coordinator.stop(from: controller); window.isHidden = true; window.rootViewController = nil }
        coordinator.update(from: controller)
        try await waitForImportUI { controller.presentedViewController != nil && controller.presentedViewController?.isBeingPresented == false }
        let first = try XCTUnwrap(controller.presentedViewController)
        let oldPresentation = try XCTUnwrap(first.presentationController)
        presented = false
        coordinator.update(from: controller)
        presented = true
        coordinator.update(from: controller)
        try await waitForImportUI {
            controller.presentedViewController != nil && controller.presentedViewController !== first
                && controller.presentedViewController?.isBeingPresented == false
        }
        let reopened = try XCTUnwrap(controller.presentedViewController)
        coordinator.presentationControllerDidDismiss(oldPresentation)
        XCTAssertTrue(presented)
        XCTAssertTrue(controller.presentedViewController === reopened)
        presented = false
        coordinator.update(from: controller)
        presented = true
        coordinator.update(from: controller)
        coordinator.stop(from: controller)
        try await waitForImportUI { controller.presentedViewController == nil }
        XCTAssertNil(controller.presentedViewController, "所有者离场后不能补弹")
    }

    @MainActor
    func testNativeScopeSheetUsesSystemDetentsAndUpdatesDismissal() throws {
        var isPresented = true
        let sheet = LibrarySelectionSheet(
            isPresented: Binding(get: { isPresented }, set: { isPresented = $0 })
        ) { Text("范围") }
        let coordinator = LibrarySelectionSheet<Text>.Coordinator(parent: sheet)
        let controller = LibraryTextPrompt.Controller()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { controller.dismiss(animated: false); window.isHidden = true; window.rootViewController = nil }
        coordinator.update(from: controller)
        let presented = try XCTUnwrap(controller.presentedViewController)
        let presentation = try XCTUnwrap(presented.sheetPresentationController)
        XCTAssertEqual(presentation.detents.count, 2)
        XCTAssertTrue(presentation.prefersGrabberVisible)
        coordinator.presentationControllerDidDismiss(presentation)
        XCTAssertFalse(isPresented)
    }

    @MainActor
    func testCloudUsesTopFortyTagsAndAdaptsPaletteWithoutRebuilding() throws {
        let cloud = TagWordCloudUIKitView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        let tags = (0..<100).map { index in
            BookTagUsage(tag: BookTag(id: UUID(), name: "标签\(index)", createdAt: Date()), bookCount: index)
        }
        cloud.configure(tagUsages: tags, onSelect: { _ in })
        cloud.layoutIfNeeded()
        let labels = cloud.subviews.compactMap { $0 as? UILabel }
        XCTAssertEqual(labels.count, 40)
        XCTAssertEqual(Set(labels.compactMap(\.text)), Set((60..<100).map { "标签\($0)" }))
        let frames = labels.map(\.frame)
        let identities = labels.map(ObjectIdentifier.init)
        cloud.configure(tagUsages: Array(tags.reversed()), onSelect: { _ in })
        cloud.layoutIfNeeded()
        XCTAssertEqual(cloud.subviews.map(ObjectIdentifier.init), identities)
        XCTAssertEqual(labels.map(\.frame), frames)
        for label in labels {
            var lightR: CGFloat = 0, lightG: CGFloat = 0, lightB: CGFloat = 0, lightA: CGFloat = 0
            var darkR: CGFloat = 0, darkG: CGFloat = 0, darkB: CGFloat = 0, darkA: CGFloat = 0
            label.textColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
                .getRed(&lightR, green: &lightG, blue: &lightB, alpha: &lightA)
            label.textColor.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
                .getRed(&darkR, green: &darkG, blue: &darkB, alpha: &darkA)
            XCTAssertGreaterThan(darkR + darkG + darkB, lightR + lightG + lightB)
        }
    }

    @MainActor
    func testCloudSmallTagCanBeSelectedOutsideTextAndUsesNearestLabel() throws {
        let cloud = TagWordCloudUIKitView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        let tag = BookTagUsage(tag: BookTag(id: UUID(), name: "书", createdAt: Date()), bookCount: 1)
        var activated: UUID?
        cloud.configure(tagUsages: [tag], onSelect: { activated = $0.id })
        cloud.layoutIfNeeded()
        let label = try XCTUnwrap(cloud.subviews.compactMap { $0 as? UILabel }.first)
        let point = CGPoint(x: label.frame.minX - 6, y: label.frame.midY)
        XCTAssertFalse(label.frame.contains(point))
        XCTAssertEqual(cloud.usage(at: point)?.id, tag.id)
        XCTAssertNil(cloud.usage(at: CGPoint(x: 0, y: 0)))
        XCTAssertTrue(label.accessibilityActivate())
        XCTAssertEqual(activated, tag.id)
    }

    @MainActor
    func testTaggedBooksUsesSeparatePersistedGridPreferenceAndExistingShelfViews() async throws {
        let suite = "TagViewMode-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        for grid in [false, true] {
            defaults.set(grid, forKey: "tags.books.grid")
            let tag = BookTag(id: PreviewLibraryRepository.sampleTagID, name: "标签书单", createdAt: Date())
            let page = TaggedBooksPage(tag: tag, repository: PreviewLibraryRepository(), sortOrder: .lastReadAt, onOpenBook: { _ in })
            let host = UIHostingController(rootView: page.defaultAppStorage(defaults))
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = host
            window.makeKeyAndVisible()
            func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
            try await waitForImportUI {
                host.view.layoutIfNeeded()
                let list = views(host.view).contains { $0 is UITableView || $0 is UICollectionView }
                let scroll = views(host.view).contains { $0 is UIScrollView }
                return grid ? (scroll && !list) : list
            }
            let listViews = views(host.view).filter { $0 is UITableView || $0 is UICollectionView }
            if grid { XCTAssertTrue(listViews.isEmpty) } else { XCTAssertFalse(listViews.isEmpty) }
            XCTAssertEqual(defaults.bool(forKey: "tags.books.grid"), grid)
            window.isHidden = true
            window.rootViewController = nil
        }
    }

    @MainActor
    func testTagCloudOverflowKeepsVisibleLabelsSeparated() {
        let cloud = TagWordCloudUIKitView()
        cloud.frame = CGRect(x: 0, y: 0, width: 240, height: 160)
        let tags = (0..<200).map { index in
            BookTagUsage(tag: BookTag(id: UUID(), name: "标签\(index)", createdAt: Date()), bookCount: index)
        }
        cloud.configure(tagUsages: tags, onSelect: { _ in })
        cloud.layoutIfNeeded()
        let labels = cloud.subviews.compactMap { $0 as? UILabel }
        let visible = labels.filter { !$0.isHidden }
        XCTAssertEqual(labels.count, 40)
        XCTAssertGreaterThan(visible.count, 0)
        XCTAssertLessThan(visible.count, tags.count)
        for (index, label) in visible.enumerated() {
            XCTAssertTrue(cloud.bounds.contains(label.frame))
            for other in visible.dropFirst(index + 1) {
                XCTAssertFalse(label.frame.intersects(other.frame))
            }
        }
    }

    @MainActor
    func testInitialLibraryFailureCanRetrySettingsAndBooks() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let settings = LibrarySettings(viewMode: .grid, sortOrder: .importedAt)
        try await repository.saveLibrarySettings(settings)
        let reads = StartupSettingsReads(failsFirst: true)
        let delayed = ModuleReviewRepository(base: repository, settingsReads: reads)
        let model = LibraryViewModel()
        await model.loadBooks(repository: delayed, scope: .ungrouped)
        XCTAssertFalse(model.hasLoadedInitialData)
        XCTAssertNotNil(model.initialLoadError)
        await model.loadBooks(repository: delayed, scope: .ungrouped)
        XCTAssertTrue(model.hasLoadedInitialData)
        XCTAssertNil(model.initialLoadError)
        XCTAssertEqual(model.settings, settings)
        let readCount = await reads.count
        XCTAssertEqual(readCount, 2)
    }

    @MainActor
    func testScopeRefreshDoesNotReinitializeLibrarySettings() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let group = try await repository.createGroup(name: "目标分组")
        let reads = StartupSettingsReads()
        let delayed = ModuleReviewRepository(base: repository, settingsReads: reads)
        let model = LibraryViewModel()
        await model.loadBooks(repository: delayed, scope: .ungrouped)
        await model.loadBooks(repository: delayed, scope: .group(group.id))
        await model.loadBooks(repository: delayed, scope: .all)
        let readCount = await reads.count
        XCTAssertEqual(readCount, 1)
        XCTAssertEqual(model.currentScope, .all)
    }

    @MainActor
    func testInitialLibrarySnapshotCannotOverrideNewDisplaySettings() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let readGate = ModuleReviewGate()
        let saveGate = ModuleReviewGate()
        addTeardownBlock { await readGate.release(); await saveGate.release() }
        let delayed = ModuleReviewRepository(base: repository, settingsReadGate: readGate, settingsSaveGate: saveGate)
        let model = LibraryViewModel()
        let loading = Task { await model.loadBooks(repository: delayed, scope: .ungrouped) }
        for _ in 0..<200 {
            let entered = await readGate.entered
            if entered { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let settings = LibrarySettings(viewMode: .grid, sortOrder: .importedAt)
        model.updateLibrarySettings(settings, repository: delayed)
        await readGate.release()
        await loading.value
        XCTAssertEqual(model.settings, settings)
        await saveGate.release()
        for _ in 0..<200 {
            if try await repository.fetchLibrarySettings() == settings { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.settings, settings)
    }

    @MainActor
    func testTagCloudKeepsLabelsAndFramesWhenDataIsUnchanged() {
        let cloud = TagWordCloudUIKitView()
        cloud.frame = CGRect(x: 0, y: 0, width: 320, height: 260)
        let tags = (0..<20).map { index in
            BookTagUsage(tag: BookTag(id: UUID(), name: "标签\(index)", createdAt: Date()), bookCount: index)
        }
        cloud.configure(tagUsages: tags, onSelect: { _ in })
        cloud.layoutIfNeeded()
        let labels = cloud.subviews.compactMap { $0 as? UILabel }
        let frames = labels.map(\.frame)
        cloud.configure(tagUsages: tags, onSelect: { _ in })
        cloud.setNeedsLayout()
        cloud.layoutIfNeeded()
        XCTAssertEqual(cloud.subviews.map(ObjectIdentifier.init), labels.map(ObjectIdentifier.init))
        XCTAssertEqual(labels.map(\.frame), frames)
        cloud.frame.size.width = 240
        cloud.layoutIfNeeded()
        XCTAssertEqual(cloud.subviews.count, tags.count)
        XCTAssertTrue(labels.allSatisfy { cloud.bounds.contains($0.frame) })
    }

    func testBookmarkPreviewUsesOriginalAnchorAndContinuesAcrossPageBoundary() throws {
        let prefix = String(repeating: "之前的正文。", count: 20)
        let original = "广告" + prefix + "目标🙂e\u{301}下一页后文" + String(repeating: "结尾。", count: 100)
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: "广告", replacement: nil, createdAt: Date())
        let map = ReaderTextFilter.apply(rules: [rule], to: original)
        let source = NSAttributedString(string: map.displayText)
        let split = prefix.utf16.count + "目标".utf16.count
        let pages = [NSRange(location: 0, length: split), NSRange(location: split, length: source.length - split)].map {
            ReaderDivisionPage(attributedText: source.attributedSubstring(from: $0), displayRange: $0, usedHeight: 500)
        }
        let result = ReaderDivisionResult(pages: pages, positionMap: map)
        let anchor = "广告".utf8.count + prefix.utf8.count
        let preview = result.bookmarkPreview(pageIndex: 0, originalByteOffset: anchor)
        XCTAssertTrue(preview.hasPrefix("目标🙂e\u{301}下一页后文"))
        XCTAssertEqual(preview.count, 80)
        XCTAssertTrue(result.containsBookmark(offset: anchor, onPage: 0), "同页书签距离页首远超过 12 字节也要匹配")
        let next = anchor + "目标".utf8.count
        XCTAssertFalse(result.containsBookmark(offset: next, onPage: 0))
        XCTAssertTrue(result.containsBookmark(offset: next, onPage: 1))
        XCTAssertTrue(result.bookmarkPreview(pageIndex: 1, originalByteOffset: next).hasPrefix("🙂e\u{301}下一页后文"))
    }

    @MainActor
    func testScrollBookmarkRangeTracksOnlyTopVisibleTextLine() throws {
        let text = (0..<100).map { "第\($0)行正文用于书签定位。" }.joined(separator: "\n")
        let map = ReaderTextFilter.identityFilteredText(for: text)
        let model = readerV2PageModel(pageIndex: 0, pageCount: 1)
        let attributed = NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 18)])
        let section = ReaderScrollSection(chapterIndex: 0, title: "章节", timestamp: Date(),
            items: [attributed], heights: [4000], pageModels: [model], fullProgresses: [0],
            sourceRanges: [NSRange(location: 0, length: attributed.length)], sourceLengths: [attributed.length],
            positionMap: map, chapterByteLength: text.utf8.count)
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        container.reload(sections: [section], layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.tableView.setContentOffset(CGPoint(x: 0, y: 220), animated: false)
        container.tableView.layoutIfNeeded()
        let offset = try XCTUnwrap(container.topVisiblePageModel()?.originalByteOffset)
        let range = try XCTUnwrap(container.topVisibleOriginalByteRange())
        XCTAssertTrue(range.contains(offset))
        XCTAssertFalse(range.contains(0), "切片开头已经滚走时不能仍高亮页首书签")
        XCTAssertLessThan(range.count, text.utf8.count / 4, "匹配范围应为可视行而非整个切片")
    }

    @MainActor
    func testScrollChapterGapChoosesNextVisibleChapterInsteadOfPreviousTail() throws {
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 650))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let texts = ["上一章末行", String(repeating: "下一章正文。\n", count: 70)]
        let sections = texts.enumerated().map { index, text in
            let attributed = NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 18)])
            let model = ReaderPageModel(chapterCount: 2, chapterIndex: index, pageCount: 1, pageIndex: 0,
                chapterProgress: 0, usesPageIndex: false, originalByteOffset: 0)
            return ReaderScrollSection(chapterIndex: index, title: "章节", timestamp: Date(),
                items: [attributed], heights: [index == 0 ? 240 : 2000], pageModels: [model], fullProgresses: [Double(index) / 2],
                sourceRanges: [NSRange(location: 0, length: attributed.length)], sourceLengths: [attributed.length],
                positionMap: ReaderTextFilter.identityFilteredText(for: text), chapterByteLength: text.utf8.count)
        }
        container.reload(sections: sections, layout: .phone, theme: .dark)
        container.view.layoutIfNeeded()
        let table = container.tableView
        let firstCell = try XCTUnwrap(table.cellForRow(at: IndexPath(row: 0, section: 0)) as? ReaderScrollPageCell)
        let textBottom = try XCTUnwrap(firstCell.textView.lastTextLineBottom)
        table.setContentOffset(CGPoint(x: 0, y: textBottom + 30 - table.adjustedContentInset.top), animated: false)
        table.layoutIfNeeded()
        let model = try XCTUnwrap(container.topVisiblePageModel())
        XCTAssertEqual(model.chapterIndex, 1)
        XCTAssertEqual(model.pageIndex, 0)
        XCTAssertTrue(try XCTUnwrap(container.topVisibleOriginalByteRange(for: model)).contains(0))
    }

    @MainActor
    func testBookmarksReadFailurePreservesInitialDataAndOffersRetry() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let loadedChapters = try await repository.fetchChapters(bookID: book.id)
        let chapter = try XCTUnwrap(loadedChapters.first)
        let bookmark = try await repository.createBookmark(bookID: book.id, chapterID: chapter.id, offset: 0, preview: "正文")
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, bookmarkReadGate: gate, bookmarkReadAttempts: TagLoadAttempts())
        var updates: [[Bookmark]] = []
        let controller = ReaderContentsViewController(bookID: book.id, repository: delayed, chapters: [chapter],
            selectedChapterIndex: 0, initialBookmarks: [bookmark], onBookmarksChanged: { updates.append($0) }, onSelect: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let segments = try XCTUnwrap(controller.navigationItem.titleView as? UISegmentedControl)
        segments.selectedSegmentIndex = 1
        segments.sendActions(for: .valueChanged)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
        XCTAssertNil(table.backgroundView)
        try await waitForReviewGate(gate)
        await gate.release()
        try await waitForImportUI { table.tableFooterView is UIButton }
        XCTAssertTrue(updates.isEmpty, "失败不能向阅读器传播空书签")
        XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
        if controller.presentedViewController != nil {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                controller.dismiss(animated: false) { continuation.resume() }
            }
        }
        (table.tableFooterView as? UIButton)?.sendActions(for: .touchUpInside)
        try await waitForImportUI { updates.last?.map(\.id) == [bookmark.id] }
        XCTAssertNil(table.tableFooterView)
    }

    @MainActor
    func testBookmarkDeleteUsesCapturedIDAndOnlyRestoresFailedItem() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await repository.fetchChapters(bookID: book.id)
        for offset in [0, 3] {
            _ = try await repository.createBookmark(bookID: book.id, chapterID: chapters[0].id, offset: offset, preview: "书签")
        }
        let initial = try await repository.fetchBookmarks(bookID: book.id)
        let failed = initial[0]
        let succeeded = initial[1]
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, failedBookmarkDeletionID: failed.id, bookmarkFailureGate: gate)
        var latest: [Bookmark]?
        let controller = ReaderContentsViewController(bookID: book.id, repository: delayed, chapters: chapters,
            selectedChapterIndex: 0, initialBookmarks: initial, onBookmarksChanged: { latest = $0 }, onSelect: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let segments = try XCTUnwrap(controller.navigationItem.titleView as? UISegmentedControl)
        segments.selectedSegmentIndex = 1
        segments.sendActions(for: .valueChanged)
        try await waitForImportUI { latest != nil }
        let a = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: IndexPath(row: 0, section: 0))?.actions.first)
        let b = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: IndexPath(row: 1, section: 0))?.actions.first)
        a.handler(a, UIView()) { XCTAssertTrue($0) }
        try await waitForReviewGate(gate)
        b.handler(b, UIView()) { XCTAssertTrue($0) }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 0)
        // B 的旧行号已越界，再点同一个动作也只能安全拒绝。
        b.handler(b, UIView()) { XCTAssertFalse($0) }
        var persisted = try await repository.fetchBookmarks(bookID: book.id)
        for _ in 0..<200 {
            if !persisted.contains(where: { $0.id == succeeded.id }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
            persisted = try await repository.fetchBookmarks(bookID: book.id)
        }
        XCTAssertFalse(persisted.contains { $0.id == succeeded.id })
        await gate.release()
        try await waitForImportUI { latest?.map(\.id) == [failed.id] }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
    }

    @MainActor
    func testCatalogJumpReadFailurePresentsErrorOnVisibleContentsPage() async throws {
        let fixture = try makeFileBackedBookFixture()
        let text = (1...10).map { "第\($0)章 新章节\n" + String(repeating: "章节正文。", count: 150) }.joined(separator: "\n")
        try text.write(to: fixture.fileStore.contentURL(for: fixture.book.id), atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await repository.fetchChapters(bookID: book.id)
        XCTAssertGreaterThan(chapters.count, 5)
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        let navigation = UINavigationController(rootViewController: reader)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        let idleTimer = UIApplication.shared.isIdleTimerDisabled
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; UIApplication.shared.isIdleTimerDisabled = idleTimer }
        try await waitForImportUI { reader.viewIfLoaded?.window != nil }
        reader.view.layoutIfNeeded()
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        try await waitForImportUI { menu.catalogButton.isEnabled }
        // 章节加载是异步的，以阅读历史写入确认正文已打开。
        let deadline = Date().addingTimeInterval(10)
        while try await repository.fetchReadingHistory(limit: 1).isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        menu.catalogButton.sendActions(for: .touchUpInside)
        try await waitForImportUI { navigation.topViewController is ReaderContentsViewController && navigation.transitionCoordinator == nil }
        let contents = try XCTUnwrap(navigation.topViewController as? ReaderContentsViewController)
        let table = try XCTUnwrap(contents.view.subviews.compactMap { $0 as? UITableView }.first)
        try FileManager.default.removeItem(at: fixture.fileStore.contentURL(for: book.id))
        contents.tableView(table, didSelectRowAt: IndexPath(row: chapters.count - 1, section: 0))
        try await waitForImportUI {
            contents.presentedViewController is UIAlertController
                && contents.presentedViewController?.viewIfLoaded?.window === window
        }
        XCTAssertTrue(navigation.topViewController === contents)
        let alert = try XCTUnwrap(contents.presentedViewController as? UIAlertController)
        // UIKit 可将子页面的呈现交给导航容器，底层页也可能查询到同一个弹窗。
        XCTAssertTrue(alert.presentingViewController === contents || alert.presentingViewController === navigation)
        XCTAssertEqual(alert.title, NSLocalizedString("reader.error.title", comment: ""))
    }

    @MainActor
    func testFilterDeletionUsesCapturedIdentityRejectsConcurrentActionsAndReportsFailure() async throws {
        for fails in [false, true] {
            let fixture = try makeFileBackedBookFixture()
            let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
            let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
                .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
            let first = try await repository.createFilterRule(bookID: book.id, source: "第一个", replacement: nil)
            let second = try await repository.createFilterRule(bookID: book.id, source: "第二个", replacement: nil)
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            let delayed = ModuleReviewRepository(base: repository, filterDeleteGate: gate,
                failedFilterDeletionID: fails ? second.id : nil)
            var updates: [[TextFilterRule]] = []
            let controller = ReaderFilterRulesViewController(bookID: book.id, repository: delayed,
                rules: [first, second], onRulesChanged: { updates.append($0) })
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            controller.view.layoutIfNeeded()
            let table = try XCTUnwrap(controller.tableView)
            let path = IndexPath(row: 0, section: 0)
            XCTAssertNil(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: IndexPath(row: 99, section: 0)))
            let configuration = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path))
            let action = try XCTUnwrap(configuration.actions.first)
            XCTAssertEqual(action.style, .normal)
            XCTAssertEqual(action.backgroundColor, UIColor.systemRed)
            var completions: [Bool] = []
            action.handler(action, UIView()) { completions.append($0) }
            try await waitForReviewGate(gate)
            action.handler(action, UIView()) { completions.append($0) }
            XCTAssertEqual(completions, [false])
            XCTAssertNil(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path))
            controller.tableView(table, didSelectRowAt: path)
            XCTAssertNil(controller.presentedViewController)
            XCTAssertEqual(table.numberOfRows(inSection: 0), 2)
            await gate.release()
            try await waitForImportUI { completions.count == 2 }
            let attempts = await gate.entries
            XCTAssertEqual(attempts, 1)
            if fails {
                try await waitForImportUI { controller.presentedViewController is UIAlertController }
                XCTAssertEqual(completions.last, false)
                XCTAssertEqual(table.numberOfRows(inSection: 0), 2)
                XCTAssertTrue(updates.isEmpty)
                XCTAssertEqual((controller.presentedViewController as? UIAlertController)?.message,
                    NSError(domain: "过滤删除测试", code: 1).localizedDescription)
            } else {
                XCTAssertEqual(table.numberOfRows(inSection: 0), 1)
                XCTAssertEqual(updates.last?.map(\.id), [first.id])
                action.handler(action, UIView()) { XCTAssertFalse($0) }
                let last = try XCTUnwrap(controller.tableView(table, trailingSwipeActionsConfigurationForRowAt: path)?.actions.first)
                last.handler(last, UIView()) { XCTAssertTrue($0) }
                try await waitForImportUI { table.numberOfRows(inSection: 0) == 0 }
                XCTAssertEqual(updates.last?.count, 0)
                XCTAssertNotNil(table.backgroundView)
            }
        }
    }

    @MainActor
    func testCatalogFilteringKeepsOriginalChapterSelection() async throws {
        let fixture = makeBookFixture()
        let controller = ReaderContentsViewController(
            bookID: fixture.book.id,
            repository: PreviewLibraryRepository(), chapters: fixture.chapters,
            selectedChapterIndex: 0, onBookmarksChanged: { _ in }, onSelect: { _ in }
        )
        controller.loadViewIfNeeded()
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        XCTAssertNil(table.tableHeaderView)
        let search = try XCTUnwrap(controller.view.subviews.flatMap(\.subviews).compactMap { $0 as? UISearchBar }.first)
        controller.searchBar(search, textDidChange: fixture.chapters[1].title)
        try await waitForImportUI { controller.tableView(table, numberOfRowsInSection: 0) == 1 }
        XCTAssertEqual(controller.tableView(table, numberOfRowsInSection: 0), 1)
        let cell = controller.tableView(table, cellForRowAt: IndexPath(row: 0, section: 0))
        XCTAssertEqual(cell.textLabel?.text, "2.\(fixture.chapters[1].title)")
        controller.searchBar(search, textDidChange: "")
        XCTAssertEqual(controller.tableView(table, numberOfRowsInSection: 0), fixture.chapters.count)
    }

    @MainActor
    func testCatalogSearchStaysBelowNavigationWhileScrollingAndCollapsesForBookmarks() throws {
        let fixture = makeBookFixture()
        let chapters = (0..<80).map { index in
            Chapter(id: UUID(), bookID: fixture.book.id, title: "章节 \(index)",
                    startOffset: index * 10, endOffset: (index + 1) * 10,
                    sortOrder: index, source: fixture.chapters[0].source)
        }
        for size in [CGSize(width: 375, height: 812), CGSize(width: 812, height: 375)] {
            let controller = ReaderContentsViewController(
                bookID: fixture.book.id, repository: PreviewLibraryRepository(), chapters: chapters,
                selectedChapterIndex: 50, onBookmarksChanged: { _ in }, onSelect: { _ in }
            )
            let navigation = UINavigationController(rootViewController: controller)
            let window = makeTestWindow(frame: CGRect(origin: .zero, size: size))
            window.rootViewController = navigation
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            controller.loadViewIfNeeded()
            navigation.view.layoutIfNeeded()
            controller.view.layoutIfNeeded()
            let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
            let search = try XCTUnwrap(controller.view.subviews.flatMap(\.subviews).compactMap { $0 as? UISearchBar }.first)
            search.layoutIfNeeded()
            XCTAssertGreaterThanOrEqual(search.searchTextField.bounds.height, SearchFieldStyle.height - 1,
                "目录搜索输入框不能被背景图压缩")
            let container = try XCTUnwrap(search.superview)
            let originalFrame = search.convert(search.bounds, to: controller.view)
            XCTAssertNil(table.tableHeaderView)
            XCTAssertEqual(container.frame.minY, controller.view.safeAreaLayoutGuide.layoutFrame.minY, accuracy: 1)
            XCTAssertEqual(table.frame.minY, container.frame.maxY, accuracy: 1, "列表不能被固定搜索栏覆盖")
            table.setContentOffset(CGPoint(x: 0, y: 600), animated: false)
            controller.view.layoutIfNeeded()
            XCTAssertEqual(search.convert(search.bounds, to: controller.view), originalFrame, "章节滚动不能带走搜索栏")
            let offset = table.contentOffset
            controller.searchBarTextDidBeginEditing(search)
            XCTAssertEqual(table.contentOffset, offset, "开始搜索不应再触发旧版卷动表头的逻辑")
            let segments = try XCTUnwrap(controller.navigationItem.titleView as? UISegmentedControl)
            segments.selectedSegmentIndex = 1
            segments.sendActions(for: .valueChanged)
            controller.view.layoutIfNeeded()
            XCTAssertTrue(container.isHidden)
            XCTAssertEqual(table.frame.minY, controller.view.safeAreaLayoutGuide.layoutFrame.minY, accuracy: 1,
                           "切到书签后必须回收搜索栏占位")
            segments.selectedSegmentIndex = 0
            segments.sendActions(for: .valueChanged)
            controller.view.layoutIfNeeded()
            XCTAssertFalse(container.isHidden)
            XCTAssertEqual(search.convert(search.bounds, to: controller.view), originalFrame)
            XCTAssertEqual(table.frame.minY, container.frame.maxY, accuracy: 1)
        }
    }

    @MainActor
    func testSearchFieldsShareOpaqueFillInLightDarkAndHighContrast() throws {
        for style in [UIUserInterfaceStyle.light, .dark] {
            for contrast in [UIAccessibilityContrast.normal, .high] {
                let traits = UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceStyle: style),
                    UITraitCollection(accessibilityContrast: contrast), UITraitCollection(displayScale: 2)])
                let bar = ReaderSearchBar(frame: CGRect(x: 0, y: 0, width: 390, height: 52))
                let parent = UIViewController()
                let child = UIViewController()
                parent.addChild(child)
                parent.view.addSubview(child.view)
                child.didMove(toParent: parent)
                let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
                window.rootViewController = parent
                window.makeKeyAndVisible()
                defer { window.isHidden = true; window.rootViewController = nil }
                parent.setOverrideTraitCollection(traits, forChild: child)
                child.view.addSubview(bar)
                parent.view.layoutIfNeeded()
                bar.layoutIfNeeded()
                XCTAssertEqual(bar.traitCollection.userInterfaceStyle, style)
                XCTAssertEqual(bar.traitCollection.accessibilityContrast, contrast)
                let fieldImage = try XCTUnwrap(bar.searchFieldBackgroundImage(for: .normal))
                XCTAssertEqual(fieldImage.size.height, SearchFieldStyle.height,
                    "搜索框背景图必须保留完整输入高度，不能使用过矮的方形切片")
                XCTAssertGreaterThanOrEqual(bar.searchTextField.bounds.height, SearchFieldStyle.height - 1)
                let expected = SearchFieldStyle.fillColor.resolvedColor(with: traits)
                XCTAssertEqual(expected.cgColor.alpha, 1)
                let format = UIGraphicsImageRendererFormat()
                format.scale = 1
                let rendered = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 30), format: format).image { _ in
                    fieldImage.draw(in: CGRect(x: 0, y: 0, width: 30, height: 30))
                }
                let cgImage = try XCTUnwrap(rendered.cgImage)
                var pixel = [UInt8](repeating: 0, count: 4)
                try pixel.withUnsafeMutableBytes { bytes in
                    let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    context.translateBy(x: -15, y: -15)
                    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 30, height: 30))
                }
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
                expected.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
                XCTAssertEqual(CGFloat(pixel[0]) / 255, red, accuracy: 0.02)
                XCTAssertEqual(CGFloat(pixel[1]) / 255, green, accuracy: 0.02)
                XCTAssertEqual(CGFloat(pixel[2]) / 255, blue, accuracy: 0.02)
                XCTAssertEqual(pixel[3], 255)
                XCTAssertEqual(bar.searchTextField.backgroundColor, .clear)
                XCTAssertNotNil(bar.searchFieldBackgroundImage(for: .selected))
            }
        }
        XCTAssertEqual(NSLocalizedString("search.field.placeholder", comment: ""), "搜索书名")
    }

    @MainActor
    func testCatalogLastChapterStartsWithJumpTopAndCancelReturnsToCurrentChapter() async throws {
        let book = makeBookFixture().book
        let chapters = (0..<100).map { index in
            Chapter(id: UUID(), bookID: book.id, title: "第\(index)章",
                    startOffset: index * 10, endOffset: (index + 1) * 10, sortOrder: index, source: .regex)
        }
        let controller = ReaderContentsViewController(bookID: book.id, repository: PreviewLibraryRepository(), chapters: chapters,
            selectedChapterIndex: 99, onBookmarksChanged: { _ in }, onSelect: { _ in })
        controller.loadViewIfNeeded()
        controller.view.frame = .zero
        controller.viewDidLayoutSubviews()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        table.layoutIfNeeded()
        XCTAssertTrue(table.indexPathsForVisibleRows?.contains(IndexPath(row: 99, section: 0)) == true)
        XCTAssertEqual(controller.navigationItem.rightBarButtonItem?.title, NSLocalizedString("reader.catalog.jumpTop", comment: ""))
        let search = try XCTUnwrap(controller.view.subviews.flatMap(\.subviews).compactMap { $0 as? UISearchBar }.first)
        XCTAssertEqual(search.searchTextField.backgroundColor, .clear)
        XCTAssertNotNil(search.searchFieldBackgroundImage(for: .normal))
        controller.searchBar(search, textDidChange: "第0章")
        try await waitForImportUI { table.numberOfRows(inSection: 0) == 1 }
        controller.searchBarCancelButtonClicked(search)
        table.layoutIfNeeded()
        XCTAssertEqual(table.numberOfRows(inSection: 0), 100)
        XCTAssertTrue(table.indexPathsForVisibleRows?.contains(IndexPath(row: 99, section: 0)) == true)
    }

    @MainActor
    func testBookEditorScrollsFormWithinKeyboardLayout() throws {
        let fixture = makeBookFixture()
        let controller = ReaderBookDetailEditViewController(book: fixture.book, repository: PreviewLibraryRepository(), onSaved: { _ in })
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 667, height: 210)
        controller.view.layoutIfNeeded()
        let scroll = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UIScrollView }.first)
        XCTAssertEqual(scroll.keyboardDismissMode, .interactive)
        XCTAssertGreaterThan(scroll.contentSize.height, scroll.bounds.height)
    }

    @MainActor
    func testPreloaderCancelledTaskCannotClearReplacement() async throws {
        let preloader = ReaderChapterPreloader()
        let oldGate = ModuleReviewGate()
        let newGate = ModuleReviewGate()
        addTeardownBlock { await oldGate.release(); await newGate.release() }
        let oldReturned = expectation(description: "旧预加载返回")
        let newLoaded = expectation(description: "新预加载完成")
        var loadedCount = 0
        preloader.load(1) {
            await oldGate.wait()
            oldReturned.fulfill()
            return ReaderDivisionResult(pages: [])
        } onLoaded: { _ in
            XCTFail("取消的预加载不能回写")
        } onError: { _ in XCTFail("取消不应报告错误") }
        for _ in 0..<200 {
            let entered = await oldGate.entered
            if entered { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        preloader.cancelAll()
        preloader.load(1) {
            await newGate.wait()
            return ReaderDivisionResult(pages: [])
        } onLoaded: { _ in
            loadedCount += 1
            newLoaded.fulfill()
        } onError: { _ in XCTFail("替代任务不应失败") }
        await oldGate.release()
        await fulfillment(of: [oldReturned], timeout: 2)
        XCTAssertTrue(preloader.isLoading(1))
        await newGate.release()
        await fulfillment(of: [newLoaded], timeout: 2)
        XCTAssertEqual(loadedCount, 1)
        XCTAssertFalse(preloader.isLoading(1))
    }

    @MainActor
    func testPreloaderForegroundWaitersShareResultWithoutCancellingEachOther() async throws {
        let preloader = ReaderChapterPreloader()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let started = expectation(description: "共享分页开始")
        let joining = expectation(description: "前台开始等待")
        let loaded = expectation(description: "预加载交付结果")
        var operationCount = 0
        var deliveryCount = 0
        preloader.load(2) {
            operationCount += 1
            started.fulfill()
            await gate.wait()
            return ReaderDivisionResult(pages: [], pageSize: CGSize(width: 240, height: 300))
        } onLoaded: { _ in
            deliveryCount += 1
            loaded.fulfill()
        } onError: { _ in XCTFail("等待者取消不能影响共享分页") }
        await fulfillment(of: [started], timeout: 2)
        let cancelledWaiter = Task { @MainActor in
            joining.fulfill()
            return try await preloader.resultIfLoading(2)
        }
        await fulfillment(of: [joining], timeout: 2)
        cancelledWaiter.cancel()
        let foregroundJoining = expectation(description: "第二个等待者加入")
        let foreground = Task { @MainActor in
            foregroundJoining.fulfill()
            return try await preloader.resultIfLoading(2)
        }
        await fulfillment(of: [foregroundJoining], timeout: 2)
        await gate.release()
        let result = try await foreground.value
        XCTAssertEqual(try XCTUnwrap(result).pageSize, CGSize(width: 240, height: 300))
        do {
            _ = try await cancelledWaiter.value
            XCTFail("取消的等待者不能交付页面")
        } catch is CancellationError {} catch { XCTFail("应返回取消错误：\(error)") }
        await fulfillment(of: [loaded], timeout: 2)
        XCTAssertEqual(operationCount, 1)
        XCTAssertEqual(deliveryCount, 1)
        XCTAssertFalse(preloader.isLoading(2))
    }

    @MainActor
    func testPreloaderJoinPropagatesFailureAndEviction() async throws {
        for evicted in [false, true] {
            let preloader = ReaderChapterPreloader()
            let gate = ModuleReviewGate()
            addTeardownBlock { await gate.release() }
            let started = expectation(description: "分页开始")
            let joining = expectation(description: "等待分页结果")
            var errors = 0
            preloader.load(3) {
                started.fulfill()
                await gate.wait()
                if !evicted { throw NSError(domain: "章节预加载测试", code: 1) }
                return ReaderDivisionResult(pages: [])
            } onLoaded: { _ in XCTFail("失败或淘汰的结果不能回写") } onError: { _ in errors += 1 }
            await fulfillment(of: [started], timeout: 2)
            let waiter = Task { @MainActor in
                joining.fulfill()
                return try await preloader.resultIfLoading(3)
            }
            await fulfillment(of: [joining], timeout: 2)
            if evicted { preloader.cancel(3) }
            await gate.release()
            do {
                _ = try await waiter.value
                XCTFail("失败或淘汰必须结束等待并抛错")
            } catch {
                XCTAssertEqual(error is CancellationError, evicted)
                if !evicted {
                    XCTAssertEqual((error as NSError).domain, "章节预加载测试")
                    XCTAssertEqual((error as NSError).code, 1)
                }
            }
            XCTAssertEqual(errors, evicted ? 0 : 1)
            XCTAssertFalse(preloader.isLoading(3))
        }
    }

    @MainActor
    func testPreloaderDeduplicatesAndCancelsEvictedChapter() async throws {
        let preloader = ReaderChapterPreloader()
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let returned = expectation(description: "被淘汰的任务返回")
        preloader.load(8) {
            await gate.wait()
            returned.fulfill()
            return ReaderDivisionResult(pages: [])
        } onLoaded: { _ in XCTFail("淘汰的章节不能回写") } onError: { _ in XCTFail("淘汰不应报告错误") }
        preloader.load(8) {
            XCTFail("相同章节不能重复加载")
            return ReaderDivisionResult(pages: [])
        } onLoaded: { _ in XCTFail("重复任务不能回写") } onError: { _ in XCTFail("重复任务不能启动") }
        for _ in 0..<200 {
            let entered = await gate.entered
            if entered { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        preloader.retainChapters([1, 2, 3])
        XCTAssertFalse(preloader.isLoading(8))
        await gate.release()
        await fulfillment(of: [returned], timeout: 2)
    }

    func testBookDeletionServiceRestoresContentWhenDatabaseRejectsDeletion() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let contentURL = fixture.fileStore.contentURL(for: book.id)
        let original = try Data(contentsOf: contentURL)
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_book_deletion BEFORE DELETE ON books BEGIN SELECT RAISE(ABORT, '测试删除失败'); END")
        }
        do {
            try await BookDeletionService.deleteBooks(ids: [book.id], fileStore: fixture.fileStore, repository: repository)
            XCTFail("数据库拒绝时应报告删除失败")
        } catch {
            XCTAssertEqual(try Data(contentsOf: contentURL), original)
            let remaining = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
            XCTAssertEqual(remaining.map(\.id), [book.id])
        }
        try await database.writer.write { db in try db.execute(sql: "DROP TRIGGER reject_book_deletion") }
        try await BookDeletionService.deleteBooks(ids: [book.id], fileStore: fixture.fileStore, repository: repository)
        let remaining = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertTrue(remaining.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: contentURL.path))
    }

    func testBookDeletionServiceCancellationRestoresStagedContent() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, deletionGate: gate)
        let deletion = Task {
            try await BookDeletionService.deleteBooks(ids: [book.id], fileStore: fixture.fileStore, repository: delayed)
        }
        for _ in 0..<200 {
            let entered = await gate.entered
            if entered { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.fileStore.contentURL(for: book.id).path))
        deletion.cancel()
        await gate.release()
        do {
            try await deletion.value
            XCTFail("取消的删除任务不能提交")
        } catch is CancellationError {
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.fileStore.contentURL(for: book.id).path))
        let remaining = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertEqual(remaining.map(\.id), [book.id])
    }

    @MainActor
    func testRandomPickerCancellationReturnsToIdleWithoutRecordingDraw() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        _ = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        model.startDraw()
        XCTAssertTrue(model.isDrawing)
        model.cancelDraw()
        model.skipAnimation()
        await model.loadPickerData()
        XCTAssertFalse(model.isDrawing)
        XCTAssertNil(model.resultBook)
        XCTAssertTrue(model.pickerState.drawCounts.isEmpty)
        model.toggleScope(.ungrouped)
        XCTAssertTrue(model.selectedScopes.isEmpty)
        await model.loadPickerData()
        XCTAssertTrue(model.selectedScopes.isEmpty)
    }

    @MainActor
    func testRandomPickerSkipRecordsOriginalWinnerOnlyOnce() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        model.startDraw()
        let winner = try XCTUnwrap(model.pendingWinner)
        model.skipAnimation()
        model.skipAnimation()
        await model.loadPickerData()
        XCTAssertEqual(model.resultBook?.id, winner.id)
        XCTAssertEqual(model.pickerState.drawCounts[book.id], 1)
        XCTAssertEqual(model.pickerState.recentBookIDs, [book.id])
        model.startDraw()
        model.skipAnimation()
        await model.loadPickerData()
        XCTAssertEqual(model.pickerState.drawCounts[book.id], 2)
        XCTAssertEqual(model.pickerState.recentBookIDs, [book.id])
        model.cancelDraw()
    }

    @MainActor
    func testRandomPickerCooldownResetPreservesHistoryAndScopeShortcutsPersist() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        var books: [Book] = []
        for index in 0..<3 {
            let url = fixture.fileStore.contentURL(for: fixture.book.id).deletingLastPathComponent().appendingPathComponent("抽取\(index).txt")
            try "第一章\n第\(index)本不同正文。".write(to: url, atomically: true, encoding: .utf8)
            books.append(try await service.importBook(from: url))
        }
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        var winners: [UUID] = []
        for _ in 0..<3 {
            model.startDraw()
            let winner = try XCTUnwrap(model.pendingWinner)
            XCTAssertFalse(winners.contains(winner.id))
            model.skipAnimation()
            winners.append(winner.id)
        }
        XCTAssertEqual(Set(model.pickerState.recentBookIDs), Set(books.map(\.id)))
        model.startDraw()
        XCTAssertEqual(model.recentBooks.count, 3, "重置冷却不能清掉抽取记录")
        model.skipAnimation()
        let fourth = try XCTUnwrap(model.resultBook)
        XCTAssertEqual(model.pickerState.recentBookIDs.count, 3)
        XCTAssertEqual(model.pickerState.cooldownBookIDs, [fourth.id])
        XCTAssertEqual(model.pickerState.drawCounts.values.reduce(0, +), 4)
        await model.loadPickerData()
        XCTAssertEqual(model.pickerState.cooldownBookIDs, [fourth.id], "冷却独立持久化")
        XCTAssertTrue(model.allScopesSelected)
        model.toggleAllScopes()
        XCTAssertTrue(model.selectedScopes.isEmpty)
        await model.loadPickerData()
        XCTAssertTrue(model.selectedScopes.isEmpty)
        model.toggleAllScopes()
        XCTAssertEqual(model.selectedScopes, Set(model.scopeOptions))
        await model.loadPickerData()
        XCTAssertTrue(model.allScopesSelected)
        model.cancelDraw()
    }

    @MainActor
    func testRandomPickerSequenceAndCenteringForOneTwoAndManyCards() {
        let books = (0..<5).map { _ in makeBookFixture().book }
        for count in 1...5 {
            let candidates = Array(books.prefix(count))
            let winner = candidates[0]
            for _ in 0..<20 {
                let sequence = RandomBookPickerModel.animationSequence(candidates: candidates, winner: winner)
                XCTAssertEqual(sequence.last?.id, winner.id)
                if count == 1 { XCTAssertEqual(sequence.map(\.id), [winner.id]) }
                else {
                    XCTAssertFalse(zip(sequence, sequence.dropFirst()).contains { pair in pair.0.id == pair.1.id })
                }
            }
        }
        for width in [CGFloat(288), 343, 700] {
            for count in [1, 2, 31] {
                let last = count - 1
                let offset = -CGFloat(last) * 138
                XCTAssertEqual(RandomPickerCarousel.cardCenterX(index: 0, offset: 0, viewportWidth: width, cardWidth: 126, spacing: 12), width / 2)
                XCTAssertEqual(RandomPickerCarousel.cardCenterX(index: last, offset: offset, viewportWidth: width, cardWidth: 126, spacing: 12), width / 2)
            }
        }
    }

    @MainActor
    func testRandomPickerLoadCanRetryAndCancelledLoadDoesNotPublish() async throws {
        let attempts = StartupSettingsReads(failsFirst: true)
        let model = RandomBookPickerModel(repository: ModuleReviewRepository(base: PreviewLibraryRepository(), pickerReadAttempts: attempts))
        model.startDraw()
        XCTAssertFalse(model.isDrawing, "首次数据未就绪不能抽取")
        await model.loadPickerData()
        XCTAssertFalse(model.hasLoadedData)
        XCTAssertFalse(model.isLoading)
        XCTAssertNotNil(model.loadError)
        XCTAssertNil(model.errorMessage)
        await model.loadPickerData()
        XCTAssertTrue(model.hasLoadedData)
        XCTAssertNil(model.loadError)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let suspended = RandomBookPickerModel(repository: ModuleReviewRepository(base: PreviewLibraryRepository(), pickerReadGate: gate))
        let load = Task { await suspended.loadPickerData() }
        try await waitForReviewGate(gate)
        XCTAssertTrue(suspended.isLoading)
        load.cancel()
        await gate.release()
        await load.value
        XCTAssertFalse(suspended.hasLoadedData)
        XCTAssertNil(suspended.loadError)
        XCTAssertFalse(suspended.isLoading)
    }

    @MainActor
    func testRandomPickerSkippedAnimationCannotFinishAgainAfterItsOriginalDeadline() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        model.startDraw(reduceMotion: true)
        try await Task.sleep(nanoseconds: 60_000_000)
        model.skipAnimation()
        model.startDraw(reduceMotion: true)
        model.cancelDraw()
        try await Task.sleep(nanoseconds: 300_000_000)
        await model.loadPickerData()
        XCTAssertEqual(model.pickerState.drawCounts[book.id], 1, "跳过只登记一次，新一轮取消也不登记")
        XCTAssertNil(model.resultBook)
        XCTAssertFalse(model.isDrawing)
    }

    @MainActor
    func testRandomPickerSpinPublishesAnimationPhasesInsteadOfEveryFrame() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        _ = try await service.importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let secondURL = fixture.fileStore.contentURL(for: fixture.book.id).deletingLastPathComponent().appendingPathComponent("动画第二本.txt")
        try "第一章\n不同的第二本正文。".write(to: secondURL, atomically: true, encoding: .utf8)
        _ = try await service.importBook(from: secondURL)
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        var offsets: [CGFloat] = []
        let subscription = model.$carouselOffset.sink { offsets.append($0) }
        model.startDraw()
        try await waitForImportUI { model.carouselOffset < 0 }
        let afterStart = offsets.count
        let stride = model.cardWidth + model.cardSpacing
        let stopIndex = Int((-model.carouselOffset / stride).rounded())
        XCTAssertEqual(model.carouselOffset, -CGFloat(stopIndex) * stride, "动画目标必须精确在中线，不能先设置过冲位置")
        XCTAssertEqual(model.carouselBooks[stopIndex].id, model.pendingWinner?.id)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(offsets.count, afterStart, "滚动插值不得继续逐帧发布到整页模型")
        XCTAssertTrue(model.isDrawing)
        model.cancelDraw()
        await model.loadPickerData()
        XCTAssertTrue(model.pickerState.drawCounts.isEmpty)
        subscription.cancel()
    }

    @MainActor
    func testRandomPickerStartsFromPersistedCenterAndKeepsVisibleNeighborsWhenRedrawing() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        var books: [Book] = []
        for index in 0..<3 {
            let url = fixture.fileStore.contentURL(for: fixture.book.id).deletingLastPathComponent().appendingPathComponent("连续抽取\(index).txt")
            try "第一章\n连续抽取\(index)的正文。".write(to: url, atomically: true, encoding: .utf8)
            books.append(try await service.importBook(from: url))
        }
        try await repository.saveRandomPickerState(RandomPickerState(recentBookIDs: [books[1].id]))
        let model = RandomBookPickerModel(repository: repository)
        await model.loadPickerData()
        XCTAssertEqual(model.carouselBooks.first?.id, books[1].id, "打开页面以上次抽中的书作为中心")
        let stride = model.cardWidth + model.cardSpacing
        var finalWinner: UUID?
        for _ in 0..<8 {
            let previous = model.carouselBooks
            let oldCenter = Int((-model.carouselOffset / stride).rounded())
            let visible = max(0, oldCenter - 3)...min(previous.count - 1, oldCenter + 3)
            model.startDraw()
            XCTAssertTrue(model.isDrawing)
            let newCenter = Int((-model.carouselOffset / stride).rounded())
            for index in visible {
                let nextIndex = newCenter + index - oldCenter
                XCTAssertEqual(model.carouselBooks[nextIndex].id, previous[index].id, "起步时不能替换可见书籍")
                XCTAssertEqual(CGFloat(index) * stride - CGFloat(oldCenter) * stride,
                    CGFloat(nextIndex) * stride + model.carouselOffset, "裁去屏幕外旧序列时必须保持屏幕位置")
            }
            finalWinner = try XCTUnwrap(model.pendingWinner).id
            model.skipAnimation()
            let resultCenter = Int((-model.carouselOffset / stride).rounded())
            XCTAssertEqual(model.carouselBooks[resultCenter].id, finalWinner)
            XCTAssertEqual(RandomPickerCarousel.cardCenterX(index: resultCenter, offset: model.carouselOffset,
                viewportWidth: 343, cardWidth: model.cardWidth, spacing: model.cardSpacing), 171.5)
            XCTAssertGreaterThan(model.carouselBooks.count, resultCenter + 3, "中奖位右侧提前准备邻卡")
        }
        await model.loadPickerData()
        let reopened = RandomBookPickerModel(repository: repository)
        await reopened.loadPickerData()
        XCTAssertEqual(reopened.carouselBooks.first?.id, finalWinner)
        XCTAssertEqual(reopened.carouselOffset, 0)
        XCTAssertTrue(reopened.allScopesSelected)
        reopened.toggleAllScopes()
        XCTAssertTrue(reopened.selectedScopes.isEmpty)
        let group = try await repository.createGroup(name: "三态测试")
        await reopened.loadPickerData()
        reopened.toggleScope(.ungrouped)
        XCTAssertFalse(reopened.allScopesSelected)
        reopened.toggleAllScopes()
        XCTAssertTrue(reopened.allScopesSelected, "半选点击必须变为全选")
        XCTAssertTrue(reopened.selectedScopes.contains(.group(group.id)))
        await reopened.loadPickerData()
    }

    @MainActor
    func testRandomPickerPersistsScopeChangesInOrder() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, pickerSaveGate: gate)
        let model = RandomBookPickerModel(repository: delayed)
        await model.loadPickerData()
        model.toggleScope(.ungrouped)
        model.toggleScope(.ungrouped)
        for _ in 0..<200 {
            let entered = await gate.entered
            if entered { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        for _ in 0..<20 { await Task.yield() }
        let pendingSaves = await gate.entries
        XCTAssertEqual(pendingSaves, 1)
        await gate.release()
        await model.loadPickerData()
        let persisted = try await repository.fetchRandomPickerState()
        XCTAssertEqual(persisted.selectedScopes, [.ungrouped])
        XCTAssertEqual(model.selectedScopes, [.ungrouped])
    }

    @MainActor
    func testSearchBatchResumesInsideChapterWithoutDuplicatesAndKeepsOriginalByteOffsets() throws {
        let first = String(repeating: "前🙂目标e\u{301}。", count: 43)
        let second = "下一章目标。"
        let fixture = try makeSearchFixture(texts: [first, "没有匹配的章节", second])
        var position = SearchPosition.start
        var cache: SearchChapterCache?
        var found: [ReaderSearchResult] = []
        var counts: [Int] = []
        repeat {
            let batch = try ReaderContentSearchViewController.scanBatch(
                book: fixture.book, chapters: fixture.chapters, startPosition: position, limit: 20,
                keyword: "目标", filterRules: [], cachedChapter: cache, fileStore: fixture.fileStore
            )
            counts.append(batch.results.count)
            found.append(contentsOf: batch.results)
            position = batch.nextPosition
            cache = batch.cachedChapter
        } while position.chapterIndex < fixture.chapters.count
        XCTAssertEqual(counts, [20, 20, 4])
        let unitLength = "前🙂目标e\u{301}。".utf8.count
        XCTAssertEqual(Array(found.prefix(43)).map(\.offset), (0..<43).map { $0 * unitLength + "前🙂".utf8.count })
        XCTAssertTrue(found.prefix(43).allSatisfy { $0.chapterID == fixture.chapters[0].id })
        XCTAssertEqual(found.last?.chapterID, fixture.chapters[2].id)
        XCTAssertEqual(found.last?.offset, "下一章".utf8.count)
    }

    @MainActor
    func testSearchSkipsUnmatchedUnfilteredChaptersButStillFindsFilteredJoinsAndReplacements() throws {
        let fixture = try makeSearchFixture(texts: ["青广告冥剑 提示", "CAFE café cafe\u{301} 🙂"])
        let miss = try ReaderContentSearchViewController.scanBatch(
            book: fixture.book, chapters: fixture.chapters, startPosition: .start, limit: 20,
            keyword: "不存在", filterRules: [], cachedChapter: nil, fileStore: fixture.fileStore
        )
        XCTAssertTrue(miss.results.isEmpty)
        XCTAssertNil(miss.cachedChapter, "未命中章不构建或缓存偏移映射")
        XCTAssertEqual(miss.nextPosition.chapterIndex, 2)
        let insensitive = try ReaderContentSearchViewController.scanBatch(
            book: fixture.book, chapters: fixture.chapters, startPosition: .start, limit: 20,
            keyword: "cafe", filterRules: [], cachedChapter: nil, fileStore: fixture.fileStore
        )
        XCTAssertEqual(insensitive.results.map(\.offset), [0, "CAFE ".utf8.count, "CAFE café ".utf8.count])
        let rules = [("广告", Optional<String>.none), ("提示", "通知")].map {
            TextFilterRule(id: UUID(), bookID: fixture.book.id, source: $0.0, replacement: $0.1, createdAt: Date())
        }
        for (keyword, offset) in [("青冥剑", 0), ("通知", "青广告冥剑 ".utf8.count)] {
            let batch = try ReaderContentSearchViewController.scanBatch(
                book: fixture.book, chapters: fixture.chapters, startPosition: .start, limit: 20,
                keyword: keyword, filterRules: rules, cachedChapter: nil, fileStore: fixture.fileStore
            )
            XCTAssertEqual(batch.results.count, 1)
            XCTAssertEqual(batch.results.first?.offset, offset)
            XCTAssertTrue(batch.results.first?.snippet.contains(keyword) == true)
        }
        let handle = try FileHandle(forReadingFrom: fixture.fileStore.contentURL(for: fixture.book.id))
        defer { try? handle.close() }
        // 共用句柄支持任意章节顺序，不关闭调用方的句柄。
        for index in [1, 0, 1] {
            let text = try ChapterTextReader.readText(chapter: fixture.chapters[index], using: handle)
            XCTAssertEqual(text, index == 0 ? "青广告冥剑 提示" : "CAFE café cafe\u{301} 🙂")
        }
    }

    @MainActor
    func testSearchBatchCancellationStopsBeforeReadingFile() async throws {
        let fixture = try makeSearchFixture(texts: ["正文目标"])
        let worker = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            return try ReaderContentSearchViewController.scanBatch(
                book: fixture.book, chapters: fixture.chapters, startPosition: .start, limit: 20,
                keyword: "目标", filterRules: [], cachedChapter: nil, fileStore: fixture.fileStore
            )
        }
        worker.cancel()
        do {
            _ = try await worker.value
            XCTFail("已取消的扫描不应继续返回结果")
        } catch is CancellationError {
        }
    }

    func testSearchSnippetKeepsKeywordNearFrontAndDoesNotBorrowOtherParagraphs() throws {
        for newline in ["\n", "\r\n", "\r", "\u{2028}"] {
            let text = "上一段无关内容" + newline + "　　萧炎深吸一口气。" + newline + "下一段不应该显示"
            let range = try XCTUnwrap(text.range(of: "萧炎"))
            XCTAssertEqual(ReaderContentSearchViewController.snippet(in: text, around: range), "萧炎深吸一口气。")
        }
        for keyword in ["青冥剑", "太古星辰引气诀", "👨‍👩‍👧‍👦", "e\u{301}"] {
            let text = String(repeating: "前", count: 80) + keyword + String(repeating: "后", count: 80)
            let range = try XCTUnwrap(text.range(of: keyword))
            let snippet = ReaderContentSearchViewController.snippet(in: text, around: range)
            XCTAssertTrue(snippet.hasPrefix("…"))
            let match = try XCTUnwrap(snippet.range(of: keyword))
            XCTAssertLessThanOrEqual(snippet.distance(from: snippet.startIndex, to: match.lowerBound), 13)
            XCTAssertEqual(snippet.distance(from: match.upperBound, to: snippet.endIndex), 56)
        }
    }

    @MainActor
    func testSearchPullWaitsForReleaseAndReboundAndCoexistsWithClickLoading() async throws {
        let fixture = try makeSearchFixture(texts: [String(repeating: "目标。", count: 75)])
        let controller = ReaderContentSearchViewController(
            book: fixture.book, fileStore: fixture.fileStore, chapters: fixture.chapters,
            filterRules: [], initialKeyword: "目标", onSelect: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let footer = try XCTUnwrap(table.tableFooterView as? UIButton)
        let stack = try XCTUnwrap(footer.subviews.compactMap { $0 as? UIStackView }.first)
        let label = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UILabel }.first)
        let spinner = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UIActivityIndicatorView }.first)
        func waitForCount(_ count: Int) async throws {
            for _ in 0..<200 {
                if table.numberOfSections == 1 && table.numberOfRows(inSection: 0) == count && footer.isEnabled { return }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            XCTFail("搜索批次未按期显示 \(count) 条结果")
        }
        try await waitForCount(20)
        XCTAssertFalse(spinner.isAnimating)
        XCTAssertEqual(footer.bounds.height, 44)
        let scroll = SearchPullTestScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 300))
        scroll.contentInsetAdjustmentBehavior = .never
        controller.view.addSubview(scroll)
        scroll.layoutIfNeeded()
        scroll.contentSize = CGSize(width: 320, height: 2000)
        // 惯性到达底部不能触发；实际手指上拉期间只更新提示，松手前不扫描。
        scroll.testDragging = true
        controller.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 1720
        controller.scrollViewDidScroll(scroll)
        XCTAssertEqual(label.text, NSLocalizedString("reader.search.pullMore", comment: ""))
        scroll.testDragging = false
        controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
        scroll.contentOffset.y = 1800
        controller.scrollViewDidScroll(scroll)
        controller.scrollViewDidEndDecelerating(scroll)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        scroll.testDragging = true
        controller.scrollViewWillBeginDragging(scroll)
        controller.scrollViewDidScroll(scroll)
        XCTAssertEqual(label.text, NSLocalizedString("reader.search.releaseMore", comment: ""))
        // 拉够后又收回到阈值内，松手不能加载。
        scroll.contentOffset.y = 1730
        controller.scrollViewDidScroll(scroll)
        scroll.testDragging = false
        controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
        controller.scrollViewDidEndDecelerating(scroll)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        scroll.testDragging = true
        controller.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 1800
        controller.scrollViewDidScroll(scroll)
        XCTAssertEqual(label.text, NSLocalizedString("reader.search.releaseMore", comment: ""))
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        scroll.testDragging = false
        controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
        XCTAssertTrue(spinner.isAnimating)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20, "回弹结束前不扫描")
        scroll.contentOffset.y = 1700
        controller.scrollViewDidEndDecelerating(scroll)
        try await waitForCount(40)
        controller.scrollViewDidScroll(scroll)
        controller.scrollViewDidEndDecelerating(scroll)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 40, "同一轮回弹不能连续加载")
        footer.sendActions(for: .touchUpInside)
        XCTAssertTrue(spinner.isAnimating)
        try await waitForCount(60)
        // 不产生减速的松手也在回弹动画完成后继续加载。
        scroll.testDragging = true
        controller.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 1760
        controller.scrollViewDidScroll(scroll)
        scroll.testDragging = false
        controller.scrollViewDidEndDragging(scroll, willDecelerate: false)
        for _ in 0..<200 {
            if table.numberOfRows(inSection: 0) == 75 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 75)
        XCTAssertFalse(spinner.isAnimating)
        XCTAssertFalse(footer.isEnabled)
        let header = try XCTUnwrap(controller.tableView(table, viewForHeaderInSection: 0))
        XCTAssertEqual(header.backgroundColor, .systemBackground)
        XCTAssertEqual(header.subviews.filter { $0.backgroundColor == .separator }.count, 1)
    }

    @MainActor
    func testSearchNoResultsOnlyShowsCenteredMessageAndFooterAdaptsToLargeText() async throws {
        let fixture = try makeSearchFixture(texts: ["正文内容"])
        let controller = ReaderContentSearchViewController(
            book: fixture.book, fileStore: fixture.fileStore, chapters: fixture.chapters,
            filterRules: [], initialKeyword: "不存在", onSelect: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        let search = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UISearchBar }.first)
        search.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(search.searchTextField.bounds.height, SearchFieldStyle.height - 1,
            "内容搜索输入框不能被背景图压缩")
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let footer = try XCTUnwrap(table.tableFooterView as? UIButton)
        for _ in 0..<200 {
            if table.backgroundView is UILabel { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let message = try XCTUnwrap(table.backgroundView as? UILabel)
        XCTAssertEqual(message.text, String(format: NSLocalizedString("reader.search.empty", comment: ""), "不存在"))
        XCTAssertEqual(message.textAlignment, .center)
        XCTAssertTrue(footer.isHidden)
        XCTAssertEqual(footer.bounds.height, 0)
        let stack = try XCTUnwrap(footer.subviews.compactMap { $0 as? UIStackView }.first)
        let label = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UILabel }.first)
        XCTAssertNil(label.text)
        XCTAssertFalse(stack.arrangedSubviews.compactMap { $0 as? UIActivityIndicatorView }.contains { $0.isAnimating })

        let content = try makeSearchFixture(texts: [String(repeating: "目标。", count: 30)])
        let large = ReaderContentSearchViewController(
            book: content.book, fileStore: content.fileStore, chapters: content.chapters,
            filterRules: [], initialKeyword: "目标", onSelect: { _ in }
        )
        controller.addChild(large)
        controller.setOverrideTraitCollection(UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge), forChild: large)
        controller.view.addSubview(large.view)
        large.view.frame = controller.view.bounds
        large.didMove(toParent: controller)
        large.view.layoutIfNeeded()
        let largeTable = try XCTUnwrap(large.view.subviews.compactMap { $0 as? UITableView }.first)
        let largeFooter = try XCTUnwrap(largeTable.tableFooterView as? UIButton)
        for _ in 0..<200 {
            if largeFooter.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(largeFooter.isEnabled)
        XCTAssertGreaterThan(largeFooter.bounds.height, 44)
    }

    @MainActor
    func testInterruptedSearchPullRestoresFooterWithoutLoadingAndIgnoresOldCompletion() async throws {
        let fixture = try makeSearchFixture(texts: [String(repeating: "目标。", count: 45)])
        let controller = ReaderContentSearchViewController(
            book: fixture.book, fileStore: fixture.fileStore, chapters: fixture.chapters,
            filterRules: [], initialKeyword: "目标", onSelect: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        let footer = try XCTUnwrap(table.tableFooterView as? UIButton)
        let stack = try XCTUnwrap(footer.subviews.compactMap { $0 as? UIStackView }.first)
        let spinner = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UIActivityIndicatorView }.first)
        for _ in 0..<200 {
            if footer.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        let scroll = SearchPullTestScrollView(frame: CGRect(x: 0, y: 0, width: 320, height: 300))
        scroll.contentInsetAdjustmentBehavior = .never
        controller.view.addSubview(scroll)
        scroll.layoutIfNeeded()
        scroll.contentSize = CGSize(width: 320, height: 2000)
        func startRebound() -> (Bool) -> Void {
            scroll.testDragging = true
            controller.scrollViewWillBeginDragging(scroll)
            scroll.contentOffset.y = 1780
            controller.scrollViewDidScroll(scroll)
            scroll.testDragging = false
            // 先进入等待回弹态，再显式驱动生产代码使用的动画完成回调。
            controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
            return controller.makePullReboundCompletion()
        }
        let interrupted = startRebound()
        XCTAssertTrue(spinner.isAnimating)
        XCTAssertFalse(footer.isEnabled)
        // 不依赖模拟器是否启用动画或某一帧的执行时机。
        interrupted(false)
        XCTAssertTrue(footer.isEnabled)
        XCTAssertFalse(spinner.isAnimating)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        let staleCompletion = startRebound()
        // 新交互使旧 completion 失效，完成和中断都不能清掉新的 armed 提示。
        scroll.testDragging = true
        controller.scrollViewWillBeginDragging(scroll)
        scroll.contentOffset.y = 1780
        controller.scrollViewDidScroll(scroll)
        staleCompletion(false)
        staleCompletion(true)
        let label = try XCTUnwrap(stack.arrangedSubviews.compactMap { $0 as? UILabel }.first)
        XCTAssertEqual(label.text, NSLocalizedString("reader.search.releaseMore", comment: ""))
        XCTAssertFalse(spinner.isAnimating)
        XCTAssertEqual(table.numberOfRows(inSection: 0), 20)
        controller.scrollViewDidEndDragging(scroll, willDecelerate: true)
        XCTAssertTrue(spinner.isAnimating)
        scroll.testDragging = false
        scroll.contentOffset.y = 1700
        controller.scrollViewDidEndDecelerating(scroll)
        for _ in 0..<200 {
            if table.numberOfRows(inSection: 0) == 40 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(table.numberOfRows(inSection: 0), 40)
    }

    @MainActor
    func testContentSearchCancelsDebounceDuringMarkedTextAndSearchesCommittedText() async throws {
        let fixture = try makeSearchFixture(texts: ["目标正文。"])
        let controller = ReaderContentSearchViewController(book: fixture.book, fileStore: fixture.fileStore,
            chapters: fixture.chapters, filterRules: [], onSelect: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.view.layoutIfNeeded()
        let bar = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UISearchBar }.first)
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        bar.text = "目标"
        controller.searchBar(bar, textDidChange: "目标")
        bar.searchTextField.becomeFirstResponder()
        bar.searchTextField.setMarkedText("mubiao", selectedRange: NSRange(location: 6, length: 0))
        XCTAssertNotNil(bar.searchTextField.markedTextRange)
        controller.searchBar(bar, textDidChange: "mubiao")
        try await Task.sleep(nanoseconds: 350_000_000)
        XCTAssertEqual(table.numberOfSections, 0, "组词期间不能提交旧防抖结果或拼音扫描")
        bar.searchTextField.unmarkText()
        bar.text = "目标"
        controller.searchBar(bar, textDidChange: "目标")
        try await waitForImportUI { table.numberOfSections == 1 && table.numberOfRows(inSection: 0) == 1 }
    }

    @MainActor
    func testSearchRestartsWhenKeywordChangesBeforeInitialScanCompletes() async throws {
        let fixture = try makeFileBackedBookFixture()
        let controller = ReaderContentSearchViewController(
            book: fixture.book, fileStore: fixture.fileStore, chapters: fixture.chapters,
            filterRules: [], initialKeyword: "Chapter", onSelect: { _ in }
        )
        controller.loadViewIfNeeded()
        let searchBar = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UISearchBar }.first)
        let table = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? UITableView }.first)
        // 在初始扫描挂起时替换为另一个非空关键词。
        controller.searchBar(searchBar, textDidChange: "下一页")
        for _ in 0..<200 {
            if table.numberOfSections > 0 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(table.numberOfSections, 1)
        if table.numberOfSections > 0 { XCTAssertEqual(table.numberOfRows(inSection: 0), 1) }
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

    @MainActor
    func testBookDetailIntroUsesNativeTruncationWithin160Points() throws {
        let fixture = makeBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        for text in ["短简介。", String(repeating: "完整简介应保留，只有展示受高度限制。\n", count: 40),
                     String(repeating: "🙂e\u{301}中文混排不会突破简介高度。", count: 80)] {
            var book = fixture.book
            book.intro = text
            let page = ReaderBookDetailViewController(book: book, repository: repository, chapters: fixture.chapters,
                selectedChapterIndex: 0, onBookUpdated: { _ in }, onBookmarksChanged: { _ in }, onSelectCatalogTarget: { _ in })
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = page
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            page.view.layoutIfNeeded()
            func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
            let label = try XCTUnwrap(views(page.view).compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "book-detail-intro" })
            XCTAssertEqual(label.text, text.trimmingCharacters(in: .whitespacesAndNewlines))
            XCTAssertLessThanOrEqual(label.bounds.height, 160)
            XCTAssertEqual(label.lineBreakMode, .byTruncatingTail)
            XCTAssertGreaterThan(label.numberOfLines, 0)
            let textBounds = CGRect(x: 0, y: 0, width: label.bounds.width, height: .greatestFiniteMagnitude)
            XCTAssertLessThanOrEqual(ceil(label.textRect(forBounds: textBounds, limitedToNumberOfLines: label.numberOfLines).height), 160,
                                     "实际文字行必须完整容纳，不能只靠高度约束压住")
            XCTAssertFalse(views(page.view).contains { $0.accessibilityIdentifier == "book-detail-intro-toggle" })
            XCTAssertNil(page.navigationItem.leftBarButtonItem, "返回项应由系统导航栏生成")
            XCTAssertEqual(page.navigationItem.backButtonTitle, NSLocalizedString("common.back", comment: ""))
            XCTAssertEqual(book.intro, text)
        }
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
        let imported = try await service.importBook(from: source)
        XCTAssertEqual(imported.intro, String(repeating: "首", count: 99) + "。")
        let loaded = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
        XCTAssertEqual(loaded.first?.intro, imported.intro)
        let manualSource = source.deletingLastPathComponent().appendingPathComponent("manual.txt")
        try Data((text + "不同正文").utf8).write(to: manualSource)
        let manual = try await service.importBook(from: manualSource,
            metadata: ImportBookMetadata(title: "手填", author: nil, intro: "我的完整简介"))
        XCTAssertEqual(manual.intro, "我的完整简介")
    }

    @MainActor
    func testDetailDoesNotFillEmptyIntroWhenEditingOtherMetadata() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let imported = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let book = try await repository.updateBookDetails(id: imported.id, title: imported.title, author: nil, intro: nil)
        var saved: Book?
        let page = ReaderBookDetailViewController(book: book, repository: repository,
            chapters: fixture.chapters, selectedChapterIndex: 0,
            onBookUpdated: { saved = $0 }, onBookmarksChanged: { _ in }, onSelectCatalogTarget: { _ in })
        let navigation = UINavigationController(rootViewController: page)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        page.view.layoutIfNeeded()
        _ = page.perform(try XCTUnwrap(page.navigationItem.rightBarButtonItem?.action))
        let editor = try XCTUnwrap(navigation.topViewController as? ReaderBookDetailEditViewController)
        editor.loadViewIfNeeded()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let intro = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextView }.first)
        XCTAssertTrue(intro.text.isEmpty)
        let title = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextField }.first)
        title.text = "只改书名"
        title.sendActions(for: .editingChanged)
        for _ in 0..<200 {
            if editor.navigationItem.rightBarButtonItem?.isEnabled == true { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        _ = editor.perform(try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action))
        for _ in 0..<200 {
            if saved != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(saved?.title, "只改书名")
        XCTAssertNil(saved?.intro)
    }

    @MainActor
    func testBookTagsFitCardAndReflowWhenContainerWidthChanges() throws {
        let host = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
        let wrap = ReaderTagBubbleWrapView()
        host.addSubview(wrap)
        let width = wrap.widthAnchor.constraint(equalToConstant: 340)
        NSLayoutConstraint.activate([wrap.leadingAnchor.constraint(equalTo: host.leadingAnchor),
                                     wrap.topAnchor.constraint(equalTo: host.topAnchor), width])
        wrap.configure(tags: [String(repeating: "长标签🙂", count: 30), "玄幻", "修仙", "冒险", "奇幻"].map {
            BookTag(id: UUID(), name: $0, createdAt: Date())
        })
        host.layoutIfNeeded()
        let oldHeight = wrap.bounds.height
        width.constant = 100
        host.setNeedsLayout()
        host.layoutIfNeeded()
        host.layoutIfNeeded()
        XCTAssertGreaterThan(wrap.bounds.height, oldHeight)
        XCTAssertEqual(wrap.bounds.height, wrap.intrinsicContentSize.height)
        for label in wrap.subviews.compactMap({ $0 as? UILabel }) {
            XCTAssertLessThanOrEqual(label.frame.maxX, wrap.bounds.width)
            XCTAssertLessThanOrEqual(label.frame.maxY, wrap.bounds.height)
            XCTAssertEqual(label.lineBreakMode, .byTruncatingTail)
            XCTAssertTrue(label.textColor.isEqual(try XCTUnwrap(UIColor(named: "AccentColor"))))
        }
        wrap.tintColor = .red
        XCTAssertTrue(wrap.subviews.compactMap { $0 as? UILabel }.allSatisfy { $0.textColor.isEqual(UIColor.red) })
    }

    @MainActor
    func testBookEditorWarnsOnDirtyBackAndEdgeSwipeButLeavesUnchangedDraftDirectly() async throws {
        let fixture = makeBookFixture()
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        let originalDelegate = BookEditorNavigationTestDelegate()
        navigation.delegate = originalDelegate
        let transitions = LibraryNavigationTransitions()
        transitions.install(on: navigation, root: root)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        var book = fixture.book
        book.intro = String(repeating: "长简介内容。\n", count: 80)
        let editor = ReaderBookDetailEditViewController(book: book, repository: PreviewLibraryRepository(), onSaved: { _ in })
        XCTAssertFalse(editor.isViewLoaded)
        XCTAssertFalse(editor.hasUnsavedChanges, "尚未加载的输入控件不代表用户清空了正文")
        navigation.pushViewController(editor, animated: false)
        try await waitForImportUI { editor.viewIfLoaded?.window != nil && navigation.transitionCoordinator == nil }
        editor.view.layoutIfNeeded()
        XCTAssertFalse(editor.hasUnsavedChanges)
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let intro = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextView }.first)
        XCTAssertGreaterThan(intro.bounds.height, 200)
        XCTAssertFalse(intro.isScrollEnabled)
        XCTAssertEqual(intro.contentOffset.y, 0, accuracy: 1)
        XCTAssertNil(editor.navigationItem.leftBarButtonItem, "不得用自定义箭头替代系统返回")
        XCTAssertEqual(editor.navigationItem.backButtonTitle, NSLocalizedString("common.back", comment: ""))
        let fields = views(editor.view).compactMap { $0 as? UITextField }
        let author = try XCTUnwrap(fields.last)
        author.text = "修改后的作者"
        XCTAssertTrue(editor.hasUnsavedChanges)
        XCTAssertTrue(navigation.delegate === editor, "离场起手前必须由编辑页保护导航")
        // 模拟旋转和 SwiftUI 重绘反复安装书架代理，不能抢占编辑页或改变原代理链。
        for _ in 0..<3 {
            transitions.install(on: navigation, root: root)
            XCTAssertTrue(navigation.delegate === editor)
            XCTAssertEqual(editor.navigationControllerSupportedInterfaceOrientations(navigation), .portrait)
            XCTAssertEqual(editor.navigationControllerPreferredInterfaceOrientationForPresentation(navigation), .portrait)
            XCTAssertNil(editor.navigationController(navigation, animationControllerFor: .push, from: editor, to: UIViewController()))
        }
        navigation.popViewController(animated: true)
        try await waitForImportUI { editor.presentedViewController is UIAlertController && navigation.transitionCoordinator == nil }
        let alert = try XCTUnwrap(editor.presentedViewController as? UIAlertController)
        XCTAssertTrue(navigation.topViewController === editor, "取消离场必须恢复编辑页及导航栈")
        XCTAssertTrue(navigation.delegate === editor, "取消离场后必须继续保护下一次返回")
        XCTAssertEqual(alert.title, NSLocalizedString("reader.bookDetail.unsavedTitle", comment: ""))
        XCTAssertEqual(Set(alert.actions.map(\.style.rawValue)), Set([UIAlertAction.Style.cancel.rawValue, UIAlertAction.Style.destructive.rawValue]))
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            editor.dismiss(animated: false) { continuation.resume() }
        }
        XCTAssertFalse(editor.gestureRecognizerShouldBegin(try XCTUnwrap(navigation.interactivePopGestureRecognizer)))
        XCTAssertTrue(navigation.topViewController === editor)
        XCTAssertNotNil(editor.presentedViewController as? UIAlertController)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            editor.dismiss(animated: false) { continuation.resume() }
        }
        author.text = fixture.book.author ?? ""
        XCTAssertFalse(editor.hasUnsavedChanges)
        navigation.popViewController(animated: true)
        try await waitForImportUI { navigation.topViewController === root && navigation.transitionCoordinator == nil }
        XCTAssertTrue(navigation.delegate === transitions, "真正离场后应归还书架代理")
        transitions.install(on: navigation, root: root)
        XCTAssertEqual(transitions.navigationControllerSupportedInterfaceOrientations(navigation), .portrait)
        XCTAssertEqual(transitions.navigationControllerPreferredInterfaceOrientationForPresentation(navigation), .portrait)
        XCTAssertGreaterThan(originalDelegate.orientationQueries, 3, "最初的代理必须保留并继续接收转发")
    }

    @MainActor
    func testBookEditorKeepsNativeReturnBlockedUntilDelayedSaveCompletes() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, bookDetailsSaveGate: gate)
        let root = UIViewController()
        let navigation = UINavigationController(rootViewController: root)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        var saved: Book?
        let editor = ReaderBookDetailEditViewController(book: book, repository: delayed) { saved = $0 }
        navigation.pushViewController(editor, animated: false)
        try await waitForImportUI { editor.navigationItem.rightBarButtonItem?.isEnabled == true }
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let title = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextField }.first)
        title.text = "延迟写入的新书名"
        title.sendActions(for: .editingChanged)
        _ = editor.perform(try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action))
        try await waitForReviewGate(gate)
        XCTAssertNotNil(editor.navigationController(navigation, animationControllerFor: .pop, from: editor, to: root))
        navigation.popViewController(animated: true)
        try await waitForImportUI { navigation.transitionCoordinator == nil && navigation.topViewController === editor }
        XCTAssertNil(editor.presentedViewController, "保存途中阻止返回，不弹出放弃保存提示")
        XCTAssertNil(saved)
        XCTAssertFalse(editor.gestureRecognizerShouldBegin(try XCTUnwrap(navigation.interactivePopGestureRecognizer)))
        await gate.release()
        try await waitForImportUI { saved != nil && navigation.topViewController === root && navigation.transitionCoordinator == nil }
        XCTAssertEqual(saved?.title, "延迟写入的新书名")
        XCTAssertNil(navigation.delegate)
    }

    @MainActor
    func testBookEditorOuterScrollFollowsCaretAfterGrowingIntroAndMovingSelection() async throws {
        let fixture = makeBookFixture()
        let editor = ReaderBookDetailEditViewController(book: fixture.book, repository: PreviewLibraryRepository(), onSaved: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = editor
        window.makeKeyAndVisible()
        defer { editor.view.endEditing(true); window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { editor.viewIfLoaded?.window != nil }
        editor.view.layoutIfNeeded()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let intro = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextView }.first)
        let scroll = try XCTUnwrap(editor.view.subviews.compactMap { $0 as? UIScrollView }.first)
        XCTAssertTrue(intro.becomeFirstResponder())
        intro.text = String(repeating: "持续输入的长简介。\n", count: 100)
        intro.selectedRange = NSRange(location: (intro.text as NSString).length, length: 0)
        editor.textViewDidChange(intro)
        editor.view.layoutIfNeeded()
        let end = try XCTUnwrap(intro.selectedTextRange?.end)
        let bottomCaret = intro.convert(intro.caretRect(for: end), to: scroll)
        XCTAssertGreaterThanOrEqual(scroll.contentSize.height, bottomCaret.maxY)
        XCTAssertFalse(scroll.hasAmbiguousLayout)
        XCTAssertLessThanOrEqual(bottomCaret.maxY, scroll.bounds.maxY + 1)
        XCTAssertGreaterThan(scroll.contentOffset.y, 0)
        intro.selectedRange = NSRange(location: 0, length: 0)
        editor.textViewDidChangeSelection(intro)
        let start = try XCTUnwrap(intro.selectedTextRange?.end)
        let topCaret = intro.convert(intro.caretRect(for: start), to: scroll)
        XCTAssertGreaterThanOrEqual(topCaret.minY, scroll.bounds.minY - 1)
        XCTAssertFalse(intro.isScrollEnabled)
    }

    @MainActor
    func testReaderCancelledReturnToLibraryClosesMenu() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
                                            onClose: {}, onStatusBarHiddenChange: { _ in })
        let navigation = UINavigationController(rootViewController: UIViewController())
        let driver = ReaderAuxiliaryReturnTestDriver()
        navigation.delegate = driver
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        let originalIdleTimer = UIApplication.shared.isIdleTimerDisabled
        defer {
            navigation.delegate = nil
            window.isHidden = true
            window.rootViewController = nil
            UIApplication.shared.isIdleTimerDisabled = originalIdleTimer
        }
        navigation.pushViewController(reader, animated: false)
        try await waitForImportUI { reader.viewIfLoaded?.window != nil && navigation.transitionCoordinator == nil }
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        menu.setMenuVisible(true, animated: false)
        driver.interaction = UIPercentDrivenInteractiveTransition()
        navigation.popViewController(animated: true)
        try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
        driver.interaction?.update(0.3)
        driver.interaction?.cancel()
        try await waitForImportUI { navigation.transitionCoordinator == nil && !menu.isMenuVisible }
        XCTAssertTrue(navigation.topViewController === reader)
        XCTAssertFalse(menu.isMenuVisible)
    }

    @MainActor
    func testBookEditorRetriesTagsValidatesTitleAndBoundsIntroHeight() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let imported = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let book = try await repository.updateBookDetails(id: imported.id, title: imported.title, author: nil, intro: nil)
        let tag = try await repository.createTag(name: "原有标签")
        try await repository.setBookTags(bookID: book.id, tagIDs: [tag.id])
        let attempts = TagLoadAttempts()
        let delayed = ModuleReviewRepository(base: repository, tagLoadAttempts: attempts)
        var saved: Book?
        let editor = ReaderBookDetailEditViewController(book: book, repository: delayed) { saved = $0 }
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = editor
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        editor.view.layoutIfNeeded()
        func views(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views($0) } }
        let intro = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextView }.first)
        let placeholder = try XCTUnwrap(intro.subviews.compactMap { $0 as? UILabel }.first)
        XCTAssertEqual(intro.bounds.height, 120)
        XCTAssertFalse(placeholder.isHidden)
        intro.text = String(repeating: "长简介正文。\n", count: 80)
        editor.textViewDidChange(intro)
        editor.view.layoutIfNeeded()
        XCTAssertGreaterThan(intro.bounds.height, 200)
        XCTAssertFalse(intro.isScrollEnabled)
        XCTAssertTrue(placeholder.isHidden)
        intro.text = "短简介"
        editor.textViewDidChange(intro)
        editor.view.layoutIfNeeded()
        XCTAssertEqual(intro.bounds.height, 120)
        XCTAssertFalse(intro.isScrollEnabled)
        for _ in 0..<200 {
            if editor.presentedViewController is UIAlertController { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let alert = try XCTUnwrap(editor.presentedViewController as? UIAlertController)
        XCTAssertTrue(alert.actions.contains { $0.title == NSLocalizedString("common.retry", comment: "") })
        XCTAssertFalse(try XCTUnwrap(editor.navigationItem.rightBarButtonItem).isEnabled)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            editor.dismiss(animated: false) { continuation.resume() }
        }
        let tags = try XCTUnwrap(views(editor.view).compactMap { $0 as? UIButton }.first {
            $0.configuration?.title == NSLocalizedString("reader.bookDetail.retryTags", comment: "")
        })
        XCTAssertNotNil(tags.configuration?.image)
        XCTAssertEqual(tags.configuration?.titleLineBreakMode, .byTruncatingTail)
        XCTAssertNotNil(tags.configuration?.titleTextAttributesTransformer)
        tags.sendActions(for: .touchUpInside)
        for _ in 0..<200 {
            if editor.navigationItem.rightBarButtonItem?.isEnabled == true { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(try XCTUnwrap(editor.navigationItem.rightBarButtonItem).isEnabled)
        let title = try XCTUnwrap(views(editor.view).compactMap { $0 as? UITextField }.first)
        title.text = "　 \n"
        title.sendActions(for: .editingChanged)
        XCTAssertFalse(try XCTUnwrap(editor.navigationItem.rightBarButtonItem).isEnabled)
        _ = editor.perform(try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action))
        XCTAssertNil(saved)
        title.text = "新书名"
        title.sendActions(for: .editingChanged)
        _ = editor.perform(try XCTUnwrap(editor.navigationItem.rightBarButtonItem?.action))
        for _ in 0..<200 {
            if saved != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(saved?.title, "新书名")
        XCTAssertEqual(saved?.intro, "短简介")
        let tagsAfterSaving = try await repository.fetchTags(bookID: book.id)
        XCTAssertEqual(tagsAfterSaving.map(\.id), [tag.id])
    }

    @MainActor
    func testBookEditorWaitsForExistingTagsBeforeSaving() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let tag = try await repository.createTag(name: "已有标签")
        try await repository.setBookTags(bookID: book.id, tagIDs: [tag.id])
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, tagsGate: gate)
        var didSave = false
        let controller = ReaderBookDetailEditViewController(book: book, repository: delayed) { _ in didSave = true }
        controller.loadViewIfNeeded()
        let button = try XCTUnwrap(controller.navigationItem.rightBarButtonItem)
        XCTAssertFalse(button.isEnabled)
        _ = controller.perform(try XCTUnwrap(button.action))
        XCTAssertFalse(didSave)
        await gate.release()
        for _ in 0..<200 {
            if button.isEnabled { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(button.isEnabled)
        _ = controller.perform(try XCTUnwrap(button.action))
        for _ in 0..<200 {
            if didSave { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(didSave)
        let savedTags = try await repository.fetchTags(bookID: book.id)
        XCTAssertEqual(savedTags.map(\.id), [tag.id])
    }

    @MainActor
    func testDelayedMoveRefreshesCurrentScopeInsteadOfCapturedScope() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let groupA = try await repository.createGroup(name: "A")
        let groupB = try await repository.createGroup(name: "B")
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id), targetGroupID: groupA.id)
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
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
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
        for _ in 0..<200 {
            if model.allBooks.first(where: { $0.id == book.id })?.isFavorite == false { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(model.currentScope, .group(group.id))
        XCTAssertTrue(model.books.isEmpty)
        XCTAssertEqual(model.allBooks.first(where: { $0.id == book.id })?.isFavorite, false)
    }

    func testLastPageWidgetProgressMatchesPersistedOriginalAnchor() throws {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let page = ReaderPageModel(
            chapterCount: 2, chapterIndex: 1, pageCount: 2, pageIndex: 1,
            chapterProgress: 1, usesPageIndex: true, originalByteOffset: 100
        )
        let progress = try XCTUnwrap(bridge.readingProgress(from: page))
        XCTAssertEqual(bridge.chapterProgress(from: page), 0.5, accuracy: 0.0001)
        XCTAssertEqual(progress.globalProgress, 2.0 / 3.0, accuracy: 0.0001)
    }

    @MainActor
    private func makeReadyAutoReadReader(mode: ReaderSettings.PageMode, endingText: String? = nil,
        databaseOverride: AppDatabase? = nil, onImported: ((Book, AppFileStore) -> Void)? = nil) async throws -> (ReaderV2ViewController, UIWindow) {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        let body = "第一章 开始\n" + String(repeating: "这是验证自动阅读位置与容器切换的正文。\n", count: 140)
            + "第二章 结束\n" + (endingText ?? String(repeating: "最后一章的正文。\n", count: 100))
        try body.write(to: source, atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try (databaseOverride ?? AppDatabase.inMemory()))
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository).importBook(from: source)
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
                return reader.children.contains { ($0 as? any ReaderContainerProtocol)?.currentPageModel?.isNormal == true }
            }
        } catch {
            window.isHidden = true
            window.rootViewController = nil
            throw error
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        return (reader, window)
    }

    @MainActor
    func testAutoReadSpeedSaveFailureStopsBeforeAlertAndRestoresPersistedSpeed() async throws {
        for mode in [ReaderSettings.PageMode.scroll, .paged] {
            let database = try AppDatabase.inMemory()
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode, databaseOverride: database)
            defer { window.isHidden = true; window.rootViewController = nil }
            reader.requestStartAutoReading()
            try await waitForImportUI { reader.isAutoReading }
            try await database.writer.write { db in
                try db.execute(sql: "CREATE TRIGGER reject_auto_speed BEFORE UPDATE ON app_settings WHEN NEW.key = 'reader.settings' BEGIN SELECT RAISE(ABORT, '测试自动阅读调速保存失败'); END")
            }
            let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
            panel.speedSlider.value = ReaderV2AutoReadPanelView.sliderValue(forSpeed: 100)
            panel.speedSlider.sendActions(for: .touchUpInside)
            try await waitForImportUI { reader.presentedViewController is UIAlertController }
            XCTAssertFalse(reader.isAutoReading, "错误弹窗背后正文必须停止")
            XCTAssertEqual(panel.speedSlider.value, ReaderV2AutoReadPanelView.sliderValue(forSpeed: ReaderSettings.defaultAutoReadSpeed))
            XCTAssertTrue(reader.children.contains {
                ($0 as? any ReaderContainerProtocol)?.turnPageType == ReaderThemeManager.turnPageType(from: ReaderSettings(pageMode: mode))
            })
            let spinner = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? UIActivityIndicatorView }.first)
            XCTAssertFalse(spinner.isAnimating)
        }
    }

    @MainActor
    func testAutoReadAtShortFinalPagedOrCurlPageKeepsOriginalPageAndProgress() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl] {
            let database = try AppDatabase.inMemory()
            var bookID: UUID?
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode, endingText: "故事结束。\n", databaseOverride: database) { book, _ in
                bookID = book.id
            }
            let repository = GRDBLibraryRepository(database: database)
            let id = try XCTUnwrap(bookID)
            defer { window.isHidden = true; window.rootViewController = nil }
            let container = try XCTUnwrap(reader.children.compactMap { $0 as? any ReaderContainerProtocol }.first)
            var target = try XCTUnwrap(container.currentPageModel)
            try await waitForImportUI {
                for _ in 0..<100 {
                    if target.chapterIndex == target.chapterCount - 1, target.pageIndex == target.pageCount - 1 { return true }
                    guard let next = container.adjacentPageModel?(target, 1) else { return false }
                    target = next
                }
                return false
            }
            let page = try XCTUnwrap(container.makePageController?(target))
            container.display(pageModel: target, pageController: page, direction: .forward, animated: false)
            container.onPageTurnCompleted?(target)
            // 等待手动翻到末页的真实进度写入，随后验证自动阅读没有把它倒写。
            for _ in 0..<200 {
                let saved = try await repository.fetchReadingProgress(bookID: id)
                if saved?.chapterOffset == Int64(target.originalByteOffset ?? -1), saved?.pageIndex == target.pageIndex { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let before = try await repository.fetchReadingProgress(bookID: id)
            reader.requestStartAutoReading()
            try await waitForImportUI { !reader.isPreparingAutoRead }
            XCTAssertFalse(reader.isAutoReading)
            XCTAssertTrue(reader.children.contains { $0 === container.viewController })
            XCTAssertEqual(container.currentPageModel?.chapterIndex, target.chapterIndex)
            XCTAssertEqual(container.currentPageModel?.pageIndex, target.pageIndex)
            let after = try await repository.fetchReadingProgress(bookID: id)
            XCTAssertEqual(after, before)
        }
    }

    @MainActor
    func testAutoReadNaturalEndRestoresFullyVisibleShortFinalPage() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged, endingText: "故事结束。\n")
        defer { window.isHidden = true; window.rootViewController = nil }
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        let table = scroll.tableView
        let bottom = max(-table.adjustedContentInset.top, table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height)
        table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        table.layoutIfNeeded()
        XCTAssertEqual(scroll.fullyVisibleLastPageModel()?.chapterIndex, 1)
        try await waitForImportUI {
            guard !reader.isAutoReading, let container = reader.children.compactMap({ $0 as? ReaderPageContainer }).first else { return false }
            return container.currentPageModel?.chapterIndex == 1 && container.currentPageModel?.pageIndex == 0
        }
    }

    @MainActor
    func testCancelledReflowClearsSpinnerAndFailedModeRestoreCanRetrySameSetting() async throws {
        var contentURL: URL?
        var bookID: UUID?
        let database = try AppDatabase.inMemory()
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged, databaseOverride: database) { book, store in
            bookID = book.id
            contentURL = try? store.url(forRelativePath: book.sourcePath)
        }
        defer { window.isHidden = true; window.rootViewController = nil }
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        let url = try XCTUnwrap(contentURL)
        let data = try Data(contentsOf: url)
        try FileManager.default.removeItem(at: url)
        reader.view.frame.size.width = 350
        reader.view.setNeedsLayout()
        reader.view.layoutIfNeeded()
        let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
        panel.exitButton.sendActions(for: .touchUpInside)
        let spinner = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? UIActivityIndicatorView }.first)
        XCTAssertFalse(spinner.isAnimating, "新任务接手时必须清除旧任务的 loading")
        try await waitForImportUI { reader.presentedViewController is UIAlertController }
        XCTAssertTrue(reader.children.contains { $0 is ReaderScrollContainer })
        try data.write(to: url)
        reader.presentedViewController?.dismiss(animated: false)
        try await waitForImportUI { reader.presentedViewController == nil }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        scroll.tableView.setContentOffset(CGPoint(x: 0, y: 180), animated: false)
        scroll.tableView.layoutIfNeeded()
        scroll.scrollViewDidEndDragging(scroll.tableView, willDecelerate: false)
        let expected = try XCTUnwrap(scroll.topVisiblePageModel()?.originalByteOffset)
        XCTAssertGreaterThan(expected, 0)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let repository = GRDBLibraryRepository(database: database)
        var savedOffset: Int64?
        for _ in 0..<200 {
            savedOffset = try await repository.fetchReadingProgress(bookID: try XCTUnwrap(bookID))?.chapterOffset
            if savedOffset == Int64(expected) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(savedOffset, Int64(expected), "恢复失败后拖动和后台保存不能再被旧恢复锚点阻断")
        XCTAssertTrue(reader.children.contains { $0 is ReaderScrollContainer }, "回前台不能自动跳回失败前的陈旧位置")
        let settings = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2SettingsPanelView }.first)
        settings.pageModeControl.selectedSegmentIndex = try XCTUnwrap(ReaderSettings.PageMode.allCases.firstIndex(of: .paged))
        settings.pageModeControl.sendActions(for: .valueChanged)
        try await waitForImportUI {
            reader.children.contains { $0 is ReaderPageContainer && ($0 as? ReaderPageContainer)?.currentPageModel?.isNormal == true }
        }
        XCTAssertFalse(spinner.isAnimating)
    }

    @MainActor
    func testAutoReadStartsInPlaceAndStopsAtFinalChapterReleasingIdleTimer() async throws {
        let originalIdle = UIApplication.shared.isIdleTimerDisabled
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            UIApplication.shared.isIdleTimerDisabled = originalIdle
        }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        let path = try XCTUnwrap(scroll.tableView.indexPathsForVisibleRows?.first)
        let cell = try XCTUnwrap(scroll.tableView.cellForRow(at: path))
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        XCTAssertTrue(scroll.tableView.cellForRow(at: path) === cell, "原地启动不能重建可见 cell")
        XCTAssertFalse(reader.view.gestureRecognizers?.contains { $0 is UILongPressGestureRecognizer && ($0 as? UILongPressGestureRecognizer)?.minimumPressDuration == 0 } ?? false)
        try await waitForImportUI { scroll.sections.last?.chapterIndex == 1 }
        let table = scroll.tableView
        let bottom = max(-table.adjustedContentInset.top, table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height)
        table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        try await waitForImportUI { !reader.isAutoReading }
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "末章停止后必须释放自动阅读的常亮请求")
    }

    @MainActor
    func testAutoReadChapterFailureInBackgroundIsReportedOnlyAfterReturningToEnd() async throws {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        let text = (1...6).map { "第\($0)章 正文\n" + String(repeating: "验证后台章节失败提示和前台恢复的正文。\n", count: 100) }.joined()
        try text.write(to: source, atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository).importBook(from: source)
        try await repository.saveReaderSettings(ReaderSettings(pageMode: .scroll))
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = reader
        window.makeKeyAndVisible()
        reader.beginAppearanceTransition(true, animated: false)
        reader.endAppearanceTransition()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        }
        try await waitForImportUI {
            reader.view.layoutIfNeeded()
            return reader.children.compactMap { $0 as? ReaderScrollContainer }.first?.currentPageModel?.isNormal == true
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        try await waitForImportUI { scroll.sections.contains { $0.chapterIndex == 1 } }
        // 先进入第二章，让第三章处于真实的预载及缓存保留范围，避免在章首空等预载阈值。
        let secondSection = try XCTUnwrap(scroll.sections.firstIndex { $0.chapterIndex == 1 })
        let secondChapterRow = scroll.tableView.rectForRow(at: IndexPath(row: 0, section: secondSection))
        scroll.tableView.setContentOffset(CGPoint(x: 0,
            y: secondChapterRow.minY - scroll.tableView.adjustedContentInset.top), animated: false)
        scroll.tableView.layoutIfNeeded()
        scroll.notifyVisiblePageFromAutoRead()
        scroll.onLoadNextChapter?()
        try await waitForImportUI { scroll.sections.last?.chapterIndex == 2 }
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        // 已显示章节保留在内存，下一章从文件读取时失败。
        try FileManager.default.removeItem(at: fixture.fileStore.contentURL(for: book.id))
        let table = scroll.tableView
        let bottom = max(-table.adjustedContentInset.top, table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height)
        table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        table.layoutIfNeeded()
        scroll.notifyVisiblePageFromAutoRead()
        scroll.onLoadNextChapter?()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNil(reader.presentedViewController, "后台失败不能弹出阅读错误框")
        XCTAssertTrue(reader.isAutoReading, "后台只记录错误，前台触底再停止")
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await waitForImportUI { !reader.isAutoReading && reader.presentedViewController is UIAlertController }
    }

    @MainActor
    func testAutoReadViewportReflowStaysPausedInBackgroundAndResumesAfterDisplay() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        }
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.isAutoReading }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        reader.view.frame.size.width = 350
        reader.view.setNeedsLayout()
        reader.view.layoutIfNeeded()
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        // 重排可以在后台完成，但绝不能重启时钟或移动新旧列表。
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(reader.isAutoReading)
        let afterDisplay = scroll.tableView.contentOffset
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(scroll.tableView.contentOffset, afterDisplay)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        let beforeResume = scroll.tableView.contentOffset.y
        try await waitForImportUI { scroll.tableView.contentOffset.y > beforeResume + 1 }
        let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
        panel.exitButton.sendActions(for: .touchUpInside)
        XCTAssertFalse(reader.isAutoReading)
    }

    @MainActor
    func testAutoReadEntryFromPagedAndCurlLaysOutBeforeRestoringLastPageTextAnchor() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode)
            defer { window.isHidden = true; window.rootViewController = nil }
            let original = try XCTUnwrap(reader.children.compactMap { $0 as? any ReaderContainerProtocol }.first)
            var target = try XCTUnwrap(original.currentPageModel)
            // 直接选择本章末页，更容易暴露零尺寸视口造成的越界与下一帧弹跳。
            for _ in 0..<target.pageCount {
                guard let next = original.adjacentPageModel?(target, 1), next.chapterIndex == target.chapterIndex else { break }
                target = next
            }
            XCTAssertGreaterThan(target.pageIndex, 0)
            let page = try XCTUnwrap(original.makePageController?(target))
            original.display(pageModel: target, pageController: page, direction: .forward, animated: false)
            original.onPageTurnCompleted?(target)
            reader.requestStartAutoReading()
            try await waitForImportUI { reader.isAutoReading }
            let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
            let table = scroll.tableView
            XCTAssertFalse(table.bounds.isEmpty)
            let model = try XCTUnwrap(scroll.currentPageModel)
            let path = try XCTUnwrap(scroll.indexPath(for: model))
            let section = scroll.sections[path.section]
            let map = try XCTUnwrap(section.positionMap)
            let byteOffset = try XCTUnwrap(target.originalByteOffset)
            let index = map.displayUTF16Index(containingOriginalByteOffset: byteOffset) - section.sourceRanges[path.row].location
            let cell = try XCTUnwrap(table.cellForRow(at: path) as? ReaderScrollPageCell)
            let rect = try XCTUnwrap(cell.textView.textRects(for: NSRange(location: index, length: 1)).first)
            let lineY = cell.textView.convert(rect, to: table).minY
            let localIndex = index
            let rowTop = table.rectForRow(at: path).minY
            let expectedTop = localIndex == 0 ? rowTop : max(rowTop, lineY)
            XCTAssertEqual(table.contentOffset.y + table.adjustedContentInset.top, expectedTop, accuracy: 1)
            let offset = table.contentOffset
            reader.view.setNeedsLayout()
            reader.view.layoutIfNeeded()
            XCTAssertEqual(table.contentOffset.y, offset.y, accuracy: 1, "下一轮布局不能再弹跳修正")
            let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
            panel.exitButton.sendActions(for: .touchUpInside)
        }
    }

    @MainActor
    func testAutoReadExitKeepsScrollContainerUntilPagedOrCurlPageIsReady() async throws {
        for mode in [ReaderSettings.PageMode.paged, .curl] {
            let (reader, window) = try await makeReadyAutoReadReader(mode: mode)
            defer { window.isHidden = true; window.rootViewController = nil }
            reader.requestStartAutoReading()
            try await waitForImportUI { reader.isAutoReading }
            let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
            let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
            panel.exitButton.sendActions(for: .touchUpInside)
            XCTAssertFalse(reader.isAutoReading)
            XCTAssertTrue(reader.children.contains { $0 === scroll }, "目标页尚未分页完成前保留原画面")
            try await waitForImportUI {
                reader.view.layoutIfNeeded()
                return reader.children.contains {
                    guard let container = $0 as? any ReaderContainerProtocol else { return false }
                    return container.turnPageType == ReaderThemeManager.turnPageType(from: ReaderSettings(pageMode: mode))
                        && container.currentPageModel?.isNormal == true
                }
            }
        }
    }

    @MainActor
    func testAutoReadPreparationCannotStartAfterLeavingOrBackgrounding() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let controller = ReaderV2ViewController(
            book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        // 等待实际页面显示，冷启动时不能把历史写入或固定延迟当作页面就绪信号。
        var didDisplayPage = false
        for _ in 0..<1000 {
            controller.view.frame = window.bounds
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            didDisplayPage = controller.children.contains { child in
                (child as? any ReaderContainerProtocol)?.currentPageModel?.isNormal == true
            }
            if didDisplayPage { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        guard didDisplayPage else {
            XCTFail("阅读页面未能在测试启动期限内显示")
            return
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        controller.requestStartAutoReading()
        XCTAssertTrue(controller.isPreparingAutoRead)
        controller.beginAppearanceTransition(false, animated: false)
        controller.endAppearanceTransition()
        XCTAssertFalse(controller.isPreparingAutoRead)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(controller.isAutoReading)
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        controller.requestStartAutoReading()
        XCTAssertTrue(controller.isPreparingAutoRead)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(controller.isPreparingAutoRead)
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(controller.isAutoReading)
    }

    @MainActor
    func testAutoReadPanelSurvivesAppSwitcherWhileScrollingPauses() async throws {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        try ("第一章 开始\n" + String(repeating: "用长正文验证切后台时保留自动阅读面板，不提前触发全书结束。\n", count: 180))
            .write(to: source, atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let controller = ReaderV2ViewController(
            book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let originalIdleTimer = UIApplication.shared.isIdleTimerDisabled
        defer {
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            window.isHidden = true
            window.rootViewController = nil
            UIApplication.shared.isIdleTimerDisabled = originalIdleTimer
        }
        controller.beginAppearanceTransition(true, animated: false)
        controller.endAppearanceTransition()
        try await waitForImportUI {
            controller.view.frame = window.bounds
            controller.view.layoutIfNeeded()
            return controller.children.contains {
                ($0 as? any ReaderContainerProtocol)?.currentPageModel?.isNormal == true
            }
        }
        NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        controller.requestStartAutoReading()
        try await waitForImportUI { controller.isAutoReading }
        let panel = try XCTUnwrap(controller.view.subviews.compactMap { $0 as? ReaderV2AutoReadPanelView }.first)
        let scroll = try XCTUnwrap(controller.children.compactMap { $0 as? ReaderScrollContainer }.first?.tableView)
        // 直接操作可见性，测试覆盖真实生命周期回调，不依赖合成屏幕触摸。
        for visible in [true, false] {
            panel.setPanelVisible(visible, animated: false)
            NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
            XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled, "系统失活时不能继续持有自动阅读常亮")
            let offset = scroll.contentOffset
            XCTAssertEqual(panel.isPanelVisible, visible)
            XCTAssertEqual(panel.isHidden, !visible)
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertEqual(scroll.contentOffset, offset, "进入后台缩放期间正文必须暂停")
            NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            XCTAssertEqual(panel.isPanelVisible, visible)
            XCTAssertEqual(panel.isHidden, !visible)
            XCTAssertTrue(controller.isAutoReading, "后台只暂停，不能退出自动阅读")
            NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            XCTAssertEqual(panel.isPanelVisible, visible)
            XCTAssertEqual(panel.isHidden, !visible)
            XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
        }
        panel.exitButton.sendActions(for: .touchUpInside)
        XCTAssertFalse(controller.isAutoReading)
        XCTAssertFalse(panel.isPanelVisible)
    }

    func testFilterOptimizationPreservesChainedRulesAndOriginalEndpoints() {
        func apply(_ text: String, _ pairs: [(String, String?)]) -> FilteredReaderText {
            ReaderTextFilter.apply(rules: pairs.map {
                TextFilterRule(id: UUID(), bookID: UUID(), source: $0.0, replacement: $0.1, createdAt: Date())
            }, to: text)
        }
        let chained = apply("广告", [("广告", "提示"), ("提示", "通知")])
        XCTAssertEqual(chained.displayText, "通知")
        XCTAssertEqual(chained.originalByteOffsetsByUTF16Index, [0, 0, 6])
        let oldFirst = apply("广告", [("广告", "提示"), ("广告", "通知")])
        XCTAssertEqual(oldFirst.displayText, "提示")
        let gap = apply("ABC", [("B", nil), ("C", nil)])
        XCTAssertEqual(gap.displayText, "A")
        XCTAssertEqual(gap.originalByteOffsetsByUTF16Index, [0, 1])
        let shortenedReplacement = apply("广告", [("广告", "AB"), ("B", nil)])
        XCTAssertEqual(shortenedReplacement.displayText, "A")
        XCTAssertEqual(shortenedReplacement.originalByteOffsetsByUTF16Index, [0, 6])
        let emptied = apply("ABC", [("C", nil), ("AB", nil)])
        XCTAssertEqual(emptied.displayText, "")
        XCTAssertEqual(emptied.originalByteOffsetsByUTF16Index, [3])
        let joined = apply("唐广告三", [("广告", nil), ("唐三", nil)])
        XCTAssertEqual(joined.displayText, "")
        XCTAssertEqual(joined.originalByteOffsetsByUTF16Index, [12])
        let combined = apply("e\u{301}广告", [("é", "提示"), ("提示", "通知")])
        XCTAssertEqual(combined.displayText, "通知广告")
        XCTAssertEqual(combined.originalByteOffsetsByUTF16Index, [0, 0, 3, 6, 9])
        let equivalent = apply("é", [("e\u{301}", "A")])
        XCTAssertEqual(equivalent.displayText, "A")
        XCTAssertEqual(equivalent.originalByteOffsetsByUTF16Index, [0, 2])
        let unsplittable = apply("👨‍👩‍👧‍👦", [("👨", nil)])
        XCTAssertEqual(unsplittable.displayText, "👨‍👩‍👧‍👦")
    }

    func testFilterOptimizationMatchesLegacyTextAndEveryOffset() {
        // 保留旧算法仅作为测试判定基准，对比原始字节及每个 UTF-16 位置，而不只比较显示文本。
        func legacy(_ text: String, _ rules: [TextFilterRule]) -> FilteredReaderText {
            var byteOffset = 0
            var values: [(text: String, start: Int, end: Int)] = text.map {
                let value = String($0)
                let start = byteOffset
                byteOffset += value.utf8.count
                return (value, start, byteOffset)
            }
            for rule in rules where !rule.source.isEmpty {
                let source = rule.source.map(String.init)
                var result: [(text: String, start: Int, end: Int)] = []
                var index = 0
                while index < values.count {
                    if index + source.count <= values.count,
                       source.indices.allSatisfy({ values[index + $0].text == source[$0] }) {
                        for character in rule.replacement ?? "" {
                            result.append((String(character), values[index].start, values[index + source.count - 1].end))
                        }
                        index += source.count
                    } else {
                        result.append(values[index])
                        index += 1
                    }
                }
                values = result
            }
            var offsets = values.flatMap { value in Array(repeating: value.start, count: value.text.utf16.count) }
            offsets.append(values.last?.end ?? byteOffset)
            return FilteredReaderText(displayText: values.map(\.text).joined(), originalByteOffsetsByUTF16Index: offsets)
        }
        // 对比完整字符的顺序替换；不要求替换出孤立组合标记后继续按旧字符片段匹配。
        let sources = ["", "A", "B", "AB", "广告", "提示", "唐三", "🙂", "👨", "👨‍👩‍👧‍👦", "é", "e\u{301}", "\r", "\n", "\r\n"]
        let replacements: [String?] = [nil, "", "提示", "AB", "🙂", "e\u{301}", "\r", "\n"]
        let texts = ["", "ABC", "ABABABA", "唐广告三广告", "é e\u{301}🙂👨‍👩‍👧‍👦", "A\r\nB\n", "eX", "👨X👩"]
        var seed: UInt64 = 0x1234_5678
        func next(_ count: Int) -> Int {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            return Int((seed >> 32) % UInt64(count))
        }
        for iteration in 0..<600 {
            var text = texts[next(texts.count)]
            if iteration % 3 == 0 { text += texts[next(texts.count)] }
            let rules = (0..<(1 + next(8))).map { _ in
                TextFilterRule(id: UUID(), bookID: UUID(), source: sources[next(sources.count)],
                               replacement: replacements[next(replacements.count)], createdAt: Date())
            }
            let expected = legacy(text, rules)
            let actual = ReaderTextFilter.apply(rules: rules, to: text)
            XCTAssertEqual(Array(actual.displayText.utf8), Array(expected.displayText.utf8), "case \(iteration)")
            XCTAssertEqual(actual.originalByteOffsetsByUTF16Index, expected.originalByteOffsetsByUTF16Index, "case \(iteration)")
        }
        let noMatches = (0..<20).map {
            TextFilterRule(id: UUID(), bookID: UUID(), source: "无命中广告\($0)", replacement: nil, createdAt: Date())
        }
        let large = String(repeating: "正文🙂e\u{301}。\n", count: 4_000)
        let actual = ReaderTextFilter.apply(rules: noMatches, to: large)
        let expected = legacy(large, noMatches)
        XCTAssertEqual(Array(actual.displayText.utf8), Array(expected.displayText.utf8))
        XCTAssertEqual(actual.originalByteOffsetsByUTF16Index, expected.originalByteOffsetsByUTF16Index)
    }

    func testPaginationMapPreservesOriginalOffsetsThroughFilteringAndTitleFormatting() throws {
        let rawText = "广告广告\r\n\r\n  第一章  \r\n  中文🙂é 正文  \r\n\r\n  目标段落  \r\n"
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: "广告广告", replacement: nil, createdAt: Date())
        let filtered = ReaderTextFilter.readingFilteredText(rules: [rule], to: rawText)
        let map = ReaderTextFilter.paginationText(from: filtered, chapterTitle: "第一章")
        XCTAssertEqual(map.displayText, "第一章\n中文🙂é 正文\n目标段落")
        XCTAssertEqual(map.originalByteOffsetsByUTF16Index.count, map.displayText.utf16.count + 1)
        XCTAssertEqual(map.originalByteOffsetsByUTF16Index, map.originalByteOffsetsByUTF16Index.sorted())
        for word in ["中文", "🙂", "é", "目标段落"] {
            let originalRange = try XCTUnwrap(rawText.range(of: word))
            let displayRange = try XCTUnwrap(map.displayText.range(of: word))
            let originalOffset = rawText[..<originalRange.lowerBound].utf8.count
            let displayOffset = displayRange.lowerBound.utf16Offset(in: map.displayText)
            XCTAssertEqual(map.originalByteOffset(atDisplayUTF16Index: displayOffset), originalOffset)
            XCTAssertEqual(map.displayUTF16Index(containingOriginalByteOffset: originalOffset), displayOffset)
        }
    }

    func testSearchAnchorFindsFilteredTextAfterRemovingLongPrefix() throws {
        let prefix = String(repeating: "广告", count: 2000)
        let bodyPrefix = String(repeating: "正文内容。", count: 200)
        let rawText = prefix + bodyPrefix + "唯一目标🙂" + String(repeating: "结尾。", count: 200)
        let rule = TextFilterRule(id: UUID(), bookID: UUID(), source: prefix, replacement: nil, createdAt: Date())
        let filtered = ReaderTextFilter.readingFilteredText(rules: [rule], to: rawText)
        let originalOffset = prefix.utf8.count + bodyPrefix.utf8.count
        for size in [CGSize(width: 240, height: 260), CGSize(width: 300, height: 440)] {
            let result = PaibanManager().divideText(
                filtered.displayText, chapterTitle: "伪章节", chapterIndex: 0,
                pageSize: size, sourceText: filtered
            )
            let map = try XCTUnwrap(result.positionMap)
            let location = try XCTUnwrap(map.displayText.range(of: "唯一目标🙂"))
                .lowerBound.utf16Offset(in: map.displayText)
            XCTAssertEqual(result.pages.map { $0.attributedText.string }.joined(), map.displayText)
            let index = result.pageIndex(containingOriginalByteOffset: originalOffset)
            XCTAssertTrue(NSLocationInRange(location, result.pages[index].displayRange))
        }
    }

    func testRepaginationRestoresLastPageByOriginalAnchorInsteadOfOneHundredPercent() throws {
        let fixture = makeBookFixture()
        let rawText = String(repeating: "正文中的中文和 English 混排。\n", count: 240)
        let oldResult = PaibanManager().divideText(
            rawText, chapterTitle: "第一章", chapterIndex: 0, pageSize: CGSize(width: 280, height: 500)
        )
        let lastPage = try XCTUnwrap(oldResult.pages.last)
        let oldMap = try XCTUnwrap(oldResult.positionMap)
        let anchor = oldMap.originalByteOffset(atDisplayUTF16Index: lastPage.displayRange.location)
        var chapter = fixture.chapters[0]
        chapter.endOffset = rawText.utf8.count
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: [chapter])
        let saved = try XCTUnwrap(bridge.readingProgress(from: ReaderPageModel(
            chapterCount: 1, chapterIndex: 0, pageCount: oldResult.pageCount,
            pageIndex: oldResult.pageCount - 1, chapterProgress: 1, usesPageIndex: true,
            originalByteOffset: anchor
        )))
        XCTAssertEqual(saved.chapterOffset, Int64(anchor))
        let record = bridge.record(from: saved)
        XCTAssertEqual(record.originalByteOffset, anchor)
        var largerLayout = ReaderLayout.notchedPhone
        largerLayout.fontSize = 28
        let newResult = PaibanManager(layout: largerLayout).divideText(
            rawText, chapterTitle: "第一章", chapterIndex: 0, pageSize: CGSize(width: 200, height: 160)
        )
        let newMap = try XCTUnwrap(newResult.positionMap)
        let location = newMap.displayUTF16Index(containingOriginalByteOffset: anchor)
        let restoredIndex = newResult.pageIndex(for: record)
        XCTAssertTrue(NSLocationInRange(location, newResult.pages[restoredIndex].displayRange))
        XCTAssertLessThan(saved.globalProgress, 1)
    }

    func testPaginationMapMatchesRenderedTextIncludingEmptyAndSyntheticTitles() throws {
        for (text, title) in [("", "第一章"), ("\n\t", ""), ("正文🙂", "伪章节"), ("第一 章\r\n正文", "第一章")] {
            let result = PaibanManager().divideText(
                text, chapterTitle: title, chapterIndex: 0, pageSize: CGSize(width: 200, height: 300)
            )
            let map = try XCTUnwrap(result.positionMap)
            XCTAssertEqual(map.displayText, result.pages.map { $0.attributedText.string }.joined())
            XCTAssertEqual(map.originalByteOffsetsByUTF16Index.count, map.displayText.utf16.count + 1)
        }
    }

    func testIdentityMappingPreservesWholeGraphemeAnchorsWithoutTemporaryStrings() {
        let text = "Ae\u{301}👩🏽‍💻🇨🇳\r\nZ"
        let map = ReaderTextFilter.identityFilteredText(for: text)
        let expected = [0, 1, 1] + Array(repeating: 4, count: 7)
            + Array(repeating: 19, count: 4) + [27, 27, 29, 30]
        XCTAssertEqual(map.displayText, text)
        XCTAssertEqual(map.originalByteOffsetsByUTF16Index, expected)
        XCTAssertEqual(map.originalByteOffsetsByUTF16Index.count, text.utf16.count + 1)
        XCTAssertEqual(map.displayUTF16Index(containingOriginalByteOffset: 4), 3)
        for offset in 4..<19 {
            let index = map.displayUTF16Index(containingOriginalByteOffset: offset)
            XCTAssertEqual(map.originalByteOffset(atDisplayUTF16Index: index), 4)
        }
        XCTAssertEqual(map.originalByteOffset(atDisplayUTF16Index: text.utf16.count), text.utf8.count)
        XCTAssertEqual(ReaderTextFilter.identityFilteredText(for: "").originalByteOffsetsByUTF16Index, [0])
    }

    func testPaginationRangesRemainContinuousAtTinyViewportAndUnicodeBoundaries() throws {
        let text = String(repeating: "组合e\u{301}👩🏽‍💻🇨🇳\n短句。\n", count: 8)
        for size in [CGSize(width: 1, height: 1), CGSize(width: 42, height: 26), CGSize(width: 240, height: 300)] {
            for returnsHeights in [false, true] {
                let result = PaibanManager().divideText(text, chapterTitle: "标题", chapterIndex: 0,
                    pageSize: size, returnsHeights: returnsHeights)
                let map = try XCTUnwrap(result.positionMap)
                let nsText = map.displayText as NSString
                var end = 0
                XCTAssertFalse(result.pages.isEmpty)
                for page in result.pages {
                    XCTAssertEqual(page.sourceTextLength, nsText.length)
                    XCTAssertEqual(page.displayRange.location, end)
                    XCTAssertGreaterThan(page.displayRange.length, 0)
                    end = NSMaxRange(page.displayRange)
                    XCTAssertLessThanOrEqual(end, nsText.length)
                    XCTAssertEqual(page.attributedText.string, nsText.substring(with: page.displayRange))
                    XCTAssertNotNil(Range(page.displayRange, in: map.displayText), "分页不能截断组合字符")
                }
                XCTAssertEqual(end, nsText.length)
                XCTAssertEqual(result.pages.map { $0.attributedText.string }.joined(), map.displayText)
                XCTAssertEqual(result.pageIndex(for: ReaderRecord(chapterIndex: 0, progress: 1, chapterTitle: "标题")), result.pages.count - 1)
            }
        }
    }

    func testPaginationStylesMappedTextWithoutRemovingRepeatedTitlesOrUnicodeBreaks() throws {
        for separator in ["\n", "\r\n", "\r", "\u{0085}", "\u{2028}", "\u{2029}", "\u{000B}", "\u{000C}"] {
            let raw = "第一章" + separator + "第一章" + separator + "  正文🙂e\u{301}  " + separator + "  目标段落  "
            for returnsHeights in [false, true] {
                let result = PaibanManager().divideText(raw, chapterTitle: "第一章", chapterIndex: 0,
                    pageSize: CGSize(width: 160, height: 100), returnsHeights: returnsHeights)
                let map = try XCTUnwrap(result.positionMap)
                XCTAssertEqual(map.displayText, "第一章\n第一章\n正文🙂e\u{301}\n目标段落")
                XCTAssertEqual(result.pages.map { $0.attributedText.string }.joined(), map.displayText)
                XCTAssertEqual(map.originalByteOffsetsByUTF16Index.count, map.displayText.utf16.count + 1)
                var nextLocation = 0
                for page in result.pages {
                    XCTAssertEqual(page.displayRange.location, nextLocation)
                    XCTAssertEqual(page.attributedText.length, page.displayRange.length)
                    nextLocation = NSMaxRange(page.displayRange)
                }
                XCTAssertEqual(nextLocation, map.displayText.utf16.count)
                let target = try XCTUnwrap(map.displayText.range(of: "目标段落"))
                let index = target.lowerBound.utf16Offset(in: map.displayText)
                let rawTarget = try XCTUnwrap(raw.range(of: "目标段落"))
                XCTAssertEqual(map.originalByteOffset(atDisplayUTF16Index: index), raw[..<rawTarget.lowerBound].utf8.count)
                let pageIndex = result.pageIndex(containingOriginalByteOffset: raw[..<rawTarget.lowerBound].utf8.count)
                XCTAssertTrue(NSLocationInRange(index, result.pages[pageIndex].displayRange))
            }
        }
    }

    func testPageSnapshotCannotOverrideAnchorEvenWhenPageCountMatches() {
        let text = String(repeating: "a", count: 1000)
        let source = NSAttributedString(string: text)
        let result = ReaderDivisionResult(
            pages: (0..<10).map { index in
                let range = NSRange(location: index * 100, length: 100)
                return ReaderDivisionPage(
                    attributedText: source.attributedSubstring(from: range),
                    displayRange: range, usedHeight: 100, sourceTextLength: source.length
                )
            },
            positionMap: ReaderTextFilter.identityFilteredText(for: text)
        )
        let record = ReaderRecord(
            chapterIndex: 0, progress: 0.95, chapterTitle: "章节",
            pageIndex: 9, pageCount: 10, usesPageIndex: true, originalByteOffset: 500
        )
        XCTAssertEqual(result.pageIndex(for: record), 5)
        XCTAssertEqual(result.pageIndex(for: ReaderRecord(chapterIndex: 0, progress: 1, chapterTitle: "")), 9)
    }

    func testChapterCacheWindowStaysBoundedDuringLongReading() {
        var cached: Set<Int> = []
        for index in 0..<1000 {
            cached.insert(index)
            cached.formIntersection(ReaderPageCalculator.cachedChapterIndexes(around: index, chapterCount: 1000))
            XCTAssertLessThanOrEqual(cached.count, 5)
            XCTAssertTrue(cached.contains(index))
        }
        let retained = ReaderPageCalculator.cachedChapterIndexes(
            around: 50, chapterCount: 100, visibleIndexes: [49, 50, 51, 52, 53, -1, 100]
        )
        XCTAssertEqual(retained, Set(47...55))
        XCTAssertTrue(ReaderPageCalculator.cachedChapterIndexes(around: 0, chapterCount: 0).isEmpty)
    }

    @MainActor
    func testScrollReloadAppendingChapterPreservesVisiblePosition() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let sections = (0..<3).map { index -> ReaderScrollSection in
            let model = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: index)
            var section = readerV2ScrollSection(chapterIndex: index, model: model)
            section.heights = [1200]
            return section
        }
        container.reload(sections: Array(sections.prefix(2)), layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.tableView.setContentOffset(CGPoint(x: 0, y: 300), animated: false)
        container.tableView.layoutIfNeeded()
        let visible = container.visibleChapterIndexes
        let oldOffset = container.tableView.contentOffset.y
        container.reload(sections: sections, layout: .phone, theme: .standard, preservesVisualPosition: true)
        XCTAssertEqual(container.visibleChapterIndexes, visible)
        XCTAssertEqual(container.tableView.contentOffset.y, oldOffset, accuracy: 0.5)
    }

    @MainActor
    func testScrollReloadPrependingChapterPreservesLocalRowOffset() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let sections = (0..<3).map { index -> ReaderScrollSection in
            let model = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: index)
            var section = readerV2ScrollSection(chapterIndex: index, model: model)
            section.heights = [1200]
            return section
        }
        container.reload(sections: Array(sections.suffix(2)), layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        let oldRect = container.tableView.rectForRow(at: IndexPath(row: 0, section: 0))
        container.tableView.setContentOffset(CGPoint(x: 0, y: oldRect.minY + 300), animated: false)
        container.tableView.layoutIfNeeded()
        let visible = container.visibleChapterIndexes
        container.reload(sections: sections, layout: .phone, theme: .standard, preservesVisualPosition: true)
        let newRect = container.tableView.rectForRow(at: IndexPath(row: 0, section: 1))
        XCTAssertEqual(container.visibleChapterIndexes, visible)
        XCTAssertEqual(container.tableView.contentOffset.y - newRect.minY, 300, accuracy: 0.5)
    }

    @MainActor
    func testScrollChapterEvictionPreservesVisibleRowPosition() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let sections = (0..<8).map { index -> ReaderScrollSection in
            let model = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: index)
            var section = readerV2ScrollSection(chapterIndex: index, model: model)
            section.heights = [1200]
            return section
        }
        container.reload(sections: sections, layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        let oldRect = container.tableView.rectForRow(at: IndexPath(row: 0, section: 5))
        container.tableView.setContentOffset(CGPoint(x: 0, y: oldRect.minY + 50), animated: false)
        container.tableView.layoutIfNeeded()
        let visible = container.visibleChapterIndexes
        let visibleCell = container.tableView.cellForRow(at: IndexPath(row: 0, section: 5))
        XCTAssertNotNil(visibleCell)
        container.retainChapters(Set(3...7))
        let newRect = container.tableView.rectForRow(at: IndexPath(row: 0, section: 2))
        XCTAssertEqual(container.sections.map(\.chapterIndex), Array(3...7))
        XCTAssertTrue(container.tableView.cellForRow(at: IndexPath(row: 0, section: 2)) === visibleCell)
        XCTAssertEqual(container.visibleChapterIndexes, visible)
        XCTAssertEqual(container.tableView.contentOffset.y - newRect.minY, 50, accuracy: 0.5)
    }

    @MainActor
    func testBackgroundNotificationFlushesManualReadingProgress() async throws {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        try ("第一章 开始\n" + String(repeating: "用足够长的正文验证手动滚动后退后台保存精确位置。\n", count: 160))
            .write(to: source, atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let service = ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
        let book = try await service.importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let chapters = try await repository.fetchChapters(bookID: book.id)
        try await repository.saveReaderSettings(ReaderSettings(pageMode: .scroll))
        let controller = ReaderV2ViewController(
            book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in }
        )
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForImportUI { controller.viewIfLoaded?.window != nil }
        controller.view.layoutIfNeeded()
        // 首次进度写入完成后移动真实视口，验证后台保存最新的行锚点。
        let openDeadline = Date().addingTimeInterval(10)
        while try await repository.fetchReadingHistory(limit: 1).isEmpty, Date() < openDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let progressAfterOpening = try await repository.fetchReadingProgress(bookID: book.id)
        let openedProgress = try XCTUnwrap(progressAfterOpening)
        let historyAfterOpening = try await repository.fetchReadingHistory(limit: 1)
        XCTAssertFalse(historyAfterOpening.isEmpty)
        let scroll = try XCTUnwrap(controller.children.compactMap { $0 as? ReaderScrollContainer }.first)
        scroll.tableView.setContentOffset(CGPoint(x: 0, y: 180), animated: false)
        scroll.tableView.layoutIfNeeded()
        let visible = try XCTUnwrap(scroll.topVisiblePageModel())
        let expected = try XCTUnwrap(ReaderProgressBridge(book: book, chapters: chapters).readingProgress(from: visible))
        XCTAssertNotEqual(expected.chapterOffset, openedProgress.chapterOffset)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        var restoredOffset: Int64?
        for _ in 0..<200 {
            restoredOffset = try await repository.fetchReadingProgress(bookID: book.id)?.chapterOffset
            if restoredOffset == expected.chapterOffset { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(restoredOffset, expected.chapterOffset)
    }

    func testPageIndexUsesProgressTimesPageCountAndClamps() {
        XCTAssertEqual(
            ReaderPageCalculator.pageIndex(
                pageCount: 10,
                pageIndex: 0,
                progress: 0.5,
                usesPageIndex: false
            ),
            5
        )
        XCTAssertEqual(
            ReaderPageCalculator.pageIndex(
                pageCount: 10,
                pageIndex: 99,
                progress: 0,
                usesPageIndex: true
            ),
            9
        )
        XCTAssertEqual(
            ReaderPageCalculator.pageIndex(
                pageCount: 0,
                pageIndex: 3,
                progress: 0.5,
                usesPageIndex: true
            ),
            0
        )
    }

    func testPageProgressMatchesOriginalReaderFormula() {
        XCTAssertEqual(
            ReaderPageCalculator.pageProgress(
                pageCount: 10,
                pageIndex: 0,
                progress: 0.4,
                usesPageIndex: true
            ),
            0
        )
        XCTAssertEqual(
            ReaderPageCalculator.pageProgress(
                pageCount: 10,
                pageIndex: 9,
                progress: 0.4,
                usesPageIndex: true
            ),
            1
        )
        XCTAssertEqual(
            ReaderPageCalculator.pageProgress(
                pageCount: 10,
                pageIndex: 3,
                progress: 0.4,
                usesPageIndex: true
            ),
            Double(3) / Double(9),
            accuracy: 0.0001
        )
        XCTAssertEqual(
            ReaderPageCalculator.pageProgress(
                pageCount: 10,
                pageIndex: 3,
                progress: 0.4,
                usesPageIndex: false
            ),
            0.4
        )
    }

    func testProgressBridgeMapsStoredProgressToReaderRecord() {
        let fixture = makeBookFixture()
        let bookID = fixture.book.id
        let secondChapterID = fixture.chapters[1].id
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let record = bridge.record(
            from: ReadingProgress(
                bookID: bookID,
                chapterID: secondChapterID,
                chapterOffset: 50,
                globalProgress: 0.5
            )
        )

        XCTAssertEqual(record.chapterIndex, 1)
        XCTAssertEqual(record.chapterTitle, "第二章")
        XCTAssertEqual(record.progress, 0.25, accuracy: 0.0001)
    }

    func testProgressBridgeFallsBackToGlobalProgressWhenChapterIDIsMissing() {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let record = bridge.record(
            from: ReadingProgress(
                bookID: fixture.book.id,
                chapterID: nil,
                chapterOffset: 0,
                globalProgress: 0.5
            )
        )

        XCTAssertEqual(record.chapterIndex, 1)
        XCTAssertEqual(record.chapterTitle, "第二章")
        XCTAssertEqual(record.progress, 0.25, accuracy: 0.0001)
    }

    func testProgressBridgeIgnoresProgressFromAnotherBook() {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let record = bridge.record(
            from: ReadingProgress(
                bookID: UUID(),
                chapterID: fixture.chapters[1].id,
                chapterOffset: 50,
                globalProgress: 0.5
            )
        )

        XCTAssertEqual(record.chapterIndex, 0)
        XCTAssertEqual(record.chapterTitle, "第一章")
        XCTAssertEqual(record.progress, 0)
    }

    func testProgressBridgeMapsReaderPageModelBackToStoredProgress() {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let progress = bridge.readingProgress(
            from: ReaderPageModel(
                chapterCount: fixture.chapters.count,
                chapterIndex: 1,
                pageCount: 10,
                pageIndex: 3,
                chapterProgress: 0,
                usesPageIndex: true
            )
        )

        XCTAssertEqual(progress?.bookID, fixture.book.id)
        XCTAssertEqual(progress?.chapterID, fixture.chapters[1].id)
        XCTAssertEqual(progress?.chapterOffset, 66)
        XCTAssertEqual(progress?.globalProgress ?? 0, Double(166) / Double(300), accuracy: 0.0001)
        XCTAssertEqual(progress?.pageIndex, 3)
        XCTAssertEqual(progress?.pageCount, 10)
        XCTAssertEqual(progress?.usesPageIndex, true)
    }

    func testProgressBridgeDoesNotPersistNonNormalPageStatus() {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let progress = bridge.readingProgress(
            from: ReaderPageModel(
                chapterCount: fixture.chapters.count,
                chapterIndex: 1,
                pageCount: 10,
                pageIndex: 3,
                chapterProgress: 0,
                usesPageIndex: true,
                pageStatus: .loading
            )
        )

        XCTAssertNil(progress)
    }

    func testReaderLayoutContentRectUsesFlippedCoreTextMargins() {
        let rect = ReaderLayout.notchedPhone.contentRect(
            in: CGRect(x: 0, y: 0, width: 390, height: 844)
        )

        XCTAssertEqual(rect.origin.x, 20)
        XCTAssertEqual(rect.origin.y, 46)
        XCTAssertEqual(rect.width, 350)
        XCTAssertEqual(rect.height, 726)
    }

    func testReaderThemeParsesGrayscaleAndRGBStrings() {
        var white: CGFloat = 0
        var alpha: CGFloat = 0
        XCTAssertTrue(ReaderTheme.color(rgbString: "249").getWhite(&white, alpha: &alpha))
        XCTAssertEqual(white, CGFloat(249.0 / 255.0), accuracy: 0.0001)
        XCTAssertEqual(alpha, 1, accuracy: 0.0001)

        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        XCTAssertTrue(ReaderTheme.color(rgbString: "147,151,158").getRed(&red, green: &green, blue: &blue, alpha: &alpha))
        XCTAssertEqual(red, CGFloat(147.0 / 255.0), accuracy: 0.0001)
        XCTAssertEqual(green, CGFloat(151.0 / 255.0), accuracy: 0.0001)
        XCTAssertEqual(blue, CGFloat(158.0 / 255.0), accuracy: 0.0001)
    }

    func testReaderFontManagerNormalizesFontAndStrokeValues() {
        let manager = ReaderFontManager(fontName: "Missing Reader Font")

        XCTAssertEqual(manager.bodyFont(size: .nan).pointSize, 20, accuracy: 0.0001)
        XCTAssertEqual(manager.titleFont(size: 2).pointSize, 8, accuracy: 0.0001)
        XCTAssertEqual(ReaderFontManager.normalizedFontWeightValue(.infinity), 0)
        XCTAssertEqual(ReaderFontManager.normalizedFontWeightValue(-1), 0)
        XCTAssertEqual(ReaderFontManager.normalizedFontWeightValue(7), 5)
        XCTAssertEqual(ReaderFontManager.clampedStrokeWidth(-12), -10)
        XCTAssertEqual(ReaderFontManager.clampedStrokeWidth(12), 10)
        XCTAssertEqual(ReaderFontManager.clampedStrokeWidth(.infinity), 0)
    }

    func testPaibanManagerBuildsTitleAndBodyAttributes() {
        var layout = ReaderLayout.phone
        layout.fontSize = 22
        layout.fontWeight = 0
        layout.titleFontWeight = 3
        layout.wordSpacing = 1.5
        layout.titleWordSpacing = 2.5
        let manager = PaibanManager(layout: layout, theme: .standard)
        let attributed = manager.attributedText(
            text: "正文第一行\n正文第二行",
            chapterTitle: "标题"
        )
        let titleAttributes = attributed.attributes(at: 0, effectiveRange: nil)
        let bodyIndex = ("标题\n" as NSString).length
        let bodyAttributes = attributed.attributes(at: bodyIndex, effectiveRange: nil)

        XCTAssertEqual((titleAttributes[.font] as? UIFont)?.pointSize ?? 0, 23, accuracy: 0.0001)
        XCTAssertEqual((bodyAttributes[.font] as? UIFont)?.pointSize ?? 0, 22, accuracy: 0.0001)
        XCTAssertNil(titleAttributes[.strokeWidth])
        XCTAssertNil(bodyAttributes[.strokeWidth])
        XCTAssertTrue((titleAttributes[.foregroundColor] as? UIColor)?.isEqual(ReaderTheme.standard.contentColor) == true)
        XCTAssertTrue((bodyAttributes[.foregroundColor] as? UIColor)?.isEqual(ReaderTheme.standard.contentColor) == true)
        XCTAssertEqual((titleAttributes[.kern] as? NSNumber)?.doubleValue ?? 0, 2.5, accuracy: 0.0001)
        XCTAssertEqual((bodyAttributes[.kern] as? NSNumber)?.doubleValue ?? 0, 1.5, accuracy: 0.0001)

        let bodyParagraph = bodyAttributes[.paragraphStyle] as? NSParagraphStyle
        XCTAssertEqual(bodyParagraph?.firstLineHeadIndent ?? 0, 44, accuracy: 0.0001)
    }

    func testPaibanManagerRemovesDuplicateBodyTitleAndLeadingWhitespace() {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let attributed = manager.attributedText(
            text: "  Chapter 1  \n\u{3000}\tFirst paragraph\n  Second paragraph",
            chapterTitle: "Chapter 1"
        )

        XCTAssertEqual(
            attributed.string,
            "Chapter 1\nFirst paragraph\nSecond paragraph"
        )
        XCTAssertFalse(attributed.string.contains("Chapter 1\nChapter 1"))
        XCTAssertEqual(
            manager.attributedText(text: " Chapter 1 ", chapterTitle: "Chapter 1").string,
            "Chapter 1"
        )
    }

    func testPaibanManagerRemovesContinuationPageFirstLineIndent() {
        var layout = ReaderLayout.phone
        layout.fontSize = 20
        layout.headIndent = 2
        layout.lineSpacing = 0
        layout.paragraphSpacing = 0
        let manager = PaibanManager(layout: layout, theme: .standard)
        let text = Array(repeating: "word", count: 160).joined(separator: " ")
        let result = manager.divideText(
            text,
            chapterTitle: "",
            chapterIndex: 0,
            pageSize: CGSize(width: 180, height: 42)
        )

        let sourceText = result.pages.map { $0.attributedText.string }.joined()
        guard let continuationPage = result.pages.first(where: { page in
            guard page.displayRange.location > 0 else {
                return false
            }
            let previous = (sourceText as NSString).substring(
                with: NSRange(location: page.displayRange.location - 1, length: 1)
            )
            return previous != "\n"
        }) else {
            XCTFail("Expected at least one continuation page")
            return
        }

        let continuationParagraph = continuationPage.attributedText.attribute(
            .paragraphStyle,
            at: 0,
            effectiveRange: nil
        ) as? NSParagraphStyle
        XCTAssertEqual(continuationParagraph?.firstLineHeadIndent ?? -1, 0, accuracy: 0.0001)

        let originalParagraph = manager.attributedText(text: text, chapterTitle: "").attribute(
            .paragraphStyle,
            at: continuationPage.displayRange.location,
            effectiveRange: nil
        ) as? NSParagraphStyle
        XCTAssertEqual(originalParagraph?.firstLineHeadIndent ?? 0, 40, accuracy: 0.0001)
    }

    func testPaibanManagerNormalizesScrollPageTailSpacingForContinuation() {
        var layout = ReaderLayout.phone
        layout.fontSize = 20
        layout.headIndent = 2
        layout.lineSpacing = 6
        layout.paragraphSpacing = 30
        let manager = PaibanManager(layout: layout, theme: .standard)
        let text = Array(repeating: "word", count: 180).joined(separator: " ")
        let result = manager.divideText(
            text,
            chapterTitle: "",
            chapterIndex: 0,
            pageSize: CGSize(width: 180, height: 48),
            returnsHeights: true
        )

        guard let firstPage = result.pages.first,
              result.pages.count > 1 else {
            XCTFail("Expected a continued paragraph split across pages")
            return
        }

        let tailParagraph = firstPage.attributedText.attribute(
            .paragraphStyle,
            at: firstPage.attributedText.length - 1,
            effectiveRange: nil
        ) as? NSParagraphStyle
        XCTAssertEqual(tailParagraph?.paragraphSpacing ?? -1, 0, accuracy: 0.0001)
        let textHeight = readerV2MeasuredTextHeight(
            firstPage.attributedText,
            fittingWidth: 180,
            fallback: 48
        )
        XCTAssertEqual(
            firstPage.usedHeight,
            ceil(textHeight) + layout.lineSpacing,
            accuracy: 0.0001
        )
        XCTAssertLessThan(
            firstPage.usedHeight - ceil(textHeight),
            layout.paragraphSpacing
        )

        let continuationParagraph = result.pages[1].attributedText.attribute(
            .paragraphStyle,
            at: 0,
            effectiveRange: nil
        ) as? NSParagraphStyle
        XCTAssertEqual(continuationParagraph?.firstLineHeadIndent ?? -1, 0, accuracy: 0.0001)
    }

    func testPaibanManagerUsesParagraphSpacingForScrollParagraphBoundary() {
        var layout = ReaderLayout.phone
        layout.fontSize = 20
        layout.headIndent = 2
        layout.lineSpacing = 4
        layout.paragraphSpacing = 32
        let manager = PaibanManager(layout: layout, theme: .standard)
        let text = [
            "第一段短句。",
            "第二段短句。",
            "第三段短句。",
            "第四段短句。"
        ].joined(separator: "\n")
        let result = manager.divideText(
            text,
            chapterTitle: "",
            chapterIndex: 0,
            pageSize: CGSize(width: 260, height: 32),
            returnsHeights: true
        )
        let source = result.pages.map { $0.attributedText.string }.joined()
        let nsSource = source as NSString

        guard let boundaryPage = result.pages.first(where: { page in
            let end = page.displayRange.location + page.displayRange.length
            guard end > page.displayRange.location,
                  end < nsSource.length else {
                return false
            }
            let previous = nsSource.substring(with: NSRange(location: end - 1, length: 1))
            let current = nsSource.substring(with: NSRange(location: end, length: 1))
            return previous.rangeOfCharacter(from: .newlines) != nil
                || current.rangeOfCharacter(from: .newlines) != nil
        }) else {
            XCTFail("Expected a scroll page ending at a paragraph boundary")
            return
        }

        let tailParagraph = boundaryPage.attributedText.attribute(
            .paragraphStyle,
            at: boundaryPage.attributedText.length - 1,
            effectiveRange: nil
        ) as? NSParagraphStyle
        XCTAssertEqual(
            tailParagraph?.paragraphSpacing ?? -1,
            0,
            accuracy: 0.0001
        )
        let textHeight = readerV2MeasuredTextHeight(
            boundaryPage.attributedText,
            fittingWidth: 260,
            fallback: 32
        )
        XCTAssertEqual(
            boundaryPage.usedHeight,
            ceil(textHeight) + layout.lineSpacing + layout.paragraphSpacing,
            accuracy: 0.0001
        )
    }

    func testScrollParagraphBoundariesUseActualBodyAndTitleSpacingWithoutClippingText() throws {
        for (lineSpacing, paragraphSpacing) in [(CGFloat(12), CGFloat(0)), (16, 4), (14, 14)] {
            var layout = ReaderLayout.phone
            layout.fontSize = 20
            layout.lineSpacing = lineSpacing
            layout.paragraphSpacing = paragraphSpacing
            layout.titleLineSpacing = 3
            layout.titleParagraphSpacing = 27
            let result = PaibanManager(layout: layout).divideText(
                Array(repeating: "短句正文。", count: 8).joined(separator: "\n"),
                chapterTitle: "标题", chapterIndex: 0,
                pageSize: CGSize(width: 260, height: 40), returnsHeights: true)
            let source = PaibanManager(layout: layout).attributedText(
                text: Array(repeating: "短句正文。", count: 8).joined(separator: "\n"), chapterTitle: "标题")
            let nsText = source.string as NSString
            var checkedBody = false
            var checkedTitle = false
            for page in result.pages {
                // 用交付给绘制器的真实切片和高度建帧，验证去掉建议尺寸测量后仍完整容纳正文。
                let framesetter = CTFramesetterCreateWithAttributedString(page.attributedText)
                let path = CGPath(rect: CGRect(x: 0, y: 0, width: 260, height: page.usedHeight), transform: nil)
                let frame = CTFramesetterCreateFrame(framesetter,
                    CFRange(location: 0, length: page.attributedText.length), path, nil)
                XCTAssertEqual(CTFrameGetVisibleStringRange(frame).length, page.attributedText.length)
                let end = NSMaxRange(page.displayRange)
                guard end < source.length else { continue }
                let boundary = nsText.substring(with: NSRange(location: end - 1, length: 1)) == "\n"
                    || nsText.substring(with: NSRange(location: end, length: 1)) == "\n"
                guard boundary else { continue }
                let style = try XCTUnwrap(source.attribute(.paragraphStyle, at: end - 1, effectiveRange: nil) as? NSParagraphStyle)
                let textHeight = readerV2MeasuredTextHeight(page.attributedText, fittingWidth: 260, fallback: 40)
                XCTAssertEqual(page.usedHeight - ceil(textHeight), style.lineSpacing + style.paragraphSpacing, accuracy: 0.0001)
                if end <= "标题\n".utf16.count { checkedTitle = true } else { checkedBody = true }
            }
            XCTAssertTrue(checkedBody, "应覆盖正文段落跨切片")
            XCTAssertTrue(checkedTitle, "标题跨切片应使用标题的行距和段距")
        }
    }

    func testPaibanManagerPaginatesSingleChapterIntoContinuousRanges() {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let text = readerV2LongText(repeating: 90)
        let result = manager.divideText(
            text,
            chapterTitle: "第一章",
            chapterIndex: 0,
            pageSize: CGSize(width: 240, height: 320)
        )

        XCTAssertGreaterThan(result.pageCount, 1)
        XCTAssertEqual(result.pages.first?.displayRange.location, 0)
        for index in 1..<result.pages.count {
            let previous = result.pages[index - 1].displayRange
            let current = result.pages[index].displayRange
            XCTAssertEqual(current.location, previous.location + previous.length)
        }
        XCTAssertEqual(
            result.pages.map(\.attributedText.string).joined(),
            manager.attributedText(text: text, chapterTitle: "第一章").string
        )
    }

    func testPaibanManagerReturnsPlaceholderPageForEmptyChapter() {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let result = manager.divideText(
            "",
            chapterTitle: "Empty",
            chapterIndex: 0,
            pageSize: CGSize(width: 260, height: 360)
        )

        XCTAssertGreaterThan(result.pageCount, 0)
        XCTAssertGreaterThan(result.pages[0].attributedText.length, 0)
        XCTAssertGreaterThan(result.pages[0].displayRange.length, 0)
    }

    func testPaibanManagerReflowsWhenFontMarginsOrLineSpacingChange() {
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let text = readerV2LongText(repeating: 160)
        let baseLayout = ReaderLayout.phone
        let baseResult = PaibanManager(layout: baseLayout, theme: .standard).divideText(
            text,
            chapterTitle: "重排测试",
            chapterIndex: 0,
            pageSize: baseLayout.contentRect(in: bounds).size
        )

        var largeLayout = baseLayout
        largeLayout.fontSize = 28
        largeLayout.lineSpacing = 18
        let largeResult = PaibanManager(layout: largeLayout, theme: .standard).divideText(
            text,
            chapterTitle: "重排测试",
            chapterIndex: 0,
            pageSize: largeLayout.contentRect(in: bounds).size
        )

        var narrowLayout = baseLayout
        narrowLayout.leftMargin = 64
        narrowLayout.rightMargin = 64
        let narrowSize = narrowLayout.contentRect(in: bounds).size
        let narrowResult = PaibanManager(layout: narrowLayout, theme: .standard).divideText(
            text,
            chapterTitle: "重排测试",
            chapterIndex: 0,
            pageSize: narrowSize
        )

        XCTAssertGreaterThan(largeResult.pageCount, baseResult.pageCount)
        XCTAssertLessThan(narrowSize.width, baseLayout.contentRect(in: bounds).width)
        XCTAssertGreaterThanOrEqual(narrowResult.pageCount, baseResult.pageCount)
    }

    func testPaibanManagerReturnsMeasuredHeightsForVerticalMode() {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let fixed = manager.divideText(
            "短正文。",
            chapterTitle: "高度",
            chapterIndex: 0,
            pageSize: CGSize(width: 260, height: 360),
            returnsHeights: false
        )
        let measured = manager.divideText(
            "短正文。",
            chapterTitle: "高度",
            chapterIndex: 0,
            pageSize: CGSize(width: 260, height: 360),
            returnsHeights: true
        )

        XCTAssertEqual(fixed.pageHeights.first ?? 0, 360, accuracy: 0.0001)
        XCTAssertEqual(measured.pageHeights.count, measured.pageCount)
        XCTAssertTrue(measured.pageHeights.allSatisfy { $0 > 0 })
        XCTAssertGreaterThan(measured.pageHeights.first ?? 0, 90)
        XCTAssertLessThan(measured.pageHeights.first ?? 360, 360)
    }

    @MainActor
    func testPaibanManagerMeasuredVerticalHeightsFitRenderedText() {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let result = manager.divideText(
            readerV2LongText(repeating: 30),
            chapterTitle: "高度验证",
            chapterIndex: 0,
            pageSize: CGSize(width: 180, height: 260),
            returnsHeights: true
        )

        XCTAssertFalse(result.pages.isEmpty)
        for page in result.pages.prefix(6) {
            let view = TextReadView(
                frame: CGRect(x: 0, y: 0, width: 180, height: page.usedHeight)
            )
            view.contentRectOverride = view.bounds
            view.setAttributedText(page.attributedText)
            view.layoutIfNeeded()

            view.ensureFrameForCurrentLayout()
            guard let frame = view.frameRef else {
                XCTFail("Expected text frame for measured scroll page")
                continue
            }
            let visible = CTFrameGetVisibleStringRange(frame)
            XCTAssertEqual(visible.location, 0)
            XCTAssertGreaterThanOrEqual(
                visible.location + visible.length,
                page.attributedText.length
            )
        }
    }

    func testAutoReadStitchingKeepsPagedBreaksInsteadOfFullHeightRepagination() {
        let layout = ReaderLayout.notchedPhone
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let pagedSize = layout.contentRect(in: bounds).size
        let fullHeightSize = CGSize(width: pagedSize.width, height: bounds.height)
        let text = readerV2LongText(repeating: 120)
        let manager = PaibanManager(layout: layout, theme: .standard)

        let paged = manager.divideText(
            text,
            chapterTitle: "拼接",
            chapterIndex: 0,
            pageSize: pagedSize,
            returnsHeights: true
        )
        let fullHeight = manager.divideText(
            text,
            chapterTitle: "拼接",
            chapterIndex: 0,
            pageSize: fullHeightSize,
            returnsHeights: true
        )

        XCTAssertGreaterThan(paged.pageCount, fullHeight.pageCount)
        XCTAssertGreaterThan(
            fullHeight.pages.first?.displayRange.length ?? 0,
            paged.pages.first?.displayRange.length ?? 0
        )
        XCTAssertEqual(
            paged.pages.dropFirst().first?.displayRange.location,
            (paged.pages.first?.displayRange.location ?? 0)
                + (paged.pages.first?.displayRange.length ?? 0)
        )
    }

    func testPaibanManagerKeepsDoubleColumnAPIAsSingleColumnFallback() {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let text = readerV2LongText(repeating: 60)
        let single = manager.divideText(
            text,
            chapterTitle: "双栏接口",
            chapterIndex: 0,
            pageSize: CGSize(width: 260, height: 360),
            doubleColumn: false
        )
        let requestedDouble = manager.divideText(
            text,
            chapterTitle: "双栏接口",
            chapterIndex: 0,
            pageSize: CGSize(width: 260, height: 360),
            doubleColumn: true
        )

        XCTAssertFalse(single.requestedDoubleColumn)
        XCTAssertTrue(requestedDouble.requestedDoubleColumn)
        XCTAssertFalse(requestedDouble.usesDoubleColumn)
        XCTAssertEqual(requestedDouble.pageSize, CGSize(width: 260, height: 360))
        XCTAssertEqual(requestedDouble.pageCount, single.pageCount)
    }

    func testPaibanManagerTinyPageStillConsumesText() {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let text = "一二三四五六"
        let result = manager.divideText(
            text,
            chapterTitle: "",
            chapterIndex: 0,
            pageSize: CGSize(width: 0, height: 0)
        )

        XCTAssertGreaterThan(result.pageCount, 0)
        XCTAssertTrue(result.pages.allSatisfy { $0.displayRange.length > 0 })
        XCTAssertEqual(
            result.pages.map(\.attributedText.string).joined(),
            manager.attributedText(text: text, chapterTitle: "").string
        )
    }

    func testPaibanManagerExposesPageProgressConversion() {
        let manager = PaibanManager(layout: .phone, theme: .standard)

        XCTAssertEqual(
            manager.pageIndex(
                pageCount: 10,
                pageIndex: 0,
                progress: 0.5,
                usesPageIndex: false
            ),
            5
        )
        XCTAssertEqual(
            manager.pageProgress(
                pageCount: 10,
                pageIndex: 5,
                progress: 0,
                usesPageIndex: true
            ),
            Double(5) / Double(9),
            accuracy: 0.0001
        )
    }

    @MainActor
    func testReaderPageBackgroundViewAppliesAndClearsThemeImage() {
        let backgroundView = ReaderPageBackgroundView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 480)
        )

        backgroundView.apply(theme: .standard)

        XCTAssertEqual(backgroundView.displayedImageName, "theme_bg5")
        XCTAssertTrue(backgroundView.backgroundColor?.isEqual(ReaderTheme.standard.backgroundColor) ?? false)
        if UIImage(named: "theme_bg5") != nil {
            XCTAssertTrue(backgroundView.usesPatternImage)
        }

        backgroundView.apply(theme: .dark)

        XCTAssertNil(backgroundView.displayedImageName)
        XCTAssertFalse(backgroundView.usesPatternImage)
        XCTAssertTrue(backgroundView.backgroundColor?.isEqual(ReaderTheme.dark.backgroundColor) ?? false)
    }

    @MainActor
    func testTextReadViewRefreshesContentColor() {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.contentColor = .red
        view.setAttributedText(NSAttributedString(string: "正文颜色"))

        let red = view.attributedText.attribute(
            .foregroundColor,
            at: 0,
            effectiveRange: nil
        ) as? UIColor
        XCTAssertTrue(red?.isEqual(UIColor.red) ?? false)

        view.contentColor = .blue
        let blue = view.attributedText.attribute(
            .foregroundColor,
            at: 0,
            effectiveRange: nil
        ) as? UIColor
        XCTAssertTrue(blue?.isEqual(UIColor.blue) ?? false)
    }

    @MainActor
    func testTextReadViewReusesFrameUntilGeometryOrTextChanges() throws {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.usesBoundsAsContentRect = true
        view.setAttributedText(NSAttributedString(string: readerV2LongText(repeating: 20)))
        view.layoutIfNeeded()
        XCTAssertNil(view.frameRef, "配置与布局只置脏，首次查询或绘制才创建排版")
        view.ensureFrameForCurrentLayout()
        let originalFrame = try XCTUnwrap(view.frameRef)
        for _ in 0..<60 {
            view.setNeedsLayout()
            view.layoutIfNeeded()
            view.ensureFrameForCurrentLayout()
            XCTAssertTrue(view.frameRef === originalFrame)
        }
        view.bounds.size.width = 240
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertNil(view.frameRef)
        view.ensureFrameForCurrentLayout()
        let resizedFrame = try XCTUnwrap(view.frameRef)
        XCTAssertFalse(resizedFrame === originalFrame)
        view.setAttributedText(NSAttributedString(string: "新的正文"))
        XCTAssertFalse(view.frameRef === resizedFrame)
    }

    @MainActor
    func testTextReadViewBuildsDecorationRectsAndReflowsOnBoundsChange() {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let attributed = manager.attributedText(
            text: readerV2LongText(repeating: 20),
            chapterTitle: "绘制测试"
        )
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 340, height: 520))
        view.layout = .phone
        view.setAttributedText(attributed)
        view.layoutIfNeeded()

        let range = NSRange(location: 0, length: min(220, view.attributedText.length))
        let wideRects = view.textRects(for: range)

        XCTAssertNotNil(view.frameRef)
        XCTAssertFalse(wideRects.isEmpty)
        XCTAssertTrue(wideRects.allSatisfy { view.bounds.insetBy(dx: -1, dy: -1).intersects($0) })

        view.frame = CGRect(x: 0, y: 0, width: 220, height: 520)
        view.layoutIfNeeded()
        let narrowRects = view.textRects(for: range)

        XCTAssertNotNil(view.frameRef)
        XCTAssertFalse(narrowRects.isEmpty)
        XCTAssertTrue(narrowRects.allSatisfy { view.bounds.insetBy(dx: -1, dy: -1).intersects($0) })
        XCTAssertGreaterThanOrEqual(narrowRects.count, wideRects.count)
    }

    @MainActor
    func testTextReadViewSupportsOriginalDisplayRangeForSelectablePageViews() {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let result = manager.divideText(
            readerV2LongText(repeating: 80),
            chapterTitle: "Display Range",
            chapterIndex: 0,
            pageSize: CGSize(width: 220, height: 260)
        )
        guard result.pages.count > 1 else {
            XCTFail("Expected multiple pages")
            return
        }
        let page = result.pages[1]
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 220, height: 260))
        view.contentRectOverride = view.bounds
        view.setAttributedText(manager.attributedText(text: readerV2LongText(repeating: 80),
            chapterTitle: "Display Range"), displayRange: page.displayRange)
        view.layoutIfNeeded()

        let rects = view.textRects(for: NSRange(location: page.displayRange.location, length: 1))

        XCTAssertNotNil(view.frameRef)
        XCTAssertEqual(view.displayRange, Optional(page.displayRange))
        XCTAssertFalse(rects.isEmpty)
    }

    @MainActor
    func testReaderScrollPageCellRebuildsFrameAfterDeferredLayout() {
        let text = readerV2LongText(repeating: 3)
        let cell = ReaderScrollPageCell(style: .default, reuseIdentifier: nil)

        cell.configure(
            attributedText: NSAttributedString(string: text),
            pageModel: readerV2PageModel(pageIndex: 0, pageCount: 1),
            layout: .phone,
            theme: .standard
        )

        XCTAssertNil(cell.textView.contentRectOverride)
        XCTAssertNil(cell.textView.frameRef)

        cell.frame = CGRect(x: 0, y: 0, width: 320, height: 420)
        cell.contentView.frame = cell.bounds
        cell.setNeedsLayout()
        cell.layoutIfNeeded()

        XCTAssertNil(cell.textView.contentRectOverride)
        XCTAssertEqual(cell.textView.activeContentRect, cell.textView.bounds)
        XCTAssertNil(cell.textView.frameRef, "复用配置和最终布局不应提前构建排版")
        cell.textView.ensureFrameForCurrentLayout()
        XCTAssertNotNil(cell.textView.frameRef)
    }

    @MainActor
    func testVerticalLineAnchorFindsIndentedShortDialogueAndAlwaysUsesLineStart() throws {
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = 44
        let text = "“好。”\n" + String(repeating: "这是一整行用于验证不会锚定行中的正文。", count: 5)
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 350, height: 400))
        view.usesBoundsAsContentRect = true
        view.setAttributedText(NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 22), .paragraphStyle: style]))
        let short = try XCTUnwrap(view.textRects(for: NSRange(location: 0, length: 1)).first)
        XCTAssertEqual(view.textLineStart(atOrBelow: short.midY), 0)
        let secondStart = ("“好。”\n" as NSString).length
        let second = try XCTUnwrap(view.textRects(for: NSRange(location: secondStart, length: 1)).first)
        XCTAssertEqual(view.textLineStart(atOrBelow: second.midY), secondStart)
        let bottom = try XCTUnwrap(view.lastTextLineBottom)
        let lastStart = try XCTUnwrap(view.textLineStart(atOrBelow: bottom + 40))
        XCTAssertEqual(view.textLineRange(containingUTF16Index: lastStart)?.location, lastStart)
    }

    @MainActor
    func testTextHitRectsUseFrameRelativeOriginsWithNegativeIndentAndNonzeroMargins() throws {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 420))
        view.contentRectOverride = CGRect(x: 42, y: 63, width: 230, height: 280)
        let style = NSMutableParagraphStyle()
        style.firstLineHeadIndent = -16
        style.headIndent = -16
        let text = NSAttributedString(string: "斜体与负缩进的命中定位正文。", attributes: [
            .font: UIFont.italicSystemFont(ofSize: 20), .paragraphStyle: style
        ])
        view.setAttributedText(text)
        view.ensureFrameForCurrentLayout()
        let frame = try XCTUnwrap(view.frameRef)
        let lines = CTFrameGetLines(frame)
        XCTAssertGreaterThan(CFArrayGetCount(lines), 0)
        let line = unsafeBitCast(CFArrayGetValueAtIndex(lines, 0), to: CTLine.self)
        var origin = CGPoint.zero
        CTFrameGetLineOrigins(frame, CFRange(location: 0, length: 1), &origin)
        let bounds = CTFrameGetPath(frame).boundingBox
        let range = CTLineGetStringRange(line)
        let rect = try XCTUnwrap(view.textRects(for: NSRange(location: range.location, length: 1)).first)
        var ascent: CGFloat = 0
        CTLineGetTypographicBounds(line, &ascent, nil, nil)
        XCTAssertEqual(rect.minX, bounds.minX + origin.x + CTLineGetOffsetForStringIndex(line, range.location, nil), accuracy: 1)
        XCTAssertEqual(rect.minY, view.bounds.height - bounds.minY - origin.y - ascent - 1, accuracy: 2)
        XCTAssertEqual(view.textLineStart(atOrBelow: rect.midY), range.location)
    }

    @MainActor
    func testDeferredTextFramePreservesUniformColorAndSupportsQueriesBeforeDrawing() throws {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        view.usesBoundsAsContentRect = true
        view.contentColor = .red
        let uniform = NSAttributedString(string: "第一行正文\n第二行正文", attributes: [.font: UIFont.systemFont(ofSize: 18), .foregroundColor: UIColor.red])
        view.setAttributedText(uniform)
        XCTAssertTrue(view.attributedText === uniform, "整段颜色一致的不可变文本应复用")
        XCTAssertNil(view.frameRef)
        let rect = try XCTUnwrap(view.textRects(for: NSRange(location: 0, length: 1)).first)
        XCTAssertNotNil(view.characterIndex(at: CGPoint(x: rect.midX, y: rect.midY)))
        let frame = try XCTUnwrap(view.frameRef)
        let unchangedLayout = view.layout
        view.layout = unchangedLayout
        view.contentRectOverride = nil
        view.layoutIfNeeded()
        XCTAssertTrue(view.frameRef === frame, "等值布局设置不应废弃排版")
        let mixed = NSMutableAttributedString(attributedString: uniform)
        mixed.addAttribute(.foregroundColor, value: UIColor.blue, range: NSRange(location: 1, length: 2))
        view.setAttributedText(mixed)
        XCTAssertNil(view.frameRef)
        XCTAssertEqual(view.attributedText.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? UIColor, .red)
        mixed.mutableString.setString("外部修改")
        XCTAssertNotEqual(view.attributedText.string, mixed.string, "可变输入必须与外部写入隔离")
    }

    @MainActor
    func testScrollCellUsesOpaqueBackgroundOnlyForSolidThemes() {
        let cell = ReaderScrollPageCell(style: .default, reuseIdentifier: nil)
        cell.configure(attributedText: NSAttributedString(string: "正文"), pageModel: readerV2PageModel(pageIndex: 0, pageCount: 1), layout: .phone, theme: .dark)
        XCTAssertTrue(cell.isOpaque)
        XCTAssertTrue(cell.textView.isOpaque)
        XCTAssertEqual(cell.textView.backgroundColor, ReaderTheme.dark.backgroundColor)
        cell.apply(theme: .standard)
        XCTAssertFalse(cell.isOpaque, "图片背景由容器绘制，正文不能用纯色盖住")
        XCTAssertFalse(cell.textView.isOpaque)
        XCTAssertEqual(cell.textView.backgroundColor, .clear)
    }

    @MainActor
    func testTextReadViewClampsHighlightRanges() {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.setAttributedText(NSAttributedString(string: "abcdef"))

        view.setHighlightedRanges([
            NSRange(location: 2, length: 99),
            NSRange(location: 20, length: 1)
        ])

        XCTAssertEqual(view.highlightedRanges, [NSRange(location: 2, length: 4)])
    }

    @MainActor
    func testSelectionHandleCrossingStopsAtFixedEndAndCanMoveBack() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        let textView = TextReadView(frame: root.view.bounds)
        textView.usesBoundsAsContentRect = true
        textView.setAttributedText(NSAttributedString(string: "ABCDEFGH", attributes: [
            .font: UIFont.monospacedSystemFont(ofSize: 24, weight: .regular)
        ]))
        root.view.addSubview(textView)
        let controller = ReaderTextSelectionController(
            hostView: root.view, menuResponder: root,
            targetProvider: { _ in textView }, isSelectionEnabled: { true }, menuItems: []
        )
        defer { controller.clearSelection(); window.isHidden = true }
        func point(at index: Int) throws -> CGPoint {
            let rect = try XCTUnwrap(textView.textRects(for: NSRange(location: index, length: 1)).first)
            textView.ensureFrameForCurrentLayout()
            let frame = try XCTUnwrap(textView.frameRef)
            let lines = CTFrameGetLines(frame)
            let line = unsafeBitCast(CFArrayGetValueAtIndex(lines, 0), to: CTLine.self)
            // 使用实际字边界，避免选区矩形取整后把测试落点移到前一个字符。
            return CGPoint(x: CTLineGetOffsetForStringIndex(line, index, nil) + 0.01, y: rect.midY)
        }
        // 注入长按起手，再通过真实覆盖层回调走控制器的拖动生命周期。
        let press = ReaderSelectionLongPressTestGesture()
        press.testPoint = try point(at: 0)
        let selector = NSSelectorFromString("longPressRecognized:")
        XCTAssertTrue(controller.responds(to: selector))
        _ = controller.perform(selector, with: press)
        let overlay = try XCTUnwrap(textView.subviews.compactMap { $0 as? ReaderTextSelectionOverlayView }.first)
        XCTAssertEqual(controller.selectedTextForCopy(), "ABCDEFGH")
        overlay.onHandlePan?(.end, try point(at: 7), .began)
        overlay.onHandlePan?(.end, try point(at: 4), .changed)
        overlay.onHandlePan?(.end, try point(at: 4), .ended)
        XCTAssertEqual(controller.selectedTextForCopy(), "ABCD")
        overlay.onHandlePan?(.start, try point(at: 0), .began)
        for index in [4, 6, 7] {
            overlay.onHandlePan?(.start, try point(at: index), .changed)
            XCTAssertEqual(controller.selectedTextForCopy(), "D", "左端越界不能推着固定右端移动")
        }
        overlay.onHandlePan?(.start, try point(at: 1), .changed)
        XCTAssertEqual(controller.selectedTextForCopy(), "BCD")
        overlay.onHandlePan?(.start, try point(at: 1), .cancelled)
        // 新一次拖动必须固定当前的左端 1，不能沿用上次固定的右端 4。
        overlay.onHandlePan?(.end, try point(at: 4), .began)
        for index in [1, 0, 0] {
            overlay.onHandlePan?(.end, try point(at: index), .changed)
            XCTAssertEqual(controller.selectedTextForCopy(), "B")
        }
        overlay.onHandlePan?(.end, try point(at: 5), .changed)
        XCTAssertEqual(controller.selectedTextForCopy(), "BCDE")
        overlay.onHandlePan?(.end, try point(at: 5), .ended)
    }

    @MainActor
    func testSelectionHandleMinimumRangePreservesEmojiAndCombiningCharactersOnDisplayedPage() throws {
        for character in ["🙂", "e\u{301}", "👨‍👩‍👧‍👦"] {
            let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            let range = NSRange(location: 1, length: character.utf16.count)
            view.setAttributedText(NSAttributedString(string: "A" + character + "Z"), displayRange: range)
            for index in [NSMaxRange(range), NSMaxRange(range) + 1, 100] {
                let actual = try XCTUnwrap(view.selectionRange(dragging: .start, to: index, fixedBoundary: NSMaxRange(range)))
                XCTAssertEqual(actual, range)
                XCTAssertEqual(view.selectedString(in: actual), character)
            }
            for index in [-100, 0, range.location] {
                let actual = try XCTUnwrap(view.selectionRange(dragging: .end, to: index, fixedBoundary: range.location))
                XCTAssertEqual(actual, range)
                XCTAssertEqual(view.selectedString(in: actual), character)
            }
        }
    }

    @MainActor
    func testSelectionDragClampsMarginsAndLineGapsWithoutChangingLongPressHitTesting() throws {
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 500))
        view.contentRectOverride = CGRect(x: 40, y: 40, width: 240, height: 420)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 40
        let text = "第一行\n末行🙂"
        view.setAttributedText(NSAttributedString(string: text, attributes: [
            .font: UIFont.systemFont(ofSize: 24), .paragraphStyle: paragraph
        ]))
        view.layoutIfNeeded()
        let first = try XCTUnwrap(view.textRects(for: NSRange(location: 0, length: 3)).first)
        let last = try XCTUnwrap(view.textRects(for: NSRange(location: 4, length: 4)).last)
        XCTAssertGreaterThan(last.minY, first.maxY)
        // 严格长按仍拒绝空白和页边距；拖动在相同位置必须吸附当前行，而不是整页首尾。
        for x in [CGFloat(-100), 300, 1000] {
            XCTAssertNil(view.characterIndex(at: CGPoint(x: x, y: first.midY)))
            XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: x, y: first.midY)), x < 0 ? 0 : 4)
            XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: x, y: last.midY)), x < 0 ? 4 : 8)
        }
        let gap = last.minY - first.maxY
        XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: -100, y: first.maxY + gap * 0.25)), 0)
        XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: -100, y: first.maxY + gap * 0.75)), 4)
        XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: 1000, y: first.minY - 30)), 0)
        XCTAssertEqual(view.selectionInsertionIndex(at: CGPoint(x: -100, y: last.maxY + 30)), 8)
        let range = try XCTUnwrap(view.normalizedSelectionRange(start: 4, end: 7))
        XCTAssertEqual(view.selectedString(in: range), "末行🙂")
    }

    @MainActor
    func testSelectionHandlesFollowTextHeightAndChooseNearestOverlappingTouchArea() throws {
        let overlay = ReaderTextSelectionOverlayView(frame: CGRect(x: 0, y: 0, width: 320, height: 500))
        for height in [CGFloat(18), 48, 72] {
            let first = CGRect(x: 80, y: 100, width: 120, height: height)
            let last = CGRect(x: 80, y: 260, width: 80, height: height)
            overlay.update(rects: [first, last])
            let start = try XCTUnwrap(overlay.subviews.first)
            let end = try XCTUnwrap(overlay.subviews.last)
            XCTAssertEqual(start.frame.midX, first.minX - 1)
            XCTAssertEqual(start.frame.minY, first.minY - 11)
            XCTAssertEqual(start.frame.maxY, first.maxY)
            XCTAssertEqual(end.frame.midX, last.maxX + 1)
            XCTAssertEqual(end.frame.minY, last.minY)
            XCTAssertEqual(end.frame.maxY, last.maxY + 11)
            XCTAssertEqual(overlay.handle(at: CGPoint(x: first.minX - 21, y: first.minY - 12)), .start)
            XCTAssertEqual(overlay.handle(at: CGPoint(x: last.maxX + 21, y: last.maxY + 12)), .end)
        }
        overlay.update(rects: [CGRect(x: 80, y: 100, width: 8, height: 20)])
        XCTAssertEqual(overlay.handle(at: CGPoint(x: 80, y: 110)), .start)
        XCTAssertEqual(overlay.handle(at: CGPoint(x: 88, y: 110)), .end)
        XCTAssertNil(overlay.handle(at: CGPoint(x: 200, y: 110)))
        let pan = try XCTUnwrap(overlay.gestureRecognizers?.compactMap { $0 as? UIPanGestureRecognizer }.first)
        let scroll = UIScrollView(frame: overlay.bounds)
        scroll.addSubview(overlay)
        XCTAssertTrue(overlay.gestureRecognizer(pan, shouldBeRequiredToFailBy: scroll.panGestureRecognizer))
        overlay.update(rects: [])
        XCTAssertNil(overlay.handle(at: CGPoint(x: 80, y: 110)))
    }

    @MainActor
    func testSelectionMagnifierIncludesBlueSelectionAndHandleAndExcludesItself() throws {
        let source = UIView(frame: CGRect(x: 0, y: 0, width: 400, height: 400))
        source.backgroundColor = .white
        source.overrideUserInterfaceStyle = .light
        let overlay = ReaderTextSelectionOverlayView(frame: source.bounds)
        source.addSubview(overlay)
        overlay.update(rects: [CGRect(x: 150, y: 180, width: 40, height: 40)])
        source.layer.displayIfNeeded()
        overlay.layer.displayIfNeeded()
        overlay.subviews.forEach { $0.layer.displayIfNeeded() }
        let lens = ReaderSelectionMagnifierView()
        lens.backgroundColor = .red
        lens.center = CGPoint(x: 170, y: 200)
        source.addSubview(lens)
        lens.isHidden = true
        lens.update(sourceView: source, sourcePoint: lens.center)
        XCTAssertTrue(lens.isHidden)
        XCTAssertFalse(overlay.isHidden)
        lens.isHidden = false
        // 放大镜位于采样范围内，连续更新也不能将自身红底或上一帧镜片拍进去。
        for _ in 0..<2 { lens.update(sourceView: source, sourcePoint: lens.center) }
        XCTAssertFalse(lens.isHidden)
        lens.layer.displayIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: lens.bounds).image { lens.layer.render(in: $0.cgContext) }
        let cgImage = try XCTUnwrap(image.cgImage)
        func pixel(_ point: CGPoint) throws -> [UInt8] {
            let cropped = try XCTUnwrap(cgImage.cropping(to: CGRect(
                x: point.x * image.scale, y: point.y * image.scale, width: 1, height: 1
            )))
            var rgba = [UInt8](repeating: 0, count: 4)
            try rgba.withUnsafeMutableBytes { bytes in
                let context = try XCTUnwrap(CGContext(data: bytes.baseAddress, width: 1, height: 1,
                    bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            return rgba
        }
        let blue = try pixel(CGPoint(x: 56, y: 56))
        XCTAssertGreaterThan(Int(blue[2]) - Int(blue[0]), 30)
        let handle = try pixel(CGPoint(x: 24.5, y: 56))
        XCTAssertGreaterThan(Int(handle[2]) - Int(handle[0]), 100)
        let outside = try pixel(CGPoint(x: 91, y: 56))
        XCTAssertGreaterThan(outside[0], 240)
        XCTAssertGreaterThan(outside[1], 240)
        XCTAssertGreaterThan(outside[2], 240)
    }

    @MainActor
    func testTextReadViewSelectionTextTrimsEdgesAndKeepsInternalWhitespace() {
        let text = "  first line\nsecond line  "
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.setAttributedText(NSAttributedString(string: text))

        let range = NSRange(location: 0, length: (text as NSString).length)

        XCTAssertEqual(
            view.selectedString(in: range),
            "first line\nsecond line"
        )
    }

    @MainActor
    func testTextReadViewParagraphSelectionTrimsVisibleParagraphEdges() {
        let text = "  first paragraph  \nsecond paragraph"
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.setAttributedText(NSAttributedString(string: text))

        let firstIndex = (text as NSString).range(of: "first").location
        let range = view.paragraphRange(containing: firstIndex)

        XCTAssertEqual(
            range.map { view.selectedString(in: $0, trimsWhitespace: false) },
            Optional("first paragraph")
        )
    }

    @MainActor
    func testTextReadViewSelectionRangeKeepsComposedCharactersWhole() {
        let flag = "\u{1F1E8}\u{1F1F3}"
        let text = "A\(flag)B"
        let view = TextReadView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        view.setAttributedText(NSAttributedString(string: text))

        let flagRange = (text as NSString).range(of: flag)
        let range = view.normalizedSelectionRange(
            start: flagRange.location + 1,
            end: flagRange.location + 2
        )

        XCTAssertEqual(
            range.map { view.selectedString(in: $0, trimsWhitespace: false) },
            Optional(flag)
        )
    }

    @MainActor
    func testReaderPageViewControllerAppliesThemeAndDecorationRanges() {
        let manager = PaibanManager(layout: .phone, theme: .standard)
        let result = manager.divideText(
            readerV2LongText(repeating: 10),
            chapterTitle: "页面",
            chapterIndex: 0,
            pageSize: CGSize(width: 260, height: 360)
        )
        guard let page = result.pages.first else {
            XCTFail("Expected at least one rendered page")
            return
        }
        let model = ReaderPageModel(
            chapterCount: 1,
            chapterIndex: 0,
            pageCount: result.pageCount,
            pageIndex: 0,
            chapterProgress: 0,
            usesPageIndex: true
        )
        let controller = ReaderPageViewController()

        controller.configure(
            page: page,
            pageModel: model,
            layout: .phone,
            theme: .standard
        )
        controller.loadViewIfNeeded()
        controller.setHighlightedRanges([NSRange(location: 0, length: 8)])

        XCTAssertEqual(controller.backgroundView.displayedImageName, "theme_bg5")
        XCTAssertTrue(controller.view.backgroundColor?.isEqual(ReaderTheme.standard.backgroundColor) ?? false)
        XCTAssertTrue(controller.view.isOpaque)
        XCTAssertTrue(controller.textView.contentColor.isEqual(ReaderTheme.standard.contentColor))
        XCTAssertEqual(controller.textView.highlightedRanges, [NSRange(location: 0, length: 8)])

        controller.configure(
            page: page,
            pageModel: model,
            layout: .phone,
            theme: .dark
        )

        XCTAssertNil(controller.backgroundView.displayedImageName)
        XCTAssertTrue(controller.view.backgroundColor?.isEqual(ReaderTheme.dark.backgroundColor) ?? false)
        XCTAssertTrue(controller.view.isOpaque)
        XCTAssertTrue(controller.textView.contentColor.isEqual(ReaderTheme.dark.contentColor))
    }

    @MainActor
    func testReaderPageViewControllerUpdatesReaderWidgets() {
        let manager = PaibanManager(layout: .notchedPhone, theme: .standard)
        let result = manager.divideText(
            readerV2LongText(repeating: 4),
            chapterTitle: "章节标题",
            chapterIndex: 0,
            pageSize: CGSize(width: 260, height: 360)
        )
        guard let page = result.pages.first else {
            XCTFail("Expected at least one rendered page")
            return
        }
        let model = ReaderPageModel(
            chapterCount: 1,
            chapterIndex: 0,
            pageCount: result.pageCount,
            pageIndex: 0,
            chapterProgress: 0,
            usesPageIndex: true
        )
        var visibility = ReaderSettings.WidgetVisibility.default
        visibility.time = true
        visibility.batteryIcon = true
        visibility.batteryPercentage = true
        visibility.globalProgress = true

        let controller = ReaderPageViewController()
        controller.configure(
            page: page,
            pageModel: model,
            layout: .notchedPhone,
            theme: .standard,
            chapterTitle: "章节标题",
            bookTitle: "Book Title",
            fullProgress: 0.1245,
            widgetVisibility: visibility
        )
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        controller.loadViewIfNeeded()
        controller.view.layoutIfNeeded()

        XCTAssertEqual(controller.chapterTitleLabel.text, Optional("Book Title"))
        XCTAssertFalse(controller.chapterTitleLabel.isHidden)
        XCTAssertEqual(controller.chapterTitleLabel.frame.minY, 43, accuracy: 0.1)
        XCTAssertFalse(controller.bottomWidgetView.progressLabel.isHidden)
        XCTAssertEqual(controller.bottomWidgetView.progressLabel.text, Optional("1/\(result.pageCount)  12.45%"))
        XCTAssertFalse(controller.bottomWidgetView.timeLabel.isHidden)
        XCTAssertFalse(controller.bottomWidgetView.batteryView.isHidden)
        XCTAssertFalse(controller.bottomWidgetView.batteryLabel.isHidden)
        XCTAssertEqual(controller.bottomWidgetView.batteryLabel.frame.minX, 0, accuracy: 0.1)
        XCTAssertEqual(controller.bottomWidgetView.batteryView.bounds.size.width, 17, accuracy: 0.1)
        XCTAssertEqual(controller.bottomWidgetView.batteryView.bounds.size.height, 8, accuracy: 0.1)
        XCTAssertLessThan(
            controller.bottomWidgetView.batteryLabel.frame.minX,
            controller.bottomWidgetView.batteryView.frame.minX
        )
        XCTAssertLessThan(
            controller.bottomWidgetView.batteryView.frame.minX,
            controller.bottomWidgetView.timeLabel.frame.minX
        )
        XCTAssertEqual(
            controller.bottomWidgetView.batteryView.frame.minX - controller.bottomWidgetView.batteryLabel.frame.maxX,
            3,
            accuracy: 0.1
        )
        XCTAssertEqual(
            controller.bottomWidgetView.timeLabel.frame.minX - controller.bottomWidgetView.batteryView.frame.maxX,
            3,
            accuracy: 0.1
        )
        XCTAssertEqual(
            controller.bottomWidgetView.batteryLabel.frame.midY,
            controller.bottomWidgetView.batteryView.frame.midY,
            accuracy: 0.1
        )
        XCTAssertEqual(
            controller.bottomWidgetView.batteryView.frame.midY,
            controller.bottomWidgetView.timeLabel.frame.midY,
            accuracy: 0.1
        )
    }

    @MainActor
    func testReaderPageHeaderUsesChapterTitleAfterFirstPage() {
        let controller = ReaderPageViewController()
        let model = readerV2PageModel(pageIndex: 1, pageCount: 3)
        controller.configure(
            page: ReaderDivisionPage(
                attributedText: NSAttributedString(string: "Second page"),
                displayRange: NSRange(location: 0, length: 11),
                usedHeight: 120
            ),
            pageModel: model,
            layout: .phone,
            theme: .standard,
            chapterTitle: "Chapter Title",
            bookTitle: "Book Title"
        )
        controller.loadViewIfNeeded()

        XCTAssertEqual(controller.chapterTitleLabel.text, Optional("Chapter Title"))
    }

    @MainActor
    func testBottomWidgetTurnsBatteryLevelGreenWhileCharging() {
        let widget = ReaderBottomWidgetView(frame: CGRect(x: 0, y: 0, width: 180, height: 14))
        widget.batterySnapshotProvider = {
            ReaderBatterySnapshot(level: 0.75, state: .charging)
        }
        widget.updateSettings(
            showTime: true,
            showBatteryView: true,
            showBatteryLabel: true,
            showChapterTitle: true,
            showPageProgress: true,
            showFullProgress: false
        )
        widget.updateContent(
            chapterTitle: "Chapter",
            pageIndex: 0,
            pageCount: 1,
            fullProgress: 0
        )
        widget.layoutIfNeeded()

        XCTAssertEqual(widget.batteryLabel.text, Optional("75%"))
        XCTAssertTrue(widget.batteryLabel.textColor.isEqual(ReaderTheme.standard.headerColor))
        let chargeColor = UIColor(red: 48.0 / 255.0, green: 208.0 / 255.0, blue: 88.0 / 255.0, alpha: 1)
        XCTAssertTrue(widget.batteryView.fillColor.isEqual(chargeColor))
    }

    @MainActor
    func testBottomWidgetTurnsBatteryRedBelowTenPercent() {
        let widget = ReaderBottomWidgetView(frame: CGRect(x: 0, y: 0, width: 180, height: 14))
        widget.batterySnapshotProvider = {
            ReaderBatterySnapshot(level: 0.09, state: .unplugged)
        }
        widget.updateSettings(
            showTime: true,
            showBatteryView: true,
            showBatteryLabel: true,
            showChapterTitle: true,
            showPageProgress: true,
            showFullProgress: false
        )
        widget.updateContent(
            chapterTitle: "Chapter",
            pageIndex: 0,
            pageCount: 1,
            fullProgress: 0
        )
        widget.layoutIfNeeded()

        XCTAssertEqual(widget.batteryLabel.text, Optional("9%"))
        XCTAssertTrue(widget.batteryLabel.textColor.isEqual(ReaderTheme.standard.headerColor))
        XCTAssertTrue(widget.batteryView.fillColor.isEqual(UIColor.red))
    }

    @MainActor
    func testBottomWidgetKeepsBatteryHeaderColorAtTenPercent() {
        let widget = ReaderBottomWidgetView(frame: CGRect(x: 0, y: 0, width: 180, height: 14))
        widget.batterySnapshotProvider = {
            ReaderBatterySnapshot(level: 0.10, state: .unplugged)
        }
        widget.updateSettings(
            showTime: true,
            showBatteryView: true,
            showBatteryLabel: true,
            showChapterTitle: true,
            showPageProgress: true,
            showFullProgress: false
        )
        widget.updateContent(
            chapterTitle: "Chapter",
            pageIndex: 0,
            pageCount: 1,
            fullProgress: 0
        )
        widget.layoutIfNeeded()

        XCTAssertEqual(widget.batteryLabel.text, Optional("10%"))
        XCTAssertTrue(widget.batteryLabel.textColor.isEqual(ReaderTheme.standard.headerColor))
        XCTAssertTrue(widget.batteryView.fillColor.isEqual(ReaderTheme.standard.headerColor))
    }

    @MainActor
    func testReaderPageContainersExposeExpectedModes() {
        let pageContainer = ReaderPageContainer()
        pageContainer.loadViewIfNeeded()
        pageContainer.apply(theme: .standard)

        XCTAssertEqual(pageContainer.turnPageType, .horizontalScroll)
        XCTAssertFalse(pageContainer.pageViewController.isDoubleSided)
        XCTAssertTrue(pageContainer.view.isOpaque)
        XCTAssertTrue(pageContainer.pageViewController.view.isOpaque)

        let curlContainer = ReaderPageCurlContainer()
        curlContainer.loadViewIfNeeded()
        curlContainer.apply(theme: .standard)

        XCTAssertEqual(curlContainer.turnPageType, .pageCurl)
        XCTAssertTrue(curlContainer.pageViewController.isDoubleSided)
        XCTAssertEqual(curlContainer.pageViewController.viewControllers?.count, 1)
        XCTAssertNil(curlContainer.currentPageController())
        XCTAssertTrue(
            curlContainer.responds(
                to: NSSelectorFromString("pageViewController:spineLocationForInterfaceOrientation:")
            )
        )
        XCTAssertEqual(
            curlContainer.pageViewController(
                curlContainer.pageViewController,
                spineLocationFor: .portrait
            ),
            .min
        )
    }

    @MainActor
    func testPagedAppearanceUpdatesCachedNeighborWithoutReplacingCurrentPage() throws {
        let container = ReaderPageContainer()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 3)
        let nextModel = readerV2PageModel(pageIndex: 1, pageCount: 3)
        let first = readerV2PageController(pageModel: firstModel)
        var madePages = 0
        container.makePageController = { [weak self] model in
            madePages += 1
            return self?.readerV2PageController(pageModel: model)
        }
        container.adjacentPageModel = { _, _ in nextModel }
        container.display(pageModel: firstModel, pageController: first, direction: .forward, animated: false)
        let cached = try XCTUnwrap(container.pageController(adjacentTo: first, delta: 1))
        XCTAssertFalse(container.pageViewController.children.contains { $0 === cached })
        let createdBeforeUpdate = madePages
        container.apply(theme: .dark)
        container.updateWidgetVisibility(.hidden)
        for page in [first, cached] {
            XCTAssertEqual(page.view.backgroundColor, ReaderTheme.dark.backgroundColor)
            XCTAssertEqual(page.textView.contentColor, ReaderTheme.dark.contentColor)
            XCTAssertTrue(page.chapterTitleLabel.isHidden)
            XCTAssertTrue(page.bottomWidgetView.progressLabel.isHidden)
        }
        XCTAssertTrue(container.currentPageController() === first)
        XCTAssertEqual(container.currentPageModel, firstModel)
        XCTAssertEqual(madePages, createdBeforeUpdate, "外观变化不得重新创建当前页或邻页")

        let future = try XCTUnwrap(container.pageController(adjacentTo: first, delta: 1))
        XCTAssertFalse(future.isViewLoaded, "邻页配置应保持延迟加载")
        future.loadViewIfNeeded()
        XCTAssertEqual(future.textView.contentColor, ReaderTheme.dark.contentColor)
        XCTAssertTrue(future.chapterTitleLabel.isHidden)
        container.updateWidgetVisibility(.default)
        container.apply(theme: .standard)
        XCTAssertFalse(cached.chapterTitleLabel.isHidden)
        XCTAssertFalse(cached.bottomWidgetView.progressLabel.isHidden)
        XCTAssertEqual(cached.textView.contentColor, ReaderTheme.standard.contentColor)
        XCTAssertTrue(container.currentPageController() === first)
    }

    @MainActor
    func testPendingPageUsesLatestAppearanceBeforeTransitionIncludingCancelledTurn() {
        let container = ReaderPageContainer()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let nextModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let first = readerV2PageController(pageModel: firstModel)
        container.display(pageModel: firstModel, pageController: first, direction: .forward, animated: false)
        container.apply(theme: .dark)
        container.updateWidgetVisibility(.hidden)
        // 模拟 UIKit 交付未在 children 中的旧外观邻页，在开始横滑前校正。
        let pending = readerV2PageController(pageModel: nextModel)
        container.pageViewController(container.pageViewController, willTransitionTo: [pending])
        XCTAssertFalse(pending.isViewLoaded, "外观同步不应提前创建页面视图")
        pending.loadViewIfNeeded()
        XCTAssertEqual(pending.textView.contentColor, ReaderTheme.dark.contentColor)
        XCTAssertTrue(pending.chapterTitleLabel.isHidden)
        container.pageViewController(container.pageViewController, didFinishAnimating: true,
            previousViewControllers: [pending], transitionCompleted: false)
        XCTAssertTrue(container.currentPageController() === first)
        XCTAssertEqual(container.currentPageModel, firstModel)
        container.apply(theme: .standard)
        container.updateWidgetVisibility(.default)
        XCTAssertEqual(pending.textView.contentColor, ReaderTheme.standard.contentColor)
        XCTAssertFalse(pending.chapterTitleLabel.isHidden)
    }

    @MainActor
    func testReaderPageContainerDisplaysAdjacentPagesAndNotifiesCompletion() {
        let container = ReaderPageContainer()
        container.loadViewIfNeeded()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let secondModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let firstController = readerV2PageController(pageModel: firstModel)
        var completedModel: ReaderPageModel?

        container.makePageController = { [weak self] model in
            self?.readerV2PageController(pageModel: model)
        }
        container.adjacentPageModel = { model, delta in
            guard model.pageIndex == 0, delta == 1 else {
                return nil
            }
            return secondModel
        }
        container.onPageTurnCompleted = { model in
            completedModel = model
        }

        container.display(
            pageModel: firstModel,
            pageController: firstController,
            direction: .forward,
            animated: false
        )
        let next = container.pageViewController(
            container.pageViewController,
            viewControllerAfter: firstController
        ) as? ReaderPageViewController

        XCTAssertEqual(container.currentPageModel, Optional(firstModel))
        XCTAssertEqual(next?.pageModel, Optional(secondModel))

        let secondController = readerV2PageController(pageModel: secondModel)
        container.pageViewController.setViewControllers(
            [secondController],
            direction: .forward,
            animated: false
        )
        container.pageViewController(
            container.pageViewController,
            didFinishAnimating: true,
            previousViewControllers: [firstController],
            transitionCompleted: true
        )

        XCTAssertEqual(completedModel, Optional(secondModel))
        XCTAssertEqual(container.currentPageModel, Optional(secondModel))
    }

    @MainActor
    func testReaderPageCurlContainerAlternatesBackPageAndContentPage() {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        container.view.layoutIfNeeded()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let secondModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let firstController = readerV2PageController(pageModel: firstModel)

        container.makePageController = { [weak self] model in
            self?.readerV2PageController(pageModel: model)
        }
        container.adjacentPageModel = { model, delta in
            guard model.pageIndex == 0, delta == 1 else {
                return nil
            }
            return secondModel
        }

        container.display(
            pageModel: firstModel,
            pageController: firstController,
            direction: .forward,
            animated: false
        )
        container.pageViewController.view.layoutIfNeeded()
        firstController.view.frame = container.pageViewController.view.bounds
        firstController.view.layoutIfNeeded()
        let backPage = container.pageViewController(
            container.pageViewController,
            viewControllerAfter: firstController
        ) as? ReaderPageCurlBackViewController
        let repeatedBackPage = container.pageViewController(
            container.pageViewController,
            viewControllerAfter: firstController
        ) as? ReaderPageCurlBackViewController
        let next = backPage.flatMap {
            container.pageViewController(
                container.pageViewController,
                viewControllerAfter: $0
            ) as? ReaderPageViewController
        }

        XCTAssertNotNil(backPage?.mirroredImage)
        XCTAssertEqual(backPage?.mirroredImage?.imageOrientation, .upMirrored)
        XCTAssertTrue(backPage?.view.backgroundColor?.isEqual(ReaderTheme.standard.backgroundColor) ?? false)
        XCTAssertEqual(backPage?.view.isOpaque, true)
        XCTAssertTrue(backPage === repeatedBackPage)
        XCTAssertEqual(next?.pageModel, Optional(secondModel))
    }

    @MainActor
    func testReaderPageCurlContainerUsesBackPageSourceForReversePage() {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        container.view.layoutIfNeeded()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let secondModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let secondController = readerV2PageController(pageModel: secondModel)

        container.makePageController = { [weak self] model in
            self?.readerV2PageController(pageModel: model)
        }
        container.adjacentPageModel = { model, delta in
            guard model.pageIndex == 1, delta == -1 else {
                return nil
            }
            return firstModel
        }

        container.display(
            pageModel: secondModel,
            pageController: secondController,
            direction: .forward,
            animated: false
        )
        container.pageViewController.view.layoutIfNeeded()
        secondController.view.frame = container.pageViewController.view.bounds
        secondController.view.layoutIfNeeded()
        let backPage = container.pageViewController(
            container.pageViewController,
            viewControllerBefore: secondController
        ) as? ReaderPageCurlBackViewController
        let previous = backPage.flatMap {
            container.pageViewController(
                container.pageViewController,
                viewControllerBefore: $0
            ) as? ReaderPageViewController
        }

        XCTAssertNotNil(backPage?.mirroredImage)
        XCTAssertEqual(previous?.pageModel, Optional(firstModel))
        XCTAssertTrue(backPage?.sourcePageController === previous, "回翻纸背必须来自上一页")
        if let backPage, let previous {
            XCTAssertTrue(container.readerViewControllerBefore(backPage) === previous, "重复查询不能创建另一份正文")
            XCTAssertTrue(container.readerViewControllerAfter(backPage) === secondController, "取消回翻应回到原来的当前页")
            XCTAssertEqual(previous.view.bounds.size, container.pageViewController.view.bounds.size)
        }
    }

    @MainActor
    func testCurlBookBoundariesNeverVendOrLeaveReaderOnABackPage() {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        container.view.layoutIfNeeded()
        let first = readerV2PageController(pageModel: readerV2PageModel(pageIndex: 0, pageCount: 2))
        let last = readerV2PageController(pageModel: readerV2PageModel(pageIndex: 1, pageCount: 2))
        container.adjacentPageModel = { model, delta in
            let index = model.pageIndex + delta
            guard (0..<2).contains(index) else { return nil }
            return self.readerV2PageModel(pageIndex: index, pageCount: 2)
        }
        container.display(pageModel: first.pageModel!, pageController: first, direction: .forward, animated: false)
        XCTAssertNil(container.readerViewControllerBefore(first))
        XCTAssertTrue(container.currentPageController() === first)
        container.display(pageModel: last.pageModel!, pageController: last, direction: .forward, animated: false)
        XCTAssertNil(container.readerViewControllerAfter(last))
        XCTAssertTrue(container.currentPageController() === last)
        let taps = container.pageViewController.gestureRecognizers.compactMap { $0 as? UITapGestureRecognizer }
        XCTAssertFalse(taps.isEmpty, "仿真容器应覆盖 UIKit 内置点击手势")
        XCTAssertTrue(taps.allSatisfy { !$0.isEnabled })
    }

    @MainActor
    func testAdjacentCacheInvalidationWaitsForCompletedOrCancelledTransition() {
        for completed in [false, true] {
            let container = ReaderPageContainer()
            container.loadViewIfNeeded()
            let first = readerV2PageController(pageModel: readerV2PageModel(pageIndex: 0, pageCount: 2))
            let next = readerV2PageController(pageModel: readerV2PageModel(pageIndex: 1, pageCount: 2))
            var ready = false
            container.adjacentPageModel = { _, _ in ready ? next.pageModel : nil }
            container.makePageController = { _ in next }
            container.display(pageModel: first.pageModel!, pageController: first, direction: .forward, animated: false)
            XCTAssertNil(container.readerViewControllerAfter(first))
            container.readerWillTransition(to: [next])
            let probe = ReaderPageDataSourceProbe()
            container.pageViewController.dataSource = probe
            ready = true
            container.invalidateAdjacentPages()
            XCTAssertTrue(container.isTransitioning)
            XCTAssertTrue(container.pageViewController.dataSource === probe, "转场中不能重设数据源")
            container.readerDidFinishPageTurn(in: container.pageViewController, transitionCompleted: completed)
            XCTAssertFalse(container.isTransitioning)
            XCTAssertTrue(container.pageViewController.dataSource === container)
            XCTAssertTrue(container.readerViewControllerAfter(first) === next)
        }
    }

    @MainActor
    func testOldPageAnimationCompletionCannotEndNewTransition() {
        let container = ReaderPageContainer()
        let old = container.beginPageTransition()
        let current = container.beginPageTransition()
        XCTAssertFalse(container.finishPageTransition(generation: old))
        XCTAssertTrue(container.isTransitioning)
        XCTAssertTrue(container.finishPageTransition(generation: current))
        XCTAssertFalse(container.isTransitioning)
    }

    @MainActor
    func testPageConfigurationDefersViewLoadingAndAppliesWhenLoaded() {
        let controller = ReaderPageViewController()
        let text = NSAttributedString(string: "正文", attributes: [.font: UIFont.systemFont(ofSize: 18)])
        controller.configure(page: ReaderDivisionPage(attributedText: text,
            displayRange: NSRange(location: 0, length: text.length), usedHeight: 100),
            pageModel: readerV2PageModel(pageIndex: 0, pageCount: 1), layout: .phone,
            theme: .dark, chapterTitle: "章节", bookTitle: "书名")
        XCTAssertFalse(controller.isViewLoaded, "配置模型不能提前加载并重复应用页面")
        controller.loadViewIfNeeded()
        XCTAssertEqual(controller.textView.attributedText.string, "正文")
        XCTAssertTrue(controller.view.backgroundColor?.isEqual(ReaderTheme.dark.backgroundColor) ?? false)
        XCTAssertEqual(controller.chapterTitleLabel.text, "书名")
    }

    @MainActor
    func testFooterFitsTextAtBothCornersWithoutFixedProgressWidthOrOverlap() {
        let footer = ReaderBottomWidgetView()
        footer.batterySnapshotProvider = { ReaderBatterySnapshot(level: 1, state: .unplugged) }
        for width in [CGFloat(320), 180, 90, 40] {
            footer.frame = CGRect(x: 0, y: 0, width: width, height: 14)
            for showsLeft in [false, true] {
                footer.updateSettings(showTime: showsLeft, showBatteryView: showsLeft,
                    showBatteryLabel: showsLeft, showChapterTitle: true,
                    showPageProgress: true, showFullProgress: true)
                for count in [1, 1_000_000] {
                    footer.updateContent(chapterTitle: "章节", pageIndex: count - 1, pageCount: count, fullProgress: 0.9999)
                    footer.layoutIfNeeded()
                    let right = footer.progressLabel.frame
                    XCTAssertEqual(right.maxX, width, accuracy: 0.1)
                    XCTAssertGreaterThanOrEqual(right.minX, 0)
                    XCTAssertLessThanOrEqual(right.width, width)
                    let widgets: [UIView] = [footer.batteryLabel, footer.batteryView, footer.timeLabel]
                    let left = widgets.filter { !$0.isHidden }
                    if let first = left.first { XCTAssertEqual(first.frame.minX, 0) }
                    for item in left { XCTAssertLessThanOrEqual(item.frame.maxX, right.minX, "左右组件不能重叠") }
                    if width == 320, !showsLeft {
                        XCTAssertEqual(right.width, ceil(footer.progressLabel.intrinsicContentSize.width), accuracy: 0.1)
                    }
                }
            }
        }
    }

    @MainActor
    func testCurlCancelledTurnReleasesIdlePagesAndInvalidationRebuildsFollowingPage() throws {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        container.view.layoutIfNeeded()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let nextModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let first = readerV2PageController(pageModel: firstModel)
        var made = 0
        container.adjacentPageModel = { model, delta in model.pageIndex == 0 && delta == 1 ? nextModel : nil }
        container.makePageController = { model in made += 1; return self.readerV2PageController(pageModel: model) }
        container.display(pageModel: firstModel, pageController: first, direction: .forward, animated: false)
        first.view.frame = container.pageViewController.view.bounds
        first.view.layoutIfNeeded()
        let back = try XCTUnwrap(container.readerViewControllerAfter(first) as? ReaderPageCurlBackViewController)
        var next = container.readerViewControllerAfter(back) as? ReaderPageViewController
        weak var weakNext: ReaderPageViewController? = next
        XCTAssertNotNil(back.followingPageController)
        container.readerWillTransition(to: [back])
        container.readerDidFinishPageTurn(in: container.pageViewController, transitionCompleted: false)
        next = nil
        XCTAssertNil(back.sourcePageController, "空闲纸背不能长持有整页")
        XCTAssertNil(back.followingPageController)
        XCTAssertNil(weakNext)
        let reused = try XCTUnwrap(container.readerViewControllerAfter(first) as? ReaderPageCurlBackViewController)
        XCTAssertTrue(reused === back)
        _ = container.readerViewControllerAfter(reused)
        let count = made
        container.invalidateAdjacentPages()
        let refreshed = try XCTUnwrap(container.readerViewControllerAfter(first) as? ReaderPageCurlBackViewController)
        XCTAssertNil(refreshed.followingPageController)
        let following = try XCTUnwrap(container.readerViewControllerAfter(refreshed) as? ReaderPageViewController)
        XCTAssertEqual(following.pageModel, nextModel)
        XCTAssertEqual(made, count + 1, "缓存失效后必须重取邻页")
    }

    @MainActor
    func testScrollAnimationDefersTableMutationsAndKeepsTopAnchorAfterFinishing() throws {
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func section(_ chapter: Int) -> ReaderScrollSection {
            let model = ReaderPageModel(chapterCount: 4, chapterIndex: chapter, pageCount: 1,
                pageIndex: 0, chapterProgress: 0, usesPageIndex: false)
            return ReaderScrollSection(chapterIndex: chapter, title: "章节\(chapter)", timestamp: Date(),
                items: [NSAttributedString(string: String(repeating: "测试正文用于精确滚动锚点。\n", count: 80),
                    attributes: [.font: UIFont.systemFont(ofSize: 18)])], heights: [2400], pageModels: [model], fullProgresses: [0])
        }
        container.reload(sections: [section(1)], layout: .phone, theme: .dark)
        container.view.layoutIfNeeded()
        let table = container.tableView
        table.setContentOffset(CGPoint(x: 0, y: 800), animated: false)
        let distance = table.bounds.height - table.adjustedContentInset.top - table.adjustedContentInset.bottom
            - ReaderLayout.phone.fontSize - ReaderLayout.phone.lineSpacing
        let target = CGPoint(x: 0, y: 800 - distance)
        var previousLoads = 0
        var saves = 0
        container.onLoadPreviousChapter = { previousLoads += 1 }
        container.onManualScrollFinished = { saves += 1 }
        container.scrollByPage(delta: -1, animated: true)
        XCTAssertEqual(previousLoads, 0, "动画未结束时不应同步插入上一章")
        container.prependSections([section(0)])
        container.appendSections([section(2)])
        container.retainChapters([0, 1, 2])
        container.updateWidgetVisibility(.hidden)
        XCTAssertEqual(container.sections.map(\.chapterIndex), [1])
        table.setContentOffset(target, animated: false)
        table.layoutIfNeeded()
        container.scrollViewDidEndScrollingAnimation(table)
        XCTAssertEqual(container.sections.map(\.chapterIndex), [0, 1, 2])
        XCTAssertTrue(container.chapterTitleLabel.isHidden)
        let currentRect = table.rectForRow(at: IndexPath(row: 0, section: 1))
        XCTAssertEqual(table.contentOffset.y - currentRect.minY, target.y, accuracy: 1)
        XCTAssertEqual(saves, 1)
        XCTAssertEqual(previousLoads, 0, "上一章已在动画结束后插入，不应再从新全局偏移误触发加载")
        let before = table.contentOffset.y
        container.scrollByPage(delta: 1, animated: false)
        XCTAssertGreaterThan(table.contentOffset.y, before)
        XCTAssertEqual(saves, 2, "同步更新结束不能留下幽灵动画状态")
    }

    @MainActor
    func testReaderPageContainerFiltersCurlBackPageWhenFindingContentPage() {
        let container = ReaderPageCurlContainer()
        container.loadViewIfNeeded()
        let model = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let pageController = readerV2PageController(pageModel: model)
        let backPage = ReaderPageCurlBackViewController()
        backPage.mirror(from: pageController.view)

        XCTAssertEqual(
            container.contentPageController(in: [backPage, pageController])?.pageModel,
            Optional(model)
        )
    }

    @MainActor
    func testScrollInsetsMatchBodyMarginsAndStillProtectWidgetsOutsideThem() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        for preset in ReaderSettings.LayoutPreset.allCases where preset != .custom {
            var settings = ReaderSettings.default
            settings.layoutPreset = preset
            let layout = ReaderThemeManager.layout(from: settings)
            container.reload(sections: [], layout: layout, theme: .dark)
            container.view.layoutIfNeeded()
            let titleBottom = ReaderPageWidgetLayout.titleFrame(screenSize: container.view.bounds.size, layout: layout).maxY
            let footerTop = ReaderPageWidgetLayout.bottomFrame(screenSize: container.view.bounds.size, layout: layout).minY
            XCTAssertEqual(container.tableView.contentInset.top, max(layout.topMargin, titleBottom), accuracy: 0.1)
            XCTAssertEqual(container.tableView.contentInset.bottom, max(layout.bottomMargin, container.view.bounds.height - footerTop), accuracy: 0.1)
            if preset == .standard || preset == .relaxed {
                XCTAssertEqual(container.tableView.contentInset.top, layout.topMargin, accuracy: 0.1)
                XCTAssertEqual(container.tableView.contentInset.bottom, layout.bottomMargin, accuracy: 0.1)
            }
        }
        var layout = ReaderLayout.notchedPhone
        layout.widgetTitleTop = layout.topMargin + 10
        layout.widgetBottom = layout.bottomMargin + 10
        container.reload(sections: [], layout: layout, theme: .dark)
        container.view.layoutIfNeeded()
        XCTAssertGreaterThan(container.tableView.contentInset.top, layout.topMargin)
        XCTAssertGreaterThan(container.tableView.contentInset.bottom, layout.bottomMargin)
    }

    @MainActor
    func testScrollTapMovesReadableScreenWithOverlapInsteadOfSkippingASlice() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll)
        defer { window.isHidden = true; window.rootViewController = nil }
        let scroll = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        let table = scroll.tableView
        let before = table.contentOffset.y
        let viewport = table.bounds.height - table.adjustedContentInset.top - table.adjustedContentInset.bottom
        let layout = ReaderThemeManager.layout(from: .default)
        let tap = ReaderAreaTapTestGesture()
        tap.testPoint = CGPoint(x: reader.view.bounds.width * 0.9, y: reader.view.bounds.height * 0.5)
        reader.perform(NSSelectorFromString("pageTapGestureRecognized:"), with: tap)
        let distance = table.contentOffset.y - before
        XCTAssertEqual(distance, viewport - layout.fontSize - max(0, layout.lineSpacing), accuracy: 1)
        XCTAssertGreaterThan(distance, 0)
        XCTAssertLessThan(distance, viewport, "点击翻屏必须留一行重叠，不能按整屏切片跳过正文")
        tap.testPoint.x = reader.view.bounds.width * 0.1
        reader.perform(NSSelectorFromString("pageTapGestureRecognized:"), with: tap)
        XCTAssertEqual(table.contentOffset.y, before, accuracy: 1)
    }

    @MainActor
    func testSupersededTapCannotOverrideChapterNavigationOrShowAnError() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let tap = ReaderAreaTapTestGesture()
        tap.testPoint = CGPoint(x: reader.view.bounds.width * 0.9, y: reader.view.bounds.height * 0.5)
        for _ in 0..<4 { reader.perform(NSSelectorFromString("pageTapGestureRecognized:"), with: tap) }
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        menu.onNextChapter?()
        try await waitForImportUI {
            reader.children.compactMap { $0 as? ReaderPageContainer }.first?.currentPageModel?.chapterIndex == 1
        }
        await Task.yield()
        XCTAssertEqual(reader.children.compactMap { $0 as? ReaderPageContainer }.first?.currentPageModel?.chapterIndex, 1)
        XCTAssertNil(reader.presentedViewController)
    }

    @MainActor
    func testManualScrollRefreshesWidgetsAndPreloadsPreviousChapterAfterInterruptingAnimation() throws {
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func section(_ chapter: Int, page: Int) -> ReaderScrollSection {
            let model = ReaderPageModel(chapterCount: 4, chapterIndex: chapter, pageCount: 2,
                pageIndex: page, chapterProgress: 0, usesPageIndex: true)
            return ReaderScrollSection(chapterIndex: chapter, title: "章节\(chapter)", timestamp: Date(),
                items: [NSAttributedString(string: "正文", attributes: [.font: UIFont.systemFont(ofSize: 18)])],
                heights: [1000], pageModels: [model], fullProgresses: [0])
        }
        let sections = [section(1, page: 0), section(2, page: 1)]
        container.reload(sections: sections, layout: .phone, theme: .dark)
        container.view.layoutIfNeeded()
        let initial = sections[0].pageModels[0]
        container.display(pageModel: initial, pageController: readerV2PageController(pageModel: initial), direction: .forward, animated: false)
        container.scrollByPage(delta: 1, animated: true)
        let table = container.tableView
        container.scrollViewWillBeginDragging(table)
        let tracking = AutoReadTrackingTestScrollView(frame: table.bounds)
        tracking.simulatedTracking = true
        var finished = 0
        var previousLoads = 0
        container.onManualScrollFinished = { finished += 1 }
        container.onLoadPreviousChapter = { previousLoads += 1 }
        // 明确交付一次被拖动打断后的旧动画回调，不能提前保存或改变拖动态。
        container.scrollViewDidEndScrollingAnimation(table)
        XCTAssertEqual(finished, 0)
        table.setContentOffset(CGPoint(x: 0, y: 1100), animated: false)
        table.layoutIfNeeded()
        tracking.contentOffset = table.contentOffset
        container.scrollViewDidScroll(tracking)
        XCTAssertEqual(container.currentPageModel?.chapterIndex, 2)
        XCTAssertEqual(container.chapterTitleLabel.text, "章节2")
        XCTAssertEqual(container.bottomWidgetView.progressLabel.text, "2/2")
        XCTAssertEqual(finished, 0, "组件必须在拖动过程中更新，不等停稳")
        table.setContentOffset(CGPoint(x: 0, y: 100), animated: false)
        table.layoutIfNeeded()
        tracking.contentOffset = table.contentOffset
        container.scrollViewDidScroll(tracking)
        XCTAssertEqual(container.chapterTitleLabel.text, "章节1")
        XCTAssertGreaterThan(previousLoads, 0, "接近顶部即可预取，不必先拉进回弹区")
        XCTAssertGreaterThan(table.contentOffset.y, -table.adjustedContentInset.top)
        container.scrollViewDidEndDragging(table, willDecelerate: false)
        XCTAssertEqual(finished, 1)
        let start = table.contentOffset.y
        let distance = table.bounds.height - table.adjustedContentInset.top - table.adjustedContentInset.bottom
            - ReaderLayout.phone.fontSize - ReaderLayout.phone.lineSpacing
        container.scrollByPage(delta: 1, animated: true)
        table.setContentOffset(CGPoint(x: 0, y: start + distance), animated: false)
        container.scrollViewDidEndScrollingAnimation(table)
        XCTAssertEqual(finished, 2, "有效的程序滚动结束仍须保存")
        container.scrollViewDidEndScrollingAnimation(table)
        XCTAssertEqual(finished, 2, "重复动画回调不能再次报告完成")
    }

    @MainActor
    func testBoundaryTapWaitsForAppendedChapterAndUserDragCancelsQueuedStep() async throws {
        for cancels in [false, true] {
            let container = ReaderScrollContainer()
            let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = container
            window.makeKeyAndVisible()
            defer { window.isHidden = true; window.rootViewController = nil }
            func section(_ index: Int) -> ReaderScrollSection {
                let model = ReaderPageModel(chapterCount: 3, chapterIndex: index, pageCount: 1,
                    pageIndex: 0, chapterProgress: 0, usesPageIndex: false)
                return ReaderScrollSection(chapterIndex: index, title: "章节", timestamp: Date(),
                    items: [NSAttributedString(string: "正文")], heights: [1200], pageModels: [model], fullProgresses: [0])
            }
            container.reload(sections: [section(0)], layout: .phone, theme: .dark)
            container.view.layoutIfNeeded()
            let table = container.tableView
            let bottom = table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height
            table.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
            var requests = 0
            container.onLoadNextChapter = { requests += 1 }
            container.scrollByPage(delta: 1, animated: false)
            XCTAssertEqual(requests, 1)
            container.appendSections([section(1)])
            let anchor = table.contentOffset.y
            if cancels { container.scrollViewWillBeginDragging(table) }
            let nextTurn = expectation(description: "边界翻屏回调已执行")
            DispatchQueue.main.async { nextTurn.fulfill() }
            await fulfillment(of: [nextTurn], timeout: 2)
            if cancels { XCTAssertEqual(table.contentOffset.y, anchor, accuracy: 0.1) }
            else { XCTAssertGreaterThan(table.contentOffset.y, anchor) }
        }
    }

    @MainActor
    func testScrollDisplayAtSliceStartNeverMovesBeforeTargetRow() throws {
        let container = ReaderScrollContainer()
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 650))
        window.rootViewController = container
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        let text = "第一行\n第二行\n"
        let map = ReaderTextFilter.identityFilteredText(for: text + text + text)
        let attributed = NSAttributedString(string: text, attributes: [.font: UIFont.systemFont(ofSize: 18)])
        let length = attributed.length
        let sections = [ReaderScrollSection(chapterIndex: 0, title: "章节", timestamp: Date(),
            items: [attributed, attributed, attributed], heights: [300, 300, 1000],
            pageModels: (0..<3).map { ReaderPageModel(chapterCount: 1, chapterIndex: 0, pageCount: 3,
                pageIndex: $0, chapterProgress: Double($0) / 3, usesPageIndex: false,
                originalByteOffset: map.originalByteOffset(atDisplayUTF16Index: $0 * length)) },
            fullProgresses: [0, 0.33, 0.66],
            sourceRanges: (0..<3).map { NSRange(location: $0 * length, length: length) },
            sourceLengths: [length * 3, length * 3, length * 3], positionMap: map,
            chapterByteLength: (text + text + text).utf8.count)]
        container.reload(sections: sections, layout: .notchedPhone, theme: .dark)
        container.view.layoutIfNeeded()
        let model = sections[0].pageModels[1]
        container.display(pageModel: model, pageController: readerV2PageController(pageModel: model), direction: .forward, animated: false)
        let expected = container.tableView.rectForRow(at: IndexPath(row: 1, section: 0)).minY - container.tableView.adjustedContentInset.top
        XCTAssertEqual(container.tableView.contentOffset.y, expected, accuracy: 0.001)
        var sameFirstLine = model
        sameFirstLine.originalByteOffset = map.originalByteOffset(atDisplayUTF16Index: length + 1)
        container.display(pageModel: sameFirstLine, pageController: readerV2PageController(pageModel: sameFirstLine), direction: .forward, animated: false)
        XCTAssertGreaterThanOrEqual(container.tableView.contentOffset.y, expected)
    }

    @MainActor
    func testReaderScrollContainerLoadsSectionsRowsAndHeights() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let secondModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let section = ReaderScrollSection(
            chapterIndex: 0,
            title: "滚动章节",
            timestamp: Date(timeIntervalSince1970: 0),
            items: [
                NSAttributedString(string: "第一页"),
                NSAttributedString(string: "第二页")
            ],
            heights: [120, 180],
            pageModels: [firstModel, secondModel],
            fullProgresses: [0.1, 0.2],
            bookTitle: "Book Title"
        )

        container.reload(
            sections: [section],
            layout: .phone,
            theme: .standard
        )
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        container.view.layoutIfNeeded()

        XCTAssertEqual(container.turnPageType, .verticalContinuous)
        XCTAssertFalse(container.tableView.showsVerticalScrollIndicator)
        XCTAssertNil(container.tableView.layer.mask)
        XCTAssertEqual(container.tableView.contentInset.top, ReaderLayout.phone.topMargin, accuracy: 0.1)
        XCTAssertEqual(container.tableView.contentInset.bottom, ReaderLayout.phone.bottomMargin, accuracy: 0.1)
        XCTAssertEqual(container.tableView.estimatedRowHeight, 0, accuracy: 0.1)
        XCTAssertFalse(container.bottomWidgetView.progressLabel.isHidden)
        XCTAssertEqual(container.tableView.numberOfSections, 1)
        XCTAssertEqual(container.tableView.numberOfRows(inSection: 0), 2)
        XCTAssertEqual(
            container.tableView(
                container.tableView,
                heightForRowAt: IndexPath(row: 1, section: 0)
            ),
            180
        )
        XCTAssertEqual(container.indexPath(for: secondModel), Optional(IndexPath(row: 1, section: 0)))

        container.display(
            pageModel: firstModel,
            pageController: readerV2PageController(pageModel: firstModel),
            direction: .forward,
            animated: false
        )

        XCTAssertEqual(container.currentPageModel, Optional(firstModel))
        XCTAssertEqual(container.chapterTitleLabel.text, Optional("滚动章节"))
    }

    @MainActor
    func testReaderScrollContainerAppendsAndPrependsSections() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: 1)
        let nextModel = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: 2)
        let previousModel = readerV2PageModel(pageIndex: 0, pageCount: 1, chapterIndex: 0)
        let first = readerV2ScrollSection(chapterIndex: 1, model: firstModel)
        let next = readerV2ScrollSection(chapterIndex: 2, model: nextModel)
        let previous = readerV2ScrollSection(chapterIndex: 0, model: previousModel)

        container.reload(sections: [first], layout: .phone, theme: .standard)
        container.appendSections([next])
        container.prependSections([previous])
        container.view.layoutIfNeeded()

        XCTAssertEqual(container.tableView.numberOfSections, 3)
        XCTAssertEqual(container.indexPath(for: previousModel), Optional(IndexPath(row: 0, section: 0)))
        XCTAssertEqual(container.indexPath(for: firstModel), Optional(IndexPath(row: 0, section: 1)))
        XCTAssertEqual(container.indexPath(for: nextModel), Optional(IndexPath(row: 0, section: 2)))
    }

    @MainActor
    func testReaderScrollContainerDoesNotNotifyNonNormalVisiblePage() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let loadingModel = ReaderPageModel(
            chapterCount: 1,
            chapterIndex: 0,
            pageCount: 1,
            pageIndex: 0,
            chapterProgress: 0,
            usesPageIndex: true,
            pageStatus: .loading
        )
        let section = readerV2ScrollSection(chapterIndex: 0, model: loadingModel)
        var completedModel: ReaderPageModel?
        container.onPageTurnCompleted = { pageModel in
            completedModel = pageModel
        }

        container.reload(sections: [section], layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.notifyVisiblePageFromAutoRead()

        XCTAssertNil(completedModel)
    }

    @MainActor
    func testReaderScrollContainerDoesNotNotifyEveryAutoReadProgressTick() {
        let container = ReaderScrollContainer()
        container.loadViewIfNeeded()
        container.view.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let firstModel = readerV2PageModel(pageIndex: 0, pageCount: 2)
        let secondModel = readerV2PageModel(pageIndex: 1, pageCount: 2)
        let section = ReaderScrollSection(
            chapterIndex: 0,
            title: "Chapter",
            timestamp: Date(timeIntervalSince1970: 0),
            items: [
                NSAttributedString(string: "first page text"),
                NSAttributedString(string: "second page text")
            ],
            heights: [300, 300],
            pageModels: [firstModel, secondModel],
            fullProgresses: [0, 0.5],
            sourceRanges: [
                NSRange(location: 0, length: 100),
                NSRange(location: 100, length: 100)
            ],
            sourceLengths: [200, 200]
        )
        var completedModels: [ReaderPageModel] = []
        container.onPageTurnCompleted = { pageModel in
            completedModels.append(pageModel)
        }

        container.reload(sections: [section], layout: .phone, theme: .standard)
        container.view.layoutIfNeeded()
        container.display(
            pageModel: firstModel,
            pageController: readerV2PageController(pageModel: firstModel),
            direction: .forward,
            animated: false
        )

        container.tableView.contentOffset.y = -container.tableView.adjustedContentInset.top + 80
        container.notifyVisiblePageFromAutoRead()
        XCTAssertTrue(completedModels.isEmpty)

        container.tableView.contentOffset.y = -container.tableView.adjustedContentInset.top + 340
        container.notifyVisiblePageFromAutoRead()
        XCTAssertEqual(completedModels.map(\.pageIndex), [1])
        XCTAssertTrue(completedModels.last?.usesPageIndex == true)
        XCTAssertFalse(container.topVisiblePageModel()?.usesPageIndex ?? true)
    }

    @MainActor
    func testReaderScrollPageCellConfiguresPageModelAndText() {
        let cell = ReaderScrollPageCell(
            style: .default,
            reuseIdentifier: ReaderScrollPageCell.reuseIdentifier
        )
        let model = readerV2PageModel(pageIndex: 0, pageCount: 1)

        cell.configure(
            attributedText: NSAttributedString(string: "visible"),
            pageModel: model,
            layout: .phone,
            theme: .dark
        )
        cell.frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        cell.layoutIfNeeded()

        XCTAssertEqual(cell.pageModel, Optional(model))
        XCTAssertEqual(cell.textView.attributedText.string, "visible")
        XCTAssertNil(cell.textView.displayRange)
    }

    func testReaderThemeManagerMapsSettingsAndInvalidatesPagination() {
        var settings = ReaderSettings.default
        settings.pageMode = .curl
        settings.theme = .dark
        settings.layoutPreset = .relaxed
        settings.fontSize = 24

        let layout = ReaderThemeManager.layout(from: settings)
        let theme = ReaderThemeManager.theme(from: settings)

        XCTAssertEqual(ReaderThemeManager.turnPageType(from: settings), .pageCurl)
        XCTAssertEqual(layout.fontSize, 24)
        XCTAssertEqual(layout.topMargin, CGFloat(ReaderSettings.LayoutValues.relaxed.bodyTopMargin))
        XCTAssertTrue(theme.isDark)

        var themeChanged = settings
        themeChanged.theme = .white
        XCTAssertFalse(ReaderThemeManager.needsRepagination(from: settings, to: themeChanged))

        var chromeOnlyChanged = settings
        chromeOnlyChanged.keepScreenAwake.toggle()
        XCTAssertFalse(ReaderThemeManager.needsRepagination(from: settings, to: chromeOnlyChanged))
    }

    @MainActor
    func testSettingsPanelFitsDefaultPageAndScrollsOnlyWhenContentExceedsAvailableHeight() throws {
        let host = UIViewController()
        let panel = ReaderV2SettingsPanelView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: host.view.bottomAnchor),
            panel.topAnchor.constraint(greaterThanOrEqualTo: host.view.safeAreaLayoutGuide.topAnchor)
        ])
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        panel.setPanelVisible(true, animated: false)
        func layout() {
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            panel.setNeedsLayout()
            panel.layoutIfNeeded()
        }
        layout()
        let scroll = try XCTUnwrap(panel.subviews.compactMap { $0 as? UIScrollView }.first)
        let defaultHeight = panel.bounds.height
        XCTAssertEqual(defaultHeight, panel.intrinsicContentSize.height, accuracy: 1)
        XCTAssertLessThanOrEqual(scroll.contentSize.height + scroll.adjustedContentInset.bottom, scroll.bounds.height + 1)
        XCTAssertFalse(scroll.isScrollEnabled, "默认页完整显示时不应还能上下滑动")

        panel.quickControl.selectedSegmentIndex = 2
        panel.quickControl.sendActions(for: .valueChanged)
        layout()
        XCTAssertEqual(panel.bounds.height, defaultHeight, accuracy: 1)
        XCTAssertTrue(scroll.isScrollEnabled, "更多设置超出面板时保留系统滚动")
        scroll.setContentOffset(CGPoint(x: 0, y: 80), animated: false)
        panel.quickControl.selectedSegmentIndex = 0
        panel.quickControl.sendActions(for: .valueChanged)
        layout()
        XCTAssertFalse(scroll.isScrollEnabled)
        XCTAssertEqual(scroll.contentOffset.y, -scroll.adjustedContentInset.top, accuracy: 1)

        // 模拟横屏等可用高度不足的情况：面板不能超出安全区，默认页此时也应能滚动。
        window.frame.size.height = 240
        host.view.frame = window.bounds
        layout()
        XCTAssertGreaterThanOrEqual(panel.frame.minY, host.view.safeAreaInsets.top - 1)
        XCTAssertLessThan(panel.bounds.height, defaultHeight)
        XCTAssertTrue(scroll.isScrollEnabled)
    }

    @MainActor
    func testHiddenSettingsPanelUsesLatestHostSafeAreaBeforeOpeningAnimation() async throws {
        let host = UIViewController()
        let panel = ReaderV2SettingsPanelView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        host.view.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: host.view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: host.view.trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: host.view.bottomAnchor),
            panel.topAnchor.constraint(greaterThanOrEqualTo: host.view.safeAreaLayoutGuide.topAnchor)
        ])
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        host.view.layoutIfNeeded()
        let firstHeight = panel.intrinsicContentSize.height
        XCTAssertTrue(panel.isHidden)
        // 通用承载页不主动转发安全区更新，验证面板自身的入场准备也能处理隐藏期间的变化。
        for extraBottom in [CGFloat(34), 0] {
            host.additionalSafeAreaInsets.bottom = extraBottom
            host.view.setNeedsLayout()
            host.view.layoutIfNeeded()
            panel.setPanelVisible(true, animated: true)
            let openingHeight = panel.bounds.height
            XCTAssertEqual(openingHeight, firstHeight + extraBottom, accuracy: 1)
            XCTAssertEqual(openingHeight, panel.intrinsicContentSize.height, accuracy: 1)
            try await Task.sleep(nanoseconds: 300_000_000)
            host.view.layoutIfNeeded()
            XCTAssertEqual(panel.bounds.height, openingHeight, accuracy: 1, "到位后不能再跳变高度")
            panel.setPanelVisible(false, animated: false)
        }
    }

    @MainActor
    func testReaderPanelsRapidReopenSurvivesLayoutAndOldCompletion() async throws {
        let controller = UIViewController()
        let settings = ReaderV2SettingsPanelView(frame: CGRect(x: 0, y: 250, width: 390, height: 594))
        let autoRead = ReaderV2AutoReadPanelView(frame: CGRect(x: 0, y: 654, width: 390, height: 190))
        controller.view.addSubview(settings)
        controller.view.addSubview(autoRead)
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        settings.setPanelVisible(true, animated: false)
        autoRead.setPanelVisible(true, animated: false)
        settings.setPanelVisible(false, animated: true)
        autoRead.setPanelVisible(false, animated: true)
        try await Task.sleep(nanoseconds: 30_000_000)
        settings.setPanelVisible(true, animated: true)
        autoRead.setPanelVisible(true, animated: true)
        settings.bounds.size.height -= 10
        autoRead.bounds.size.height -= 10
        settings.setNeedsLayout()
        autoRead.setNeedsLayout()
        settings.layoutIfNeeded()
        autoRead.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 350_000_000)
        for panel in [settings as UIView, autoRead as UIView] {
            XCTAssertFalse(panel.isHidden)
            XCTAssertTrue(panel.isUserInteractionEnabled)
            XCTAssertEqual(panel.transform, .identity)
        }
        let scroll = try XCTUnwrap(settings.subviews.compactMap { $0 as? UIScrollView }.first)
        XCTAssertEqual(scroll.contentInset.bottom, controller.view.safeAreaInsets.bottom + 16, accuracy: 0.1)
        XCTAssertEqual(scroll.verticalScrollIndicatorInsets.bottom, scroll.contentInset.bottom, accuracy: 0.1)
        XCTAssertTrue(scroll.touchesShouldCancel(in: settings.fontIncreaseButton))
        XCTAssertEqual(scroll.panGestureRecognizer.isEnabled, scroll.isScrollEnabled)
        XCTAssertNil(settings.fontIncreaseButton.gestureRecognizers?.first { $0 is UIPanGestureRecognizer })
        // 内容完整时原生滚动可以关闭；快速重开后压缩可用高度，仍必须能恢复原生滚动。
        settings.bounds.size.height = 200
        settings.setNeedsLayout()
        settings.layoutIfNeeded()
        XCTAssertTrue(scroll.isScrollEnabled)
        XCTAssertTrue(scroll.panGestureRecognizer.isEnabled)
    }

    @MainActor
    func testCustomLayoutStartsFromVisiblePresetAndDisablesBoundaryButtons() throws {
        let panel = ReaderV2SettingsPanelView()
        var emitted: ReaderSettings?
        panel.onChange = { emitted = $0 }
        for preset in [ReaderSettings.LayoutPreset.compact, .relaxed] {
            var settings = ReaderSettings.default
            settings.layoutPreset = preset
            panel.setSettings(settings)
            panel.layoutControl.selectedSegmentIndex = try XCTUnwrap(ReaderSettings.LayoutPreset.allCases.firstIndex(of: .custom))
            panel.layoutControl.sendActions(for: .valueChanged)
            XCTAssertEqual(emitted?.customLayoutValues, ReaderThemeManager.layoutValues(from: settings))
        }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { descendants($0) } }
        let buttons = descendants(panel).compactMap { $0 as? ReaderV2SettingsPanelView.LayoutAdjustmentButton }
        XCTAssertEqual(buttons.count, ReaderV2SettingsPanelView.LayoutAdjustment.allCases.count * 2)
        for direction in [-1.0, 1.0] {
            var settings = ReaderSettings.default
            var values = ReaderSettings.LayoutValues.standard
            for adjustment in ReaderV2SettingsPanelView.LayoutAdjustment.allCases { adjustment.apply(delta: direction * 10_000, to: &values) }
            settings.layoutPreset = .custom
            settings.customLayoutValues = values
            settings.fontSize = direction < 0 ? ReaderSettings.minimumFontSize : ReaderSettings.maximumFontSize
            panel.setSettings(settings)
            let fontButton = direction < 0 ? panel.fontDecreaseButton : panel.fontIncreaseButton
            XCTAssertFalse(fontButton.isEnabled)
            for button in buttons where button.delta * direction > 0 { XCTAssertFalse(button.isEnabled) }
        }
        XCTAssertFalse(panel.fontValueButton.accessibilityHint?.isEmpty ?? true)
    }

    @MainActor
    func testReaderTopBarKeepsFavoriteAndBookmarkColorsAcrossStyleAndMoreMenuChanges() throws {
        let menu = ReaderV2MenuView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let inactiveColor = menu.closeButton.tintColor
        XCTAssertNotNil(menu.favoriteButton.image(for: .normal))
        menu.updateFavorite(isFavorite: true)
        menu.updateBookmark(isBookmarked: true)
        let favoriteColor = menu.favoriteButton.tintColor
        let bookmarkColor = menu.bookmarkButton.tintColor
        XCTAssertNotEqual(favoriteColor, inactiveColor)
        XCTAssertNotEqual(bookmarkColor, inactiveColor)
        XCTAssertNotEqual(favoriteColor, bookmarkColor)
        menu.applyMenuStyle()
        XCTAssertEqual(menu.favoriteButton.tintColor, favoriteColor)
        XCTAssertEqual(menu.bookmarkButton.tintColor, bookmarkColor)
        menu.setMoreMenuVisible(true, animated: false)
        menu.applyMenuStyle()
        XCTAssertEqual(menu.moreButton.tintColor, .white)
        menu.setMoreMenuVisible(false, animated: false)
        XCTAssertEqual(menu.moreButton.tintColor, inactiveColor)
        menu.setMoreMenuVisible(false, animated: false)
        XCTAssertEqual(menu.moreButton.tintColor, inactiveColor)
        menu.updateFavorite(isFavorite: false)
        menu.updateBookmark(isBookmarked: false)
        menu.applyMenuStyle()
        for button in [menu.closeButton, menu.favoriteButton, menu.bookmarkButton, menu.moreButton] {
            XCTAssertEqual(button.tintColor, inactiveColor)
            XCTAssertNotNil(button.preferredSymbolConfigurationForImage(in: .normal))
        }
        menu.setMenuVisible(true, animated: false)
        menu.layoutIfNeeded()
        XCTAssertEqual(menu.favoriteButton.bounds.size, CGSize(width: 44, height: 36))
        XCTAssertEqual(menu.bookmarkButton.convert(menu.bookmarkButton.bounds, to: menu).minX,
            menu.favoriteButton.convert(menu.favoriteButton.bounds, to: menu).maxX, accuracy: 0.5)
    }

    @MainActor
    func testAccessibilitySliderValueChangeCommitsWithoutTouchEvents() {
        let menu = ReaderV2MenuView()
        var events: [String] = []
        var values: [Double] = []
        menu.onProgressSliderBegan = { events.append("开始") }
        menu.onProgressSliderChanged = { _ in events.append("预览") }
        menu.onProgressSliderFinished = { values.append($0); events.append("提交") }
        menu.updateProgress(chapterTitle: "章节", chapterProgress: 0.2, globalProgress: 0.1, pageIndex: 1, pageCount: 8)
        menu.progressSlider.value = 0.6
        menu.progressSlider.sendActions(for: .valueChanged)
        XCTAssertEqual(events, ["开始", "预览", "提交"])
        XCTAssertEqual(values.first ?? -1, 0.6, accuracy: 0.0001)
        menu.progressSlider.sendActions(for: .touchUpInside)
        XCTAssertEqual(values.count, 1)
        menu.progressSlider.sendActions(for: .touchDown)
        menu.progressSlider.value = 0.7
        menu.progressSlider.sendActions(for: .valueChanged)
        XCTAssertEqual(values.count, 1, "手指拖动仍只预览")
        menu.progressSlider.sendActions(for: .touchUpInside)
        XCTAssertEqual(values.count, 2)
    }

    @MainActor
    func testCancelledProgressRestoresValueAndReopenedTooltipStaysVisible() async throws {
        let menu = ReaderV2MenuView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var finished = 0
        menu.onProgressSliderFinished = { _ in finished += 1 }
        menu.updateProgress(chapterTitle: "第一章", chapterProgress: 0.2, globalProgress: 0.1, pageIndex: 1, pageCount: 8)
        menu.setMenuVisible(true, animated: false)
        menu.progressSlider.sendActions(for: .touchDown)
        menu.progressSlider.value = 0.8
        menu.progressSlider.sendActions(for: .valueChanged)
        menu.progressSlider.sendActions(for: .touchCancel)
        XCTAssertEqual(finished, 0)
        XCTAssertEqual(menu.progressSlider.value, 0.2, accuracy: 0.0001)
        menu.progressSlider.sendActions(for: .touchDown)
        try await Task.sleep(nanoseconds: 150_000_000)
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { descendants($0) } }
        let tooltip = try XCTUnwrap(descendants(menu).compactMap { $0 as? UILabel }.first {
            $0.text == String(format: NSLocalizedString("reader.progress.tooltip.format", comment: ""), ReadingProgressFormatter.tooltipPercentString(from: 0.2), 2)
        })
        XCTAssertFalse(try XCTUnwrap(tooltip.superview).isHidden)
        XCTAssertEqual(tooltip.superview?.alpha, 1)
        menu.progressSlider.sendActions(for: .touchCancel)
        XCTAssertEqual(finished, 0)
    }

    @MainActor
    func testLightReadingThemesAndBatteryResolveIndependentlyOfSystemAppearance() throws {
        for option in [ReaderSettings.Theme.eyeCare, .paper] {
            var settings = ReaderSettings.default
            settings.theme = option
            let color = ReaderThemeManager.theme(from: settings).headerColor
            XCTAssertEqual(color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)),
                           color.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark)))
        }
        let host = UIViewController()
        let battery = WKJBatteryView(frame: CGRect(x: 0, y: 0, width: 20, height: 10))
        host.view.addSubview(battery)
        battery.color = .secondaryLabel
        battery.batteryState = .unplugged
        battery.value = 0.8
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for style in [UIUserInterfaceStyle.light, .dark] {
            host.overrideUserInterfaceStyle = style
            host.view.layoutIfNeeded()
            let expected = UIColor.secondaryLabel.resolvedColor(with: battery.traitCollection)
            let layers = try XCTUnwrap(battery.layer.sublayers?.compactMap { $0 as? CAShapeLayer })
            XCTAssertEqual(layers.first?.strokeColor, expected.cgColor)
            XCTAssertEqual(battery.fillColor, expected)
        }
    }

    @MainActor
    func testReaderNonLayoutSwitchesAndNightModeKeepScrollCellAndPosition() async throws {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        try Data(("第一章 开始\n" + String(repeating: "这是连续滚动的正文，用于验证原始阅读位置。\n", count: 450)
            + "第二章 继续\n" + String(repeating: "后续正文。\n", count: 100)).utf8).write(to: source)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository).importBook(from: source)
        let chapters = try await repository.fetchChapters(bookID: book.id)
        XCTAssertFalse(chapters.isEmpty, "必须先确认导入的章节存在，不能把数据问题报成界面等待超时")
        XCTAssertTrue(FileManager.default.fileExists(atPath: try fixture.fileStore.url(forRelativePath: book.sourcePath).path))
        var settings = ReaderSettings.default
        settings.pageMode = .scroll
        settings.theme = .paper
        try await repository.saveReaderSettings(settings)
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = reader
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        // 测试窗口未接入 Scene，显式交付生命周期与布局，让异步开书获得有效的分页尺寸。
        reader.loadViewIfNeeded()
        reader.beginAppearanceTransition(true, animated: false)
        reader.endAppearanceTransition()
        // 从保存的滚动模式开始开书，并在首次显示前改变宽度，验证布局重入不会丢掉开书请求。
        try await waitForImportUI {
            reader.children.contains { $0 is ReaderScrollContainer }
        }
        let resizedBounds = CGRect(x: 0, y: 0, width: 370, height: 844)
        try await waitForImportUI {
            reader.view.frame = resizedBounds
            reader.view.setNeedsLayout()
            reader.view.layoutIfNeeded()
            guard let container = reader.children.compactMap({ $0 as? ReaderScrollContainer }).first else { return false }
            return container.currentPageModel?.isNormal == true && !container.sections.isEmpty
                && container.tableView.indexPathsForVisibleRows?.isEmpty == false
        }
        let container = try XCTUnwrap(reader.children.compactMap { $0 as? ReaderScrollContainer }.first)
        let table = container.tableView
        table.setContentOffset(CGPoint(x: 0, y: 180), animated: false)
        table.layoutIfNeeded()
        let first = try XCTUnwrap(table.indexPathsForVisibleRows?.first)
        let cell = try XCTUnwrap(table.cellForRow(at: first) as? ReaderScrollPageCell)
        let offset = table.contentOffset
        let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2SettingsPanelView }.first)
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        for toggle in [panel.keepAwakeSwitch, panel.homeIndicatorSwitch, panel.statusBarSwitch] {
            toggle.isOn.toggle()
            toggle.sendActions(for: .valueChanged)
            XCTAssertTrue(table.cellForRow(at: first) === cell)
            XCTAssertEqual(table.contentOffset.y, offset.y, accuracy: 0.1)
        }
        let pages = container.sections.flatMap(\.pageModels)
        for _ in 0..<2 {
            menu.darkModeButton.sendActions(for: .touchUpInside)
            XCTAssertTrue(table.cellForRow(at: first) === cell)
            XCTAssertEqual(table.contentOffset.y, offset.y, accuracy: 0.1)
            XCTAssertEqual(container.sections.flatMap(\.pageModels), pages)
        }
        XCTAssertEqual(panel.themeControl.selectedSegmentIndex, ReaderSettings.Theme.allCases.firstIndex(of: .paper))
        XCTAssertEqual(cell.textView.contentColor, ReaderThemeManager.theme(from: settings).contentColor)
        panel.chapterTitleSwitch.isOn.toggle()
        panel.chapterTitleSwitch.sendActions(for: .valueChanged)
        XCTAssertTrue(table.cellForRow(at: first) === cell)
        XCTAssertEqual(table.contentOffset.y, offset.y, accuracy: 0.1)
    }

    @MainActor
    func testReaderV2SettingsPanelEmitsSettingsChanges() {
        let panel = ReaderV2SettingsPanelView()
        var emittedSettings: [ReaderSettings] = []
        panel.onChange = { settings in
            emittedSettings.append(settings)
        }

        panel.pageModeControl.selectedSegmentIndex = ReaderSettings.PageMode.allCases.firstIndex(of: .scroll) ?? 0
        panel.pageModeControl.sendActions(for: .valueChanged)
        XCTAssertEqual(emittedSettings.last?.pageMode, .scroll)

        panel.themeControl.selectedSegmentIndex = ReaderSettings.Theme.allCases.firstIndex(of: .dark) ?? 0
        panel.themeControl.sendActions(for: .valueChanged)
        XCTAssertEqual(emittedSettings.last?.theme, .dark)

        panel.layoutControl.selectedSegmentIndex = ReaderSettings.LayoutPreset.allCases.firstIndex(of: .compact) ?? 0
        panel.layoutControl.sendActions(for: .valueChanged)
        XCTAssertEqual(emittedSettings.last?.layoutPreset, .compact)

        var fontSettings = ReaderSettings.default
        fontSettings.fontSize = 21
        panel.setSettings(fontSettings)
        panel.fontIncreaseButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(emittedSettings.last?.fontSize, 22)

        panel.quickControl.selectedSegmentIndex = 1
        panel.quickControl.sendActions(for: .valueChanged)
        XCTAssertEqual(panel.quickControl.selectedSegmentIndex, 1)

        panel.keepAwakeSwitch.isOn = true
        panel.keepAwakeSwitch.sendActions(for: .valueChanged)
        XCTAssertEqual(emittedSettings.last?.keepScreenAwake, true)

        panel.homeIndicatorSwitch.isOn = false
        panel.homeIndicatorSwitch.sendActions(for: .valueChanged)
        XCTAssertEqual(emittedSettings.last?.autoHideHomeIndicator, false)

        panel.statusBarSwitch.isOn = false
        panel.statusBarSwitch.sendActions(for: .valueChanged)
        XCTAssertEqual(emittedSettings.last?.autoHideStatusBar, false)

        panel.edgeSwipeBackSwitch.isOn = false
        panel.edgeSwipeBackSwitch.sendActions(for: .valueChanged)
        XCTAssertEqual(emittedSettings.last?.edgeSwipeBackEnabled, false)

        panel.chapterTitleSwitch.isOn = false
        panel.globalProgressSwitch.isOn = true
        panel.globalProgressSwitch.sendActions(for: .valueChanged)
        XCTAssertEqual(emittedSettings.last?.widgetVisibility.chapterTitle, false)
        XCTAssertEqual(emittedSettings.last?.widgetVisibility.globalProgress, true)
    }

    @MainActor
    func testReaderV2MenuViewShowsHidesAndDispatchesActions() {
        let menuView = ReaderV2MenuView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let model = readerV2PageModel(pageIndex: 1, pageCount: 3)
        var closeCount = 0
        var catalogCount = 0
        var bookmarkCount = 0
        var settingsCount = 0
        var previousChapterCount = 0
        var autoReadCount = 0
        var nextChapterCount = 0
        var darkModeCount = 0
        var bookDetailCount = 0
        var contentSearchCount = 0
        var contentFilterCount = 0
        var pageTouchAreasCount = 0
        var progressBeganCount = 0
        var changedProgress: Double?
        var finishedProgress: Double?

        menuView.onClose = {
            closeCount += 1
        }
        menuView.onCatalog = {
            catalogCount += 1
        }
        menuView.onBookmark = {
            bookmarkCount += 1
        }
        menuView.onSettings = {
            settingsCount += 1
        }
        menuView.onPreviousChapter = {
            previousChapterCount += 1
        }
        menuView.onAutoRead = {
            autoReadCount += 1
        }
        menuView.onNextChapter = {
            nextChapterCount += 1
        }
        menuView.onDarkMode = {
            darkModeCount += 1
        }
        menuView.onMoreBookDetail = {
            bookDetailCount += 1
        }
        menuView.onMoreContentSearch = {
            contentSearchCount += 1
        }
        menuView.onMoreContentFilter = {
            contentFilterCount += 1
        }
        menuView.onMorePageTouchAreas = {
            pageTouchAreasCount += 1
        }
        menuView.onProgressSliderBegan = {
            progressBeganCount += 1
        }
        menuView.onProgressSliderChanged = { progress in
            changedProgress = progress
        }
        menuView.onProgressSliderFinished = { progress in
            finishedProgress = progress
        }
        menuView.configure(bookTitle: "Book")
        menuView.updateProgress(
            chapterTitle: "Chapter",
            chapterProgress: model.chapterProgress,
            globalProgress: 0.42,
            pageIndex: model.pageIndex,
            pageCount: model.pageCount
        )
        menuView.updateChapterNavigation(canGoPrevious: true, canGoNext: true)

        menuView.setMenuVisible(true, animated: false)
        XCTAssertTrue(menuView.isMenuVisible)
        XCTAssertTrue(menuView.isTopBarVisible)
        XCTAssertFalse(menuView.isHidden)
        XCTAssertTrue(menuView.isUserInteractionEnabled)
        menuView.layoutIfNeeded()
        let moreButtonPoint = menuView.moreButton.convert(
            CGPoint(x: menuView.moreButton.bounds.midX, y: menuView.moreButton.bounds.midY),
            to: menuView
        )
        XCTAssertTrue(menuView.containsMoreMenuOrButton(at: moreButtonPoint))

        menuView.setBarsVisible(top: false, bottom: true, floatingActions: false, animated: false)
        XCTAssertTrue(menuView.isMenuVisible)
        XCTAssertFalse(menuView.isTopBarVisible)
        menuView.setMenuVisible(true, animated: false)
        XCTAssertTrue(menuView.isTopBarVisible)

        menuView.closeButton.sendActions(for: .touchUpInside)
        menuView.catalogButton.sendActions(for: .touchUpInside)
        menuView.bookmarkButton.sendActions(for: .touchUpInside)
        menuView.settingsButton.sendActions(for: .touchUpInside)
        menuView.previousChapterButton.sendActions(for: .touchUpInside)
        menuView.autoReadButton.sendActions(for: .touchUpInside)
        menuView.nextChapterButton.sendActions(for: .touchUpInside)
        menuView.darkModeButton.sendActions(for: .touchUpInside)

        menuView.moreButton.sendActions(for: .touchUpInside)
        XCTAssertTrue(menuView.isMoreMenuVisible)
        menuView.moreButton.sendActions(for: .touchUpInside)
        XCTAssertFalse(menuView.isMoreMenuVisible)
        XCTAssertTrue(menuView.isMenuVisible)
        menuView.moreButton.sendActions(for: .touchUpInside)
        XCTAssertTrue(menuView.isMoreMenuVisible)
        menuView.moreBookDetailButton.sendActions(for: .touchUpInside)
        menuView.setMoreMenuVisible(true, animated: false)
        menuView.moreContentSearchButton.sendActions(for: .touchUpInside)
        menuView.setMoreMenuVisible(true, animated: false)
        menuView.moreContentFilterButton.sendActions(for: .touchUpInside)
        menuView.setMoreMenuVisible(true, animated: false)
        menuView.morePageTouchAreasButton.sendActions(for: .touchUpInside)

        menuView.progressSlider.sendActions(for: .touchDown)
        menuView.progressSlider.value = 0.75
        menuView.progressSlider.sendActions(for: .valueChanged)
        menuView.progressSlider.sendActions(for: .touchUpInside)

        XCTAssertEqual(closeCount, 1)
        XCTAssertEqual(catalogCount, 1)
        XCTAssertEqual(bookmarkCount, 1)
        XCTAssertEqual(settingsCount, 1)
        XCTAssertEqual(previousChapterCount, 1)
        XCTAssertEqual(autoReadCount, 1)
        XCTAssertEqual(nextChapterCount, 1)
        XCTAssertEqual(darkModeCount, 1)
        XCTAssertEqual(bookDetailCount, 1)
        XCTAssertEqual(contentSearchCount, 1)
        XCTAssertEqual(contentFilterCount, 1)
        XCTAssertEqual(pageTouchAreasCount, 1)
        XCTAssertEqual(progressBeganCount, 1)
        XCTAssertEqual(changedProgress ?? 0, 0.75, accuracy: 0.0001)
        XCTAssertEqual(finishedProgress ?? 0, 0.75, accuracy: 0.0001)

        menuView.updateBookmark(isBookmarked: true)
        XCTAssertEqual(
            menuView.bookmarkButton.accessibilityLabel,
            NSLocalizedString("reader.bookmark.remove", comment: "")
        )
        menuView.setBookmarkButtonEnabled(false)
        XCTAssertFalse(menuView.bookmarkButton.isEnabled)
        menuView.updateChapterNavigation(canGoPrevious: false, canGoNext: true)
        XCTAssertFalse(menuView.previousChapterButton.isEnabled)
        XCTAssertTrue(menuView.nextChapterButton.isEnabled)

        menuView.setMenuVisible(false, animated: false)
        XCTAssertFalse(menuView.isMenuVisible)
        XCTAssertFalse(menuView.isMoreMenuVisible)
        XCTAssertTrue(menuView.isHidden)
        XCTAssertFalse(menuView.isUserInteractionEnabled)
    }

    @MainActor
    func testReaderMoreActionsCloseOnlyMorePanelForPagePush() {
        let menu = ReaderV2MenuView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        var opened: [String] = []
        menu.onMoreBookDetail = { opened.append("详情") }
        menu.onMoreContentSearch = { opened.append("搜索") }
        menu.onMoreContentFilter = { opened.append("过滤") }
        menu.onMorePageTouchAreas = { opened.append("翻页区域") }
        menu.setMenuVisible(true, animated: false)
        menu.setMoreMenuVisible(true, animated: false)
        for button in [menu.moreBookDetailButton, menu.moreContentSearchButton, menu.moreContentFilterButton, menu.morePageTouchAreasButton] {
            menu.setMoreMenuVisible(true, animated: false)
            button.sendActions(for: .touchUpInside)
            XCTAssertTrue(menu.isMenuVisible)
            XCTAssertFalse(menu.isMoreMenuVisible, "入口只收回更多面板，主阅读菜单继续展开")
        }
        XCTAssertEqual(opened, ["详情", "搜索", "过滤", "翻页区域"])
    }

    @MainActor
    func testReaderMenuCloseButtonEndsSwiftUIReaderRoute() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let state = LibraryDrawerNavigationTestState()
        state.drawerIsOpen = false
        let root = UIHostingController(rootView: ReaderCloseRouteTestPage(state: state, book: book,
                                                                         fileStore: fixture.fileStore, repository: repository))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        func descendants(_ controller: UIViewController) -> [UIViewController] {
            [controller] + controller.children.flatMap { descendants($0) }
        }
        try await waitForImportUI { descendants(root).contains { $0 is UINavigationController } }
        let navigation = try XCTUnwrap(descendants(root).compactMap { $0 as? UINavigationController }.first)
        state.isActive = true
        try await waitForImportUI {
            navigation.viewControllers.count == 2 && navigation.transitionCoordinator == nil
                && descendants(root).contains { $0 is ReaderV2ViewController }
        }
        let reader = try XCTUnwrap(descendants(root).compactMap { $0 as? ReaderV2ViewController }.first)
        XCTAssertTrue(navigation.interactivePopGestureRecognizer?.delegate === reader,
                      "书架共用导航不能覆盖阅读页自身的手势代理")
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        menu.setMenuVisible(true, animated: false)
        menu.closeButton.sendActions(for: .touchUpInside)
        XCTAssertFalse(state.isActive, "返回书架按钮必须显式结束阅读路由")
        try await waitForImportUI { navigation.viewControllers.count == 1 && navigation.transitionCoordinator == nil }
        XCTAssertFalse(navigation.isNavigationBarHidden)
    }

    @MainActor
    func testReaderMenuReversesInFlightAnimationWithoutJumpingOrHiding() async throws {
        let controller = UIViewController()
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let menu = ReaderV2MenuView(frame: controller.view.bounds)
        menu.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        controller.view.addSubview(menu)
        controller.view.layoutIfNeeded()
        menu.setMenuVisible(true, animated: false)
        // 放慢测试动画以便在云端采样中间帧，不改变产品动画时长。
        menu.layer.speed = 0.25
        defer { window.isHidden = true; window.rootViewController = nil }
        let bars = menu.subviews.compactMap { $0 as? UIVisualEffectView }
        XCTAssertEqual(bars.count, 2)
        let top = try XCTUnwrap(bars.first)
        let bottom = try XCTUnwrap(bars.last)
        func offset(_ view: UIView) throws -> CGFloat {
            CGFloat(try XCTUnwrap(view.layer.presentation()).transform.m42)
        }

        for partial in [false, true] {
            if partial {
                menu.setBarsVisible(top: false, bottom: true, floatingActions: false, animated: true)
            } else {
                menu.setMenuVisible(false, animated: true)
            }
            try await Task.sleep(nanoseconds: 140_000_000)
            let closingOffset = try offset(top)
            XCTAssertLessThan(closingOffset, -1)
            XCTAssertGreaterThan(closingOffset, -(top.bounds.height + 1))
            menu.setMenuVisible(true, animated: true)
            menu.setNeedsLayout()
            menu.layoutIfNeeded()
            let reversingOffset = try offset(top)
            XCTAssertEqual(reversingOffset, closingOffset, accuracy: 6)
            XCTAssertFalse(menu.isHidden)
            try await Task.sleep(nanoseconds: 180_000_000)
            let openingOffset = try offset(top)
            XCTAssertGreaterThan(openingOffset, closingOffset)
            XCTAssertLessThan(openingOffset, -0.1)
            XCTAssertFalse(menu.isHidden)
            try await Task.sleep(nanoseconds: 1_000_000_000)
            XCTAssertTrue(menu.isMenuVisible)
            XCTAssertFalse(menu.isHidden)
            XCTAssertTrue(top.transform.isIdentity)
            XCTAssertTrue(bottom.transform.isIdentity)
        }

        // 动画进行中立即切换到无动画状态，旧回调也不能覆盖最后一次请求。
        menu.setMenuVisible(false, animated: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        menu.setMenuVisible(true, animated: false)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertTrue(menu.isMenuVisible)
        XCTAssertFalse(menu.isHidden)
        XCTAssertTrue(top.transform.isIdentity)
        menu.setMenuVisible(false, animated: true)
        try await Task.sleep(nanoseconds: 1_100_000_000)
        XCTAssertFalse(menu.isMenuVisible)
        XCTAssertTrue(menu.isHidden)
    }

    @MainActor
    func testReaderSystemAppearanceControllerFollowsReaderRules() {
        let controller = ReaderSystemAppearanceController()
        var settings = ReaderSettings.default

        controller.update(
            settings: settings,
            theme: .standard,
            isViewVisible: true,
            isTopBarVisible: false,
            isSettingsPanelVisible: false,
            isAutoReadPanelVisible: false,
            isAutoReading: false
        )
        XCTAssertTrue(controller.prefersStatusBarHidden)
        XCTAssertEqual(controller.preferredStatusBarStyle, .darkContent)

        controller.update(
            settings: settings,
            theme: .standard,
            isViewVisible: true,
            isTopBarVisible: true,
            isSettingsPanelVisible: false,
            isAutoReadPanelVisible: false,
            isAutoReading: false
        )
        XCTAssertFalse(controller.prefersStatusBarHidden)
        XCTAssertEqual(controller.preferredStatusBarStyle, .lightContent)

        controller.update(
            settings: settings,
            theme: .standard,
            isViewVisible: true,
            isTopBarVisible: true,
            isSettingsPanelVisible: true,
            isAutoReadPanelVisible: false,
            isAutoReading: false
        )
        XCTAssertTrue(controller.prefersStatusBarHidden)

        controller.update(
            settings: settings,
            theme: .standard,
            isViewVisible: true,
            isTopBarVisible: false,
            isSettingsPanelVisible: true,
            isAutoReadPanelVisible: false,
            isAutoReading: false
        )
        XCTAssertTrue(controller.prefersStatusBarHidden)

        controller.update(
            settings: settings,
            theme: .dark,
            isViewVisible: true,
            isTopBarVisible: false,
            isSettingsPanelVisible: false,
            isAutoReadPanelVisible: false,
            isAutoReading: false
        )
        XCTAssertTrue(controller.prefersStatusBarHidden)
        XCTAssertEqual(controller.preferredStatusBarStyle, .lightContent)

        controller.update(
            settings: settings,
            theme: .dark,
            isViewVisible: true,
            isTopBarVisible: false,
            isSettingsPanelVisible: false,
            isAutoReadPanelVisible: true,
            isAutoReading: false
        )
        XCTAssertTrue(controller.prefersStatusBarHidden)

        settings.autoHideStatusBar = false
        settings.autoHideHomeIndicator = false
        controller.update(
            settings: settings,
            theme: .dark,
            isViewVisible: true,
            isTopBarVisible: false,
            isSettingsPanelVisible: false,
            isAutoReadPanelVisible: false,
            isAutoReading: false
        )
        XCTAssertFalse(controller.prefersStatusBarHidden)
        XCTAssertEqual(controller.preferredStatusBarStyle, .lightContent)

        controller.update(
            settings: settings,
            theme: .dark,
            isViewVisible: true,
            isTopBarVisible: false,
            isSettingsPanelVisible: true,
            isAutoReadPanelVisible: false,
            isAutoReading: false
        )
        XCTAssertFalse(controller.prefersStatusBarHidden)

        controller.update(
            settings: settings,
            theme: .dark,
            isViewVisible: true,
            isTopBarVisible: false,
            isSettingsPanelVisible: false,
            isAutoReadPanelVisible: false,
            isAutoReading: true
        )
        XCTAssertFalse(controller.prefersStatusBarHidden)

        controller.reset()
        XCTAssertFalse(controller.prefersStatusBarHidden)
    }

    @MainActor
    func testReaderStatusBarDeferralFreezesRootStyleButKeepsIdleTimerUpdates() async throws {
        let host = UIViewController()
        let root = YominkHostingController(rootView: StatusBarReaderTestHost(controller: host))
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        let originalIdleTimer = UIApplication.shared.isIdleTimerDisabled
        defer {
            UIApplication.shared.isIdleTimerDisabled = originalIdleTimer
            window.isHidden = true
            window.rootViewController = nil
        }
        try await waitForImportUI { host.viewIfLoaded?.window != nil }
        let originalStyle = root.preferredStatusBarStyle
        let originalChild = root.childForStatusBarStyle
        var hiddenChanges: [Bool] = []
        let appearance = ReaderSystemAppearanceController(hostViewController: host, onStatusBarHiddenChange: { hiddenChanges.append($0) })
        var settings = ReaderSettings.default
        settings.keepScreenAwake = true
        appearance.deferStatusBarUpdates()
        // 同一转场可能触发多次菜单、设置或自动阅读刷新，不能覆盖冻结时的偏好。
        for menuVisible in [false, true, false] {
            appearance.update(settings: settings, theme: .dark, isViewVisible: true,
                              isTopBarVisible: menuVisible, isSettingsPanelVisible: false,
                              isAutoReadPanelVisible: false, isAutoReading: true)
            appearance.deferStatusBarUpdates()
            XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled, "冻结状态栏不能暂停正常防休眠逻辑")
            XCTAssertFalse(appearance.prefersStatusBarHidden)
            XCTAssertEqual(appearance.preferredStatusBarStyle, .darkContent, "转场期间不能提前切换到深色阅读主题的白色状态栏")
            XCTAssertTrue(hiddenChanges.isEmpty)
            XCTAssertEqual(root.preferredStatusBarStyle, originalStyle)
            XCTAssertTrue(root.childForStatusBarStyle === originalChild)
        }
        appearance.resumeStatusBarUpdates()
        XCTAssertEqual(hiddenChanges, [true])
        XCTAssertTrue(appearance.prefersStatusBarHidden)
        XCTAssertEqual(root.preferredStatusBarStyle, .lightContent)
        appearance.reset()
        XCTAssertEqual(hiddenChanges, [true, false])
        XCTAssertEqual(root.preferredStatusBarStyle, originalStyle)
        XCTAssertTrue(root.childForStatusBarStyle === originalChild)
    }

    @MainActor
    func testCancelledReaderStatusBarDeferralNeverEmitsHiddenOrKeepsStalePreference() {
        let originalIdleTimer = UIApplication.shared.isIdleTimerDisabled
        defer { UIApplication.shared.isIdleTimerDisabled = originalIdleTimer }
        var changes: [Bool] = []
        let appearance = ReaderSystemAppearanceController(onStatusBarHiddenChange: { changes.append($0) })
        let settings = ReaderSettings.default
        appearance.deferStatusBarUpdates()
        appearance.update(settings: settings, theme: .dark, isViewVisible: true,
                          isTopBarVisible: false, isSettingsPanelVisible: false,
                          isAutoReadPanelVisible: false, isAutoReading: false)
        // 取消返回时会先调用阅读页 viewWillDisappear，记录不可见后才解除冻结。
        appearance.update(settings: settings, theme: .dark, isViewVisible: false,
                          isTopBarVisible: false, isSettingsPanelVisible: false,
                          isAutoReadPanelVisible: false, isAutoReading: false)
        appearance.resumeStatusBarUpdates()
        XCTAssertTrue(changes.isEmpty)
        XCTAssertFalse(appearance.prefersStatusBarHidden)
        appearance.deferStatusBarUpdates()
        appearance.reset()
        appearance.update(settings: settings, theme: .standard, isViewVisible: true,
                          isTopBarVisible: false, isSettingsPanelVisible: false,
                          isAutoReadPanelVisible: false, isAutoReading: false)
        XCTAssertEqual(changes, [true], "reset 必须清除冻结，不能阻止以后重新进入阅读时接管")
    }

    @MainActor
    func testReaderAuxiliaryInteractiveReturnKeepsStatusBarUntilFinishedAndSurvivesCancellation() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importBook(from: fixture.fileStore.contentURL(for: fixture.book.id))
        var hiddenChanges: [Bool] = []
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
                                            onClose: {}, onStatusBarHiddenChange: { hiddenChanges.append($0) })
        let navigation = UINavigationController(rootViewController: reader)
        let systemPopDelegate = navigation.interactivePopGestureRecognizer?.delegate
        let originalIdleTimer = UIApplication.shared.isIdleTimerDisabled
        let driver = ReaderAuxiliaryReturnTestDriver()
        navigation.delegate = driver
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer {
            navigation.delegate = nil
            window.isHidden = true
            window.rootViewController = nil
            UIApplication.shared.isIdleTimerDisabled = originalIdleTimer
        }
        try await waitForImportUI { reader.viewIfLoaded?.window != nil && reader.prefersStatusBarHidden }
        let menu = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2MenuView }.first)
        menu.setMenuVisible(true, animated: false)
        menu.setMoreMenuVisible(true, animated: false)
        menu.moreContentFilterButton.sendActions(for: .touchUpInside)
        XCTAssertTrue(menu.isMenuVisible, "辅助页推入前不能先收回阅读菜单")
        XCTAssertFalse(menu.isMoreMenuVisible, "进入辅助页时只收起更多面板")
        try await waitForImportUI {
            navigation.topViewController is ReaderFilterRulesViewController && navigation.transitionCoordinator == nil
        }
        let auxiliary = try XCTUnwrap(navigation.topViewController as? ReaderFilterRulesViewController)
        XCTAssertNil(auxiliary.navigationItem.leftBarButtonItem, "推入的辅助页必须显示系统返回")
        XCTAssertTrue(navigation.interactivePopGestureRecognizer?.delegate === systemPopDelegate, "离开正文后应交还系统侧滑代理")
        for cancel in [true, false] {
            hiddenChanges.removeAll()
            driver.interaction = UIPercentDrivenInteractiveTransition()
            navigation.popViewController(animated: true)
            try await waitForImportUI { navigation.transitionCoordinator?.isInteractive == true }
            driver.interaction?.update(0.35)
            try await Task.sleep(nanoseconds: 50_000_000)
            XCTAssertTrue(menu.isMenuVisible, "返回中途应保留底层阅读菜单")
            XCTAssertFalse(menu.isMoreMenuVisible)
            XCTAssertFalse(reader.prefersStatusBarHidden, "辅助页面仍在屏幕上时不能提前隐藏状态栏")
            XCTAssertFalse(hiddenChanges.contains(true))
            XCTAssertFalse(navigation.isNavigationBarHidden)
            if cancel { driver.interaction?.cancel() } else { driver.interaction?.finish() }
            try await waitForImportUI { navigation.transitionCoordinator == nil }
            driver.interaction = nil
            if cancel {
                XCTAssertTrue(navigation.topViewController === auxiliary)
                XCTAssertTrue(navigation.interactivePopGestureRecognizer?.delegate === systemPopDelegate)
                XCTAssertTrue(menu.isMenuVisible)
                XCTAssertFalse(menu.isMoreMenuVisible)
                XCTAssertFalse(reader.prefersStatusBarHidden)
                XCTAssertFalse(hiddenChanges.contains(true), "取消侧滑不能出现隐藏再显示的闪烁")
                XCTAssertFalse(navigation.isNavigationBarHidden)
            } else {
                try await waitForImportUI { reader.prefersStatusBarHidden && navigation.isNavigationBarHidden }
                XCTAssertTrue(navigation.topViewController === reader)
                XCTAssertTrue(navigation.interactivePopGestureRecognizer?.delegate === reader, "阅读正文恢复原有触区手势设置")
                XCTAssertEqual(hiddenChanges, [true])
                XCTAssertFalse(menu.isMenuVisible, "只有返回完成后才自动收回菜单")
                XCTAssertFalse(menu.isMoreMenuVisible)
            }
        }
    }

    @MainActor
    func testReaderStatusBarStyleTracksTopMenuAndRestoresThroughSwiftUIHosting() async throws {
        let reader = UIViewController()
        let root = YominkHostingController(rootView:
            NavigationView {
                StatusBarReaderTestHost(controller: reader).navigationBarHidden(true)
            }.navigationViewStyle(.stack)
        )
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(reader.viewIfLoaded?.window === window)
        let appearance = ReaderSystemAppearanceController(hostViewController: reader)
        var settings = ReaderSettings.default
        settings.autoHideStatusBar = false

        for systemStyle in [UIUserInterfaceStyle.light, .dark] {
            root.overrideUserInterfaceStyle = systemStyle
            root.view.layoutIfNeeded()
            let originalStyle = root.preferredStatusBarStyle
            let originalChild = root.childForStatusBarStyle
            let states: [(ReaderTheme, Bool, UIStatusBarStyle)] = [
                (.standard, false, .darkContent),
                (.standard, true, .lightContent),
                (.standard, false, .darkContent),
                (.dark, false, .lightContent),
                (.dark, true, .lightContent)
            ]
            for (theme, menuVisible, expectedStyle) in states {
                appearance.update(settings: settings, theme: theme, isViewVisible: true,
                                  isTopBarVisible: menuVisible, isSettingsPanelVisible: false,
                                  isAutoReadPanelVisible: false, isAutoReading: false)
                XCTAssertFalse(appearance.prefersStatusBarHidden)
                XCTAssertEqual(root.preferredStatusBarStyle, expectedStyle)
                XCTAssertNil(root.childForStatusBarStyle)
            }

            // 打开辅助页或退出阅读时，恢复宿主原有规则；返回阅读时重新接管。
            appearance.update(settings: settings, theme: .dark, isViewVisible: false,
                              isTopBarVisible: true, isSettingsPanelVisible: false,
                              isAutoReadPanelVisible: false, isAutoReading: false)
            XCTAssertEqual(root.preferredStatusBarStyle, originalStyle)
            XCTAssertTrue(root.childForStatusBarStyle === originalChild)
            appearance.update(settings: settings, theme: .standard, isViewVisible: true,
                              isTopBarVisible: true, isSettingsPanelVisible: false,
                              isAutoReadPanelVisible: false, isAutoReading: false)
            XCTAssertEqual(root.preferredStatusBarStyle, .lightContent)
            appearance.reset()
            XCTAssertEqual(root.preferredStatusBarStyle, originalStyle)
            XCTAssertTrue(root.childForStatusBarStyle === originalChild)
        }
    }

    @MainActor
    func testReaderV2HomeIndicatorPreferencesFollowReaderSettings() {
        var settings = ReaderSettings.default

        XCTAssertFalse(ReaderV2ViewController.homeIndicatorAutoHidden(for: settings))
        XCTAssertEqual(ReaderV2ViewController.screenEdgesDeferringSystemGestures(for: settings), .bottom)

        settings.autoHideHomeIndicator = false

        XCTAssertFalse(ReaderV2ViewController.homeIndicatorAutoHidden(for: settings))
        XCTAssertEqual(ReaderV2ViewController.screenEdgesDeferringSystemGestures(for: settings), [])
    }

    @MainActor
    func testAutoReadFromPagedModeUsesPagedContentRectForVerticalStitching() {
        let layout = ReaderLayout.notchedPhone
        let bounds = CGRect(x: 0, y: 0, width: 390, height: 844)
        let pagedSize = layout.contentRect(in: bounds).size

        XCTAssertEqual(
            ReaderV2ViewController.paginationSize(
                in: bounds,
                layout: layout,
                turnPageType: .verticalContinuous,
                usesPagedAutoReadStitching: true
            ),
            pagedSize
        )
        XCTAssertEqual(
            ReaderV2ViewController.paginationSize(
                in: bounds,
                layout: layout,
                turnPageType: .verticalContinuous,
                usesPagedAutoReadStitching: false
            ),
            CGSize(
                width: bounds.width - layout.leftMargin - layout.rightMargin,
                height: bounds.height
            )
        )
    }

    @MainActor
    func testReaderAutoReadControllerLifecycleAndAdvance() {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scrollView.contentSize = CGSize(width: 100, height: 1_000)
        let controller = ReaderAutoReadController()
        var saveCount = 0
        controller.onProgressSaveNeeded = {
            saveCount += 1
        }

        controller.start(scrollView: scrollView, speed: ReaderSettings.defaultAutoReadSpeed)
        XCTAssertTrue(controller.isReading)
        XCTAssertFalse(controller.hasDisplayLink)

        controller.advance()
        XCTAssertGreaterThan(scrollView.contentOffset.y, 0)

        controller.pauseForBackground()
        XCTAssertTrue(controller.isReading)
        XCTAssertTrue(controller.isPausedForBackground)
        XCTAssertFalse(controller.hasDisplayLink)
        XCTAssertGreaterThanOrEqual(saveCount, 1)

        controller.resumeAfterBackgroundIfNeeded(scrollView: scrollView)
        XCTAssertTrue(controller.isReading)
        XCTAssertFalse(controller.isPausedForBackground)
        XCTAssertTrue(controller.hasDisplayLink)

        controller.stop()
        XCTAssertFalse(controller.isReading)
        XCTAssertFalse(controller.hasDisplayLink)
    }

    @MainActor
    func testReaderAutoReadSpeedRangeUsesDeviceIndependentPointsPerSecond() {
        XCTAssertEqual(ReaderSettings.minimumAutoReadSpeed, 20)
        XCTAssertEqual(ReaderSettings.defaultAutoReadSpeed, 50)
        XCTAssertEqual(ReaderSettings.maximumAutoReadSpeed, 250)
        for invalid in [Double.nan, .infinity, 5, 19, 251] {
            XCTAssertEqual(ReaderAutoReadController.normalizedSpeed(invalid), 50)
        }
        XCTAssertEqual(ReaderAutoReadController.normalizedSpeed(30.75), 31)
        XCTAssertEqual(ReaderAutoReadController.normalizedSpeed(20), 20)
        XCTAssertEqual(ReaderAutoReadController.normalizedSpeed(250), 250)
    }

    @MainActor
    func testAutoReadThrottlesMaintenanceAndProgressWithoutThrottlingMovement() {
        for frames in [30, 60, 120] {
            let scroll = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
            scroll.contentSize = CGSize(width: 100, height: 10000)
            let controller = ReaderAutoReadController()
            var ticks = 0
            var saves = 0
            controller.onScrollTick = { ticks += 1 }
            controller.onProgressSaveNeeded = { saves += 1 }
            controller.start(scrollView: scroll, speed: 60)
            for _ in 0..<(frames * 10) {
                controller.advance(elapsedTime: 1.0 / Double(frames))
            }
            XCTAssertEqual(scroll.contentOffset.y, 600, accuracy: 1 / max(UIScreen.main.scale, 1) + 0.000_001)
            XCTAssertEqual(ticks, 100)
            XCTAssertEqual(saves, 2)
            controller.pauseForBackground()
            XCTAssertEqual(saves, 3)
            controller.stop()
        }
    }

    @MainActor
    func testAutoReadSliderRoundTripsEverySpeedAndExpandsLowSpeedRange() {
        for speed in stride(from: 20.0, through: 250.0, by: 1.0) {
            let value = ReaderV2AutoReadPanelView.sliderValue(forSpeed: speed)
            XCTAssertEqual(ReaderV2AutoReadPanelView.speed(forSliderValue: value), speed)
        }
        XCTAssertEqual(ReaderV2AutoReadPanelView.speed(forSliderValue: 0), 20)
        XCTAssertEqual(ReaderV2AutoReadPanelView.speed(forSliderValue: 1), 250)
        XCTAssertLessThan(ReaderV2AutoReadPanelView.sliderValue(forSpeed: 60), 0.5)
        let panel = ReaderV2AutoReadPanelView()
        panel.setSpeed(30.75)
        XCTAssertEqual(panel.speedSlider.value, ReaderV2AutoReadPanelView.sliderValue(forSpeed: 31))
        XCTAssertEqual(panel.speedSlider.accessibilityValue, String(
            format: NSLocalizedString("reader.autoRead.speedValue", comment: ""), 31.0
        ))
    }

    @MainActor
    func testReaderAutoReadControllerStopsWhenOwnerConfirmsFinalContentEnd() {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scrollView.contentSize = CGSize(width: 100, height: 1000)
        let controller = ReaderAutoReadController()
        var reachedEndCount = 0
        controller.onReachedEnd = { [weak controller] in
            reachedEndCount += 1
            controller?.stop()
        }

        controller.start(scrollView: scrollView, speed: ReaderSettings.defaultAutoReadSpeed)
        scrollView.contentOffset.y = 900
        controller.advance()

        XCTAssertEqual(reachedEndCount, 1)
        XCTAssertFalse(controller.isReading)
        XCTAssertFalse(controller.hasDisplayLink)
    }

    @MainActor
    func testReaderAutoReadControllerKeepsDisplayLinkAtLoadedEndWhenContinuationStarts() {
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        scrollView.contentSize = CGSize(width: 100, height: 95)
        let controller = ReaderAutoReadController()
        defer { controller.stop() }
        var reachedEndCount = 0
        controller.onReachedEnd = {
            reachedEndCount += 1
        }

        controller.start(scrollView: scrollView, speed: ReaderSettings.defaultAutoReadSpeed)
        controller.pauseForBackground()
        controller.resumeAfterBackgroundIfNeeded(scrollView: scrollView)
        XCTAssertTrue(controller.hasDisplayLink)

        controller.advance()

        XCTAssertEqual(reachedEndCount, 1)
        XCTAssertTrue(controller.isReading)
        XCTAssertTrue(controller.hasDisplayLink)
    }

    @MainActor
    func testAutoReadPanelGrowsForAccessibilityTextAndKeepsExitButtonVisible() throws {
        let host = UIViewController()
        let child = UIViewController()
        host.addChild(child)
        host.view.addSubview(child.view)
        child.didMove(toParent: host)
        let panel = ReaderV2AutoReadPanelView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        child.view.addSubview(panel)
        NSLayoutConstraint.activate([
            panel.leadingAnchor.constraint(equalTo: child.view.leadingAnchor),
            panel.trailingAnchor.constraint(equalTo: child.view.trailingAnchor),
            panel.bottomAnchor.constraint(equalTo: child.view.bottomAnchor),
            panel.topAnchor.constraint(greaterThanOrEqualTo: child.view.safeAreaLayoutGuide.topAnchor)
        ])
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        child.view.frame = host.view.bounds
        panel.setPanelVisible(true, animated: false)
        host.view.layoutIfNeeded()
        let normalHeight = panel.bounds.height
        host.setOverrideTraitCollection(UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge), forChild: child)
        panel.invalidateIntrinsicContentSize()
        child.view.layoutIfNeeded()
        panel.layoutIfNeeded()
        let label = try XCTUnwrap(panel.exitButton.titleLabel)
        XCTAssertGreaterThan(panel.bounds.height, normalHeight)
        XCTAssertGreaterThanOrEqual(panel.exitButton.bounds.height, label.font.lineHeight + 20 - 1)
        let buttonRect = panel.exitButton.convert(panel.exitButton.bounds, to: panel)
        XCTAssertLessThanOrEqual(buttonRect.maxY, panel.bounds.height - child.view.safeAreaInsets.bottom + 1)
    }

    @MainActor
    func testReaderV2AutoReadPanelEmitsSpeedAndExit() {
        let panel = ReaderV2AutoReadPanelView()
        var liveSpeed: Double?
        var finishedSpeed: Double?
        var exitCount = 0
        panel.onSpeedChange = { liveSpeed = $0 }
        panel.onSpeedChangeFinished = { speed in
            finishedSpeed = speed
        }
        panel.onExit = {
            exitCount += 1
        }

        panel.setSpeed(ReaderSettings.maximumAutoReadSpeed + 1)
        XCTAssertEqual(panel.speedSlider.value, ReaderV2AutoReadPanelView.sliderValue(forSpeed: ReaderSettings.defaultAutoReadSpeed))
        XCTAssertGreaterThan(panel.intrinsicContentSize.height, 0)
        XCTAssertNil(panel.speedSlider.minimumValueImage)
        XCTAssertNil(panel.speedSlider.maximumValueImage)
        XCTAssertEqual(panel.exitButton.layer.cornerRadius, CGFloat(21))

        panel.speedSlider.value = ReaderV2AutoReadPanelView.sliderValue(forSpeed: 45)
        panel.speedSlider.sendActions(for: .valueChanged)
        XCTAssertEqual(liveSpeed, 45)
        XCTAssertNil(finishedSpeed)
        panel.speedSlider.sendActions(for: .touchUpInside)
        XCTAssertEqual(finishedSpeed, 45)

        panel.exitButton.sendActions(for: .touchUpInside)
        XCTAssertEqual(exitCount, 1)

        panel.setPanelVisible(true, animated: false)
        XCTAssertTrue(panel.isPanelVisible)
        panel.setPanelVisible(false, animated: false)
        XCTAssertFalse(panel.isPanelVisible)
    }

    func testBookAdapterExposesReaderV2BridgeComponents() throws {
        let fixture = try makeFileBackedBookFixture()
        let adapter = ReaderBookAdapter(
            book: fixture.book,
            chapters: fixture.chapters,
            fileStore: fixture.fileStore
        )

        XCTAssertEqual(adapter.chapterProvider.chapterCount, 2)
        XCTAssertEqual(adapter.progressBridge.record(from: nil).chapterTitle, "Chapter One")
        XCTAssertEqual(adapter.recordBridge.record(chapterIndex: 1)?.chapterTitle, "Chapter Two")
    }

    func testChapterProviderReadsUTF8ChapterText() async throws {
        let fixture = try makeFileBackedBookFixture()
        let provider = ReaderChapterProvider(
            book: fixture.book,
            chapters: fixture.chapters,
            fileStore: fixture.fileStore
        )

        XCTAssertEqual(try provider.text(forChapterAt: 0), fixture.firstText)
        let secondText = try await provider.textAsync(forChapterAt: 1)
        XCTAssertEqual(secondText, fixture.secondText)
    }

    func testChapterProviderThrowsForMissingChapter() throws {
        let fixture = try makeFileBackedBookFixture()
        let provider = ReaderChapterProvider(
            book: fixture.book,
            chapters: fixture.chapters,
            fileStore: fixture.fileStore
        )

        XCTAssertThrowsError(try provider.text(forChapterAt: 9)) { error in
            XCTAssertEqual(error as? ReaderChapterProviderError, .missingChapter)
        }
    }

    func testRecordBridgeMapsChaptersTargetsAndBookmarksToReaderRecords() {
        let fixture = makeBookFixture()
        let bridge = ReaderRecordBridge(chapters: fixture.chapters)
        let target = ReaderContentTarget(
            chapterID: fixture.chapters[1].id,
            offset: 50
        )
        let bookmark = Bookmark(
            id: UUID(),
            bookID: fixture.book.id,
            chapterID: fixture.chapters[1].id,
            offset: 50,
            preview: "Preview",
            createdAt: Date(timeIntervalSince1970: 0)
        )
        let legacyBookmark = Bookmark(
            id: UUID(),
            bookID: fixture.book.id,
            chapterID: nil,
            offset: 50,
            preview: "Legacy",
            createdAt: Date(timeIntervalSince1970: 0)
        )

        XCTAssertEqual(bridge.record(chapterIndex: 0)?.chapterTitle, "第一章")
        XCTAssertEqual(bridge.record(from: target)?.chapterIndex, 1)
        XCTAssertEqual(bridge.record(from: target)?.progress ?? 0, 0.25, accuracy: 0.0001)
        XCTAssertEqual(bridge.record(from: bookmark)?.chapterTitle, "第二章")
        XCTAssertNil(bridge.record(from: legacyBookmark))
    }

    private func readerV2LongText(repeating count: Int) -> String {
        Array(
            repeating: "这是一段用于 ReaderV2 分页验证的正文，包含足够多的中文字符和标点，方便 CoreText 稳定换行。",
            count: count
        )
        .joined(separator: "\n")
    }

    private func readerV2MeasuredTextHeight(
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

    private func readerV2PageModel(
        pageIndex: Int,
        pageCount: Int,
        chapterIndex: Int = 0
    ) -> ReaderPageModel {
        ReaderPageModel(
            chapterCount: 1,
            chapterIndex: chapterIndex,
            pageCount: pageCount,
            pageIndex: pageIndex,
            chapterProgress: ReaderPageCalculator.pageProgress(
                pageCount: pageCount,
                pageIndex: pageIndex,
                progress: 0,
                usesPageIndex: true
            ),
            usesPageIndex: true
        )
    }

    @MainActor
    private func readerV2PageController(pageModel: ReaderPageModel) -> ReaderPageViewController {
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

    private func readerV2ScrollSection(
        chapterIndex: Int,
        model: ReaderPageModel
    ) -> ReaderScrollSection {
        let text = "Chapter \(chapterIndex)"
        let attributed = NSAttributedString(string: text)
        return ReaderScrollSection(
            chapterIndex: chapterIndex,
            title: text,
            timestamp: Date(timeIntervalSince1970: Double(chapterIndex)),
            items: [attributed],
            heights: [120],
            pageModels: [model],
            fullProgresses: [0]
        )
    }

    private func makeBookFixture() -> (book: Book, chapters: [Chapter]) {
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
    private func makeTestWindow(frame: CGRect) -> UIWindow {
        UIWindow(frame: frame)
    }

    private func makeSearchFixture(texts: [String]) throws -> (book: Book, chapters: [Chapter], fileStore: AppFileStore) {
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

    private func makeFileBackedBookFixture() throws -> (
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

@MainActor
private final class ReaderAreaTapTestGesture: UITapGestureRecognizer {
    var testPoint = CGPoint.zero
    override var state: UIGestureRecognizer.State {
        get { .ended }
        set { }
    }
    override func location(in view: UIView?) -> CGPoint { testPoint }
}

@MainActor
private final class ReaderPageDataSourceProbe: NSObject, UIPageViewControllerDataSource {
    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? { nil }
    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? { nil }
}

private actor ModuleReviewGate {
    private(set) var entered = false
    private(set) var entries = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        entries += 1
        entered = true
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private struct ModuleReviewRepository: LibraryRepository {
    let base: any LibraryRepository
    var searchRequests: BookSearchRequests? = nil
    var delayedSearchKeyword: String? = nil
    var bookSearchGate: ModuleReviewGate? = nil
    var searchHistoryGate: ModuleReviewGate? = nil
    var failsSearchHistorySave = false
    var groupReadAttempts: StartupSettingsReads? = nil
    var groupOrderGate: ModuleReviewGate? = nil
    var groupOrderAttempts: StartupSettingsReads? = nil
    var groupWriteEvents: GroupWriteEvents? = nil
    var bookmarkReadGate: ModuleReviewGate? = nil
    var bookmarkReadAttempts: TagLoadAttempts? = nil
    var filterDeleteGate: ModuleReviewGate? = nil
    var failedFilterDeletionID: UUID? = nil
    var failedBookmarkDeletionID: UUID? = nil
    var bookmarkFailureGate: ModuleReviewGate? = nil
    var bookDetailsSaveGate: ModuleReviewGate? = nil
    var tagsGate: ModuleReviewGate? = nil
    var tagLoadAttempts: TagLoadAttempts? = nil
    var tagCatalogSnapshotGate: ModuleReviewGate? = nil
    var tagCreateGate: ModuleReviewGate? = nil
    var moveGate: ModuleReviewGate? = nil
    var favoriteGate: ModuleReviewGate? = nil
    var deletionGate: ModuleReviewGate? = nil
    var pickerSaveGate: ModuleReviewGate? = nil
    var pickerReadAttempts: StartupSettingsReads? = nil
    var pickerReadGate: ModuleReviewGate? = nil
    var settingsReadGate: ModuleReviewGate? = nil
    var settingsSaveGate: ModuleReviewGate? = nil
    var settingsReads: StartupSettingsReads? = nil
    var bookReads: LibraryBookReads? = nil
    var storageReadGate: ModuleReviewGate? = nil
    var storageReadAttempts: StartupSettingsReads? = nil
    var librarySettingsWrites: LibrarySettingsWrites? = nil
    var failedLibraryAppearance: LibrarySettings.Appearance? = nil
    var readerSettingsReads: StartupSettingsReads? = nil
    var progressSaveGate: ModuleReviewGate? = nil
    var historyDeleteGate: ModuleReviewGate? = nil
    var historyReads: StartupSettingsReads? = nil
    var historyReadGate: ModuleReviewGate? = nil
    var cancelsHistoryRead = false
    var historyClearGate: ModuleReviewGate? = nil
    var historyClearCalls: StartupSettingsReads? = nil
    var historyDeleteCalls: StartupSettingsReads? = nil
    var failsHistoryDelete = false
    var readerSettingsSaveGate: ModuleReviewGate? = nil
    var importInsertGate: ModuleReviewGate? = nil
    var gatedImportFileName: String? = nil
    var missingHashGate: ModuleReviewGate? = nil

    func fetchBooks(scope: LibraryScope, sortOrder: LibrarySettings.SortOrder) async throws -> [Book] {
        if let bookReads { await bookReads.record(sortOrder) }
        if let storageReadAttempts { try await storageReadAttempts.read() }
        let books = try await base.fetchBooks(scope: scope, sortOrder: sortOrder)
        if let storageReadGate {
            if let storageReadAttempts {
                let attempt = await storageReadAttempts.count
                if attempt == 1 { await storageReadGate.wait() }
            } else { await storageReadGate.wait() }
        }
        return books
    }

    func fetchBooksMissingContentHash() async throws -> [Book] {
        if let missingHashGate { await missingHashGate.wait() }
        return try await base.fetchBooksMissingContentHash()
    }
    func saveBookContentHash(id: UUID, contentHash: String) async throws {
        try await base.saveBookContentHash(id: id, contentHash: contentHash)
    }

    func findBook(contentHash: String) async throws -> Book? {
        return try await base.findBook(contentHash: contentHash)
    }

    func searchBooks(keyword: String, sortOrder: LibrarySettings.SortOrder) async throws -> [Book] {
        if let searchRequests { await searchRequests.record(keyword) }
        if keyword == delayedSearchKeyword, let bookSearchGate { await bookSearchGate.wait() }
        return try await base.searchBooks(keyword: keyword, sortOrder: sortOrder)
    }

    func fetchSearchHistory() async throws -> [SearchHistoryItem] {
        return try await base.fetchSearchHistory()
    }

    func saveSearchKeyword(_ keyword: String) async throws {
        if let searchHistoryGate { await searchHistoryGate.wait() }
        if failsSearchHistorySave { throw NSError(domain: "搜索历史保存测试", code: 1) }
        try await base.saveSearchKeyword(keyword)
    }

    func clearSearchHistory() async throws {
        try await base.clearSearchHistory()
    }

    func fetchTagsWithUsage() async throws -> [BookTagUsage] {
        let snapshot = try await base.fetchTagsWithUsage()
        if let tagCatalogSnapshotGate { await tagCatalogSnapshotGate.wait() }
        return snapshot
    }

    func fetchTags(bookID: UUID) async throws -> [BookTag] {
        if let tagsGate { await tagsGate.wait() }
        if let tagLoadAttempts { try await tagLoadAttempts.read() }
        return try await base.fetchTags(bookID: bookID)
    }

    func createTag(name: String) async throws -> BookTag {
        if let tagCreateGate { await tagCreateGate.wait() }
        return try await base.createTag(name: name)
    }

    func renameTag(id: UUID, name: String) async throws {
        try await base.renameTag(id: id, name: name)
    }

    func deleteTag(id: UUID) async throws {
        try await base.deleteTag(id: id)
    }

    func setBookTags(bookID: UUID, tagIDs: Set<UUID>) async throws {
        try await base.setBookTags(bookID: bookID, tagIDs: tagIDs)
    }

    func fetchGroups() async throws -> [BookGroup] {
        if let groupReadAttempts { try await groupReadAttempts.read() }
        return try await base.fetchGroups()
    }

    func createGroup(name: String) async throws -> BookGroup {
        if let groupWriteEvents { await groupWriteEvents.record("create") }
        return try await base.createGroup(name: name)
    }

    func renameGroup(id: UUID, name: String) async throws {
        if let groupWriteEvents { await groupWriteEvents.record("rename") }
        try await base.renameGroup(id: id, name: name)
    }

    func deleteGroup(id: UUID) async throws {
        if let groupWriteEvents { await groupWriteEvents.record("delete") }
        try await base.deleteGroup(id: id)
    }

    func reorderGroups(ids: [UUID]) async throws {
        if let groupWriteEvents { await groupWriteEvents.record("reorder") }
        if let groupOrderGate { await groupOrderGate.wait() }
        if let groupOrderAttempts { try await groupOrderAttempts.read() }
        try await base.reorderGroups(ids: ids)
    }

    func moveBooks(ids: Set<UUID>, to groupID: UUID?) async throws {
        if let moveGate { await moveGate.wait() }
        try await base.moveBooks(ids: ids, to: groupID)
    }

    func setBookPinned(id: UUID, isPinned: Bool) async throws {
        try await base.setBookPinned(id: id, isPinned: isPinned)
    }

    func setBookFavorite(id: UUID, isFavorite: Bool) async throws -> Book {
        if let favoriteGate { await favoriteGate.wait() }
        return try await base.setBookFavorite(id: id, isFavorite: isFavorite)
    }

    func updateBookDetails(id: UUID, title: String, author: String?, intro: String?) async throws -> Book {
        return try await base.updateBookDetails(id: id, title: title, author: author, intro: intro)
    }

    func updateBookDetails(id: UUID, title: String, author: String?, intro: String?, tagIDs: Set<UUID>?) async throws -> Book {
        if let bookDetailsSaveGate { await bookDetailsSaveGate.wait() }
        return try await base.updateBookDetails(id: id, title: title, author: author, intro: intro, tagIDs: tagIDs)
    }

    func fetchChapters(bookID: UUID) async throws -> [Chapter] {
        return try await base.fetchChapters(bookID: bookID)
    }

    func fetchBookmarks(bookID: UUID) async throws -> [Bookmark] {
        if let bookmarkReadGate { await bookmarkReadGate.wait() }
        if let bookmarkReadAttempts { try await bookmarkReadAttempts.read() }
        return try await base.fetchBookmarks(bookID: bookID)
    }

    func createBookmark(bookID: UUID, chapterID: UUID?, offset: Int, preview: String) async throws -> Bookmark {
        return try await base.createBookmark(bookID: bookID, chapterID: chapterID, offset: offset, preview: preview)
    }

    func deleteBookmark(id: UUID) async throws {
        if id == failedBookmarkDeletionID {
            if let bookmarkFailureGate { await bookmarkFailureGate.wait() }
            throw NSError(domain: "书签删除测试", code: 1)
        }
        try await base.deleteBookmark(id: id)
    }

    func fetchFilterRules(bookID: UUID) async throws -> [TextFilterRule] {
        return try await base.fetchFilterRules(bookID: bookID)
    }

    func createFilterRule(bookID: UUID, source: String, replacement: String?) async throws -> TextFilterRule {
        return try await base.createFilterRule(bookID: bookID, source: source, replacement: replacement)
    }

    func updateFilterRule(id: UUID, source: String, replacement: String?) async throws -> TextFilterRule {
        return try await base.updateFilterRule(id: id, source: source, replacement: replacement)
    }

    func deleteFilterRule(id: UUID) async throws {
        if let filterDeleteGate { await filterDeleteGate.wait() }
        if id == failedFilterDeletionID { throw NSError(domain: "过滤删除测试", code: 1) }
        try await base.deleteFilterRule(id: id)
    }

    func fetchReadingProgress(bookID: UUID) async throws -> ReadingProgress? {
        return try await base.fetchReadingProgress(bookID: bookID)
    }

    func saveReadingProgress(_ progress: ReadingProgress) async throws {
        if let progressSaveGate { await progressSaveGate.wait() }
        try await base.saveReadingProgress(progress)
    }

    func fetchReadingHistory(limit: Int) async throws -> [ReadingHistoryItem] {
        if let historyReadGate { await historyReadGate.wait() }
        if let historyReads { try await historyReads.read() }
        if cancelsHistoryRead { throw CancellationError() }
        return try await base.fetchReadingHistory(limit: limit)
    }

    func deleteReadingHistory(bookID: UUID) async throws {
        if let historyDeleteCalls { try await historyDeleteCalls.read() }
        if let historyDeleteGate { await historyDeleteGate.wait() }
        if failsHistoryDelete { throw NSError(domain: "测试足迹删除失败", code: 1) }
        try await base.deleteReadingHistory(bookID: bookID)
    }

    func clearReadingHistory() async throws {
        if let historyClearCalls { try await historyClearCalls.read() }
        if let historyClearGate { await historyClearGate.wait() }
        try await base.clearReadingHistory()
    }

    func fetchLibrarySettings() async throws -> LibrarySettings {
        if let settingsReads { try await settingsReads.read() }
        let value = try await base.fetchLibrarySettings()
        if let settingsReadGate { await settingsReadGate.wait() }
        return value
    }

    func saveLibrarySettings(_ settings: LibrarySettings) async throws {
        if let settingsSaveGate { await settingsSaveGate.wait() }
        if settings.appearance == failedLibraryAppearance { throw NSError(domain: "书架外观保存测试", code: 1) }
        try await base.saveLibrarySettings(settings)
        if let librarySettingsWrites { await librarySettingsWrites.record() }
    }

    func fetchRandomPickerState() async throws -> RandomPickerState {
        if let pickerReadGate { await pickerReadGate.wait() }
        if let pickerReadAttempts { try await pickerReadAttempts.read() }
        return try await base.fetchRandomPickerState()
    }

    func saveRandomPickerState(_ state: RandomPickerState) async throws {
        if let pickerSaveGate { await pickerSaveGate.wait() }
        try await base.saveRandomPickerState(state)
    }

    func fetchReaderSettings() async throws -> ReaderSettings {
        if let readerSettingsReads { try await readerSettingsReads.read() }
        return try await base.fetchReaderSettings()
    }

    func saveReaderSettings(_ settings: ReaderSettings) async throws {
        if let readerSettingsSaveGate { await readerSettingsSaveGate.wait() }
        try await base.saveReaderSettings(settings)
    }

    func markBookOpened(id: UUID, at date: Date) async throws {
        try await base.markBookOpened(id: id, at: date)
    }

    func insertImportedBook(_ draft: ImportedBookDraft) async throws -> Book {
        if draft.fileName == gatedImportFileName, let importInsertGate {
            await importInsertGate.wait()
            try Task.checkCancellation()
        }
        return try await base.insertImportedBook(draft)
    }

    func deleteBook(id: UUID) async throws {
        try await base.deleteBook(id: id)
    }

    func deleteBooks(ids: Set<UUID>) async throws {
        if let deletionGate { await deletionGate.wait() }
        try Task.checkCancellation()
        try await base.deleteBooks(ids: ids)
    }
}

private actor StartupSettingsReads {
    private(set) var count = 0
    let failsFirst: Bool
    init(failsFirst: Bool = false) { self.failsFirst = failsFirst }
    func read() throws {
        count += 1
        if failsFirst, count == 1 {
            throw NSError(domain: "启动读取测试", code: 1)
        }
    }
}

@MainActor
private struct StatusBarReaderTestHost: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { controller }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}

private struct NativeLibraryReturnTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let screen: AnyView

    var body: some View {
        LibraryNavigationContainer(drawerOffset: 0, opensFromLeft: false, onRootCovered: {}, onNavigationBarHeightChange: { _ in }) { _ in
            Text("书架").navigationTitle("Yomink")
        } destinations: {
            NavigationLink(isActive: $state.isActive) { screen } label: { EmptyView() }
                .hidden().frame(width: 0, height: 0)
        }
    }
}

private struct SettingsNavigationReturnTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let repository: any LibraryRepository
    let fileStore: AppFileStore

    var body: some View {
        NavigationView {
            Text("书架").navigationTitle("Yomink")
                .background {
                    NavigationLink(isActive: $state.isActive) {
                        LibrarySettingsPage(repository: repository, fileStore: fileStore, settings: .default,
                                            onOpenBook: { _ in }, onLibraryChanged: {}, onChange: { _ in })
                    } label: { EmptyView() }
                    .hidden().frame(width: 0, height: 0)
                }
        }.navigationViewStyle(.stack)
    }
}

private struct TouchAreaEditorLifetimeTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let settings: ReaderSettings
    let onSave: (ReaderSettings) -> Void

    var body: some View {
        if state.isActive {
            ReaderTouchAreasEditor(settings: settings, onSave: onSave, onClose: { state.isActive = false })
        } else {
            Text("阅读设置")
        }
    }
}

private final class LibraryDrawerNavigationTestState: ObservableObject {
    @Published var isActive = false
    @Published var drawerIsOpen = true
    @Published var navigationBarHeight: CGFloat = 0
    var coveredCount = 0
}

private struct LibraryDrawerNavigationTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let offset: CGFloat

    var body: some View {
        LibraryNavigationContainer(drawerOffset: state.drawerIsOpen ? offset : 0, opensFromLeft: offset < 0 && state.drawerIsOpen, onRootCovered: {
            state.coveredCount += 1
            state.drawerIsOpen = false
        }, onNavigationBarHeightChange: { state.navigationBarHeight = $0 }) { frameOffset in
            ZStack {
                Color.gray
                Color.white
                    .overlay(alignment: .topLeading) { LibraryDrawerFrameMarker().frame(width: 8, height: 8) }
                    .offset(x: frameOffset)
                    .animation(nil, value: frameOffset)
            }
            .navigationTitle("书架")
        } destinations: {
            NavigationLink(isActive: $state.isActive) {
                Text("目标页")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle("目标页")
                    .navigationBarHidden(false)
            } label: { EmptyView() }
            .hidden()
            .frame(width: 0, height: 0)
        }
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

/// 使用公开的交互转场接口驱动返回完成与取消，验证真实阅读控制器的生命周期接线。
@MainActor
private final class ReaderAuxiliaryReturnTestDriver: NSObject, UINavigationControllerDelegate, UIViewControllerAnimatedTransitioning {
    var interaction: UIPercentDrivenInteractiveTransition?
    weak var previousDelegate: UINavigationControllerDelegate?

    func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        previousDelegate?.navigationController?(navigationController, willShow: viewController, animated: animated)
    }

    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        previousDelegate?.navigationController?(navigationController, didShow: viewController, animated: animated)
    }

    func navigationController(_ navigationController: UINavigationController,
                              animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController, to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        operation == .pop ? self : nil
    }

    func navigationController(_ navigationController: UINavigationController,
                              interactionControllerFor animationController: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        interaction
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval { 0.2 }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        guard let source = context.viewController(forKey: .from), let destination = context.viewController(forKey: .to) else {
            context.completeTransition(false)
            return
        }
        let container = context.containerView
        destination.view.frame = context.finalFrame(for: destination)
        container.insertSubview(destination.view, belowSubview: source.view)
        UIView.animate(withDuration: transitionDuration(using: context), animations: {
            source.view.transform = CGAffineTransform(translationX: container.bounds.width, y: 0)
        }, completion: { _ in
            let completed = !context.transitionWasCancelled
            source.view.transform = .identity
            context.completeTransition(completed)
        })
    }
}

private struct ReaderCloseRouteTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let book: Book
    let fileStore: AppFileStore
    let repository: any LibraryRepository

    var body: some View {
        LibraryNavigationContainer(drawerOffset: 0, opensFromLeft: false, onRootCovered: {}, onNavigationBarHeightChange: { _ in }) { _ in
            Text("书架").navigationTitle("书架")
        } destinations: {
            NavigationLink(isActive: $state.isActive) {
                ReaderV2HostView(book: book, fileStore: fileStore, repository: repository, onClose: { state.isActive = false })
                    .ignoresSafeArea()
                    .navigationBarHidden(true)
            } label: { EmptyView() }
            .hidden()
            .frame(width: 0, height: 0)
        }
    }
}

private struct LibraryDrawerFrameMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.accessibilityIdentifier = "drawer-frame-marker"
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}


/// 使用与书架相同的环境交付和原生 NavigationLink，隔离阅读通知等业务副作用。
private struct LocalTextImportRouteTestPage: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var route: LocalTextImportRoute?
    @State private var isActive = false

    var body: some View {
        NavigationView {
            Text("书架").navigationTitle("返回")
                .background {
                    NavigationLink(isActive: $isActive) {
                        if let route, case let .ready(services) = environment.bootstrapState {
                            ImportBookEditPage(preview: route.preview, importService: services.importService,
                                               repository: services.libraryRepository,
                                               onImported: route.onImported, onOpenExistingBook: route.onOpenExistingBook)
                                .background(ImportNavigationLifetimeObserver(onRemoved: route.onRemoved).frame(width: 0, height: 0))
                                .id(route.id)
                        }
                    } label: { EmptyView() }
                    .hidden().frame(width: 0, height: 0)
                }
        }
        .navigationViewStyle(.stack)
        .onChange(of: environment.localTextImport?.id) { _ in
            if let request = environment.localTextImport { route = request; isActive = true }
            else { isActive = false }
        }
    }
}

/// 仅为长按入口提供确定的起手事件，拖动仍调用实际覆盖层绑定的回调。
@MainActor
private final class ReaderSelectionLongPressTestGesture: UILongPressGestureRecognizer {
    var testPoint = CGPoint.zero

    override var state: UIGestureRecognizer.State {
        get { .began }
        set { }
    }

    override func location(in view: UIView?) -> CGPoint { testPoint }
}

/// 用确定的拖动状态驱动列表委托，区分手动上拉与惯性回弹。
@MainActor
private final class SearchPullTestScrollView: UIScrollView {
    var testDragging = false
    override var isDragging: Bool { testDragging }
}

/// 第一次标签读取失败，之后成功，验证页面内重试保留已有标签。
private actor TagLoadAttempts {
    private var count = 0
    func read() throws {
        count += 1
        if count == 1 { throw NSError(domain: "标签读取测试", code: 1) }
    }
}

/// 验证书架与编辑页临时代理不会丢失最初的系统代理。
@MainActor
private final class BookEditorNavigationTestDelegate: NSObject, UINavigationControllerDelegate {
    var orientationQueries = 0
    func navigationControllerSupportedInterfaceOrientations(_ navigationController: UINavigationController) -> UIInterfaceOrientationMask {
        orientationQueries += 1
        return .portrait
    }
    func navigationControllerPreferredInterfaceOrientationForPresentation(_ navigationController: UINavigationController) -> UIInterfaceOrientation {
        .portrait
    }
}

private actor LibraryBookReads {
    private(set) var sorts: [LibrarySettings.SortOrder] = []
    func record(_ sort: LibrarySettings.SortOrder) { sorts.append(sort) }
}

private actor LibrarySettingsWrites {
    private(set) var count = 0
    func record() { count += 1 }
}

private struct SettingsStorageLifetimeTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let repository: any LibraryRepository
    let fileStore: AppFileStore
    var body: some View {
        if state.isActive {
            LibrarySettingsPage(repository: repository, fileStore: fileStore, settings: .default,
                onOpenBook: { _ in }, onLibraryChanged: {}, onChange: { _ in })
        } else {
            Text("设置之外")
        }
    }
}

private actor GroupWriteEvents {
    private(set) var values: [String] = []
    func record(_ value: String) { values.append(value) }
}

private actor BookSearchRequests {
    private(set) var values: [String] = []
    func record(_ value: String) { values.append(value) }
}

@MainActor
private final class AutoReadTrackingTestScrollView: UIScrollView {
    var simulatedTracking = false
    override var isTracking: Bool { simulatedTracking }
}

@MainActor
private final class StatusBarCleanupTestHost: UIViewController, ReaderStatusBarStyleHosting {
    var readerStyle: UIStatusBarStyle?
    func setReaderStatusBarStyle(_ style: UIStatusBarStyle?) { readerStyle = style }
}

@MainActor
private final class SeparateSystemGesturePolicyTestController: UIViewController {
    let homeChild = UIViewController()
    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(homeChild)
        view.addSubview(homeChild.view)
        homeChild.didMove(toParent: self)
    }
    override var childForHomeIndicatorAutoHidden: UIViewController? { homeChild }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { nil }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .bottom }
}

// 在正常 loadView 生命周期中注入交互视图，让 viewDidLoad 为同一个视图初始化数据源。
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

@MainActor
private final class GroupAnimationTestController: LibraryGroupsTableController {
    override func loadView() {
        super.loadView()
        tableView = GroupAnimationTestTable(frame: .zero, style: .insetGrouped)
    }
}

@MainActor
private final class GroupAnimationTestTable: UITableView {
    var insertAnimations: [UITableView.RowAnimation] = []
    var deleteAnimations: [UITableView.RowAnimation] = []
    override func insertRows(at indexPaths: [IndexPath], with animation: UITableView.RowAnimation) {
        insertAnimations.append(animation)
        super.insertRows(at: indexPaths, with: animation)
    }
    override func deleteRows(at indexPaths: [IndexPath], with animation: UITableView.RowAnimation) {
        deleteAnimations.append(animation)
        super.deleteRows(at: indexPaths, with: animation)
    }
}
