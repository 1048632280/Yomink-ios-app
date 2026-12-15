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
    @ScaledMetric(relativeTo: .body) private var searchBarHeight = SearchBarStyle.height

    init(repository: (any LibraryRepository)?, sortOrder: LibrarySettings.SortOrder, onOpenBook: @escaping (Book) -> Void) {
        _model = StateObject(wrappedValue: GlobalBookSearchModel(repository: repository, sortOrder: sortOrder))
        self.onOpenBook = onOpenBook
    }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 16) {
                searchBar.padding(.horizontal, 16).padding(.top, 16)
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
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .regular)).foregroundColor(.secondary)
            FocusableSearchTextField(text: Binding(get: { model.keyword }, set: { model.changeKeyword($0) }),
                placeholder: NSLocalizedString("search.field.placeholder", comment: ""),
                focusToken: searchFocusToken, isActive: isVisible) {
                    focusTask?.cancel()
                    model.submit()
                }
                .frame(height: searchBarHeight)
            if !model.keyword.isEmpty {
                Button { model.changeKeyword("") } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundColor(.secondary)
                }.accessibilityLabel(Text("search.clearInput"))
            }
        }
        .padding(.horizontal, 10)
        .frame(height: searchBarHeight)
        .background(Color(.tertiarySystemFill))
        .clipShape(RoundedRectangle(cornerRadius: SearchBarStyle.cornerRadius, style: .continuous))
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

struct FocusableSearchTextField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let focusToken: Int
    let isActive: Bool
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, onSubmit: onSubmit) }

    func makeUIView(context: Context) -> SearchTextField {
        let textField = SearchTextField()
        textField.borderStyle = .none
        textField.backgroundColor = .clear
        textField.font = .preferredFont(forTextStyle: .body)
        textField.adjustsFontForContentSizeCategory = true
        textField.textColor = .label
        textField.tintColor = UIColor(named: "AccentColor")
        textField.returnKeyType = .search
        textField.autocapitalizationType = .none
        textField.autocorrectionType = .no
        textField.clearButtonMode = .never
        textField.delegate = context.coordinator
        textField.addTarget(context.coordinator, action: #selector(Coordinator.textDidChange(_:)), for: .editingChanged)
        return textField
    }

    func updateUIView(_ textField: SearchTextField, context: Context) {
        context.coordinator.update(text: $text, onSubmit: onSubmit)
        context.coordinator.synchronize(text, into: textField)
        textField.placeholder = placeholder
        textField.isSearchActive = isActive
        guard isActive, focusToken != context.coordinator.lastFocusToken else { return }
        context.coordinator.lastFocusToken = focusToken
        textField.focusWhenReady()
    }

    static func dismantleUIView(_ uiView: SearchTextField, coordinator: Coordinator) {
        uiView.isSearchActive = false
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        @Binding private var text: String
        private var onSubmit: () -> Void
        private var isSynchronizingText = false
        var lastFocusToken = 0
        init(text: Binding<String>, onSubmit: @escaping () -> Void) { _text = text; self.onSubmit = onSubmit }
        func update(text: Binding<String>, onSubmit: @escaping () -> Void) { _text = text; self.onSubmit = onSubmit }
        func synchronize(_ value: String, into textField: SearchTextField) {
            isSynchronizingText = true
            defer { isSynchronizingText = false }
            textField.synchronizeText(value)
        }
        @objc func textDidChange(_ textField: UITextField) {
            // 只把已提交的文本交给实时搜索，组字期间保留键盘自己的候选状态。
            guard !isSynchronizingText, textField.markedTextRange == nil else { return }
            text = textField.text ?? ""
        }
        func textFieldDidChangeSelection(_ textField: UITextField) { textDidChange(textField) }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            (textField as? SearchTextField)?.cancelPendingFocus()
            // 搜索键显式结束组字并同步最终文本，不依赖收键盘后的编辑事件。
            textField.unmarkText()
            textField.resignFirstResponder()
            text = textField.text ?? ""
            onSubmit()
            return true
        }
    }

    final class SearchTextField: UITextField {
        private var needsFocus = false
        var isSearchActive = false {
            didSet { if !isSearchActive { needsFocus = false; resignFirstResponder() } }
        }
        func synchronizeText(_ value: String) {
            guard markedTextRange == nil, text != value else { return }
            text = value
        }
        func cancelPendingFocus() { needsFocus = false }
        func focusWhenReady() { needsFocus = true; requestFocusIfPossible() }
        override func didMoveToWindow() { super.didMoveToWindow(); requestFocusIfPossible() }
        private func requestFocusIfPossible() {
            guard needsFocus, isSearchActive, window != nil, !isFirstResponder else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, needsFocus, isSearchActive, window != nil else { return }
                needsFocus = false
                becomeFirstResponder()
            }
        }
    }
}

private enum SearchBarStyle {
    static let height: CGFloat = 36
    static let cornerRadius: CGFloat = 10
}
