import Foundation
import SwiftUI

@MainActor
final class RandomBookPickerModel: ObservableObject {
    @Published private(set) var groups: [BookGroup] = []
    @Published private(set) var books: [Book] = []
    @Published private(set) var selectedScopes: Set<RandomPickerScope> = []
    @Published private(set) var pickerState = RandomPickerState.default
    @Published private(set) var carouselBooks: [Book] = []
    @Published private(set) var carouselOffset: CGFloat = 0
    @Published private(set) var carouselOpacity: Double = 1
    @Published private(set) var resultBook: Book?
    @Published private(set) var highlightedIndex: Int?
    @Published private(set) var showsCooldownResetMessage = false
    @Published var errorMessage: String?
    @Published private(set) var hasLoadedData = false
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    @Published private(set) var carouselID = UUID()
    @Published private var activeDraw: Draw?

    let cardWidth: CGFloat = 126
    let cardSpacing: CGFloat = 12

    private struct Draw {
        let id = UUID()
        let winner: Book
        let targetIndex: Int
        let baseState: RandomPickerState
    }

    private let repository: any LibraryRepository
    private var drawTask: Task<Void, Never>?
    private var loadGeneration = 0
    private var saveTask: Task<Void, Never>?
    private var saveID = UUID()
    private var cooldownMessageTask: Task<Void, Never>?

    var isDrawing: Bool { activeDraw != nil }
    var pendingWinner: Book? { activeDraw?.winner }

    init(repository: any LibraryRepository) {
        self.repository = repository
    }

    deinit {
        drawTask?.cancel()
        cooldownMessageTask?.cancel()
    }

    var scopeOptions: [RandomPickerScope] {
        [.ungrouped] + groups.map { .group($0.id) }
    }

    private var selectedScopeList: [RandomPickerScope] {
        scopeOptions.filter { selectedScopes.contains($0) }
    }

    var candidateBooks: [Book] {
        let scopes = selectedScopes
        guard !scopes.isEmpty else {
            return []
        }

        return books.filter { book in
            if book.groupID == nil,
               scopes.contains(.ungrouped) {
                return true
            }
            if let groupID = book.groupID,
               scopes.contains(.group(groupID)) {
                return true
            }
            return false
        }
    }

    var recentBooks: [Book] {
        let lookup = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        return pickerState.recentBookIDs.compactMap { lookup[$0] }
    }

