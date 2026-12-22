import Foundation
import XCTest
import UIKit
@testable import Yomink

final class ReadingStatisticsTests: XCTestCase {
    private let bookID = UUID()
    private var calendar: Calendar {
        var value = ReadingDay.calendar
        value.timeZone = TimeZone(secondsFromGMT: 0)!
        return value
    }

    private func instant(_ seconds: Double) -> ReadingClock.Instant {
        .init(date: Date(timeIntervalSince1970: seconds), uptime: seconds, calendar: calendar)
    }

    func testIdleLimitBeforeAndAfterCheckpoint() {
        var clock = ReadingClock(bookID: bookID)
        XCTAssertTrue(clock.interact(at: instant(0)).isEmpty)
        XCTAssertTrue(clock.change(to: .manual, at: instant(10)).isEmpty)
        XCTAssertTrue(clock.interact(at: instant(80)).isEmpty)
        XCTAssertEqual(clock.checkpoint(at: instant(110)).first?.seconds, 100)
        XCTAssertEqual(clock.interact(at: instant(500)).first?.seconds, 270)
        XCTAssertEqual(clock.checkpoint(at: instant(900)).first?.seconds, 300)
        XCTAssertFalse(clock.isCounting)
        XCTAssertTrue(clock.change(to: .manual, at: instant(930)).isEmpty)
        XCTAssertFalse(clock.isCounting, "刷新界面不能重启已超时的计时")
        XCTAssertTrue(clock.interact(at: instant(1000)).isEmpty)
        XCTAssertEqual(clock.change(to: .paused, at: instant(1012)).first?.seconds, 12)
        XCTAssertTrue(clock.change(to: .paused, at: instant(1100)).isEmpty)
    }

    func testAutomaticAndPausedPeriods() {
        var clock = ReadingClock(bookID: bookID)
        _ = clock.change(to: .automatic, at: instant(0))
        XCTAssertEqual(clock.change(to: .manual, at: instant(900)).first?.seconds, 900)
        XCTAssertEqual(clock.change(to: .paused, at: instant(1500)).first?.seconds, 300)
        XCTAssertTrue(clock.change(to: .automatic, at: instant(8500)).isEmpty)
        XCTAssertEqual(clock.change(to: .paused, at: instant(8510)).first?.seconds, 10)
    }

    func testMidnightAndManualClockChanges() {
        var clock = ReadingClock(bookID: bookID)
        _ = clock.change(to: .manual, at: instant(86395))
        let movedForward = ReadingClock.Instant(date: Date(timeIntervalSince1970: 172800), uptime: 86405, calendar: calendar)
        let entries = clock.checkpoint(at: movedForward)
        XCTAssertEqual(entries.map(\.day), [19700101, 19700102])
        XCTAssertEqual(entries.map(\.seconds), [5, 5])
        let movedBack = ReadingClock.Instant(date: Date(timeIntervalSince1970: 10), uptime: 86406.5, calendar: calendar)
        XCTAssertEqual(clock.change(to: .paused, at: movedBack).first?.seconds, 1.5)
    }

    func testIdleDeadlineSplitsAtMidnightWithoutCountingTheGap() {
        var clock = ReadingClock(bookID: bookID)
        _ = clock.change(to: .manual, at: instant(86340))
        let entries = clock.interact(at: instant(90000))
        XCTAssertEqual(entries.map(\.day), [19700101, 19700102])
        XCTAssertEqual(entries.map(\.seconds), [60, 240])
        XCTAssertEqual(clock.change(to: .paused, at: instant(90005)).first?.seconds, 5)
    }

    func testLocalDayWithDaylightSaving() throws {
        var local = calendar
        local.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        let date = try XCTUnwrap(local.date(from: DateComponents(year: 2026, month: 3, day: 8)))
        var clock = ReadingClock(bookID: bookID)
        _ = clock.change(to: .automatic, at: .init(date: date, uptime: 0, calendar: local))
        let end = ReadingClock.Instant(date: date.addingTimeInterval(86400), uptime: 86400, calendar: local)
        let entries = clock.change(to: .paused, at: end)
        XCTAssertEqual(entries.map(\.day), [20260308, 20260309])
        XCTAssertEqual(entries.map(\.seconds), [82800, 3600])
    }

