import Foundation
import SwiftUI
import UIKit

struct ReadingHistoryPage: View {
    let onOpenBook: (Book) -> Void
    @StateObject private var model: ReadingHistoryModel
    @State private var confirmsClear = false

    private enum HistoryAlert: Identifiable {
        case clear
        case operation(String)
        var id: String {
            switch self { case .clear: return "clear"; case .operation(let message): return "error-" + message }
        }
    }

    init(repository: any LibraryRepository, onOpenBook: @escaping (Book) -> Void) {
        self.onOpenBook = onOpenBook
        _model = StateObject(wrappedValue: ReadingHistoryModel(repository: repository))
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background.ignoresSafeArea()
            if !model.hasLoadedData {
                if let message = model.loadError {
                    VStack(spacing: 12) {
                        Text("history.error.title").font(.headline)
                        Text(message).foregroundColor(.secondary)
                        if model.isLoading { ProgressView() }
                        else { Button("common.retry") { Task { await model.retry() } } }
                    }.padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                VStack(spacing: 0) {
                    if let message = model.loadError {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(message).foregroundColor(.secondary)
                            if model.isLoading { ProgressView() }
                            else { Button("common.retry") { Task { await model.retry() } } }
                        }.padding()
                    }
                    ReadingHistoryTable(items: model.items, isClearing: model.isClearing,
                        onOpenBook: onOpenBook, onDelete: { model.delete($0) },
                        onLoadMore: model.canLoadMore ? { Task { await model.loadMore() } } : nil)
                }
                if model.items.isEmpty && model.loadError == nil {
                    Text("history.empty.message").font(.subheadline).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity).allowsHitTesting(false)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("add.reading.history")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { confirmsClear = true } label: {
                    Label("history.clear", systemImage: "trash")
                }
                    .labelStyle(.iconOnly)
                    .disabled(model.items.isEmpty || model.isMutating || model.isLoading)
            }
        }
        .task { await model.reload() }
        .alert(item: Binding<HistoryAlert?>(get: {
            if let message = model.errorMessage { return .operation(message) }
            return confirmsClear ? .clear : nil
        }, set: { if $0 == nil { confirmsClear = false; model.errorMessage = nil } })) { alert in
            switch alert {
            case .clear:
                return Alert(title: Text("history.clear.confirm.title"), message: Text("history.clear.confirm.message"),
                    primaryButton: .destructive(Text("history.clear")) { model.clear() }, secondaryButton: .cancel())
            case .operation(let message):
                return Alert(title: Text("history.operation.error.title"), message: Text(message), dismissButton: .default(Text("common.ok")))
            }
        }
    }
}

/// 模型按 ID 乐观删除并串行写入，失败后重查数据库，不回滚过期的整组快照。
@MainActor
final class ReadingHistoryModel: ObservableObject {
    @Published private(set) var items: [ReadingHistoryItem] = []
    @Published var errorMessage: String?
    @Published private(set) var hasLoadedData = false
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    @Published private(set) var deletingBookIDs: Set<UUID> = []
    @Published private(set) var isClearing = false
    var isMutating: Bool { isClearing || !deletingBookIDs.isEmpty }
    private let repository: any LibraryRepository
    private static let pageSize = 50
    @Published private(set) var hasMore = false
    var canLoadMore: Bool { hasMore && !isLoading && !isMutating && loadError == nil }
    private var failedAppend = false
    private var rowsToRecover = 0
    private var loadGeneration = 0
    private var pendingMutations = 0
    private var mutationTask: Task<Void, Never>?

    init(repository: any LibraryRepository) { self.repository = repository }

    func reload() async {
        guard pendingMutations == 0 else { return }
        await load(before: nil, count: max(Self.pageSize, items.count + rowsToRecover))
    }

    func loadMore() async {
        guard canLoadMore else { return }
        await load(before: items.last, count: Self.pageSize)
    }

    func retry() async {
        guard !isLoading, !isMutating else { return }
        if failedAppend { await load(before: items.last, count: Self.pageSize) }
        else { await reload() }
    }

