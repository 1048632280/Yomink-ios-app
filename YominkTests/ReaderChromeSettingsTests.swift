import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink

final class ReaderChromeSettingsTests: ReaderV2TestCase {

    @MainActor
    func testOldReaderCannotReleaseNewReadersIdleTimer() {
        let previous = UIApplication.shared.isIdleTimerDisabled
        defer { UIApplication.shared.isIdleTimerDisabled = previous }
        let old = ReaderSystemAppearanceController()
        let current = ReaderSystemAppearanceController()
        for autoRead in [false, true] {
            var settings = ReaderSettings.default
            settings.keepScreenAwake = !autoRead
            for controller in [old, current] {
                controller.update(settings: settings, theme: .dark, isViewVisible: true,
                    isTopBarVisible: false, isSettingsPanelVisible: false,
                    isAutoReadPanelVisible: false, isAutoReading: autoRead)
            }
            old.reset()
            old.refresh()
            XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
            current.reset()
            XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
        }
    }

    @MainActor
    func testBookmarkLoadDoesNotBlockReaderOrSettings() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, bookmarkReadGate: gate, bookmarkReadAttempts: TagLoadAttempts())
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: delayed,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let navigation = UINavigationController(rootViewController: reader)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForReviewGate(gate)
        try await waitForImportUI { reader.currentPageModel != nil }
        XCTAssertNotNil(reader.settingsModel)
        XCTAssertFalse(reader.menuView.bookmarkButton.isEnabled)
        reader.toggleBookmark()
        XCTAssertNil(reader.bookmarkTask)
        await gate.release()
        await reader.bookmarkStore.loadTask?.value
        guard case .failed = reader.bookmarkStore.state else { return XCTFail("首次读取应失败") }
        XCTAssertNotNil(reader.currentPageModel)
        XCTAssertFalse(reader.menuView.bookmarkButton.isEnabled)
        XCTAssertNil(reader.presentedViewController)
        reader.bookmarkStore.load()
        await reader.bookmarkStore.loadTask?.value
        XCTAssertTrue(reader.menuView.bookmarkButton.isEnabled)
    }

    @MainActor
    func testLoadingReaderCannotEditDefaultPreferences() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
        var settings = ReaderSettings.default
        settings.theme = .dark
        settings.fontSize = 24
        try await repository.saveReaderSettings(settings)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, readerSettingsReadGate: gate)
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: delayed,
            onClose: {}, onStatusBarHiddenChange: { _ in })
        let window = makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let navigation = UINavigationController(rootViewController: reader)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        try await waitForReviewGate(gate)
        XCTAssertFalse(reader.menuView.morePageTouchAreasButton.isEnabled)
        XCTAssertFalse(reader.menuView.moreContentFilterButton.isEnabled)
        reader.showPageTouchAreas()
        reader.showFilterRules(initialSource: nil)
        XCTAssertTrue(navigation.topViewController === reader)
        await gate.release()
        try await waitForImportUI { reader.settingsModel != nil }
        XCTAssertTrue(reader.menuView.morePageTouchAreasButton.isEnabled)
        XCTAssertEqual(reader.readerSettings, settings.normalized)
    }

    @MainActor
    func testCompactReaderPreservesDismissAreaAndHorizontalCutoutMargins() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let size = CGSize(width: 667, height: 320)
        var layout = ReaderLayout.notchedPhone
        layout.widgetTitleTop = 72
        layout.widgetBottom = 54
        let resolved = ReaderPageWidgetLayout.resolved(layout: layout, size: size,
            safeArea: UIEdgeInsets(top: 0, left: 47, bottom: 21, right: 47), visibility: .default)
        XCTAssertEqual(resolved.leftMargin, 47)
        XCTAssertEqual(resolved.rightMargin, 47)
        XCTAssertGreaterThanOrEqual(resolved.topMargin, ReaderPageWidgetLayout.titleFrame(screenSize: size, layout: resolved).maxY)
        XCTAssertGreaterThanOrEqual(resolved.bottomMargin, size.height - ReaderPageWidgetLayout.bottomFrame(screenSize: size, layout: resolved).minY)
        let portrait = ReaderPageWidgetLayout.resolved(layout: .notchedPhone, size: CGSize(width: 390, height: 844),
            safeArea: UIEdgeInsets(top: 59, left: 0, bottom: 34, right: 0), visibility: .default)
        XCTAssertGreaterThanOrEqual(portrait.widgetTitleTop, 59)
        XCTAssertGreaterThanOrEqual(portrait.widgetBottom, 34)
        window.frame.size = size
        reader.view.frame = window.bounds
        reader.view.layoutIfNeeded()
        reader.setMenuVisible(true, animated: false)
        reader.menuView.onSettings?()
        reader.view.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(reader.settingsPanelView.frame.minY, reader.view.safeAreaInsets.top + 43)
        let tap = ReaderAreaTapTestGesture()
        tap.testPoint = CGPoint(x: reader.view.bounds.midX, y: reader.view.safeAreaInsets.top + 22)
        reader.pageTapGestureRecognized(tap)
        XCTAssertFalse(reader.settingsPanelView.isPanelVisible)
        reader.setMenuVisible(true, animated: false)
        reader.menuView.onSettings?()
        XCTAssertTrue(reader.settingsPanelView.accessibilityPerformEscape())
        XCTAssertFalse(reader.settingsPanelView.isPanelVisible)
    }

    @MainActor
    func testChangedBookTitleRefreshesPreparedChapterFirstPage() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let container = try XCTUnwrap(reader.activeContainer as? ReaderPageContainer)
        let page = try XCTUnwrap(container.currentPageController())
        XCTAssertEqual(page.pageModel?.pageIndex, 0)
        container.updateBookTitle("修改后的书名")
        XCTAssertEqual(page.chapterTitleLabel.text, "修改后的书名")
        let original = reader.chapters[0].title
        let rules = [TextFilterRule(id: UUID(), bookID: reader.book.id, source: "开始",
                                    replacement: "序曲", createdAt: Date())]
        let apply = try await reader.prepareFilterRules(rules)
        apply(rules)
        let filtered = try await reader.displayedChapters()
        XCTAssertEqual(filtered[0].title, "第一章 序曲")
        XCTAssertEqual(filtered.map(\.id), reader.chapters.map(\.id))
        await reader.pagination.openTask?.value
        XCTAssertEqual(reader.pagination.cache[0]?.positionMap.chapterTitle, "第一章 序曲")
        XCTAssertEqual(reader.chapterTitle(at: 0), "第一章 序曲")
        XCTAssertEqual(reader.chapters[0].title, original)
        let clear = try await reader.prepareFilterRules([])
        clear([])
        let restored = try await reader.displayedChapters()
        XCTAssertEqual(restored, reader.chapters)
        await reader.pagination.openTask?.value
        XCTAssertEqual(reader.chapterTitle(at: 0), original)
        XCTAssertEqual(reader.pagination.cache[0]?.positionMap.chapterTitle, original)
    }

    @MainActor
    func testDisplayedChaptersRefreshWhenRulesOrTitlesChange() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        let original = reader.chapters
        reader.filterRules = [TextFilterRule(id: UUID(), bookID: reader.book.id,
            source: "结束", replacement: "终章", createdAt: Date())]
        let first = try await reader.displayedChapters()
        let repeated = try await reader.displayedChapters()
        XCTAssertEqual(first.last?.title, "第二章 终章")
        XCTAssertEqual(first, repeated)
        XCTAssertEqual(reader.chapters, original)

        reader.filterRules[0].replacement = "尾声"
        let changed = try await reader.displayedChapters()
        XCTAssertEqual(changed.last?.title, "第二章 尾声")
        reader.chapters[0].title = "重新开始"
        let renamed = try await reader.displayedChapters()
        XCTAssertEqual(renamed.first?.title, "重新开始")
    }

    @MainActor
    func testReaderMenuSaveFailureRollsBackFontAndPresentsError() async throws {
        let fixture = try makeFileBackedBookFixture()
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        try await repository.saveReaderSettings(.default)
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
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
    func testCrossModelSettingsCoalesceAndRecoverLastSuccessfulValue() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let gate = ModuleReviewGate()
        addTeardownBlock { await gate.release() }
        let delayed = ModuleReviewRepository(base: repository, readerSettingsSaveGate: gate)
        try await database.writer.write { db in
            try db.execute(sql: #"CREATE TRIGGER reject_last BEFORE UPDATE ON app_settings WHEN instr(NEW.value, '"fontSize":25') > 0 BEGIN SELECT RAISE(ABORT, '最后一次失败'); END"#)
        }
        let first = GlobalReaderSettingsModel(repository: delayed, initialSettings: .default)
        let second = GlobalReaderSettingsModel(repository: delayed, initialSettings: .default)
        var next = ReaderSettings.default
        next.fontSize = 20
        first.change(next)
        try await waitForReviewGate(gate)
        for size in 21...25 {
            next.fontSize = Double(size)
            second.change(next)
        }
        await gate.release()
        await first.waitForPendingSaves()
        let writes = await gate.entries
        XCTAssertEqual(writes, 2)
        XCTAssertEqual(second.settings.fontSize, 20)
        XCTAssertNotNil(second.saveError)
        let reopened = GlobalReaderSettingsModel(repository: repository)
        await reopened.load()
        XCTAssertEqual(reopened.settings.fontSize, 20)
    }

    @MainActor
    func testSettingsFailureFromOlderScreenRestoresAnotherScreensCommittedValue() async throws {
        let database = try AppDatabase.inMemory()
        let repository = GRDBLibraryRepository(database: database)
        let older = GlobalReaderSettingsModel(repository: repository, initialSettings: .default)
        let newer = GlobalReaderSettingsModel(repository: repository, initialSettings: .default)
        var next = ReaderSettings.default
        next.fontSize = 21
        newer.change(next)
        await newer.waitForPendingSaves()
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TRIGGER reject_edit BEFORE UPDATE ON app_settings BEGIN SELECT RAISE(ABORT, '保存失败'); END")
        }
        next.fontSize = 25
        older.change(next)
        await older.waitForPendingSaves()
        XCTAssertNotNil(older.saveError)
        XCTAssertEqual(older.settings.fontSize, 21)
        let persisted = try await repository.fetchReaderSettings()
        XCTAssertEqual(older.settings, persisted)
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
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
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
            return reader.children.contains { ($0 as? any ReaderContainerProtocol)?.currentPageModel != nil }
        }
        XCTAssertFalse(reader.children.isEmpty)
        for _ in 0..<10 { reader.refreshHomeIndicatorDeferralPreferences() }
        XCTAssertTrue(root.readerGestureBridge.activeReader(in: root) === reader)
        XCTAssertNil(root.childForScreenEdgesDeferringSystemGestures)
        XCTAssertNil(root.childForHomeIndicatorAutoHidden)
        XCTAssertFalse(root.prefersHomeIndicatorAutoHidden)
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, .bottom)
        let panel = try XCTUnwrap(reader.view.subviews.compactMap { $0 as? ReaderV2SettingsPanelView }.first)
        panel.homeIndicatorSwitch.isOn = false
        panel.homeIndicatorSwitch.sendActions(for: .valueChanged)
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, [])
        panel.homeIndicatorSwitch.isOn = true
        panel.homeIndicatorSwitch.sendActions(for: .valueChanged)
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, .bottom)
        let alert = UIAlertController(title: "临时提示", message: nil, preferredStyle: .alert)
        // 即使禁用了动画，UIKit 也要到转场完成后才会解除呈现关系。
        await withCheckedContinuation { continuation in
            root.present(alert, animated: false) { continuation.resume() }
        }
        XCTAssertNil(root.readerGestureBridge.activeReader(in: root))
        await withCheckedContinuation { continuation in
            alert.dismiss(animated: false) { continuation.resume() }
        }
        XCTAssertTrue(root.readerGestureBridge.activeReader(in: root) === reader)
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, .bottom)
        reader.beginAppearanceTransition(false, animated: false)
        reader.endAppearanceTransition()
        XCTAssertNil(root.readerGestureBridge.activeReader(in: root))
        // SwiftUI 宿主可能自行延迟左右边缘，离场时必须释放阅读器独占的底部边缘。
        XCTAssertFalse(root.preferredScreenEdgesDeferringSystemGestures.contains(.bottom))
        reader.beginAppearanceTransition(true, animated: false)
        reader.endAppearanceTransition()
        XCTAssertTrue(root.readerGestureBridge.activeReader(in: root) === reader)
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, .bottom, "取消侧滑后恢复偏好")
    }

    @MainActor
    func testHostingBridgeLeavesOtherHostsAndUIKitChildPoliciesUntouched() {
        let root = UIHostingController(rootView: Text("桥接策略测试"))
        root.loadViewIfNeeded()
        let container = SeparateSystemGesturePolicyTestController()
        root.addChild(container)
        root.view.addSubview(container.view)
        container.didMove(toParent: root)
        let previousEdges = root.preferredScreenEdgesDeferringSystemGestures
        let previousChild = root.childForHomeIndicatorAutoHidden
        let owner = YominkHostingController(rootView: Text("另一个窗口"))
        owner.readerGestureBridge.update(container, visible: true)
        XCTAssertNil(owner.readerGestureBridge.activeReader(in: owner))
        XCTAssertEqual(root.preferredScreenEdgesDeferringSystemGestures, previousEdges)
        XCTAssertTrue(root.childForHomeIndicatorAutoHidden === previousChild)
        XCTAssertEqual(container.preferredScreenEdgesDeferringSystemGestures, .bottom)
        XCTAssertTrue(container.childForHomeIndicatorAutoHidden === container.homeChild)
        XCTAssertNil(container.childForScreenEdgesDeferringSystemGestures)
    }

    @MainActor
    func testReaderDestructionClearsRootStyleWithoutDisappearanceCallback() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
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
            return reader?.children.contains { ($0 as? any ReaderContainerProtocol)?.currentPageModel != nil } == true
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

    func testLastPageWidgetProgressMatchesPersistedOriginalAnchor() throws {
        let fixture = makeBookFixture()
        let bridge = ReaderProgressBridge(book: fixture.book, chapters: fixture.chapters)
        let page = ReaderPageModel(
            chapterCount: 2, chapterIndex: 1, pageCount: 2, pageIndex: 1,
            chapterProgress: 1, originalByteOffset: 100
        )
        let progress = try XCTUnwrap(bridge.readingProgress(from: page))
        XCTAssertEqual(bridge.chapterProgress(from: page), 0.5, accuracy: 0.0001)
        XCTAssertEqual(progress.globalProgress, 2.0 / 3.0, accuracy: 0.0001)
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

    func testReaderThemeMatchesTextAndBackgroundValues() {
        var white: CGFloat = 0
        var alpha: CGFloat = 0
        XCTAssertTrue(ReaderTheme.standard.backgroundColor.getWhite(&white, alpha: &alpha))
        XCTAssertEqual(white, CGFloat(249.0 / 255.0), accuracy: 0.0001)
        XCTAssertEqual(alpha, 1, accuracy: 0.0001)
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        XCTAssertTrue(ReaderTheme.dark.contentColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
        XCTAssertEqual(red, CGFloat(147.0 / 255.0), accuracy: 0.0001)
        XCTAssertEqual(green, CGFloat(151.0 / 255.0), accuracy: 0.0001)
        XCTAssertEqual(blue, CGFloat(158.0 / 255.0), accuracy: 0.0001)
    }

    func testReaderFontManagerNormalizesFontAndWeightValues() {
        let manager = ReaderFontManager()

        XCTAssertEqual(manager.font(size: .nan).pointSize, 20, accuracy: 0.0001)
        XCTAssertEqual(manager.font(size: 2).pointSize, 8, accuracy: 0.0001)
        XCTAssertEqual(ReaderFontManager.normalizedFontWeightValue(.infinity), 0)
        XCTAssertEqual(ReaderFontManager.normalizedFontWeightValue(-1), 0)
        XCTAssertEqual(ReaderFontManager.normalizedFontWeightValue(7), 5)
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
    func testReaderPageViewControllerUpdatesReaderWidgets() throws {
        let manager = PaibanManager(layout: .notchedPhone, theme: .standard)
        let result = try manager.divideText(
            ReaderTextFilter.identityFilteredText(for: readerV2LongText(repeating: 4)),
            chapterTitle: "章节标题",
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
            chapterProgress: 0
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
        widget.applyStatus(time: Date(), battery: ReaderBatterySnapshot(level: 0.75, state: .charging))
        widget.updateSettings(
            showTime: true,
            showBatteryView: true,
            showBatteryLabel: true,
            showPageProgress: true,
            showFullProgress: false
        )
        widget.updateContent(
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
        widget.applyStatus(time: Date(), battery: ReaderBatterySnapshot(level: 0.09, state: .unplugged))
        widget.updateSettings(
            showTime: true,
            showBatteryView: true,
            showBatteryLabel: true,
            showPageProgress: true,
            showFullProgress: false
        )
        widget.updateContent(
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
        widget.applyStatus(time: Date(), battery: ReaderBatterySnapshot(level: 0.10, state: .unplugged))
        widget.updateSettings(
            showTime: true,
            showBatteryView: true,
            showBatteryLabel: true,
            showPageProgress: true,
            showFullProgress: false
        )
        widget.updateContent(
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
        footer.applyStatus(time: Date(), battery: ReaderBatterySnapshot(level: 1, state: .unplugged))
        for width in [CGFloat(320), 180, 90, 40] {
            footer.frame = CGRect(x: 0, y: 0, width: width, height: 14)
            for showsLeft in [false, true] {
                footer.updateSettings(showTime: showsLeft, showBatteryView: showsLeft,
                    showBatteryLabel: showsLeft,
                    showPageProgress: true, showFullProgress: true)
                for count in [1, 1_000_000] {
                    footer.updateContent(pageIndex: count - 1, pageCount: count, fullProgress: 0.9999)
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

    func testReaderThemeManagerMapsSettingsAndInvalidatesPagination() {
        var settings = ReaderSettings.default
        settings.pageMode = .curl
        settings.theme = .dark
        settings.layoutPreset = .relaxed
        settings.fontSize = 24

        let layout = ReaderThemeManager.layout(from: settings)
        let theme = ReaderThemeManager.theme(from: settings)

        var otherMode = settings
        otherMode.pageMode = .paged
        XCTAssertFalse(ReaderThemeManager.needsRepagination(from: settings, to: otherMode))
        otherMode.pageMode = .scroll
        XCTAssertTrue(ReaderThemeManager.needsRepagination(from: settings, to: otherMode))
        XCTAssertEqual(layout.fontSize, 24)
        XCTAssertEqual(layout.topMargin, CGFloat(ReaderSettings.LayoutValues.relaxed.bodyTopMargin))
        XCTAssertTrue(theme.isDark)

        var themeChanged = settings
        themeChanged.theme = .white
        XCTAssertFalse(ReaderThemeManager.needsRepagination(from: settings, to: themeChanged))

        var chromeOnlyChanged = settings
        chromeOnlyChanged.keepScreenAwake.toggle()
        XCTAssertFalse(ReaderThemeManager.needsRepagination(from: settings, to: chromeOnlyChanged))

        var changed = settings
        changed.layoutPreset = .custom
        changed.customLayoutValues = settings.effectiveLayout
        changed.customLayoutValues?.widgetBottomMargin += 5
        XCTAssertFalse(ReaderThemeManager.needsRepagination(from: settings, to: changed))
        changed.customLayoutValues?.bodyLineSpacing += 1
        XCTAssertTrue(ReaderThemeManager.needsRepagination(from: settings, to: changed))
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
            XCTAssertEqual(emitted?.customLayoutValues, settings.effectiveLayout)
        }
        func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap { descendants($0) } }
        let buttons = descendants(panel).compactMap { $0 as? ReaderV2SettingsPanelView.LayoutAdjustmentButton }
        XCTAssertEqual(buttons.count, ReaderSettings.LayoutAdjustment.allCases.count * 2)
        for direction in [-1.0, 1.0] {
            var settings = ReaderSettings.default
            var values = ReaderSettings.LayoutValues.standard
            for adjustment in ReaderSettings.LayoutAdjustment.allCases { adjustment.apply(delta: direction * 10_000, to: &values) }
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
    func testProgressSliderPreviewsThePageReachedAfterFiltering() async throws {
        let ending = String(repeating: "广告", count: 2_000) + String(repeating: "可见正文。\n", count: 180)
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged, endingText: ending)
        defer { window.isHidden = true; window.rootViewController = nil }
        let rules = [TextFilterRule(id: UUID(), bookID: reader.book.id, source: "广告", replacement: nil, createdAt: Date())]
        let apply = try await reader.prepareFilterRules(rules)
        apply(rules)
        await reader.pagination.openTask?.value
        reader.open(record: ReaderRecord(chapterIndex: 1))
        await reader.pagination.openTask?.value
        let page = try XCTUnwrap(reader.currentPageModel)
        XCTAssertEqual(page.chapterIndex, 1)
        XCTAssertGreaterThan(page.pageCount, 1)
        reader.setMenuVisible(true, animated: false)
        let menu = reader.menuView
        // 原文的 60% 仍在被过滤的段落里，应停在第一页。拖到最右侧应到末页。
        for (progress, index) in [(Float(0.6), 0), (Float(1), page.pageCount - 1)] {
            menu.progressSlider.sendActions(for: .touchDown)
            menu.progressSlider.value = progress
            menu.progressSlider.sendActions(for: .valueChanged)
            let percent = ReadingProgressFormatter.tooltipPercentString(from: Double(progress))
            XCTAssertFalse(menu.progressTooltipView.isHidden)
            XCTAssertEqual(menu.progressTooltipLabel.text,
                           String(format: NSLocalizedString("reader.progress.tooltip.format", comment: ""), percent, index + 1))
            menu.progressSlider.sendActions(for: .touchUpInside)
            await reader.pagination.openTask?.value
            XCTAssertEqual(reader.currentPageModel?.pageIndex, index)
        }
    }

    @MainActor
    func testSliderEndRestoresTheLastGraphemeOfAMultiPageReplacement() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged, endingText: "正文X")
        defer { window.isHidden = true; window.rootViewController = nil }
        let prefix = String(repeating: "跨页正文", count: 800)
        reader.filterRules = [TextFilterRule(id: UUID(), bookID: reader.book.id,
            source: "X", replacement: prefix + "👩‍💻", createdAt: Date())]
        reader.open(record: ReaderRecord(chapterIndex: 1))
        await reader.pagination.openTask?.value
        let result = try XCTUnwrap(reader.pagination.cache[1])
        XCTAssertGreaterThan(result.pageCount, 1)
        let menu = reader.menuView
        reader.setMenuVisible(true, animated: false)
        XCTAssertEqual(menu.pageIndexForProgress?(1), result.pageCount - 1)
        menu.onProgressSliderFinished?(1)
        await reader.pagination.openTask?.value
        XCTAssertEqual(reader.currentPageModel?.pageIndex, result.pageCount - 1)
        await ReaderProgressWriter.waitForCommittedProgress(repository: reader.repository, bookID: reader.book.id)
        let saved = try await reader.repository.fetchReadingProgress(bookID: reader.book.id)
        let record = try XCTUnwrap(reader.progressBridge?.record(from: saved))
        XCTAssertEqual(record.originalByteOffset, reader.chapters[1].byteLength - 1)
        XCTAssertEqual(record.replacementOffset, prefix.utf16.count)
        XCTAssertEqual(result.pageIndex(for: record), result.pageCount - 1)
    }

    @MainActor
    func testReflowSuppressesOldSliderPreviewUntilNewPagesAreInstalled() async throws {
        let (reader, window) = try await makeReadyAutoReadReader(mode: .paged)
        defer { window.isHidden = true; window.rootViewController = nil }
        reader.setMenuVisible(true, animated: false)
        let menu = reader.menuView
        menu.progressSlider.sendActions(for: .touchDown)
        menu.progressSlider.value = 0.75
        menu.progressSlider.sendActions(for: .valueChanged)
        let old = try XCTUnwrap(menu.pageIndexForProgress?(0.75))
        var settings = reader.readerSettings
        settings.fontSize = ReaderSettings.maximumFontSize
        reader.applyReaderSettings(settings, persists: false)
        XCTAssertNotNil(reader.pagination.retainedLayout)
        XCTAssertNil(menu.pageIndexForProgress?(0.75))
        XCTAssertEqual(menu.progressTooltipView.alpha, 0)
        await reader.pagination.openTask?.value
        let updated = try XCTUnwrap(menu.pageIndexForProgress?(0.75))
        XCTAssertNotEqual(old, updated)
        XCTAssertFalse(menu.progressTooltipView.isHidden)
        menu.progressSlider.sendActions(for: .touchUpInside)
        await reader.pagination.openTask?.value
        XCTAssertEqual(reader.currentPageModel?.pageIndex, updated)
    }

    @MainActor
    func testAccessibilitySliderValueChangeCommitsWithoutTouchEvents() {
        let menu = ReaderV2MenuView()
        var events: [String] = []
        var values: [Double] = []
        menu.onProgressSliderBegan = { events.append("开始") }
        menu.onProgressSliderFinished = { values.append($0); events.append("提交") }
        menu.updateProgress(chapterProgress: 0.2, pageIndex: 1)
        menu.progressSlider.value = 0.6
        menu.progressSlider.sendActions(for: .valueChanged)
        XCTAssertEqual(events, ["开始", "提交"])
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
        menu.pageIndexForProgress = { $0 < 0.5 ? 1 : 6 }
        menu.updateProgress(chapterProgress: 0.2, pageIndex: 1)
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
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository).importFixture(from: source)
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
            return container.currentPageModel != nil && !container.sections.isEmpty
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
        let pages = container.sections.flatMap { $0.pages.indices.map($0.modelAt) }
        for _ in 0..<2 {
            menu.darkModeButton.sendActions(for: .touchUpInside)
            XCTAssertTrue(table.cellForRow(at: first) === cell)
            XCTAssertEqual(table.contentOffset.y, offset.y, accuracy: 0.1)
            XCTAssertEqual(container.sections.flatMap { $0.pages.indices.map($0.modelAt) }, pages)
        }
        XCTAssertEqual(panel.themeControl.selectedSegmentIndex, ReaderSettings.Theme.allCases.firstIndex(of: .paper))
        XCTAssertEqual(cell.textView.contentColor, ReaderThemeManager.theme(from: settings).contentColor)
        let readingEdge = table.contentOffset.y + table.adjustedContentInset.top
        panel.chapterTitleSwitch.isOn.toggle()
        panel.chapterTitleSwitch.sendActions(for: .valueChanged)
        XCTAssertTrue(table.cellForRow(at: first) === cell)
        XCTAssertEqual(table.contentOffset.y + table.adjustedContentInset.top, readingEdge, accuracy: 0.1)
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
        menuView.onProgressSliderFinished = { progress in
            finishedProgress = progress
        }
        menuView.configure(bookTitle: "Book")
        menuView.pageIndexForProgress = { _ in model.pageIndex }
        menuView.updateProgress(chapterProgress: model.chapterProgress, pageIndex: model.pageIndex)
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
        XCTAssertFalse(menuView.progressTooltipLabel.text?.isEmpty ?? true)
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
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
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
    func testCatalogJumpOnlyClosesThePageThatStartedIt() async throws {
        let fixture = try makeFileBackedBookFixture()
        let source = fixture.fileStore.contentURL(for: fixture.book.id)
        try "第一章 开始\n正文一。\n第二章 结束\n正文二。".write(to: source, atomically: true, encoding: .utf8)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: source)
        let reader = ReaderV2ViewController(book: book, fileStore: fixture.fileStore, repository: repository,
                                           onClose: {}, onStatusBarHiddenChange: { _ in })
        let navigation = UINavigationController(rootViewController: reader)
        let window = makeTestWindow(frame: UIScreen.main.bounds)
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil }
        for row in [1, 0] {
            try await waitForImportUI {
                reader.currentPageModel != nil && reader.isViewVisible && navigation.transitionCoordinator == nil
            }
            reader.setMenuVisible(true, animated: false)
            reader.showContents()
            try await waitForImportUI {
                navigation.topViewController is ReaderContentsViewController && navigation.transitionCoordinator == nil
            }
            let contents = try XCTUnwrap(navigation.topViewController as? ReaderContentsViewController)
            let table = try XCTUnwrap(contents.view.subviews.compactMap { $0 as? UITableView }.first)
            contents.tableView(table, didSelectRowAt: IndexPath(row: row, section: 0))
            XCTAssertEqual(reader.pagination.openingRecord?.chapterIndex, row)
            if row == 1 {
                // 仍在同一次主线程调用中，异步跳转尚未提交，先打开另一页。
                let replacement = UIViewController()
                navigation.setViewControllers([reader, replacement], animated: false)
                await reader.pagination.openTask?.value
                XCTAssertTrue(navigation.topViewController === replacement)
                navigation.popViewController(animated: false)
            } else {
                try await waitForImportUI { navigation.topViewController === reader && navigation.transitionCoordinator == nil }
            }
            XCTAssertEqual(reader.currentPageModel?.chapterIndex, row)
        }
    }

    @MainActor
    func testReaderAuxiliaryInteractiveReturnKeepsStatusBarUntilFinishedAndSurvivesCancellation() async throws {
        let fixture = try makeFileBackedBookFixture()
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let book = try await ImportService(fileStore: fixture.fileStore, libraryRepository: repository)
            .importFixture(from: fixture.fileStore.contentURL(for: fixture.book.id))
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
        try await waitForImportUI {
            reader.viewIfLoaded?.window != nil && reader.prefersStatusBarHidden && reader.menuView.moreContentFilterButton.isEnabled
        }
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
}

@MainActor
private struct StatusBarReaderTestHost: UIViewControllerRepresentable {
    let controller: UIViewController
    func makeUIViewController(context: Context) -> UIViewController { controller }
    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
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
