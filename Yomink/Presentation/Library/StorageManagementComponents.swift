import Foundation
import SwiftUI
import UIKit

struct StorageUsageChartCard: View {
    let snapshot: StorageUsageSnapshot
    var isPlaceholder = false
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if sizeCategory.isAccessibilityCategory {
                total
                chart
                legend
            } else {
                HStack(spacing: 18) {
                    chart.overlay { total.padding(.horizontal, 12) }
                    legend
                }
            }
        }
        .libraryCardStyle()
    }

    private var chart: some View {
        StorageDonutChart(categories: snapshot.categories)
            .frame(width: 132, height: 132)
            .accessibilityHidden(true)
    }

    private var total: some View {
        VStack(alignment: sizeCategory.isAccessibilityCategory ? .leading : .center, spacing: 3) {
            Text(isPlaceholder ? "—" : StorageByteCountFormatter.string(from: snapshot.totalBytes))
                .font(sizeCategory.isAccessibilityCategory ? .title2.weight(.semibold) : .system(size: 20, weight: .semibold))
                .foregroundColor(.primary)
                .minimumScaleFactor(0.64)
                .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 1)

            Text("storage.total")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var legend: some View {
        VStack(spacing: 8) {
            ForEach(snapshot.categories) { category in
                StorageLegendRow(category: category, isPlaceholder: isPlaceholder)
            }
        }
    }
}

private struct StorageDonutChart: View {
    let categories: [StorageUsageCategory]

    private var visibleCategories: [StorageUsageCategory] {
        categories.filter { $0.bytes > 0 }
    }

    private var totalBytes: Int64 {
        categories.reduce(Int64(0)) { $0 + $1.bytes }
    }

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color(.systemGray5), lineWidth: 18)

            if totalBytes > 0 {
                ForEach(chartSlices) { slice in
                    Circle()
                        .trim(from: CGFloat(slice.start), to: CGFloat(slice.end))
                        .stroke(
                            slice.category.kind.color,
                            style: StrokeStyle(lineWidth: 18, lineCap: .butt)
                        )
                        .rotationEffect(.degrees(-90))
                }
            }
        }
    }

    private var chartSlices: [StorageDonutSlice] {
        guard totalBytes > 0 else {
            return []
        }

        var start = 0.0
        return visibleCategories.map { category in
            let fraction = Double(category.bytes) / Double(totalBytes)
            let slice = StorageDonutSlice(
                category: category,
                start: start,
                end: min(start + fraction, 1)
            )
            start += fraction
            return slice
        }
    }
}

private struct StorageLegendRow: View {
    let category: StorageUsageCategory
    var isPlaceholder = false
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        if sizeCategory.isAccessibilityCategory {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    marker
                    title
                }
                value
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
        } else {
            HStack(spacing: 8) {
                marker
                title.lineLimit(1)
                Spacer(minLength: 8)
                value.lineLimit(1)
            }
        }
    }

    private var marker: some View {
        Circle().fill(category.kind.color).frame(width: 9, height: 9)
    }

    private var title: some View {
        Text(category.kind.titleKey).font(.subheadline).foregroundColor(.primary)
    }

    private var value: some View {
        Text(verbatim: isPlaceholder ? "—" : StorageByteCountFormatter.string(from: category.bytes))
            .font(.subheadline.monospacedDigit()).foregroundColor(.secondary)
    }
}

struct StorageDashboardCard: View {
    let snapshot: StorageUsageSnapshot
    var isPlaceholder = false
    @Environment(\.sizeCategory) private var sizeCategory

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if sizeCategory.isAccessibilityCategory {
                VStack(spacing: 12) { metrics }
            } else {
                HStack(spacing: 12) { metrics }
            }
        }
        .libraryCardStyle()
    }

    @ViewBuilder private var metrics: some View {
        StorageMetricTile(title: "storage.dashboard.books", value: isPlaceholder ? "—" : "\(snapshot.bookCount)")
        StorageMetricTile(title: "storage.dashboard.total", value: isPlaceholder ? "—" : StorageByteCountFormatter.string(from: snapshot.totalBytes))
    }
}

