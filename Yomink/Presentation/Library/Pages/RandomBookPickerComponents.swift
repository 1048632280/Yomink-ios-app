import Foundation
import SwiftUI
import UIKit

struct RandomPickerStatsPage: View {
    private let rankedBooks: [RandomPickerRankedBook]
    let onOpenBook: (Book) -> Void

    init(books: [Book], pickerState: RandomPickerState, onOpenBook: @escaping (Book) -> Void) {
        self.onOpenBook = onOpenBook
        let bookLookup = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        rankedBooks = pickerState.drawCounts.compactMap { entry -> RandomPickerCountedBook? in
            guard entry.value > 0,
                  let book = bookLookup[entry.key]
            else {
                return nil
            }
            return RandomPickerCountedBook(book: book, count: entry.value)
        }
        .sorted { lhs, rhs in
            if lhs.count != rhs.count {
                return lhs.count > rhs.count
            }
            let titleOrder = lhs.book.title.localizedStandardCompare(rhs.book.title)
            if titleOrder != .orderedSame {
                return titleOrder == .orderedAscending
            }
            return lhs.book.id.uuidString < rhs.book.id.uuidString
        }
        .prefix(10)
        .enumerated()
        .map { index, item in
            RandomPickerRankedBook(rank: index + 1, book: item.book, count: item.count)
        }
    }

    private var remainingRankedBooks: [RandomPickerRankedBook] {
        Array(rankedBooks.dropFirst(3))
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            if rankedBooks.isEmpty {
                Text("randomPicker.stats.empty")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(spacing: 20) {
                        podiumSection
                        leaderboardSection
                    }
                    .padding(.horizontal, LibraryPageStyle.horizontalInset)
                    .padding(.top, 20)
                    .padding(.bottom, 32)
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("randomPicker.stats.title")
    }

    private var podiumSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .bottom, spacing: 10) {
                podiumColumn(item: rankedBook(forRank: 2), rank: 2, coverWidth: 84, baseHeight: 58)
                podiumColumn(item: rankedBook(forRank: 1), rank: 1, coverWidth: 105, baseHeight: 74)
                podiumColumn(item: rankedBook(forRank: 3), rank: 3, coverWidth: 78, baseHeight: 50)
            }
            .padding(.horizontal, 6).padding(.top, 4)
        }
    }

    private func podiumBorderColor(for rank: Int) -> Color {
        Color(uiColor: UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            switch rank {
            case 1:
                return isDark
                    ? UIColor(red: 0.85, green: 0.73, blue: 0.45, alpha: 1)
                    : UIColor(red: 0.72, green: 0.60, blue: 0.35, alpha: 1)
            case 2:
                return isDark
                    ? UIColor(red: 0.70, green: 0.76, blue: 0.82, alpha: 1)
                    : UIColor(red: 0.53, green: 0.59, blue: 0.65, alpha: 1)
            default:
                return isDark
                    ? UIColor(red: 0.81, green: 0.63, blue: 0.51, alpha: 1)
                    : UIColor(red: 0.71, green: 0.53, blue: 0.41, alpha: 1)
            }
        })
    }

    private func rankedBook(forRank rank: Int) -> RandomPickerRankedBook? {
        rankedBooks.first { $0.rank == rank }
    }

    private func podiumColumn(item: RandomPickerRankedBook?, rank: Int, coverWidth: CGFloat, baseHeight: CGFloat) -> some View {
        VStack(spacing: 8) {
            if let item {
                Button { onOpenBook(item.book) } label: {
                    VStack(spacing: 8) {
                        BookCoverPlaceholder(bookID: item.book.id, title: item.book.title, initialFontSize: rank == 1 ? 40 : 32)
                            .aspectRatio(BookCoverStyle.aspectRatio, contentMode: .fit)
                            .frame(maxWidth: coverWidth)
                            .overlay {
                                RoundedRectangle(cornerRadius: BookCoverStyle.cornerRadius, style: .continuous)
                                    .strokeBorder(podiumBorderColor(for: rank), lineWidth: 1)
                            }
                            .shadow(color: .black.opacity(0.1), radius: 5, x: 0, y: 3)
                        Text(displayTitle(for: item.book))
                            .font(rank == 1 ? .subheadline.weight(.semibold) : .caption)
                            .foregroundColor(.primary).lineLimit(2).multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity)
                }.buttonStyle(.plain)
                VStack(spacing: 4) {
                    Text(verbatim: "\(rank)").font(.title3.bold()).foregroundColor(podiumBorderColor(for: rank))
                    Text(countText(item.count)).font(.caption).foregroundColor(.secondary)
                        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 4).padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: baseHeight)
                .background(podiumBorderColor(for: rank).opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                Color.clear.frame(height: baseHeight)
            }
        }.frame(maxWidth: .infinity)
    }

    @ViewBuilder private var leaderboardSection: some View {
        if !remainingRankedBooks.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("randomPicker.stats.more").font(.footnote).foregroundColor(.secondary).padding(.leading, 14)
                VStack(spacing: 0) {
                    ForEach(remainingRankedBooks) { item in
                        RandomPickerStatsRow(item: item, countText: countText(item.count), onOpenBook: onOpenBook)
                        if item.id != remainingRankedBooks.last?.id {
                            Divider().overlay(Color(uiColor: .separator)).padding(.leading, 76)
                        }
                    }
                }
                .background(LibraryPageStyle.surface)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func displayTitle(for book: Book) -> String {
        let trimmed = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : trimmed
    }

    private func countText(_ count: Int) -> String {
        String(
            format: NSLocalizedString("randomPicker.stats.count", comment: ""),
            count
        )
    }
}

