import Foundation
import SwiftUI

struct StorageManagementPage: View {
    let repository: any LibraryRepository
    let fileStore: AppFileStore
    let onOpenBook: (Book) -> Void
    let onLibraryChanged: () -> Void
    @StateObject private var model: StorageManagementModel

    init(repository: any LibraryRepository, fileStore: AppFileStore,
         onOpenBook: @escaping (Book) -> Void, onLibraryChanged: @escaping () -> Void,
         loader: StorageUsageLoader? = nil) {
        self.repository = repository
        self.fileStore = fileStore
        self.onOpenBook = onOpenBook
        self.onLibraryChanged = onLibraryChanged
        _model = StateObject(wrappedValue: StorageManagementModel(repository: repository, fileStore: fileStore, loader: loader))
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background.ignoresSafeArea()
            StorageBookManagementCard(repository: repository, fileStore: fileStore, snapshot: model.snapshot,
                visibleBooks: model.visibleBooks,
                isLoading: model.isLoading, errorMessage: model.loadError, onRetry: model.refresh,
                sort: $model.sort, filter: $model.filter, onOpenBook: onOpenBook,
                onDeleteBook: { book in
                    try await model.deleteBook(book)
                    onLibraryChanged()
                })
                .disabled(model.isDeleting)
                .refreshable { await model.reloadStorage() }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("storage.title")
        .onAppear { model.refresh() }
        .onDisappear { model.cancelReload() }
        .alert("storage.error.title", isPresented: Binding(
            get: { model.refreshError != nil },
            set: { if !$0 { model.refreshError = nil } }
        )) {
            Button("common.ok", role: .cancel) { model.refreshError = nil }
        } message: {
            Text(model.refreshError ?? "")
        }
    }
}

@MainActor
final class StorageManagementModel: ObservableObject {
    @Published private(set) var snapshot: StorageUsageSnapshot? { didSet { updateVisibleBooks() } }
    @Published var sort: StorageBookSort = .size { didSet { updateVisibleBooks() } }
    @Published var filter: StorageBookFilter = .all { didSet { updateVisibleBooks() } }
    private(set) var visibleBooks: [StorageBookUsage] = []
    @Published private(set) var isLoading = true
    @Published private(set) var loadError: String?
    @Published var refreshError: String?
    @Published private(set) var isDeleting = false
    private let repository: any LibraryRepository
    private let fileStore: AppFileStore
    private var generation = 0
    private var reloadTask: Task<Void, Never>?
    private let loader: StorageUsageLoader

    init(repository: any LibraryRepository, fileStore: AppFileStore, loader: StorageUsageLoader? = nil) {
        self.repository = repository
        self.fileStore = fileStore
        self.loader = loader ?? StorageUsageLoader(repository: repository, fileStore: fileStore)
    }

    private func updateVisibleBooks() {
        guard let snapshot else { visibleBooks = []; return }
        let now = Date()
        visibleBooks = snapshot.books.filter { filter.includes($0, groups: snapshot.groups, now: now) }
            .sorted { sort.areInIncreasingOrder($0, $1) }
    }

    func refresh() {
        reloadTask?.cancel()
        reloadTask = Task { await reloadStorage(force: snapshot != nil) }
    }

    func cancelReload() {
        generation += 1
        reloadTask?.cancel()
        reloadTask = nil
        isLoading = false
    }

    func reloadStorage(force: Bool = true) async {
        guard !isDeleting, !Task.isCancelled else { return }
        if force { loader.invalidate() }
        generation += 1
        let current = generation
        isLoading = true
        loadError = nil
        defer { if generation == current { isLoading = false } }
        do {
            let loaded = try await loader.load()
            guard !Task.isCancelled, generation == current else { return }
            snapshot = loaded
            if case let .group(id) = filter, !loaded.groups.contains(where: { $0.id == id }) { filter = .all }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, generation == current else { return }
            if snapshot == nil { loadError = error.localizedDescription }
            else { refreshError = error.localizedDescription }
        }
    }

    func deleteBook(_ book: Book) async throws {
        guard !isDeleting else { throw CancellationError() }
        isDeleting = true
        defer { isDeleting = false }
        cancelReload()
        try await BookDeletionService.deleteBooks(ids: [book.id], fileStore: fileStore, repository: repository)
        loader.invalidate()
        // 数据库已提交时立即移除列表行，完整统计随后在父页重新出现时刷新。
        if let snapshot {
            let removedBytes = snapshot.books.first(where: { $0.id == book.id })?.bytes ?? 0
            let categories = snapshot.categories.map { category in
                StorageUsageCategory(kind: category.kind,
                    bytes: category.kind == .txt ? max(0, category.bytes - removedBytes) : category.bytes)
            }
            self.snapshot = StorageUsageSnapshot(categories: categories,
                books: snapshot.books.filter { $0.id != book.id }, groups: snapshot.groups)
        }
    }
}