    private func load(before: ReadingHistoryItem?, count: Int) async {
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let loaded = try await repository.fetchReadingHistory(limit: count + 1, before: before)
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }
            hasMore = loaded.count > count
            if before == nil {
                items = Array(loaded.prefix(count))
                // 只有恢复结果实际生效才清账，期间的新删除可能让这次读取失效。
                rowsToRecover = 0
            } else {
                items.append(contentsOf: loaded.prefix(count))
            }
            hasLoadedData = true
            loadError = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, generation == loadGeneration else { return }
            failedAppend = before != nil
            loadError = error.localizedDescription
        }
    }

    func clear() {
        guard hasLoadedData, !isClearing, (!items.isEmpty || !deletingBookIDs.isEmpty) else { return }
        isClearing = true
        mutate(deleting: nil)
    }

    func delete(_ item: ReadingHistoryItem) {
        guard !isClearing, !deletingBookIDs.contains(item.book.id), items.contains(where: { $0.id == item.id }) else { return }
        deletingBookIDs.insert(item.book.id)
        items.removeAll { $0.id == item.id }
        mutate(deleting: item)
    }

    private func mutate(deleting item: ReadingHistoryItem?) {
        loadGeneration += 1
        isLoading = false
        let previous = mutationTask
        pendingMutations += 1
        mutationTask = Task {
            await previous?.value
            do {
                if let item {
                    // 同书重开会更换足迹 ID，旧删除不再命中时重新取出新记录。
                    let deleted = try await repository.deleteReadingHistory(id: item.id)
                    if !deleted { rowsToRecover += 1 }
                } else {
                    try await repository.clearReadingHistory()
                    items = []
                    hasMore = false
                    loadError = nil
                    rowsToRecover = 0
                }
            } catch {
                if item != nil { rowsToRecover += 1 }
                errorMessage = error.localizedDescription
            }
            pendingMutations -= 1
            // 删除成功不重置滚动位置，失败时等整批写入完成再恢复已加载的范围。
            if pendingMutations == 0, rowsToRecover > 0 {
                await reload()
            }
            if let item { deletingBookIDs.remove(item.book.id) }
            else { isClearing = false }
        }
    }

    func waitForPendingMutations() async { await mutationTask?.value }
}

/// 始终保留同一张原生表，完整左滑与删行动画由 UIKit 协调，末行删除不卸载表。
private struct ReadingHistoryTable: UIViewControllerRepresentable {
    @Environment(\.bookCoverMode) private var coverMode
    let items: [ReadingHistoryItem]
    let isClearing: Bool
    let onOpenBook: (Book) -> Void
    let onDelete: (ReadingHistoryItem) -> Void
    let onLoadMore: (() -> Void)?
    func makeUIViewController(context: Context) -> ReadingHistoryTableController { ReadingHistoryTableController() }
    func updateUIViewController(_ controller: ReadingHistoryTableController, context: Context) {
        controller.coverMode = coverMode
        controller.render(items: items, isClearing: isClearing, onOpenBook: onOpenBook, onDelete: onDelete, onLoadMore: onLoadMore)
    }
}