private struct RandomPickerCountedBook: Equatable {
    let book: Book
    let count: Int
}

private struct RandomPickerRankedBook: Identifiable, Equatable {
    let rank: Int
    let book: Book
    let count: Int

    var id: UUID {
        book.id
    }
}

private struct RandomPickerStatsRow: View {
    let item: RandomPickerRankedBook
    let countText: String
    let onOpenBook: (Book) -> Void

    var body: some View {
        Button {
            onOpenBook(item.book)
        } label: {
            HStack(spacing: 12) {
                Text(verbatim: "\(item.rank)")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.secondary)
                    .frame(width: 24)

                BookCoverPlaceholder(bookID: item.book.id, title: item.book.title, initialFontSize: 22)
                    .frame(width: 42, height: 42 / BookCoverStyle.aspectRatio)

                Text(displayTitle)
                    .font(.subheadline)
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text(countText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var displayTitle: String {
        let trimmed = item.book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : trimmed
    }
}

struct RandomPickerCarousel: View, Animatable {
    let books: [Book]
    var offset: CGFloat
    let cardWidth: CGFloat
    let cardHeight: CGFloat
    let spacing: CGFloat
    let resultID: UUID?
    let highlightedIndex: Int?
    let onOpenBook: (Book) -> Void

    var animatableData: CGFloat {
        get { offset }
        set { offset = newValue }
    }

    static func cardCenterX(index: Int, offset: CGFloat, viewportWidth: CGFloat, cardWidth: CGFloat, spacing: CGFloat) -> CGFloat {
        viewportWidth / 2 + CGFloat(index) * (cardWidth + spacing) + offset
    }

    var body: some View {
        GeometryReader { proxy in
            HStack(alignment: .top, spacing: spacing) {
                ForEach(Array(books.enumerated()), id: \.offset) { index, book in
                    let center = Self.cardCenterX(index: index, offset: offset, viewportWidth: proxy.size.width,
                        cardWidth: cardWidth, spacing: spacing)
                    let distance = min(abs(center - proxy.size.width / 2) / (cardWidth + spacing), 1)
                    let isResult = resultID == book.id && highlightedIndex == index
                    Button { if isResult { onOpenBook(book) } } label: {
                        RandomPickerBookCard(book: book)
                            .frame(width: cardWidth, height: cardHeight, alignment: .top)
                    }
                    .buttonStyle(.plain).allowsHitTesting(isResult).accessibilityHidden(!isResult)
                    .scaleEffect((1 - distance * 0.08) * (isResult ? 1.03 : 1))
                    .animation(.easeOut(duration: 0.18), value: isResult)
                    .opacity(1 - Double(distance) * 0.24)
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .offset(x: offset + (proxy.size.width - cardWidth) / 2)
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
            // offset 已由外层 Animatable 插值，内部禁止再次隐式插值，避免反向追赶。
            .transaction { $0.animation = nil }
        }
        // 上下留出投影空间，渐隐只发生在两侧，不切掉封面阴影。
        .padding(.vertical, 16)
        .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.07),
            .init(color: .black, location: 0.93), .init(color: .clear, location: 1)], startPoint: .leading, endPoint: .trailing))
        .clipped()
    }
}

struct RandomPickerBookCard: View {
    let book: Book
    private let coverWidth: CGFloat = 106

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            BookCoverPlaceholder(bookID: book.id, title: displayTitle, initialFontSize: 40)
                .frame(width: coverWidth, height: coverWidth / BookCoverStyle.aspectRatio)
                .shadow(color: .black.opacity(0.12), radius: 6, x: 0, y: 4)
            Text(displayTitle).font(.subheadline.weight(.medium)).foregroundColor(.primary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            Text(ReadingProgressFormatter.percentString(from: book.progressPercentage))
                .font(.caption).foregroundColor(.secondary).monospacedDigit()
        }
        .frame(width: coverWidth, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var displayTitle: String {
        let trimmed = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : trimmed
    }
}

struct RandomPickerHistoryCard: View {
    let book: Book

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            BookCoverPlaceholder(bookID: book.id, title: displayTitle, initialFontSize: 24)
                .frame(width: 60, height: 60 / BookCoverStyle.aspectRatio)