    @MainActor
    func testTimeZoneNotificationSplitsReadingAtChange() async throws {
        var east = calendar
        east.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        let start = try XCTUnwrap(east.date(from: DateComponents(year: 2026, month: 12, day: 21, second: 30)))
        var now = ReadingClock.Instant(date: start, uptime: 0, calendar: east)
        let center = NotificationCenter()
        let repository = StatisticsTestRepository(failFirstWrite: false)
        let store = ReadingStatisticsStore(repository: repository)
        let tracker = ReadingTimeTracker(bookID: bookID, store: store, notificationCenter: center) { now }

        tracker.update(.automatic)
        now = .init(date: start.addingTimeInterval(59), uptime: 59, calendar: calendar)
        center.post(name: .NSSystemTimeZoneDidChange, object: nil)
        now = .init(date: start.addingTimeInterval(60), uptime: 60, calendar: calendar)
        tracker.update(.paused)
        await store.waitForPendingWrites()
        let days = await repository.days
        XCTAssertEqual(days, [20261221: 59, 20261220: 1])
        XCTAssertEqual(days.values.reduce(0, +), 60)
    }

    @MainActor
    func testTimeZoneNotificationsDoNotExtendIdleLimitOrResumeReading() async throws {
        let center = NotificationCenter()
        let repository = StatisticsTestRepository(failFirstWrite: false)
        let store = ReadingStatisticsStore(repository: repository)
        var now = instant(0)
        weak var releasedTracker: ReadingTimeTracker?
        do {
            let tracker = ReadingTimeTracker(bookID: bookID, store: store, notificationCenter: center) { now }
            releasedTracker = tracker
            tracker.update(.manual)
            now = instant(290)
            center.post(name: .NSSystemTimeZoneDidChange, object: nil)
            now = instant(400)
            center.post(name: .NSSystemTimeZoneDidChange, object: nil)
            now = instant(500)
            tracker.update(.paused)
            center.post(name: .NSSystemTimeZoneDidChange, object: nil)
            now = instant(600)
            tracker.update(.automatic)
            now = instant(601)
            tracker.update(.paused)
        }
        XCTAssertNil(releasedTracker)
        let snapshot = try await store.load()
        XCTAssertEqual(snapshot.total, 301)
    }

    func testWeekAndMonthAcrossYearBoundary() throws {
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2027, month: 1, day: 2)))
        let summary = ReadingStatistics(daily: [20261227: 1, 20261228: 2, 20261231: 3, 20270102: 4],
                                        ranking: [], now: date, calendar: calendar)
        XCTAssertEqual(summary.today, 4)
        XCTAssertEqual(summary.week, 9)
        XCTAssertEqual(summary.month, 4)
        XCTAssertEqual(summary.total, 10)
        XCTAssertEqual(summary.dayCount, 4)
        XCTAssertEqual(summary.recentDays(30).count, 30)
        XCTAssertEqual(summary.recentDays(7).map(\.seconds), [1, 2, 0, 0, 3, 0, 4])
        let december = try XCTUnwrap(summary.month(offset: -1))
        XCTAssertEqual(december.days.first?.id, 20261201)
        XCTAssertEqual(december.days.last?.seconds, 3)
        XCTAssertTrue(december.canGoForward)
        XCTAssertFalse(december.canGoBack)
    }

    func testCalendarUsesWholeLocalMonthsAndMondayFirst() throws {
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2024, month: 3, day: 31)))
        let summary = ReadingStatistics(daily: [20240101: 50, 20240229: 1, 20240301: 60, 20240331: 5],
                                        ranking: [], now: date, calendar: calendar)
        let march = try XCTUnwrap(summary.month(offset: 0))
        XCTAssertFalse(march.canGoForward)
        XCTAssertTrue(march.canGoBack)
        XCTAssertEqual(march.days.count, 31)
        XCTAssertEqual(march.leadingSpaces, 4)
        XCTAssertEqual(march.days.filter { $0.seconds > 0 }.count, 2)
        XCTAssertEqual(summary.recentDays(30).filter { $0.seconds > 0 }.count, 1)
        let february = try XCTUnwrap(summary.month(offset: -1))
        XCTAssertEqual(february.days.count, 29)
        XCTAssertEqual(february.days.last?.id, 20240229)
        XCTAssertEqual(february.days.last?.seconds, 1)
        XCTAssertEqual(february.leadingSpaces, 3)
        let january = try XCTUnwrap(summary.month(offset: -2))
        XCTAssertEqual(january.leadingSpaces, 0)
        XCTAssertFalse(january.canGoBack)
    }

    func testCalendarHasSixRowsAndNoFabricatedActivity() throws {
        let date = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 3)))
        let summary = ReadingStatistics(daily: [20261001: 60], ranking: [], now: date, calendar: calendar)
        let november = try XCTUnwrap(summary.month(offset: 0))
        XCTAssertEqual(november.leadingSpaces, 6)
        XCTAssertEqual(november.days.count, 30)
        XCTAssertEqual(november.days.filter { $0.date <= summary.todayStart }.count, 3)
        XCTAssertTrue(november.days.allSatisfy { $0.seconds == 0 })
        XCTAssertEqual(summary.dayCount, 1)
        XCTAssertEqual(summary.recentDays(30).last?.id, 20261103)
        XCTAssertTrue(november.canGoBack)
    }

    @MainActor
    func testClearDiscardsFailedWritesBeforeNewReading() async throws {
        let store = ReadingStatisticsStore(repository: StatisticsTestRepository())
        store.record([ReadingTimeEntry(bookID: bookID, day: 20261220, seconds: 60)])
        try await store.clear()
        store.record([ReadingTimeEntry(bookID: bookID, day: 20261221, seconds: 8)])
        let afterClear = try await store.load()
        XCTAssertEqual(afterClear.total, 8)
        XCTAssertEqual(afterClear.dayCount, 1)
    }

    @MainActor
    func testStoreRetriesAtomicFailureAndOrdersClear() async throws {
        let repository = StatisticsTestRepository()
        let store = ReadingStatisticsStore(repository: repository)
        let entry = ReadingTimeEntry(bookID: bookID, day: 20261221, seconds: 17)
        store.record([entry])
        store.record([entry])
        let snapshot = try await store.load()
        XCTAssertEqual(snapshot.total, 34)
        let successfulBatch = await repository.lastBatch
        XCTAssertEqual(successfulBatch, [ReadingTimeEntry(bookID: bookID, day: entry.day, seconds: 34)])
        store.record([entry])
        try await store.clear()
        let empty = try await store.load()
        XCTAssertEqual(empty.total, 0)
    }
}

