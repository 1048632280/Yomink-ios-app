import SwiftUI
import UIKit
import Combine

struct ReadingStatisticsPage: View {
    let store: ReadingStatisticsStore
    @State private var statistics: ReadingStatistics?
    @State private var loadError: String?
    @State private var isBusy = false
    @State private var needsReload = false
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        LibraryGroupedList {
            if let loadError {
                Section {
                    Text("statistics.loadError").font(.headline)
                    Text(verbatim: loadError).foregroundColor(.secondary)
                    Button("common.retry") { Task { await load() } }.disabled(isBusy)
                }
            } else if let statistics {
                if statistics.dayCount == 0 {
                    Section {
                        VStack(spacing: 8) {
                            Image(systemName: "chart.bar").font(.largeTitle).foregroundColor(.secondary)
                            Text("statistics.empty").font(.headline)
                            Text("statistics.empty.notes").font(.subheadline).foregroundColor(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .padding(.vertical, 24)
                        .frame(maxWidth: .infinity)
                    }
                } else {
                    Section {
                        ReadingOverview(stats: statistics)
                            .padding(.vertical, 6)
                            .libraryGroupedRow()
                    }
                    Section("statistics.records") {
                        ReadingRecordsView(stats: statistics)
                            .id(statistics.todayStart)
                            .padding(.vertical, 6)
                            .libraryGroupedRow()
                    }
                    if !statistics.ranking.isEmpty { ranking(statistics.ranking) }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("statistics.title")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            if isBusy { needsReload = true }
            else { Task { await load() } }
        }
    }

    private func ranking(_ books: [ReadingStatistics.RankedBook]) -> some View {
        Section("statistics.ranking") {
            ForEach(books.indices, id: \.self) { index in
                let book = books[index]
                HStack(spacing: 10) {
                    Text(verbatim: "\(index + 1)").font(.subheadline.monospacedDigit()).foregroundColor(.secondary)
                    BookCoverPlaceholder(bookID: book.id, title: book.title, initialFontSize: 17)
                        .frame(width: 33, height: 44)
                    let duration = Text(verbatim: durationText(book.seconds))
                        .font(.subheadline.monospacedDigit()).foregroundColor(.secondary)
                    if sizeCategory.isAccessibilityCategory {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: book.title)
                            duration
                        }
                    } else {
                        Text(verbatim: book.title).lineLimit(2)
                        Spacer(minLength: 0)
                        duration.lineLimit(1).minimumScaleFactor(0.75).layoutPriority(1)
                    }
                }
                .accessibilityElement(children: .combine)
                .libraryGroupedRow()
            }
        }
    }

    @MainActor private func load() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        repeat {
            needsReload = false
            do {
                let result = try await store.load()
                guard !needsReload else { continue }
                statistics = result
                loadError = nil
            } catch is CancellationError {
            } catch {
                if !needsReload { loadError = error.localizedDescription }
            }
        } while needsReload
    }
}

private struct ReadingOverview: View {
    let stats: ReadingStatistics

    var body: some View {
        VStack(spacing: 14) {
            // 两列最小宽度都为零，分隔线叠在中点，不参与两侧宽度分配。
            HStack(spacing: 0) {
                primary("statistics.total", icon: "book", value: duration(stats.total))
                primary("statistics.days", icon: "calendar", value: number(stats.dayCount, unit: "statistics.dayUnit"))
            }
            .overlay(Rectangle().fill(Color(uiColor: .separator)).frame(width: 0.5))
            Divider()
            HStack(spacing: 0) {
                summary("statistics.today", stats.today)
                summary("statistics.week", stats.week)
                summary("statistics.month", stats.month)
            }
        }
        .monospacedDigit()
    }