            Text(displayTitle)
                .font(.caption)
                .foregroundColor(.primary)
                .lineLimit(2)
                .frame(width: 60, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(width: 60, alignment: .topLeading)
    }

    private var displayTitle: String {
        let trimmed = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : trimmed
    }
}

/// 卡片显示身份与书籍 ID 分离，退出与新插入不会被 SwiftUI 合并成跨卡片移动。
struct RandomPickerHistoryStrip: View {
    let books: [Book]
    let drawCount: Int
    let onOpenBook: (Book) -> Void
    private struct Card: Identifiable {
        let id = UUID()
        var book: Book
    }
    @State private var displayed: [Card] = []
    @State private var initialized = false
    @State private var lastDrawCount = 0
    private struct Update: Hashable {
        let ids: [UUID]
        let count: Int
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(displayed) { card in
                            Button { onOpenBook(card.book) } label: { RandomPickerHistoryCard(book: card.book) }
                                .buttonStyle(.plain).id(card.id)
                                .transition(.asymmetric(insertion: .move(edge: .leading).combined(with: .opacity),
                                    removal: .offset(y: -36).combined(with: .opacity)))
                        }
                    }.padding(14).frame(minHeight: 118, alignment: .topLeading).id("history-start")
                }
                .task(id: Update(ids: books.map(\.id), count: drawCount)) {
                    let target = books
                    guard initialized else {
                        withoutAnimation { displayed = target.map { Card(book: $0) }; lastDrawCount = drawCount; initialized = true }
                        return
                    }
                    let newDraw = lastDrawCount != drawCount
                    lastDrawCount = drawCount
                    guard let first = target.first else { withoutAnimation { displayed = [] }; return }
                    guard newDraw || displayed.map(\.book.id) != target.map(\.id) else {
                        withoutAnimation {
                            displayed = displayed.map { old in
                                var card = old
                                if let book = target.first(where: { $0.id == old.book.id }) { card.book = book }
                                return card
                            }
                        }
                        return
                    }
                    if reduceMotion { withoutAnimation { displayed = target.map { Card(book: $0) } }; return }
                    let removed = displayed.filter { old in old.book.id == first.id || !target.contains(where: { $0.id == old.book.id }) }
                    if !removed.isEmpty {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            displayed.removeAll { card in removed.contains(where: { $0.id == card.id }) }
                        }
                        do { try await Task.sleep(nanoseconds: 190_000_000) } catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    // 定位先完成且不参与动画；插入只负责推入，不与滚动叠加。
                    withoutAnimation {
                        // 新结果可打断上轮退出阶段，按最新尾部快照补齐，不让旧任务留下缺卡。
                        displayed = target.dropFirst().map { book in
                            if var existing = displayed.first(where: { $0.book.id == book.id }) {
                                existing.book = book
                                return existing
                            }
                            return Card(book: book)
                        }
                        proxy.scrollTo("history-start", anchor: .leading)
                    }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    let inserted = Card(book: first)
                    withAnimation(.easeOut(duration: 0.24)) {
                        displayed.insert(inserted, at: 0)
                    }
                }
            }
            if books.isEmpty {
                Text("randomPicker.history.empty").font(.subheadline).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 118).allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 118)
        .clipped()
    }

    private func withoutAnimation(_ update: () -> Void) {
        var transaction = Transaction()
        transaction.animation = nil
        transaction.disablesAnimations = true
        withTransaction(transaction, update)
    }
}
