import Foundation
import SwiftUI
import UIKit

struct ReadingHistoryPage: View {
    let onOpenBook: (Book) -> Void
    @StateObject private var model: ReadingHistoryModel

    init(repository: any LibraryRepository, onOpenBook: @escaping (Book) -> Void) {
        self.onOpenBook = onOpenBook
        _model = StateObject(wrappedValue: ReadingHistoryModel(repository: repository))
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            if !model.hasLoadedData {
                EmptyView()
            } else if model.items.isEmpty {
                Text("history.empty.message")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ReadingHistoryTableView(
                    items: $model.items,
                    onOpenBook: onOpenBook,
                    onDelete: model.delete
                )
                .background(LibraryPageStyle.background)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("add.reading.history")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("history.clear") {
                    model.clear()
                }
                .disabled(model.items.isEmpty)
            }
        }
        .task {
            await model.reload()
        }
        .alert(
            "history.error.title",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        model.errorMessage = nil
                    }
                }
            )
        ) {
            Button("common.ok", role: .cancel) {
                model.errorMessage = nil
            }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

}

/// 数据操作按提交顺序执行，只让最新一轮结果更新界面，不恢复过期的本地行快照。
@MainActor
final class ReadingHistoryModel: ObservableObject {
    @Published var items: [ReadingHistoryItem] = []
    @Published var errorMessage: String?
    @Published private(set) var hasLoadedData = false
    private let repository: any LibraryRepository
    private var revision = 0
    private var mutationTask: Task<Void, Never>?

    init(repository: any LibraryRepository) { self.repository = repository }

    func reload() async {
        let expectedRevision = revision
        do {
            let loaded = try await repository.fetchReadingHistory(limit: 30)
            guard revision == expectedRevision else { return }
            items = loaded
            hasLoadedData = true
        } catch {
            guard revision == expectedRevision else { return }
            errorMessage = error.localizedDescription
        }
    }

    func clear() { mutate(deleting: nil) }

    func delete(_ item: ReadingHistoryItem) {
        mutate(deleting: item.book.id)
    }

    private func mutate(deleting bookID: UUID?) {
        revision += 1
        let expectedRevision = revision
        let previous = mutationTask
        mutationTask = Task {
            await previous?.value
            do {
                if let bookID { try await repository.deleteReadingHistory(bookID: bookID) }
                else { try await repository.clearReadingHistory() }
            } catch {
                errorMessage = error.localizedDescription
            }
            // 后续操作已经提交时，由最后一次操作刷新，避免闪回已删除或已清空的行。
            guard revision == expectedRevision else { return }
            await reload()
        }
    }

    func waitForPendingMutations() async { await mutationTask?.value }
}


private struct ReadingHistoryTableView: UIViewRepresentable {
    @Binding var items: [ReadingHistoryItem]
    let onOpenBook: (Book) -> Void
    let onDelete: (ReadingHistoryItem) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            items: $items,
            onOpenBook: onOpenBook,
            onDelete: onDelete
        )
    }

    func makeUIView(context: Context) -> UITableView {
        let tableView = UITableView(frame: .zero, style: .plain)
        tableView.backgroundColor = .systemGray6
        tableView.separatorStyle = .none
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = LibraryPageStyle.rowHeight
        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator
        tableView.register(
            ReadingHistoryCell.self,
            forCellReuseIdentifier: ReadingHistoryCell.reuseIdentifier
        )
        return tableView
    }

    func updateUIView(_ tableView: UITableView, context: Context) {
        let changed = context.coordinator.displayedItems != items
        context.coordinator.displayedItems = items
        context.coordinator.items = $items
        context.coordinator.onOpenBook = onOpenBook
        context.coordinator.onDelete = onDelete
        if changed { tableView.reloadData() }
    }

    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        var items: Binding<[ReadingHistoryItem]>
        var displayedItems: [ReadingHistoryItem]
        var onOpenBook: (Book) -> Void
        var onDelete: (ReadingHistoryItem) -> Void

        init(
            items: Binding<[ReadingHistoryItem]>,
            onOpenBook: @escaping (Book) -> Void,
            onDelete: @escaping (ReadingHistoryItem) -> Void
        ) {
            self.items = items
            self.displayedItems = items.wrappedValue
            self.onOpenBook = onOpenBook
            self.onDelete = onDelete
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            items.wrappedValue.count
        }

        func tableView(
            _ tableView: UITableView,
            cellForRowAt indexPath: IndexPath
        ) -> UITableViewCell {
            let cell = tableView.dequeueReusableCell(
                withIdentifier: ReadingHistoryCell.reuseIdentifier,
                for: indexPath
            ) as? ReadingHistoryCell ?? ReadingHistoryCell(
                style: .default,
                reuseIdentifier: ReadingHistoryCell.reuseIdentifier
            )
            cell.configure(item: items.wrappedValue[indexPath.row])
            return cell
        }

        func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            tableView.deselectRow(at: indexPath, animated: true)
            guard items.wrappedValue.indices.contains(indexPath.row) else {
                return
            }
            onOpenBook(items.wrappedValue[indexPath.row].book)
        }

        func tableView(
            _ tableView: UITableView,
            trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
        ) -> UISwipeActionsConfiguration? {
            let action = UIContextualAction(
                style: .destructive,
                title: NSLocalizedString("library.delete", comment: "")
            ) { [weak self] _, _, completion in
                guard let self,
                      self.items.wrappedValue.indices.contains(indexPath.row)
                else {
                    completion(false)
                    return
                }
                let item = self.items.wrappedValue[indexPath.row]
                self.items.wrappedValue.remove(at: indexPath.row)
                self.displayedItems = self.items.wrappedValue
                tableView.deleteRows(at: [indexPath], with: .automatic)
                self.onDelete(item)
                completion(true)
            }
            return UISwipeActionsConfiguration(actions: [action])
        }
    }
}

private final class ReadingHistoryCell: UITableViewCell {
    static let reuseIdentifier = "readingHistory"

    private let titleLabel = UILabel()
    private let dateLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        configureViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(item: ReadingHistoryItem) {
        titleLabel.text = item.book.title
        dateLabel.text = Self.dateFormatter.localizedString(for: item.readAt, relativeTo: Date())
    }

    private func configureViews() {
        selectionStyle = .default
        backgroundColor = .secondarySystemGroupedBackground
        contentView.backgroundColor = .secondarySystemGroupedBackground

        titleLabel.font = .preferredFont(forTextStyle: .body)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .label
        titleLabel.numberOfLines = 1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        dateLabel.font = .preferredFont(forTextStyle: .subheadline)
        dateLabel.adjustsFontForContentSizeCategory = true
        dateLabel.textColor = .secondaryLabel
        dateLabel.numberOfLines = 1
        dateLabel.textAlignment = .right
        dateLabel.setContentHuggingPriority(.required, for: .horizontal)
        dateLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        dateLabel.translatesAutoresizingMaskIntoConstraints = false

        let separator = UIView()
        separator.backgroundColor = .systemGray4
        separator.translatesAutoresizingMaskIntoConstraints = false

        contentView.addSubview(titleLabel)
        contentView.addSubview(dateLabel)
        contentView.addSubview(separator)

        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            titleLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 13),
            titleLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -13),
            contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: LibraryPageStyle.rowHeight),

            dateLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 12),
            dateLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            dateLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),

            separator.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 0.5)
        ])
    }

    private static let dateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()
}