private struct StorageMetricTile: View {
    let title: LocalizedStringKey
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)

            Text(verbatim: value)
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(.primary)
                .minimumScaleFactor(0.75)
                .lineLimit(1)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
        .background(LibraryPageStyle.background)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct StorageBookManagementCard: View {
    @Environment(\.sizeCategory) private var sizeCategory
    let repository: any LibraryRepository
    let fileStore: AppFileStore
    let snapshot: StorageUsageSnapshot?
    var isLoading = false
    var errorMessage: String? = nil
    var onRetry: () -> Void = {}
    private var books: [StorageBookUsage] { snapshot?.books ?? [] }
    private var groups: [BookGroup] { snapshot?.groups ?? [] }
    @Binding var sort: StorageBookSort
    @Binding var filter: StorageBookFilter
    @State private var selectedBook: StorageBookUsage?
    let onOpenBook: (Book) -> Void
    let onDeleteBook: (Book) async throws -> Void

    private var displayedSnapshot: StorageUsageSnapshot {
        snapshot ?? StorageUsageSnapshot(categories: [
            .init(kind: .txt, bytes: 0), .init(kind: .database, bytes: 0),
            .init(kind: .temporaryExport, bytes: 0), .init(kind: .indexCache, bytes: 0), .init(kind: .other, bytes: 0)
        ], books: [], groups: [])
    }

    private var visibleBooks: [StorageBookUsage] {
        let now = Date()
        return books
            .filter { filter.includes($0, groups: groups, now: now) }
            .sorted { sort.areInIncreasingOrder($0, $1) }
    }

    var body: some View {
        let visibleBooks = self.visibleBooks
        LibraryGroupedList {
            // 管理页三块区域从首帧就存在，扫描只填充各区数据，不再替换整页。
            Section("storage.usage.title") {
                StorageUsageChartCard(snapshot: displayedSnapshot, isPlaceholder: snapshot == nil)
                    .overlay(alignment: .topTrailing) {
                        if snapshot == nil, isLoading {
                            ProgressView().padding(12).accessibilityLabel(Text("storage.loading"))
                        }
                    }
                    .listRowInsets(EdgeInsets())
                    .libraryGroupedRow()
            }
            Section("storage.dashboard.title") {
                StorageDashboardCard(snapshot: displayedSnapshot, isPlaceholder: snapshot == nil)
                    .listRowInsets(EdgeInsets())
                    .libraryGroupedRow()
            }
            Section("storage.books.title") {
                VStack(alignment: .leading, spacing: 12) {
                    if sizeCategory.isAccessibilityCategory {
                        VStack(spacing: 10) { selectors }
                    } else { HStack(spacing: 10) { selectors } }
                }
                .disabled(snapshot == nil)
                .padding(.vertical, LibraryPageStyle.cardInset)
                .listRowSeparator(.hidden)
                .libraryGroupedRow()
                if snapshot == nil {
                    VStack(spacing: 12) {
                        if isLoading {
                            ProgressView()
                            Text("storage.loading").foregroundColor(.secondary)
                        } else if let errorMessage {
                            Text(verbatim: errorMessage).foregroundColor(.secondary)
                            Button("bootstrap.retry", action: onRetry).buttonStyle(.borderedProminent)
                        }
                    }
                    .font(.subheadline)
                    .frame(maxWidth: .infinity, minHeight: 86)
                    .listRowSeparator(.hidden)
                    .libraryGroupedRow()
                } else if visibleBooks.isEmpty {
                    Text("storage.books.empty")
                        .font(.subheadline).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 86)
                        .listRowSeparator(.hidden)
                        .libraryGroupedRow()
                } else {
                    ForEach(visibleBooks) { book in
                        Button { selectedBook = book } label: {
                            HStack {
                                StorageBookUsageRow(book: book)
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundColor(Color(uiColor: .tertiaryLabel))
                            }
                        }
                        .buttonStyle(.plain)
                        .libraryGroupedRow()
                    }
                }
            }
        }
        .transaction { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
        .background {
            NavigationLink(isActive: Binding(get: { selectedBook != nil }, set: { if !$0 { selectedBook = nil } })) {
                if let selectedBook {
                    StorageBookDetailPage(repository: repository, fileStore: fileStore,
                        bookUsage: selectedBook, groups: groups, onOpenBook: onOpenBook, onDeleteBook: onDeleteBook)
                }
            } label: { EmptyView() }
        }
    }

    @ViewBuilder private var selectors: some View {
        StorageSortMenu(sort: $sort)
        StorageFilterMenu(filter: $filter, groups: groups)
    }
}