@MainActor
final class ReadingHistoryTableController: UITableViewController {
    var coverMode: BookCoverMode = .classic {
        didSet {
            guard isViewLoaded, oldValue != coverMode else { return }
            for cell in tableView.visibleCells {
                if let row = tableView.indexPath(for: cell)?.row, items.indices.contains(row) {
                    configure(cell, item: items[row])
                }
            }
        }
    }
    private var items: [ReadingHistoryItem] = []
    private var isClearing = false
    private var onOpenBook: (Book) -> Void = { _ in }
    private var onDelete: (ReadingHistoryItem) -> Void = { _ in }
    private var onLoadMore: (() -> Void)?
    init() { super.init(style: .plain) }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.backgroundColor = .systemGray6
        tableView.separatorColor = .separator
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 50
        tableView.tableFooterView = UIView()
    }
    func render(items next: [ReadingHistoryItem], isClearing: Bool,
                onOpenBook: @escaping (Book) -> Void, onDelete: @escaping (ReadingHistoryItem) -> Void,
                onLoadMore: (() -> Void)? = nil) {
        loadViewIfNeeded()
        self.isClearing = isClearing
        self.onOpenBook = onOpenBook
        self.onDelete = onDelete
        self.onLoadMore = onLoadMore
        // 翻页被删除打断时，底部的行可能一直可见，不会再收到 willDisplay。
        defer {
            if items.isEmpty || tableView.indexPathsForVisibleRows?.contains(where: { $0.row >= items.count - 5 }) == true {
                requestNextPage()
            }
        }
        guard items != next else { return }
        let previous = items
        items = next
        if !previous.isEmpty, next.count > previous.count, next.starts(with: previous) {
            let added = (previous.count..<next.count).map { IndexPath(row: $0, section: 0) }
            tableView.insertRows(at: added, with: .none)
            return
        }
        let retained = Set(next.map(\.book.id))
        if next.count < previous.count, previous.filter({ retained.contains($0.book.id) }) == next {
            let deleted = previous.indices.filter { !retained.contains(previous[$0].book.id) }
            tableView.deleteRows(at: deleted.map { IndexPath(row: $0, section: 0) },
                                 with: UIAccessibility.isReduceMotionEnabled ? .none : .automatic)
        } else {
            tableView.reloadData()
        }
    }
    override func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        if indexPath.row >= items.count - 5 { requestNextPage() }
    }
    private func requestNextPage() {
        // 同一批中多行可能同时进入可视区，只发出一次请求。
        let request = onLoadMore
        onLoadMore = nil
        request?()
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "history") ?? ReadingHistoryCell(style: .default, reuseIdentifier: "history")
        configure(cell, item: items[indexPath.row])
        return cell
    }
    private func configure(_ cell: UITableViewCell, item: ReadingHistoryItem) {
        (cell as? ReadingHistoryCell)?.configure(item: item, coverMode: coverMode, dateText: Self.dateFormatter.localizedString(for: item.readAt, relativeTo: Date()))
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if items.indices.contains(indexPath.row) { onOpenBook(items[indexPath.row].book) }
    }
    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isClearing, items.indices.contains(indexPath.row) else { return nil }
        let item = items[indexPath.row]
        return tableView.swipeDeleteConfiguration { [weak self] in
            guard let self, !isClearing, let row = items.firstIndex(where: { $0.book.id == item.book.id }) else { return nil }
            items.remove(at: row)
            onDelete(item)
            return IndexPath(row: row, section: 0)
        }
    }
    private static let dateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()
}

/// 明确约束时间宽度优先，标题按字符和剩余空间双重截断，仅改变显示。
final class ReadingHistoryCell: UITableViewCell {
    private let cover = BookCoverView()
    private let bookTitle = UILabel()
    private let date = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .secondarySystemGroupedBackground
        cover.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(cover)
        bookTitle.font = .preferredFont(forTextStyle: .body)
        date.font = .preferredFont(forTextStyle: .subheadline)
        for label in [bookTitle, date] {
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 1
            label.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(label)
        }
        bookTitle.lineBreakMode = .byTruncatingTail
        bookTitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        date.textColor = .secondaryLabel
        date.textAlignment = .right
        date.setContentHuggingPriority(.required, for: .horizontal)
        date.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            cover.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            cover.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            cover.widthAnchor.constraint(equalToConstant: 27),
            cover.heightAnchor.constraint(equalToConstant: 36),
            bookTitle.leadingAnchor.constraint(equalTo: cover.trailingAnchor, constant: 10),
            bookTitle.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 13),
            bookTitle.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -13),
            date.leadingAnchor.constraint(greaterThanOrEqualTo: bookTitle.trailingAnchor, constant: 12),
            date.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            date.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 50)
        ])
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func displayTitle(_ title: String) -> String {
        title.count > 16 ? String(title.prefix(16)) + "…" : title
    }

    func configure(item: ReadingHistoryItem, coverMode: BookCoverMode = .classic, dateText: String) {
        cover.configure(bookID: item.book.id, title: item.book.title, fontSize: 15, mode: coverMode)
        bookTitle.text = Self.displayTitle(item.book.title)
        date.text = dateText
        accessibilityLabel = item.book.title + "，" + dateText
    }
}