    private func primary(_ title: LocalizedStringKey, icon: String, value: Text) -> some View {
        VStack(spacing: 7) {
            Label(title, systemImage: icon)
                .font(.subheadline).foregroundColor(.secondary)
            value.font(.title.weight(.semibold)).foregroundColor(.accentColor)
        }
        .padding(.horizontal, 4)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
        .frame(minWidth: 0, maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func summary(_ title: LocalizedStringKey, _ seconds: TimeInterval) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.footnote).foregroundColor(.secondary)
            duration(seconds).font(.headline)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(minWidth: 0, maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private func number(_ value: Int, unit: LocalizedStringKey) -> Text {
        Text(verbatim: "\(value)") + Text(unit).font(.caption).foregroundColor(.secondary)
    }

    private func duration(_ seconds: TimeInterval) -> Text {
        let whole = Int(seconds)
        if whole == 0 && seconds > 0 { return Text("statistics.underSecond") }
        if whole < 60 { return number(whole, unit: "statistics.secondUnit") }
        let minutes = number(whole / 60 % 60, unit: "statistics.minuteUnit")
        if whole < 3600 { return minutes }
        return number(whole / 3600, unit: "statistics.hourUnit") + minutes
    }
}

private struct ReadingRecordsView: View {
    let stats: ReadingStatistics
    @State private var range = 0
    @State private var monthOffset = 0
    @State private var selectedID: Int?
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        VStack(spacing: 10) {
            Picker("statistics.records", selection: $range) {
                Text("statistics.calendar").tag(0)
                Text("statistics.seven").tag(7)
                Text("statistics.thirty").tag(30)
            }
            .pickerStyle(.segmented)
            .onChange(of: range) { _ in
                selectedID = nil
                monthOffset = 0
            }

            if range == 0, let month = stats.month(offset: monthOffset) {
                monthHeader(month)
                records(month.days, leadingSpaces: month.leadingSpaces)
            } else if range > 0 {
                records(stats.recentDays(range), leadingSpaces: nil)
            }
        }
        .monospacedDigit()
        .environment(\.calendar, stats.calendar)
    }

    private func monthHeader(_ month: ReadingStatistics.Month) -> some View {
        HStack(spacing: 0) {
            Button {
                monthOffset -= 1
                selectedID = nil
            } label: {
                Image(systemName: "chevron.left").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(Text("statistics.previousMonth"))
            .disabled(!month.canGoBack)
            Text(month.start, format: .dateTime.year().month(.wide))
                .font(.headline)
                .lineLimit(1).minimumScaleFactor(0.65)
                .frame(minWidth: 0, maxWidth: .infinity)
            Button {
                monthOffset += 1
                selectedID = nil
            } label: {
                Image(systemName: "chevron.right").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(Text("statistics.nextMonth"))
            .disabled(!month.canGoForward)
        }
        .buttonStyle(.borderless)
    }

    @ViewBuilder
    private func records(_ days: [ReadingStatistics.Day], leadingSpaces: Int?) -> some View {
        let selected = days.first { $0.id == selectedID }
            ?? days.first { $0.date == stats.todayStart }
            ?? days.last { $0.seconds > 0 }
            ?? days.last
        if let selected {
            if let leadingSpaces {
                calendarGrid(days, leadingSpaces: leadingSpaces, selected: selected)
            } else {
                ReadingBars(days: days, selected: selected, selectedID: $selectedID)
            }
            Divider()
            footer(selected, count: days.filter { $0.seconds > 0 }.count)
        }
    }

    private func calendarGrid(_ days: [ReadingStatistics.Day], leadingSpaces: Int,
                              selected: ReadingStatistics.Day) -> some View {
        let symbols = stats.calendar.veryShortStandaloneWeekdaySymbols
        let maximum = max(days.map(\.seconds).max() ?? 0, 1)
        let rows = (days.count + leadingSpaces + 6) / 7
        // 月历最多六周，一次排完所有格子，避免列表滚动时懒加载网格反复修正行高。
        return VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<7, id: \.self) { column in
                    Text(verbatim: symbols[(stats.calendar.firstWeekday - 1 + column) % 7])
                        .font(.caption).foregroundColor(.secondary)
                        .frame(minWidth: 0, maxWidth: .infinity)
                }
            }
            .frame(height: 24)
            .accessibilityHidden(true)
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: 0) {
                    ForEach(0..<7, id: \.self) { column in
                        let index = row * 7 + column - leadingSpaces
                        if days.indices.contains(index) {
                            let day = days[index]
                            calendarDay(day, isSelected: selected.id == day.id, maximum: maximum)
                        } else {
                            Color.clear.accessibilityHidden(true)
                        }
                    }
                }
                .frame(height: 216 / CGFloat(rows))
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    private func calendarDay(_ day: ReadingStatistics.Day, isSelected: Bool, maximum: TimeInterval) -> some View {
        let highlighted = isSelected && day.seconds > 0
        let future = day.date > stats.todayStart
        let opacity = day.seconds > 0 ? 0.10 + 0.23 * day.seconds / maximum : 0
        return Button {
            selectedID = day.id
        } label: {
            Text(verbatim: "\(day.id % 100)")
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .foregroundColor(highlighted ? Color(uiColor: .systemBackground) : .primary)
                .lineLimit(1).minimumScaleFactor(0.6)
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color.accentColor.opacity(highlighted ? 1 : opacity)))
                .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: isSelected ? 1.5 : 0))
                .opacity(future ? 0.3 : 1)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(future)
        .accessibilityHidden(future)
        .accessibilityLabel(Text(day.date, format: .dateTime.month().day().weekday()))
        .accessibilityValue(Text(verbatim: durationText(day.seconds)))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func footer(_ day: ReadingStatistics.Day, count: Int) -> some View {
        let date = Text(day.date, format: .dateTime.month(.defaultDigits).day().weekday(.abbreviated))
        let duration = Text(verbatim: durationText(day.seconds)).fontWeight(.semibold).foregroundColor(.accentColor)
        let days = Text(verbatim: String(format: NSLocalizedString("statistics.dayCount", comment: ""), count))
        return Group {
            if sizeCategory.isAccessibilityCategory {
                VStack(spacing: 4) {
                    date
                    duration
                    days
                }
                .frame(maxWidth: .infinity)
            } else {
                // 每段独占固定比例的空间，切换日期时数字增减不挤动相邻字段。
                HStack(spacing: 0) {
                    date.frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    duration.frame(minWidth: 0, maxWidth: .infinity)
                    days.frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            }
        }
        .font(.footnote)
        .foregroundColor(.secondary)
        .accessibilityElement(children: .combine)
    }
}