private struct StorageSortMenu: View {
    @Binding var sort: StorageBookSort

    var body: some View {
        Menu {
            ForEach(StorageBookSort.allCases, id: \.self) { option in
                Button {
                    sort = option
                } label: {
                    if sort == option {
                        Label(option.titleKey, systemImage: "checkmark")
                    } else {
                        Text(option.titleKey)
                    }
                }
            }
        } label: {
            StorageSelectorLabel(
                title: "storage.sort.title",
                value: sort.titleKey,
                systemImage: "arrow.up.arrow.down"
            )
        }
        .buttonStyle(.plain)
    }
}

private struct StorageFilterMenu: View {
    @Binding var filter: StorageBookFilter
    let groups: [BookGroup]

    var body: some View {
        Menu {
            Button {
                filter = .all
            } label: {
                if filter == .all {
                    Label("storage.filter.all", systemImage: "checkmark")
                } else {
                    Text("storage.filter.all")
                }
            }

            Button {
                filter = .ungrouped
            } label: {
                if filter == .ungrouped {
                    Label("sidebar.ungrouped", systemImage: "checkmark")
                } else {
                    Text("sidebar.ungrouped")
                }
            }

            ForEach(groups) { group in
                Button {
                    filter = .group(group.id)
                } label: {
                    if filter == .group(group.id) {
                        Label {
                            Text(verbatim: group.name)
                        } icon: {
                            Image(systemName: "checkmark")
                        }
                    } else {
                        Text(verbatim: group.name)
                    }
                }
            }

            Button {
                filter = .unread
            } label: {
                if filter == .unread {
                    Label("storage.filter.unread", systemImage: "checkmark")
                } else {
                    Text("storage.filter.unread")
                }
            }

            Button {
                filter = .longUnread
            } label: {
                if filter == .longUnread {
                    Label("storage.filter.longUnread", systemImage: "checkmark")
                } else {
                    Text("storage.filter.longUnread")
                }
            }
        } label: {
            StorageSelectorLabel(
                title: "storage.filter.title",
                value: filter.title(groups: groups),
                systemImage: "line.3.horizontal.decrease.circle"
            )
        }
        .buttonStyle(.plain)
    }
}

private struct StorageSelectorLabel: View {
    @Environment(\.sizeCategory) private var sizeCategory
    let title: LocalizedStringKey
    let value: Text
    let systemImage: String

    init(
        title: LocalizedStringKey,
        value: LocalizedStringKey,
        systemImage: String
    ) {
        self.title = title
        self.value = Text(value)
        self.systemImage = systemImage
    }

    init(
        title: LocalizedStringKey,
        value: String,
        systemImage: String
    ) {
        self.title = title
        self.value = Text(verbatim: value)
        self.systemImage = systemImage
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.accentColor)

            value
                .font(.subheadline.weight(.medium))
                .foregroundColor(.primary)
                .lineLimit(sizeCategory.isAccessibilityCategory ? nil : 1)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Image(systemName: "chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundColor(Color(.tertiaryLabel))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: LibraryPageStyle.rowHeight, alignment: .leading)
        .background(LibraryPageStyle.background)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(title) + Text("，") + value)
    }
}

private struct StorageBookUsageRow: View {
    let book: StorageBookUsage

