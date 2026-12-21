import SwiftUI
import UIKit
import Combine

struct ReadingStatisticsPage: View {
    let store: ReadingStatisticsStore
    @Binding var isEnabled: Bool
    @State private var statistics: ReadingStatistics?
    @State private var loadError: String?
    @State private var clearError: String?
    @State private var confirmsClear = false
    @State private var isBusy = false
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        LibraryGroupedList {
            Section {
                Toggle("statistics.enabled", isOn: $isEnabled)
            } footer: {
                Text("statistics.notes")
            }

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
                    overview(statistics)
                    Section("statistics.trend") {
                        ReadingTrendView(days: statistics.recent)
                            .padding(.vertical, 6)
                    }
                    if !statistics.ranking.isEmpty { ranking(statistics.ranking) }
                    Section {
                        Button("statistics.clear", role: .destructive) { confirmsClear = true }
                            .disabled(isBusy)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("statistics.title")
        .navigationBarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            Task { await load() }
        }
        .alert("statistics.clear.confirm", isPresented: $confirmsClear) {
            Button("statistics.clear", role: .destructive) { Task { await clear() } }
            Button("common.cancel", role: .cancel) {}
        } message: { Text("statistics.clear.message") }
        .alert("statistics.clearError", isPresented: Binding(get: { clearError != nil }, set: { if !$0 { clearError = nil } })) {
            Button("common.ok") {}
        } message: { Text(verbatim: clearError ?? "") }
    }

    private func overview(_ stats: ReadingStatistics) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Text("statistics.today").font(.subheadline).foregroundColor(.secondary)
                Text(verbatim: durationText(stats.today))
                    .font(.title.weight(.semibold)).monospacedDigit().foregroundColor(.accentColor)
            }
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
            summaryRow("statistics.week", durationText(stats.week))
            summaryRow("statistics.month", durationText(stats.month))
            summaryRow("statistics.total", durationText(stats.total))
            summaryRow("statistics.days", String(format: NSLocalizedString("statistics.dayCount", comment: ""), stats.dayCount))
        }
    }

    private func summaryRow(_ label: LocalizedStringKey, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
            Spacer()
            Text(verbatim: value).monospacedDigit().foregroundColor(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private func ranking(_ books: [ReadingStatistics.RankedBook]) -> some View {
        Section {
            ForEach(books.indices, id: \.self) { index in
                let book = books[index]
                HStack(spacing: 10) {
                    Text(verbatim: "\(index + 1)").font(.subheadline.monospacedDigit()).foregroundColor(.secondary)
                    BookCoverPlaceholder(bookID: book.id, title: book.title, initialFontSize: 17)
                        .frame(width: 33, height: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: book.title).lineLimit(sizeCategory.isAccessibilityCategory ? nil : 2)
                        Text(verbatim: durationText(book.seconds)).font(.subheadline.monospacedDigit()).foregroundColor(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        } header: {
            Text("statistics.ranking")
        } footer: {
            Text("statistics.ranking.notes")
        }
    }

    @MainActor private func load() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            statistics = try await store.load()
            loadError = nil
        } catch {
            loadError = error.localizedDescription
        }
    }

    @MainActor private func clear() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            try await store.clear()
            statistics = ReadingStatistics(daily: [:], ranking: [])
        } catch {
            clearError = error.localizedDescription
        }
    }
}

private struct ReadingTrendView: View {
    let days: [ReadingStatistics.Day]
    @State private var range = 7
    @State private var daysAgo = 0
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        let visible = Array(days.suffix(range))
        let selected = visible.dropLast(daysAgo).last ?? visible.last
        VStack(spacing: 14) {
            Picker("statistics.trend", selection: $range) {
                Text("statistics.seven").tag(7)
                Text("statistics.thirty").tag(30)
            }
            .pickerStyle(.segmented)
            .onChange(of: range) { _ in daysAgo = 0 }

            if let selected, let first = visible.first, let last = visible.last {
                Group {
                    if sizeCategory.isAccessibilityCategory {
                        VStack(spacing: 4) {
                            Text(selected.date, format: .dateTime.month().day())
                            Text(verbatim: durationText(selected.seconds)).monospacedDigit()
                        }
                    } else {
                        HStack {
                            Text(selected.date, format: .dateTime.month().day())
                            Spacer()
                            Text(verbatim: durationText(selected.seconds)).monospacedDigit()
                        }
                    }
                }
                .font(.subheadline)
                .accessibilityHidden(true)

                bars(visible, selected: selected)
                    .frame(height: 124)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("statistics.trend"))
                    .accessibilityValue(Text(selected.date, format: .dateTime.month().day()) + Text(verbatim: "，" + durationText(selected.seconds)))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: daysAgo = max(0, daysAgo - 1)
                        case .decrement: daysAgo = min(visible.count - 1, daysAgo + 1)
                        @unknown default: break
                        }
                    }
                HStack {
                    Text(first.date, format: .dateTime.month().day())
                    Spacer()
                    Text(last.date, format: .dateTime.month().day())
                }
                .font(.caption).foregroundColor(.secondary)
            }
        }
    }

    private func bars(_ visible: [ReadingStatistics.Day], selected: ReadingStatistics.Day) -> some View {
        let maximum = max(visible.map(\.seconds).max() ?? 0, 1)
        return GeometryReader { proxy in
            let step = proxy.size.width / CGFloat(visible.count)
            HStack(alignment: .bottom, spacing: 0) {
                ForEach(visible) { day in
                    let isSelected = day.id == selected.id
                    let height = CGFloat(day.seconds / maximum) * (proxy.size.height - 12)
                    VStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(isSelected ? Color.accentColor : Color.accentColor.opacity(0.5))
                            .frame(width: min(24, step * 0.63), height: day.seconds > 0 ? max(1, height) : 0)
                        Circle().fill(isSelected ? Color.accentColor : Color(uiColor: .systemGray4))
                            .frame(width: isSelected ? 6 : 3, height: 6)
                    }
                    .frame(width: step)
                }
            }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard step > 0, abs(value.translation.height) <= max(8, abs(value.translation.width)) else { return }
                let index = min(visible.count - 1, max(0, Int(value.location.x / step)))
                daysAgo = visible.count - 1 - index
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