private struct ReadingBars: View {
    let days: [ReadingStatistics.Day]
    let selected: ReadingStatistics.Day
    @Binding var selectedID: Int?

    var body: some View {
        VStack(spacing: 8) {
            bars
                .frame(height: 214)
            HStack(spacing: 0) {
                if days.count == 7 {
                    ForEach(days) { day in
                        Text(day.date, format: .dateTime.weekday(.abbreviated))
                            .frame(minWidth: 0, maxWidth: .infinity)
                            .foregroundColor(day.id == selected.id ? .accentColor : .secondary)
                    }
                } else if let first = days.first, let last = days.last {
                    Text(first.date, format: .dateTime.month().day())
                    Spacer()
                    Text(last.date, format: .dateTime.month().day())
                }
            }
            .font(.caption).foregroundColor(.secondary)
            .lineLimit(1).minimumScaleFactor(0.6)
            .frame(height: 24)
        }
        .padding(.vertical, 24)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("statistics.records"))
        .accessibilityValue(Text(selected.date, format: .dateTime.month().day()) + Text(verbatim: "，" + durationText(selected.seconds)))
        .accessibilityAdjustableAction { direction in
            guard let index = days.firstIndex(where: { $0.id == selected.id }) else { return }
            switch direction {
            case .increment: selectedID = days[min(days.count - 1, index + 1)].id
            case .decrement: selectedID = days[max(0, index - 1)].id
            @unknown default: break
            }
        }
    }

    private var bars: some View {
        let maximum = max(days.map(\.seconds).max() ?? 0, 1)
        return GeometryReader { proxy in
            let step = proxy.size.width / CGFloat(days.count)
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(days) { day in
                    let isSelected = day.id == selected.id
                    let height = CGFloat(day.seconds / maximum) * (proxy.size.height - 12)
                    VStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(isSelected ? Color.accentColor : Color.accentColor.opacity(0.5))
                            .frame(width: min(24, step * 0.63), height: day.seconds > 0 ? max(1, height) : 0)
                        Circle().fill(isSelected ? Color.accentColor : Color(uiColor: .systemGray4))
                            .frame(width: 6, height: 6).scaleEffect(isSelected ? 1 : 0.5)
                    }
                    .frame(width: step)
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard step > 0, abs(value.translation.height) <= max(8, abs(value.translation.width)) else { return }
                let index = min(days.count - 1, max(0, Int(value.location.x / step)))
                if days[index].id != selected.id { selectedID = days[index].id }
            })
        }
    }
}

private func durationText(_ seconds: TimeInterval) -> String {
    let value = Int(seconds)
    if value >= 3600 {
        return String(format: NSLocalizedString("statistics.hours", comment: ""), value / 3600, value / 60 % 60)
    }
    if value >= 60 {
        return String(format: NSLocalizedString("statistics.minutes", comment: ""), value / 60, value % 60)
    }
    if value == 0 && seconds > 0 { return NSLocalizedString("statistics.underSecond", comment: "") }
    return String(format: NSLocalizedString("statistics.seconds", comment: ""), value)
}