private actor StatisticsTestRepository: ReadingStatisticsRepository {
    private var failNext: Bool
    private(set) var lastBatch: [ReadingTimeEntry] = []
    private(set) var days: [Int: TimeInterval] = [:]
    init(failFirstWrite: Bool = true) { failNext = failFirstWrite }
    func addReadingTime(_ entries: [ReadingTimeEntry]) throws {
        if failNext {
            failNext = false
            throw CocoaError(.fileWriteUnknown)
        }
        lastBatch = entries
        for entry in entries { days[entry.day, default: 0] += entry.seconds }
    }
    func fetchReadingStatistics() -> ReadingStatistics { ReadingStatistics(daily: days, ranking: []) }
    func clearReadingStatistics() { days.removeAll() }
}

final class ReadingStatisticsIntegrationTests: ReaderV2TestCase {
    private let bookID = UUID()

    @MainActor
    func testStatisticsAreIndependentFromProgressAndHistory() async throws {
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let draft = ImportedBookDraft(id: bookID, title: "山中小记", author: nil, intro: nil, fileName: "山.txt",
            fileSize: 12, encoding: "utf-8", wordCount: 4, contentHash: UUID().uuidString, chapters: [],
            importedAt: Date(), sourcePath: "Books/\(bookID.uuidString)/content.txt")
        _ = try await repository.insertImportedBook(draft)
        let store = ReadingStatisticsStore(repository: repository)
        let day = ReadingDay.key(Date(), in: ReadingDay.calendar)
        let entry = ReadingTimeEntry(bookID: bookID, day: day, seconds: 37.5)
        store.record([entry])
        store.record([entry])
        let first = try await store.load()
        XCTAssertEqual(first.today, 75)
        XCTAssertEqual(first.dayCount, 1)
        XCTAssertEqual(first.ranking.map(\.title), ["山中小记"])
        XCTAssertEqual(first.ranking.first?.seconds, 75)
        try await repository.clearReadingHistory()
        let afterHistory = try await store.load()
        XCTAssertEqual(afterHistory.total, 75)
        try await repository.deleteBooks(ids: [bookID], scope: .all)
        let afterDelete = try await store.load()
        XCTAssertEqual(afterDelete.total, 75)
        XCTAssertTrue(afterDelete.ranking.isEmpty)
        try await store.clear()
        let afterClear = try await store.load()
        XCTAssertEqual(afterClear.dayCount, 0)
    }