    var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: displayTitle)
                .font(.body)
                .foregroundColor(.primary)
                .lineLimit(1)

            Spacer(minLength: 12)

            Text(verbatim: StorageByteCountFormatter.string(from: book.bytes))
                .font(.body.monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var displayTitle: String {
        let trimmed = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : trimmed
    }
}

private struct StorageBookDetailPage: View {
    @Environment(\.dismiss) private var dismiss

    let repository: any LibraryRepository
    let fileStore: AppFileStore
    let bookUsage: StorageBookUsage
    let groups: [BookGroup]
    let onOpenBook: (Book) -> Void
    let onDeleteBook: (Book) async throws -> Void

    @State private var tags: [BookTag] = []
    @State private var activeAlert: StorageBookDetailAlert?
    @State private var isExporting = false
    @State private var isDeleting = false
    @State private var exportTask: Task<Void, Never>?
    @State private var exportPayload: ExportPayload?
    @State private var pendingExport: ExportPayload?

    private var isBusy: Bool { isExporting || isDeleting || exportPayload != nil }

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 16) {
                    detailCard
                    actionCard
                }
                .padding(.horizontal, LibraryPageStyle.horizontalInset)
                .padding(.vertical, LibraryPageStyle.topInset)
            }
            .disabled(isBusy)
            if isExporting || isDeleting {
                ProgressView(LocalizedStringKey(isDeleting ? "storage.book.deleting" : "storage.book.exporting"))
                    .padding(20).background(.regularMaterial).cornerRadius(10)
            }
        }
        .navigationBarBackButtonHidden(isDeleting)
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("storage.book.detail.title")
        .task(id: bookUsage.id) {
            await reloadTags()
        }
        .sheet(item: $exportPayload, onDismiss: cleanupExport) { payload in
            ActivityPresenter(activityItems: payload.urls.map { $0 as Any }, onComplete: { cleanupExport(payload) })
        }
        .onDisappear { exportTask?.cancel() }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .deleteConfirmation:
                return Alert(title: Text("storage.book.delete.title"), message: Text("storage.book.delete.message"),
                    primaryButton: .destructive(Text("storage.book.delete.action")) { deleteBook() },
                    secondaryButton: .cancel(Text("common.cancel")))
            case let .error(title, message):
                return Alert(title: Text(title), message: Text(verbatim: message), dismissButton: .default(Text("common.ok")))
            }
        }
    }

    private var detailCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(displayTitle)
                .font(.footnote)
                .foregroundColor(.secondary)
                .lineLimit(2)
                .padding(.horizontal, LibraryPageStyle.cardInset)

            metadataCard
        }
    }

    private var metadataCard: some View {
        VStack(spacing: 0) {
            StorageBookDetailRow(
                title: "storage.book.size",
                value: StorageByteCountFormatter.string(from: bookUsage.bytes)
            )
            SettingsPageStyle.separator

            StorageBookDetailRow(
                title: "storage.book.importedAt",
                value: StorageDateFormatter.string(from: bookUsage.importedAt)
            )
            SettingsPageStyle.separator

            StorageBookDetailRow(
                title: "storage.book.lastReadAt",
                value: bookUsage.lastReadAt.map { StorageDateFormatter.string(from: $0) }
                    ?? NSLocalizedString("storage.book.neverRead", comment: "")
            )
            SettingsPageStyle.separator

            StorageBookDetailRow(
                title: "storage.book.progress",
                value: ReadingProgressFormatter.percentString(from: bookUsage.progressPercentage)
            )
            SettingsPageStyle.separator

            StorageBookDetailRow(
                title: "storage.book.group",
                value: groupName
            )
            SettingsPageStyle.separator

            StorageBookTagsDisplayRow(tags: tags)
        }
        .libraryCardStyle()
    }

    private var actionCard: some View {
        VStack(spacing: 0) {
            Button {
                onOpenBook(bookUsage.book)
            } label: {
                StorageBookActionRow(
                    title: "storage.book.action.read",
                    systemImage: "book",
                    tint: .accentColor
                )
            }
            .buttonStyle(.plain)

            SettingsPageStyle.separator

            Button {
                exportBook()
            } label: {
                StorageBookActionRow(
                    title: "storage.book.action.export",
                    systemImage: "square.and.arrow.up",
                    tint: .accentColor
                )
            }
            .buttonStyle(.plain)

            SettingsPageStyle.separator

            Button(role: .destructive) {
                guard !isBusy else { return }
                activeAlert = .deleteConfirmation
            } label: {
                StorageBookActionRow(
                    title: "storage.book.action.delete",
                    systemImage: "trash",
                    tint: .red
                )
            }
            .buttonStyle(.plain)
        }
        .background(LibraryPageStyle.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var displayTitle: String {
        let trimmed = bookUsage.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : trimmed
    }

    private var groupName: String {
        guard let groupID = bookUsage.groupID else {
            return NSLocalizedString("sidebar.ungrouped", comment: "")
        }
        return groups.first { $0.id == groupID }?.name
            ?? NSLocalizedString("sidebar.untitledGroup", comment: "")
    }

    private func exportBook() {
        guard !isBusy else { return }
        isExporting = true
        exportTask = Task { @MainActor in
            defer { isExporting = false; exportTask = nil }
            do {
                let files = try await BookExportService.prepareExport(for: [bookUsage.book], fileStore: fileStore)
                let payload = ExportPayload(urls: files.urls, directoryURL: files.directoryURL)
                try Task.checkCancellation()
                guard !files.urls.isEmpty else { payload.cleanup(); return }
                pendingExport = payload
                exportPayload = payload
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                activeAlert = .error("library.export.error.title", error.localizedDescription)
            }
        }
    }

    private func cleanupExport() {
        if let payload = pendingExport { cleanupExport(payload) }
    }

    private func cleanupExport(_ payload: ExportPayload) {
        payload.cleanup()
        if pendingExport?.id == payload.id { pendingExport = nil }
    }

    private func deleteBook() {
        guard !isBusy else { return }
        isDeleting = true
        Task { @MainActor in
            defer { isDeleting = false }
            do {
                try await onDeleteBook(bookUsage.book)
                dismiss()
            } catch is CancellationError {
            } catch {
                activeAlert = .error("library.delete.error.title", error.localizedDescription)
            }
        }
    }

    @MainActor
    private func reloadTags() async {
        do {
            let fetchedTags = try await repository.fetchTags(bookID: bookUsage.id)
            try Task.checkCancellation()
            tags = fetchedTags
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            activeAlert = .error("tags.error.title", error.localizedDescription)
        }
    }
}

private struct StorageBookDetailRow: View {
    let title: LocalizedStringKey
    let value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .font(.body)
                .foregroundColor(.secondary)

            Spacer(minLength: 16)

            Text(verbatim: value)
                .font(.body)
                .foregroundColor(.primary)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
        .padding(.vertical, 11)
    }
}

private struct StorageBookTagsDisplayRow: View {
    let tags: [BookTag]

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("tags.field.title")
                .font(.body)
                .foregroundColor(.secondary)
                .padding(.top, tags.isEmpty ? 0 : 7)

            Spacer(minLength: 16)

            if tags.isEmpty {
                Text("tags.none")
                    .font(.body)
                    .foregroundColor(.primary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(tags) { tag in
                            BookTagBubble(name: tag.name)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 11)
    }
}

private struct StorageBookActionRow: View {
    let title: LocalizedStringKey
    let systemImage: String
    let tint: Color

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.body.weight(.semibold))
                .foregroundColor(tint)
                .frame(width: 22)

            Text(title)
                .font(.body)
                .foregroundColor(tint)

            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: LibraryPageStyle.rowHeight, alignment: .leading)
        .background(LibraryPageStyle.surface)
        .contentShape(Rectangle())
    }
}

private enum StorageBookDetailAlert: Identifiable {
    case deleteConfirmation
    case error(LocalizedStringKey, String)
    var id: String {
        switch self {
        case .deleteConfirmation: return "delete"
        case let .error(_, message): return "error-" + message
        }
    }
}