    func loadPickerData() async {
        guard !isDrawing else { return }
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer { if loadGeneration == generation { isLoading = false } }
        await saveTask?.value
        do {
            async let fetchedGroups = repository.fetchGroups()
            async let fetchedBooks = repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
            async let fetchedState = repository.fetchRandomPickerState()
            let groups = try await fetchedGroups
            let books = try await fetchedBooks
            let state = try await fetchedState
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }
            self.groups = groups
            self.books = books
            pickerState = state
            applyPersistedScopes()
            pruneMissingPickerStateEntries()
            if let resultBook { self.resultBook = books.first { $0.id == resultBook.id } }
            refreshCarouselSeed()
            hasLoadedData = true
            loadError = nil
        } catch is CancellationError {
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            loadError = error.localizedDescription
        }
    }

    private func applyPersistedScopes() {
        let options = scopeOptions
        guard !options.isEmpty else {
            selectedScopes = []
            return
        }

        if let persistedScopes = pickerState.selectedScopes {
            let filtered = persistedScopes.filter { options.contains($0) }
            selectedScopes = filtered.isEmpty && !persistedScopes.isEmpty
                ? Set(options)
                : Set(filtered)
        } else {
            selectedScopes = Set(options)
        }
    }

    private func pruneMissingPickerStateEntries() {
        let bookIDs = Set(books.map(\.id))
        var nextState = pickerState
        nextState.recentBookIDs = nextState.recentBookIDs.filter { bookIDs.contains($0) }
        nextState.cooldownBookIDs = nextState.cooldownBookIDs.filter { bookIDs.contains($0) }
        nextState.drawCounts = nextState.drawCounts.filter { entry in
            bookIDs.contains(entry.key) && entry.value > 0
        }
        nextState = nextState.normalized

        guard nextState != pickerState else {
            return
        }
        pickerState = nextState
        persistPickerState()
    }

    private func refreshCarouselSeed() {
        let candidates = candidateBooks
        let previous = resultBook.flatMap { result in candidates.first { $0.id == result.id } }
            ?? pickerState.recentBookIDs.compactMap { id in candidates.first { $0.id == id } }.first
        let anchor = previous ?? candidates.first
        let sourceBooks = anchor.map { [$0] + Self.previewSequence(candidates: candidates, after: $0) } ?? []
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            carouselID = UUID()
            carouselBooks = sourceBooks
            carouselOpacity = 1
            highlightedIndex = resultBook == nil ? nil : 0
            carouselOffset = 0
        }
    }

    func toggleScope(_ scope: RandomPickerScope) {
        guard hasLoadedData, !isLoading, !isDrawing, scopeOptions.contains(scope) else { return }
        if selectedScopes.contains(scope) {
            selectedScopes.remove(scope)
        } else {
            selectedScopes.insert(scope)
        }
        clearCooldownMessage()
        resultBook = nil
        highlightedIndex = nil
        refreshCarouselSeed()
        persistPickerState()
    }

    var allScopesSelected: Bool { !scopeOptions.isEmpty && selectedScopes == Set(scopeOptions) }
    var scopeSelectionSymbol: String {
        allScopesSelected ? "checkmark.circle.fill" : selectedScopes.isEmpty ? "circle" : "minus.circle.fill"
    }

    func toggleAllScopes() {
        guard hasLoadedData, !isLoading, !isDrawing else { return }
        selectedScopes = allScopesSelected ? [] : Set(scopeOptions)
        clearCooldownMessage()
        resultBook = nil
        highlightedIndex = nil
        refreshCarouselSeed()
        persistPickerState()
    }

    func title(for scope: RandomPickerScope) -> String {
        switch scope {
        case .ungrouped:
            return NSLocalizedString("randomPicker.scope.ungrouped", comment: "")
        case let .group(id):
            return groups.first { $0.id == id }?.name
                ?? NSLocalizedString("sidebar.untitledGroup", comment: "")
        }
    }

    func bookCount(for scope: RandomPickerScope) -> Int {
        books.filter { book in
            switch scope {
            case .ungrouped:
                return book.groupID == nil
            case let .group(id):
                return book.groupID == id
            }
        }.count
    }

    func startDraw(reduceMotion: Bool = false) {
        guard hasLoadedData, !isLoading, !isDrawing else { return }
        let candidates = candidateBooks
        guard !candidates.isEmpty else {
            return
        }

        clearCooldownMessage()
        var state = pickerState.normalized
        let candidateIDs = Set(candidates.map(\.id))
        var availableBooks = candidates.filter { !state.cooldownBookIDs.contains($0.id) }
        if availableBooks.isEmpty {
            state.cooldownBookIDs.removeAll { candidateIDs.contains($0) }
            availableBooks = candidates
            if candidates.count > 1 { showCooldownResetMessage() }
        }

        guard let winner = availableBooks.randomElement() else {
            return
        }

        withAnimation(.easeOut(duration: 0.18)) {
            resultBook = nil
            highlightedIndex = nil
        }

        // 保留当前视口中的书和位置，只在右侧画面之外追加本轮动画序列。
        let stride = cardWidth + cardSpacing
        let center = max(0, min(carouselBooks.count - 1, Int((-carouselOffset / stride).rounded())))
        var sequence = carouselBooks
        var startOffset = carouselOffset
        if center > 8 {
            // 丢弃已远离视口的旧卡，原子平移坐标，所有可见卡的屏幕位置保持不变。
            let removed = center - 8
            sequence.removeFirst(removed)
            startOffset += CGFloat(removed) * stride
        }
        let targetIndex: Int
        if candidates.count == 1, let index = sequence.firstIndex(where: { $0.id == winner.id }) {
            targetIndex = index
        } else {
            let tail = reduceMotion ? [winner] : Self.animationSequence(candidates: candidates, winner: winner)
            sequence.append(contentsOf: tail.first?.id == sequence.last?.id ? Array(tail.dropFirst()) : tail)
            targetIndex = sequence.count - 1
            // 中奖位右侧也提前备好邻卡，下次开始无需把可见空白突然换成书。
            sequence.append(contentsOf: Self.previewSequence(candidates: candidates, after: winner))
        }
        let draw = Draw(winner: winner, targetIndex: targetIndex, baseState: state.normalized)
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            if startOffset != carouselOffset { carouselID = UUID() }
            carouselBooks = sequence
            carouselOffset = startOffset
            activeDraw = draw
        }

        drawTask = Task { [weak self] in
            guard let self else { return }
            await self.runDrawAnimation(draw, reduceMotion: reduceMotion)
        }
    }

    private func runDrawAnimation(_ draw: Draw, reduceMotion: Bool) async {
        do {
            // 新一轮先提交起始布局，只在阶段切换发布位移，不再逐帧重建整页。
            try await Task.sleep(nanoseconds: 30_000_000)
            guard shouldContinueDraw(draw.id) else { return }
            let target = -(cardWidth + cardSpacing) * CGFloat(draw.targetIndex)
            if reduceMotion {
                withAnimation(.easeOut(duration: 0.12)) { carouselOpacity = 0 }
                try await Task.sleep(nanoseconds: 120_000_000)
                guard shouldContinueDraw(draw.id) else { return }
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    carouselID = UUID()
                    carouselOffset = target
                }
                withAnimation(.easeIn(duration: 0.12)) { carouselOpacity = 1 }
                try await Task.sleep(nanoseconds: 120_000_000)
            } else if carouselOffset != target {
                // 单调减速，目标就是中心点，不再越线或弹簧回退。
                withAnimation(.timingCurve(0.18, 0.65, 0.24, 1.0, duration: 2.72)) {
                    carouselOffset = target
                }
                try await Task.sleep(nanoseconds: 2_720_000_000)
            }
            guard shouldContinueDraw(draw.id) else { return }
            withAnimation(.easeOut(duration: 0.18)) { highlightedIndex = draw.targetIndex }
            try await Task.sleep(nanoseconds: 180_000_000)
            guard shouldContinueDraw(draw.id) else { return }
            withAnimation(.easeOut(duration: 0.18)) { finishDraw(draw) }
        } catch is CancellationError {
        } catch { }
    }

    func cancelDraw() {
        drawTask?.cancel()
        drawTask = nil
        activeDraw = nil
        clearCooldownMessage()
        refreshCarouselSeed()
    }

    func skipAnimation() {
        guard let draw = activeDraw else { return }
        drawTask?.cancel()
        drawTask = nil
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            carouselID = UUID()
            carouselOpacity = 1
            carouselOffset = -(cardWidth + cardSpacing) * CGFloat(draw.targetIndex)
            highlightedIndex = draw.targetIndex
        }
        finishDraw(draw)
    }

    private func shouldContinueDraw(_ id: UUID) -> Bool {
        !Task.isCancelled && activeDraw?.id == id
    }

    private func finishDraw(_ draw: Draw) {
        guard activeDraw?.id == draw.id else { return }
        highlightedIndex = draw.targetIndex
        resultBook = draw.winner
        activeDraw = nil
        drawTask = nil

        var nextState = draw.baseState
        nextState.selectedScopes = selectedScopeList
        nextState.recentBookIDs.removeAll { $0 == draw.winner.id }
        nextState.recentBookIDs.insert(draw.winner.id, at: 0)
        nextState.recentBookIDs = Array(nextState.recentBookIDs.prefix(RandomPickerState.historyLimit))
        nextState.cooldownBookIDs.removeAll { $0 == draw.winner.id }
        nextState.cooldownBookIDs.insert(draw.winner.id, at: 0)
        nextState.drawCounts[draw.winner.id, default: 0] += 1
        pickerState = nextState.normalized
        persistPickerState()
    }

    private static func previewSequence(candidates: [Book], after anchor: Book) -> [Book] {
        guard candidates.count > 1 else { return [] }
        var sequence: [Book] = []
        var previous = anchor.id
        for _ in 0..<8 {
            guard let next = candidates.filter({ $0.id != previous }).randomElement() else { break }
            sequence.append(next)
            previous = next.id
        }
        return sequence
    }

    static func animationSequence(candidates: [Book], winner: Book) -> [Book] {
        guard candidates.count > 1 else { return [winner] }
        // 从中奖卡往前生成，连最终两张也不会重复，且不会改变已选定的中奖书。
        var reversed = [winner]
        let spinCount = max(18, min(30, candidates.count * 6))
        for _ in 0..<spinCount {
            let alternatives = candidates.filter { $0.id != reversed.last?.id }
            if let next = alternatives.randomElement() { reversed.append(next) }
        }
        return Array(reversed.reversed())
    }

    private func clearCooldownMessage() {
        cooldownMessageTask?.cancel()
        cooldownMessageTask = nil
        showsCooldownResetMessage = false
    }

    private func showCooldownResetMessage() {
        cooldownMessageTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) {
            showsCooldownResetMessage = true
        }
        cooldownMessageTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 2_300_000_000)
                guard let self else { return }
                withAnimation(.easeInOut(duration: 0.18)) {
                    self.showsCooldownResetMessage = false
                }
                self.cooldownMessageTask = nil
            } catch {}
        }
    }

    private func persistPickerState() {
        var state = pickerState
        state.selectedScopes = selectedScopeList
        pickerState = state.normalized
        let repository = repository
        let nextState = pickerState
        let previousSave = saveTask
        let id = UUID()
        saveID = id
        // 按用户操作顺序写入，返回页面前也等待最后一次保存。
        saveTask = Task { [weak self] in
            await previousSave?.value
            do {
                try await repository.saveRandomPickerState(nextState)
            } catch {
                self?.errorMessage = error.localizedDescription
            }
            if self?.saveID == id { self?.saveTask = nil }
        }
    }
}