    @MainActor
    func testReaderLifecycleGatesCounting() async throws {
        let database = try AppDatabase.inMemory()
        let (reader, window) = try await makeReadyAutoReadReader(mode: .scroll, databaseOverride: database)
        defer { reader.endSession(); window.isHidden = true; window.rootViewController = nil }
        let store = ReadingStatisticsStore(repository: GRDBLibraryRepository(database: database))
        reader.setStatisticsStore(store)
        try await waitForImportUI { reader.readingTime?.mode == .manual }
        reader.setMenuVisible(true, animated: false)
        XCTAssertEqual(reader.readingTime?.mode, .paused)
        reader.setMenuVisible(false, animated: false)
        reader.requestStartAutoReading()
        try await waitForImportUI { reader.readingTime?.mode == .automatic }
        reader.autoReadController.pauseForPagination()
        XCTAssertEqual(reader.readingTime?.mode, .paused)
        reader.resumeAutoReadAfterPaginationIfPossible()
        XCTAssertEqual(reader.readingTime?.mode, .automatic)
        reader.applicationWillResignActive()
        XCTAssertEqual(reader.readingTime?.mode, .paused)
        reader.applicationDidEnterBackground()
        XCTAssertEqual(reader.readingTime?.mode, .paused)
        reader.applicationDidBecomeActive()
        try await waitForImportUI { reader.readingTime?.mode == .automatic }
        reader.stopAutoReading(animated: false)
        XCTAssertEqual(reader.readingTime?.mode, .manual)
        reader.beginAppearanceTransition(false, animated: false)
        reader.endAppearanceTransition()
        XCTAssertEqual(reader.readingTime?.mode, .paused)
        reader.setStatisticsStore(nil)
        XCTAssertNil(reader.readingTime)
        let before = try await store.load()
        reader.beginAppearanceTransition(true, animated: false)
        reader.endAppearanceTransition()
        reader.endSession()
        let after = try await store.load()
        XCTAssertEqual(before.total, after.total)
    }

    @MainActor
    func testShelfStringsCoverReuseAndSettings() async throws {
        XCTAssertEqual(ReaderSettings.Theme.white.readerV2Title, "默认")
        XCTAssertThrowsError(try BookGroup.validatedName(" 默认书架 "))
        let counts = LibraryCounts(groups: [UUID(): 1])
        XCTAssertEqual(LibraryView.emptyShelfKeys(scope: .ungrouped, counts: counts).title, "library.default.empty.title")
        XCTAssertEqual(LibraryView.emptyShelfKeys(scope: .ungrouped, counts: .init()).title, "library.empty.title")
        XCTAssertEqual(LibraryView.emptyShelfKeys(scope: .group(UUID()), counts: counts).title, "library.group.empty.title")
        let cover = BookCoverView(frame: CGRect(x: 0, y: 0, width: 90, height: 120))
        cover.configure(bookID: bookID, title: "山中小记", fontSize: 32, mode: .landscape)
        let ornament = try XCTUnwrap(cover.subviews.compactMap { $0 as? LandscapeOrnamentView }.first)
        let original = try XCTUnwrap(ornament.artwork)
        let originalLayers = try XCTUnwrap(ornament.layer.sublayers)
        let color = cover.backgroundColor
        cover.configure(bookID: bookID, title: "北岸来信", fontSize: 32, mode: .landscape)
        XCTAssertEqual(ornament.artwork, original)
        XCTAssertEqual(ornament.layer.sublayers, originalLayers)
        XCTAssertEqual(cover.backgroundColor, color)
        XCTAssertEqual(cover.subviews.compactMap { $0 as? UILabel }.first?.text, "北")
        cover.configure(bookID: bookID, title: "书", fontSize: 32, mode: .pastel)
        XCTAssertNil(ornament.superview)
        XCTAssertEqual(cover.backgroundColor, color)
        cover.configure(bookID: bookID, title: "书", fontSize: 32, mode: .classic)
        XCTAssertFalse(cover.subviews.contains { $0 is LandscapeOrnamentView })
        XCTAssertEqual(cover.backgroundColor, .systemGray5)
        XCTAssertEqual(LibrarySettings.default.coverMode, .classic)
        let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
        let settings = LibrarySettings(coverMode: .landscape, recordsReadingTime: false)
        try await repository.saveLibrarySettings(settings)
        let saved = try await repository.fetchLibrarySettings()
        XCTAssertEqual(settings, saved)
    }
}
