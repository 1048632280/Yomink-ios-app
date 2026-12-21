import Foundation
import SwiftUI
import UIKit

@MainActor
final class GlobalBookSearchModel: ObservableObject {
    @Published private(set) var keyword = ""
    @Published private(set) var results: [Book] = []
    @Published private(set) var historyItems: [SearchHistoryItem] = []
    @Published private(set) var isSearching = false
    @Published private(set) var settledKeyword: String?
    @Published var errorMessage: String?
    private let repository: (any LibraryRepository)?
    private let sortOrder: LibrarySettings.SortOrder
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var historyTask: Task<Void, Never>?
    private var historyGeneration = 0

    init(repository: (any LibraryRepository)?, sortOrder: LibrarySettings.SortOrder) {
        self.repository = repository
        self.sortOrder = sortOrder
    }

    var trimmedKeyword: String { keyword.trimmingCharacters(in: .whitespacesAndNewlines) }
    var hasCurrentResults: Bool { !isSearching && settledKeyword == trimmedKeyword && !results.isEmpty }

    func changeKeyword(_ value: String) {
        guard value != keyword else { return }
        keyword = value
        search(debounce: true)
    }

    func submit() {
        search(debounce: false)
        saveHistory(trimmedKeyword)
    }

    func selectHistory(_ value: String) {
        keyword = value
        submit()
    }

    func recordResultOpening(_ book: Book) {
        // 点选结果记录实际书名；查询尚未完成或旧结果已失效时不记历史。
        guard hasCurrentResults, let selected = results.first(where: { $0.id == book.id }) else { return }
        saveHistory(selected.title)
    }

    private func search(debounce: Bool) {
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        let query = trimmedKeyword
        results = []
        settledKeyword = nil
        errorMessage = nil
        isSearching = !query.isEmpty
        guard !query.isEmpty else { return }
        searchTask = Task { [weak self] in
            do {
                if debounce { try await Task.sleep(nanoseconds: 120_000_000) }
                try Task.checkCancellation()
                guard let self else { return }
                let found = try await repository?.searchBooks(keyword: query, sortOrder: sortOrder) ?? []
                try Task.checkCancellation()
                guard searchGeneration == generation else { return }
                results = found
                settledKeyword = query
                isSearching = false
            } catch is CancellationError {
            } catch {
                guard let self, searchGeneration == generation, !Task.isCancelled else { return }
                isSearching = false
                errorMessage = error.localizedDescription
            }
        }
    }

    func stopSearching() {
        searchGeneration += 1
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
    }

    func resumeSearching() {
        if !trimmedKeyword.isEmpty, settledKeyword != trimmedKeyword { search(debounce: false) }
    }

