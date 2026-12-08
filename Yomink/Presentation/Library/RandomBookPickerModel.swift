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
    @Published private(set) var resultBook: Book?
    @Published private(set) var highlightedIndex: Int?
    @Published private(set) var showsCooldownResetMessage = false
    @Published var errorMessage: String?
    @Published private var activeDraw: Draw?

    let cardWidth: CGFloat = 126
    let cardHeight: CGFloat = 226
    let cardSpacing: CGFloat = 12

    private struct Draw {
        let id = UUID()
        let winner: Book
        let targetIndex: Int
        let baseState: RandomPickerState
    }

    private let repository: any LibraryRepository
    private var drawTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var saveID = UUID()
    private var cooldownMessageTask: Task<Void, Never>?

    var isDrawing: Bool { activeDraw != nil }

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
        pickerState.recentBookIDs.compactMap { id in
            books.first { $0.id == id }
        }
    }

    func loadPickerData() async {
        await saveTask?.value
        do {
            async let fetchedGroups = repository.fetchGroups()
            async let fetchedBooks = repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
            async let fetchedState = repository.fetchRandomPickerState()
            let groups = try await fetchedGroups
            let books = try await fetchedBooks
            let state = try await fetchedState
            try Task.checkCancellation()
            self.groups = groups
            self.books = books
            pickerState = state
            applyPersistedScopes()
            pruneMissingPickerStateEntries()
            if !isDrawing { refreshCarouselSeed() }
        } catch is CancellationError {
        } catch {
            errorMessage = error.localizedDescription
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
        let sourceBooks = resultBook.map { [$0] } ?? Array(candidateBooks.prefix(8))
        carouselBooks = sourceBooks
        highlightedIndex = resultBook == nil ? nil : 0
        carouselOffset = 0
    }

    func toggleScope(_ scope: RandomPickerScope) {
        guard !isDrawing else { return }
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

    func startDraw() {
        guard !isDrawing else { return }
        let candidates = candidateBooks
        guard !candidates.isEmpty else {
            return
        }

        var state = pickerState.normalized
        let candidateIDs = Set(candidates.map(\.id))
        var availableBooks = candidates.filter { !state.recentBookIDs.contains($0.id) }
        if availableBooks.isEmpty {
            state.recentBookIDs.removeAll { candidateIDs.contains($0) }
            availableBooks = candidates
            showCooldownResetMessage()
        }

        guard let winner = availableBooks.randomElement() else {
            return
        }

        resultBook = nil
        highlightedIndex = nil

        let sequence = animationSequence(candidates: candidates, winner: winner)
        let targetIndex = sequence.count - 1
        let draw = Draw(winner: winner, targetIndex: targetIndex, baseState: state.normalized)
        activeDraw = draw
        carouselBooks = sequence
        carouselOffset = 0

        drawTask = Task { [weak self] in
            guard let self else { return }
            await self.runDrawAnimation(draw)
        }
    }

    private func runDrawAnimation(_ draw: Draw) async {
        let targetIndex = draw.targetIndex
        let stride = cardWidth + cardSpacing
        let targetOffset = -stride * CGFloat(targetIndex)
        let overshootOffset = targetOffset - min(18, stride * 0.14)
        let duration: TimeInterval = 2.72
        let startDate = Date()

        while shouldContinueDraw(draw.id) {
            let elapsed = Date().timeIntervalSince(startDate)
            let progress = min(max(elapsed / duration, 0), 1)
            let easedProgress = drawAnimationProgress(progress)

            var transaction = Transaction()
            transaction.animation = nil
            withTransaction(transaction) {
                carouselOffset = overshootOffset * CGFloat(easedProgress)
            }

            if progress >= 1 {
                break
            }

            try? await Task.sleep(nanoseconds: 16_000_000)
        }

        guard shouldContinueDraw(draw.id) else {
            return
        }

        withAnimation(.interpolatingSpring(stiffness: 210, damping: 18)) {
            carouselOffset = targetOffset
            highlightedIndex = targetIndex
        }
        try? await Task.sleep(nanoseconds: 260_000_000)
        guard shouldContinueDraw(draw.id) else {
            return
        }

        finishDraw(draw)
    }

    private func drawAnimationProgress(_ progress: Double) -> Double {
        let clampedProgress = min(max(progress, 0), 1)
        return clampedProgress * clampedProgress * clampedProgress
            * (clampedProgress * (clampedProgress * 6 - 15) + 10)
    }

    func cancelDraw() {
        drawTask?.cancel()
        drawTask = nil
        activeDraw = nil
        cooldownMessageTask?.cancel()
        cooldownMessageTask = nil
        showsCooldownResetMessage = false
        refreshCarouselSeed()
    }

    func skipAnimation() {
        guard let draw = activeDraw else { return }
        drawTask?.cancel()
        drawTask = nil
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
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
        nextState.recentBookIDs = Array(nextState.recentBookIDs.prefix(RandomPickerState.cooldownLimit))
        nextState.drawCounts[draw.winner.id, default: 0] += 1
        pickerState = nextState.normalized
        persistPickerState()
    }

    private func animationSequence(candidates: [Book], winner: Book) -> [Book] {
        var sequence: [Book] = []
        let spinCount = max(18, min(30, candidates.count * 6))
        for _ in 0..<spinCount {
            if let book = candidates.randomElement() {
                sequence.append(book)
            }
        }
        sequence.append(winner)
        return sequence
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
