import Foundation
import SwiftUI

@MainActor
final class RandomBookPickerModel: ObservableObject {
    private(set) var scopeOptions: [RandomPickerScope] = [.ungrouped]
    private var groupNames: [UUID: String] = [:]
    private var scopeCounts: [RandomPickerScope: Int] = [:]
    private var bookIndexes: [UUID: Int] = [:]
    private(set) var candidateBooks: [Book] = []
    @Published private(set) var books: [Book] = []
    @Published private(set) var selectedScopes: Set<RandomPickerScope> = []
    @Published private(set) var pickerState = RandomPickerState.default
    @Published private(set) var carouselBooks: [Book] = []
    @Published private(set) var carouselOffset: CGFloat = 0
    @Published private(set) var carouselOpacity: Double = 1
    @Published private(set) var resultBook: Book?
    @Published private(set) var highlightedIndex: Int?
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
    private(set) var drawTask: Task<Void, Never>?
    private var loadGeneration = 0

    var isDrawing: Bool { activeDraw != nil }
    var pendingWinner: Book? { activeDraw?.winner }

    init(repository: any LibraryRepository) {
        self.repository = repository
    }

    deinit {
        drawTask?.cancel()
    }

    private var selectedScopeList: [RandomPickerScope] {
        scopeOptions.filter { selectedScopes.contains($0) }
    }

    private static func scope(of book: Book) -> RandomPickerScope {
        book.groupID.map(RandomPickerScope.group) ?? .ungrouped
    }

    var recentBooks: [Book] {
        pickerState.recentBookIDs.compactMap { bookIndexes[$0] }.map { books[$0] }
    }

    func loadPickerData() async {
        guard !isDrawing else { return }
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer { if loadGeneration == generation { isLoading = false } }
        // 重新进页会创建新模型，读取前应等同一书库中的旧页面写完。
        while let pending = repository.pickerWrites.pending {
            await pending.value
            guard generation == loadGeneration, !Task.isCancelled else { return }
        }
        do {
            async let fetchedGroups = repository.fetchGroups()
            async let fetchedBooks = repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
            async let fetchedState = repository.fetchRandomPickerState()
            let groups = try await fetchedGroups
            let books = try await fetchedBooks
            let state = try await fetchedState
            try Task.checkCancellation()
            guard generation == loadGeneration else { return }
            scopeOptions = [.ungrouped] + groups.map { .group($0.id) }
            groupNames = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.name) })
            bookIndexes = Dictionary(uniqueKeysWithValues: books.enumerated().map { ($0.element.id, $0.offset) })
            scopeCounts = books.reduce(into: [:]) { $0[Self.scope(of: $1), default: 0] += 1 }
            self.books = books
            pickerState = state
            applyPersistedScopes()
            pruneMissingPickerStateEntries()
            if let resultBook { self.resultBook = bookIndexes[resultBook.id].map { books[$0] } }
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
        let options = Set(scopeOptions)
        if let persistedScopes = pickerState.selectedScopes {
            let filtered = options.intersection(persistedScopes)
            selectedScopes = filtered.isEmpty && !persistedScopes.isEmpty
                ? options
                : filtered
        } else {
            selectedScopes = options
        }
    }

    private func pruneMissingPickerStateEntries() {
        let bookIDs = bookIndexes.keys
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
        if selectedScopes.isEmpty { candidateBooks = [] }
        else if selectedScopes.isSuperset(of: scopeCounts.keys) { candidateBooks = books }
        else { candidateBooks = books.filter { selectedScopes.contains(Self.scope(of: $0)) } }
        let candidates = candidateBooks
        let previous = ([resultBook].compactMap { $0 } + recentBooks).first { selectedScopes.contains(Self.scope(of: $0)) }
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
        resultBook = nil
        highlightedIndex = nil
        refreshCarouselSeed()
        persistPickerState()
    }

    var allScopesSelected: Bool { selectedScopes.count == scopeOptions.count }
    func toggleAllScopes() {
        guard hasLoadedData, !isLoading, !isDrawing else { return }
        selectedScopes = allScopesSelected ? [] : Set(scopeOptions)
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
            return groupNames[id]
                ?? NSLocalizedString("sidebar.untitledGroup", comment: "")
        }
    }

    func bookCount(for scope: RandomPickerScope) -> Int {
        scopeCounts[scope, default: 0]
    }

    func startDraw(reduceMotion: Bool = false) {
        guard hasLoadedData, !isLoading, !isDrawing else { return }
        let candidates = candidateBooks
        guard !candidates.isEmpty else {
            return
        }

        var state = pickerState.normalized
        var availableBooks = candidates.filter { !state.cooldownBookIDs.contains($0.id) }
        if availableBooks.isEmpty {
            state.cooldownBookIDs.removeAll { id in
                guard let index = bookIndexes[id] else { return false }
                return selectedScopes.contains(Self.scope(of: books[index]))
            }
            availableBooks = candidates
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
                withAnimation(.timingCurve(0.42, 0.0, 0.24, 1.0, duration: 2.2)) {
                    carouselOffset = target
                }
                try await Task.sleep(nanoseconds: 2_200_000_000)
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

    private static func previewSequence(candidates: [Book], after anchor: Book, count: Int = 8) -> [Book] {
        guard candidates.count > 1, var previous = candidates.firstIndex(where: { $0.id == anchor.id }) else { return [] }
        // 等概率抽取其余 n-1 个位置，再跳过上一张。每一帧无需分配过滤后的书单。
        return (0..<count).map { _ in
            let index = Int.random(in: 0..<(candidates.count - 1))
            previous = index >= previous ? index + 1 : index
            return candidates[previous]
        }
    }

    static func animationSequence(candidates: [Book], winner: Book) -> [Book] {
        let spinCount = max(6, min(12, candidates.count * 3))
        let sequence = previewSequence(candidates: candidates, after: winner, count: spinCount)
        return Array(sequence.reversed()) + [winner]
    }

    private func persistPickerState() {
        var state = pickerState
        state.selectedScopes = selectedScopeList
        pickerState = state.normalized
        let repository = repository
        let nextState = pickerState
        let writes = repository.pickerWrites
        let previousSave = writes.pending
        let id = UUID()
        writes.id = id
        writes.pending = Task { [weak self] in
            defer { if writes.id == id { writes.pending = nil } }
            await previousSave?.value
            do {
                try await repository.saveRandomPickerState(nextState)
            } catch {
                self?.errorMessage = error.localizedDescription
            }
        }
    }
}
