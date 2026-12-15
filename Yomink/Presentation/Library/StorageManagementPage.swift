import Foundation
import SwiftUI
import UIKit

struct StorageManagementPage: View {
    let repository: any LibraryRepository
    let fileStore: AppFileStore
    let onOpenBook: (Book) -> Void
    let onLibraryChanged: () -> Void
    @StateObject private var model: StorageManagementModel

    init(repository: any LibraryRepository, fileStore: AppFileStore,
         onOpenBook: @escaping (Book) -> Void, onLibraryChanged: @escaping () -> Void) {
        self.repository = repository
        self.fileStore = fileStore
        self.onOpenBook = onOpenBook
        self.onLibraryChanged = onLibraryChanged
        _model = StateObject(wrappedValue: StorageManagementModel(repository: repository, fileStore: fileStore))
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background.ignoresSafeArea()
            if let snapshot = model.snapshot {
                StorageBookManagementCard(repository: repository, fileStore: fileStore, snapshot: snapshot,
                    sort: $model.sort, filter: $model.filter, onOpenBook: onOpenBook,
                    onDeleteBook: { book in
                        try await model.deleteBook(book)
                        onLibraryChanged()
                    })
                    .disabled(model.isDeleting)
                    .refreshable { await model.reloadStorage() }
            } else {
                StorageLoadingCard(isLoading: model.isLoading, errorMessage: model.loadError) {
                    model.refresh()
                }
                .padding(.horizontal, LibraryPageStyle.horizontalInset)
                .padding(.vertical, LibraryPageStyle.topInset)
            }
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
    @Published private(set) var snapshot: StorageUsageSnapshot?
    @Published var sort: StorageBookSort = .size
    @Published var filter: StorageBookFilter = .all
    @Published private(set) var isLoading = true
    @Published private(set) var loadError: String?
    @Published var refreshError: String?
    @Published private(set) var isDeleting = false
    private let repository: any LibraryRepository
    private let fileStore: AppFileStore
    private var generation = 0
    private var reloadTask: Task<Void, Never>?
    private var scanTask: Task<StorageUsageSnapshot, Error>?

    init(repository: any LibraryRepository, fileStore: AppFileStore) {
        self.repository = repository
        self.fileStore = fileStore
    }

    func refresh() {
        reloadTask?.cancel()
        reloadTask = Task { await reloadStorage() }
    }

    func cancelReload() {
        generation += 1
        reloadTask?.cancel()
        reloadTask = nil
        scanTask?.cancel()
        scanTask = nil
        isLoading = false
    }

    func reloadStorage() async {
        guard !isDeleting else { return }
        generation += 1
        let current = generation
        isLoading = true
        loadError = nil
        scanTask?.cancel()
        let repository = repository
        let fileStore = fileStore
        let worker = Task {
            async let books = repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
            async let groups = repository.fetchGroups()
            let loadedBooks = try await books
            let loadedGroups = try await groups
            try Task.checkCancellation()
            return try await StorageUsageScanner.snapshot(fileStore: fileStore, books: loadedBooks, groups: loadedGroups)
        }
        scanTask = worker
        defer { if generation == current { isLoading = false; scanTask = nil } }
        do {
            let loaded = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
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