    func reloadHistory() async {
        let generation = historyGeneration
        do {
            let items = try await repository?.fetchSearchHistory() ?? []
            guard !Task.isCancelled, generation == historyGeneration else { return }
            historyItems = items
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled, generation == historyGeneration else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func saveHistory(_ query: String) {
        guard !query.isEmpty, let repository else { return }
        historyGeneration += 1
        let generation = historyGeneration
        let previous = historyTask
        // 历史写入独立排队，失败不拦截查书，离开搜索页也不取消已交付的记录。
        historyTask = Task {
            await previous?.value
            do {
                try await repository.saveSearchKeyword(query)
                let items = try await repository.fetchSearchHistory()
                guard generation == historyGeneration else { return }
                historyItems = items
            } catch { }
        }
    }

    func clearHistory() {
        historyGeneration += 1
        let generation = historyGeneration
        let previous = historyTask
        historyTask = Task {
            await previous?.value
            do {
                try await repository?.clearSearchHistory()
                guard generation == historyGeneration else { return }
                historyItems = []
            } catch {
                guard generation == historyGeneration else { return }
                errorMessage = error.localizedDescription
            }
        }
    }

    func waitForPendingHistory() async { await historyTask?.value }
}

struct GlobalBookSearchView: View {
    @StateObject private var model: GlobalBookSearchModel
    private let onOpenBook: (Book) -> Void
    @State private var searchFocusToken = 0
    @State private var focusTask: Task<Void, Never>?
    @State private var isVisible = false

    init(repository: (any LibraryRepository)?, sortOrder: LibrarySettings.SortOrder, onOpenBook: @escaping (Book) -> Void) {
        _model = StateObject(wrappedValue: GlobalBookSearchModel(repository: repository, sortOrder: sortOrder))
        self.onOpenBook = onOpenBook
    }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                searchBar.padding(.top, 16)
                if model.trimmedKeyword.isEmpty && !model.historyItems.isEmpty {
                    historySection.padding(.horizontal, 16)
                }
                resultList
            }
        }
        .navigationTitle("search.title")
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.reloadHistory() }
        .onAppear {
            isVisible = true
            model.resumeSearching()
            focusSearchField()
        }
        .onDisappear {
            isVisible = false
            focusTask?.cancel()
            model.stopSearching()
        }
        .alert("search.error.title", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("common.ok", role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }

    private var searchBar: some View {
        BookSearchBar(text: Binding(get: { model.keyword }, set: { model.changeKeyword($0) }),
            focusToken: searchFocusToken, isActive: isVisible,
            cancelFocus: { focusTask?.cancel() }, onSubmit: { model.submit() })
            .frame(maxWidth: .infinity)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("search.history.title").font(.footnote.weight(.semibold)).foregroundColor(.secondary)
                Spacer()
                Button("search.history.clear") { model.clearHistory() }.font(.footnote)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.historyItems) { item in
                        Button {
                            focusTask?.cancel()
                            model.selectHistory(item.keyword)
                        } label: {
                            Text(verbatim: item.keyword).font(.subheadline.weight(.medium))
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .background(Color.accentColor.opacity(0.12)).cornerRadius(8)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder private var resultList: some View {
        if model.trimmedKeyword.isEmpty {
            Spacer(minLength: 0)
        } else if model.isSearching || model.settledKeyword != model.trimmedKeyword {
            VStack {
                Spacer(minLength: 0)
                if model.isSearching { ProgressView() }
                Spacer(minLength: 0)
            }.frame(maxWidth: .infinity)
        } else if model.results.isEmpty {
            VStack(spacing: 10) {
                Spacer(minLength: 0)
                Image(systemName: "books.vertical").font(.system(size: 42)).foregroundColor(.secondary)
                Text("search.empty.message").font(.subheadline).foregroundColor(.secondary)
                Spacer(minLength: 0)
            }.frame(maxWidth: .infinity)
        } else {
            List(model.results) { book in
                Button {
                    guard model.hasCurrentResults else { return }
                    focusTask?.cancel()
                    model.recordResultOpening(book)
                    onOpenBook(book)
                } label: {
                    BookRowView(book: book, isSelecting: false, isSelected: false)
                }
                .buttonStyle(.plain)
                .listRowBackground(LibraryPageStyle.surface)
                .listRowInsets(EdgeInsets())
            }
            .listStyle(.plain)
            .background(LibraryPageStyle.surface)
        }
    }

    private func focusSearchField() {
        focusTask?.cancel()
        focusTask = Task {
            do {
                try await Task.sleep(nanoseconds: 650_000_000)
                try Task.checkCancellation()
                guard isVisible else { return }
                searchFocusToken += 1
            } catch { }
        }
    }
}

struct BookSearchBar: UIViewRepresentable {
    @Binding var text: String
    let focusToken: Int
    let isActive: Bool
    let cancelFocus: () -> Void
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> ReaderSearchBar {
        let bar = ReaderSearchBar(frame: .zero)
        bar.placeholder = NSLocalizedString("search.field.placeholder", comment: "")
        bar.autocapitalizationType = .none
        bar.autocorrectionType = .no
        bar.delegate = context.coordinator
        return bar
    }

    func updateUIView(_ bar: ReaderSearchBar, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        coordinator.synchronize(text, into: bar)
        guard isActive else {
            coordinator.stopEditing(bar)
            return
        }
        guard focusToken != coordinator.lastFocusToken else { return }
        coordinator.lastFocusToken = focusToken
        coordinator.requestFocus(bar)
    }

    static func dismantleUIView(_ bar: ReaderSearchBar, coordinator: Coordinator) {
        bar.delegate = nil
        coordinator.stopEditing(bar)
    }

    @MainActor
    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: BookSearchBar
        var lastFocusToken = 0
        private var pendingFocus: Task<Void, Never>?

        init(_ parent: BookSearchBar) { self.parent = parent }

        func requestFocus(_ bar: ReaderSearchBar) {
            pendingFocus?.cancel()
            pendingFocus = Task { [weak bar] in
                guard !Task.isCancelled, let bar, bar.window != nil else { return }
                bar.becomeFirstResponder()
            }
        }

        func stopEditing(_ bar: UISearchBar) {
            pendingFocus?.cancel()
            bar.resignFirstResponder()
            (bar as? ReaderSearchBar)?.updateCancelButton(animated: true)
        }

        func synchronize(_ value: String, into bar: ReaderSearchBar) {
            guard bar.searchTextField.markedTextRange == nil, bar.text != value else { return }
            bar.text = value
            bar.updateCancelButton(animated: false)
        }

        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            parent.cancelFocus()
            (searchBar as? ReaderSearchBar)?.updateCancelButton(animated: true)
        }

        func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
            (searchBar as? ReaderSearchBar)?.updateCancelButton(animated: true)
            // 输入法组词期间保留候选文本，不触发搜索或用旧关键词覆盖输入框。
            guard searchBar.searchTextField.markedTextRange == nil else { return }
            parent.text = searchText
        }

        func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
            parent.cancelFocus()
            searchBar.searchTextField.unmarkText()
            stopEditing(searchBar)
            parent.text = searchBar.text ?? ""
            parent.onSubmit()
        }

        func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
            parent.cancelFocus()
            searchBar.text = nil
            stopEditing(searchBar)
            parent.text = ""
        }

        func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
            (searchBar as? ReaderSearchBar)?.updateCancelButton(animated: true)
        }
    }
}
