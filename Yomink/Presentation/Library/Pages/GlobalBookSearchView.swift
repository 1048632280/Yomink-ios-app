import Foundation
import OSLog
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
    private let repository: any LibraryRepository
    private let sortOrder: LibrarySettings.SortOrder
    private var searchTask: Task<Void, Never>?
    private var searchGeneration = 0
    private var currentQuery: String?
    private var currentRevision = 0
    private var waitingForInput = false

    init(repository: any LibraryRepository, sortOrder: LibrarySettings.SortOrder) {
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
        let query = trimmedKeyword
        let revision = repository.searchState.revision
        if query == currentQuery, revision == currentRevision, debounce || !waitingForInput { return }
        searchTask?.cancel()
        searchGeneration += 1
        let generation = searchGeneration
        currentQuery = query
        currentRevision = revision
        waitingForInput = debounce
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
                waitingForInput = false
                currentRevision = repository.searchState.revision
                let found = try await repository.searchBooks(keyword: query, sortOrder: sortOrder)
                try Task.checkCancellation()
                guard searchGeneration == generation else { return }
                // 批量导入可能持续写入。交付这一轮结果，下一次提交或返回页面再按版本刷新。
                results = found
                settledKeyword = query
                isSearching = false
            } catch {
                guard let self, searchGeneration == generation, !Task.isCancelled else { return }
                currentQuery = nil
                isSearching = false
                if !(error is CancellationError) { errorMessage = error.localizedDescription }
            }
        }
    }

    func stopSearching() {
        searchGeneration += 1
        searchTask?.cancel()
        searchTask = nil
        if isSearching { currentQuery = nil }
        isSearching = false
    }

    func resumeSearching() {
        if !trimmedKeyword.isEmpty { search(debounce: false) }
    }

    func reloadHistory() async {
        repository.searchState.enqueueHistory { [weak self, repository] in
            do {
                let items = try await repository.fetchSearchHistory()
                self?.historyItems = items
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
        await waitForPendingHistory()
    }

    private func saveHistory(_ query: String) {
        guard !query.isEmpty else { return }
        repository.searchState.enqueueHistory { [weak self, repository] in
            do {
                try await repository.saveSearchKeyword(query)
                guard self != nil else { return }
                let items = try await repository.fetchSearchHistory()
                self?.historyItems = items
            } catch {
                Logger(subsystem: "com.yomink.reader", category: "Search").error("保存搜索历史失败：\(error.localizedDescription, privacy: .private)")
            }
        }
    }

    func clearHistory() {
        repository.searchState.enqueueHistory { [weak self, repository] in
            do {
                try await repository.clearSearchHistory()
                self?.historyItems = []
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }

    func waitForPendingHistory() async { await repository.searchState.waitForHistory() }
}

struct GlobalBookSearchView: View {
    @StateObject private var model: GlobalBookSearchModel
    private let onOpenBook: (Book) -> Void
    @State private var searchFocusToken = 0
    @State private var isVisible = false

    init(repository: any LibraryRepository, sortOrder: LibrarySettings.SortOrder, onOpenBook: @escaping (Book) -> Void) {
        _model = StateObject(wrappedValue: GlobalBookSearchModel(repository: repository, sortOrder: sortOrder))
        self.onOpenBook = onOpenBook
    }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 0) {
                searchBar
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
            searchFocusToken = 1
        }
        .onDisappear {
            isVisible = false
            searchFocusToken = 0
            model.stopSearching()
        }
        .alert("search.error.title", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("common.ok", role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }

    private var searchBar: some View {
        BookSearchBar(text: Binding(get: { model.keyword }, set: { model.changeKeyword($0) }),
            focusToken: searchFocusToken, isActive: isVisible,
            cancelFocus: { searchFocusToken = 0 }, onSubmit: { model.submit() })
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
                            searchFocusToken = 0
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
                    searchFocusToken = 0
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
            coordinator.lastFocusToken = 0
            coordinator.stopEditing(bar)
            return
        }
        guard focusToken != coordinator.lastFocusToken else { return }
        coordinator.lastFocusToken = focusToken
        if focusToken == 0 { coordinator.cancelFocus(bar) }
        else { coordinator.requestFocus(bar) }
    }

    static func dismantleUIView(_ bar: ReaderSearchBar, coordinator: Coordinator) {
        bar.delegate = nil
        coordinator.stopEditing(bar)
    }

    @MainActor
    final class Coordinator: NSObject, UISearchBarDelegate {
        var parent: BookSearchBar
        var lastFocusToken = 0
        private var pendingFocus: UUID?

        init(_ parent: BookSearchBar) { self.parent = parent }

        func requestFocus(_ bar: ReaderSearchBar) {
            let request = UUID()
            pendingFocus = request
            bar.onWindowChange = { [weak self, weak bar] in
                guard let self, let bar else { return }
                if bar.window == nil { self.cancelFocus(bar) }
                else { self.focusWhenReady(bar, request: request) }
            }
            if bar.window != nil { focusWhenReady(bar, request: request) }
        }

        private func focusWhenReady(_ bar: ReaderSearchBar, request: UUID) {
            // 等窗口和导航转场就绪。交付前再次校验请求，避免离场后弹出键盘。
            Task { [weak self, weak bar] in
                guard let self, let bar, pendingFocus == request else { return }
                let focus = { [weak self, weak bar] in
                    guard let self, let bar, bar.window != nil, self.pendingFocus == request else { return }
                    self.cancelFocus(bar)
                    bar.becomeFirstResponder()
                }
                var responder: UIResponder? = bar
                while let current = responder {
                    if let transition = (current as? UIViewController)?.transitionCoordinator,
                       transition.animate(alongsideTransition: nil, completion: { _ in focus() }) { return }
                    responder = current.next
                }
                focus()
            }
        }

        func cancelFocus(_ bar: UISearchBar) {
            pendingFocus = nil
            (bar as? ReaderSearchBar)?.onWindowChange = nil
        }

        func stopEditing(_ bar: UISearchBar) {
            cancelFocus(bar)
            bar.resignFirstResponder()
            (bar as? ReaderSearchBar)?.updateCancelButton(animated: true)
        }

        func synchronize(_ value: String, into bar: ReaderSearchBar) {
            guard bar.searchTextField.markedTextRange == nil, bar.text != value else { return }
            bar.text = value
            bar.updateCancelButton(animated: false)
        }

        func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
            cancelFocus(searchBar)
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
