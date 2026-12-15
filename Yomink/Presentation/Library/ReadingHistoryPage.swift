import Foundation
import SwiftUI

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
                LibraryPlainList {
                    if let message = model.loadError {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(message).foregroundColor(.secondary)
                            if model.isLoading { ProgressView() }
                            else { Button("common.retry") { Task { await model.reload() } } }
                        }.libraryListRow()
                    }
                    ForEach(model.items, id: \.book.id) { item in
                        Button { onOpenBook(item.book) } label: {
                            HStack(spacing: 12) {
                                Text(verbatim: item.book.title).foregroundColor(.primary).lineLimit(1)
                                Spacer(minLength: 0)
                                Text(verbatim: Self.dateFormatter.localizedString(for: item.readAt, relativeTo: Date()))
                                    .font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            .padding(.horizontal, 16).padding(.vertical, 13)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .libraryListRow()
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            // 普通红色动作只交付模型操作，列表统一负责实际删行与末行过渡。
                            Button { model.delete(item) } label: {
                                Label("library.delete", systemImage: "trash")
                            }
                            .tint(.red)
                            .disabled(model.isClearing || model.deletingBookIDs.contains(item.book.id))
                        }
                    }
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

    private static let dateFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()
}

/// 写操作串行，最后一项完成后刷新；界面只有一份模型快照，不再手动删 UIKit 行。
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
            withAnimation { items = loaded }
            hasLoadedData = true
            loadError = nil
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, revision == expectedRevision, generation == loadGeneration else { return }
            loadError = error.localizedDescription
        }
    }

    func clear() {
        guard hasLoadedData, !isClearing, !items.isEmpty else { return }
        isClearing = true
        mutate(deleting: nil)
    }

    func delete(_ item: ReadingHistoryItem) {
        guard !isClearing, !deletingBookIDs.contains(item.book.id), items.contains(where: { $0.book.id == item.book.id }) else { return }
        deletingBookIDs.insert(item.book.id)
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
