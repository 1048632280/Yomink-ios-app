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
                        else { Button("common.retry") { Task { await model.reload() } } }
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
                            else { Button("common.retry") { Task { await model.reload() } } }
                        }.padding()
                    }
                    ReadingHistoryTable(items: model.items, isClearing: model.isClearing,
                        onOpenBook: onOpenBook, onDelete: { model.delete($0) })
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
    private var revision = 0
    private var loadGeneration = 0
    private var pendingMutations = 0
    private var mutationTask: Task<Void, Never>?

    init(repository: any LibraryRepository) { self.repository = repository }

    func reload() async {
        guard pendingMutations == 0 else { return }
        loadGeneration += 1
        let generation = loadGeneration
        let expectedRevision = revision
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let loaded = try await repository.fetchReadingHistory(limit: 30)
            try Task.checkCancellation()
            guard revision == expectedRevision, generation == loadGeneration else { return }
            items = loaded
            hasLoadedData = true
            loadError = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, revision == expectedRevision, generation == loadGeneration else { return }
            loadError = error.localizedDescription
        }
    }

    func clear() {
        guard hasLoadedData, !isClearing, (!items.isEmpty || !deletingBookIDs.isEmpty) else { return }
        isClearing = true
        mutate(deleting: nil)
    }

    func delete(_ item: ReadingHistoryItem) {
        guard !isClearing, !deletingBookIDs.contains(item.book.id), items.contains(where: { $0.book.id == item.book.id }) else { return }
        deletingBookIDs.insert(item.book.id)
        items.removeAll { $0.book.id == item.book.id }
        mutate(deleting: item.book.id)
    }

    private func mutate(deleting bookID: UUID?) {
        revision += 1
        let previous = mutationTask
        pendingMutations += 1
        mutationTask = Task {
            await previous?.value
            do {
                if let bookID { try await repository.deleteReadingHistory(bookID: bookID) }
                else { try await repository.clearReadingHistory() }
            } catch {
                errorMessage = error.localizedDescription
            }
            pendingMutations -= 1
            // 后续操作已经提交时不刷新旧结果，失败也不恢复过期的本地数组。
            if pendingMutations == 0 { await reload() }
            if let bookID { deletingBookIDs.remove(bookID) }
            else { isClearing = false }
        }
    }

    func waitForPendingMutations() async { await mutationTask?.value }
}

/// 始终保留同一张原生表，完整左滑与删行动画由 UIKit 协调，末行删除不卸载表。
private struct ReadingHistoryTable: UIViewControllerRepresentable {
    let items: [ReadingHistoryItem]
    let isClearing: Bool
    let onOpenBook: (Book) -> Void
    let onDelete: (ReadingHistoryItem) -> Void
    func makeUIViewController(context: Context) -> ReadingHistoryTableController { ReadingHistoryTableController() }
    func updateUIViewController(_ controller: ReadingHistoryTableController, context: Context) {
        controller.render(items: items, isClearing: isClearing, onOpenBook: onOpenBook, onDelete: onDelete)
    }
}

@MainActor
final class ReadingHistoryTableController: UITableViewController {
    private var items: [ReadingHistoryItem] = []
    private var isClearing = false
    private var onOpenBook: (Book) -> Void = { _ in }
    private var onDelete: (ReadingHistoryItem) -> Void = { _ in }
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
                onOpenBook: @escaping (Book) -> Void, onDelete: @escaping (ReadingHistoryItem) -> Void) {
        loadViewIfNeeded()
        self.isClearing = isClearing
        self.onOpenBook = onOpenBook
        self.onDelete = onDelete
        guard items != next else { return }
        let oldIDs = items.map(\.book.id)
        let newIDs = next.map(\.book.id)
        items = next
        if oldIDs.isEmpty || newIDs.contains(where: { !oldIDs.contains($0) }) || oldIDs.filter({ newIDs.contains($0) }) != newIDs {
            tableView.reloadData()
        } else {
            let deleted = oldIDs.enumerated().compactMap { newIDs.contains($0.element) ? nil : IndexPath(row: $0.offset, section: 0) }
            if !deleted.isEmpty {
                tableView.deleteRows(at: deleted, with: UIAccessibility.isReduceMotionEnabled ? .none : .automatic)
            }
            for cell in tableView.visibleCells {
                if let path = tableView.indexPath(for: cell), items.indices.contains(path.row) { configure(cell, item: items[path.row]) }
            }
        }
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "history") ?? ReadingHistoryCell(style: .default, reuseIdentifier: "history")
        configure(cell, item: items[indexPath.row])
        return cell
    }
    private func configure(_ cell: UITableViewCell, item: ReadingHistoryItem) {
        (cell as? ReadingHistoryCell)?.configure(item: item, dateText: Self.dateFormatter.localizedString(for: item.readAt, relativeTo: Date()))
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if items.indices.contains(indexPath.row) { onOpenBook(items[indexPath.row].book) }
    }
    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !isClearing, items.indices.contains(indexPath.row) else { return nil }
        let item = items[indexPath.row]
        let action = UIContextualAction(style: .destructive, title: NSLocalizedString("library.delete", comment: "")) { [weak self] _, _, completion in
            guard let self, !isClearing, let row = items.firstIndex(where: { $0.book.id == item.book.id }) else { completion(false); return }
            // 先同步表快照和模型，整次删除只在这里向左滑出；桥接刷新不再二次折叠。
            items.remove(at: row)
            onDelete(item)
            tableView.deleteRows(at: [IndexPath(row: row, section: 0)], with: UIAccessibility.isReduceMotionEnabled ? .none : .left)
            completion(true)
        }
        action.backgroundColor = .systemRed
        let configuration = UISwipeActionsConfiguration(actions: [action])
        configuration.performsFirstActionWithFullSwipe = true
        return configuration
    }
    private static let dateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()
}

/// 明确约束时间宽度优先，标题按字符和剩余空间双重截断，仅改变显示。
final class ReadingHistoryCell: UITableViewCell {
    private let bookTitle = UILabel()
    private let date = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .secondarySystemGroupedBackground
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
            bookTitle.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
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

    func configure(item: ReadingHistoryItem, dateText: String) {
        bookTitle.text = Self.displayTitle(item.book.title)
        date.text = dateText
        accessibilityLabel = item.book.title + "，" + dateText
    }
}
