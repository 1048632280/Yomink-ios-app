import Foundation
import SwiftUI
import UIKit

struct RandomPickerStatsPage: View {
    let books: [Book]
    let pickerState: RandomPickerState
    let onOpenBook: (Book) -> Void

    private var rankedBooks: [RandomPickerRankedBook] {
        let bookLookup = Dictionary(uniqueKeysWithValues: books.map { ($0.id, $0) })
        return pickerState.drawCounts.compactMap { entry -> RandomPickerCountedBook? in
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
                        BookCoverPlaceholder(title: item.book.title, initialFontSize: rank == 1 ? 40 : 32)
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

                BookCoverPlaceholder(title: item.book.title, initialFontSize: 22)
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
            BookCoverPlaceholder(title: displayTitle, initialFontSize: 40)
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
            BookCoverPlaceholder(title: displayTitle, initialFontSize: 24)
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

/// 最近记录分两步抽出旧卡、推入首位，所有过渡都裁剪在白卡内部。
struct RandomPickerHistoryStrip: View {
    let books: [Book]
    let drawCount: Int
    let onOpenBook: (Book) -> Void
    @State private var displayed: [Book] = []
    @State private var initialized = false
    @State private var lastDrawCount = 0
    private struct Update: Hashable {
        let ids: [UUID]
        let count: Int
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 14) {
                    if books.isEmpty {
                        Text("randomPicker.history.empty").font(.subheadline).foregroundColor(.secondary)
                            .frame(minHeight: 90)
                    }
                    ForEach(displayed) { book in
                        Button { onOpenBook(book) } label: { RandomPickerHistoryCard(book: book) }
                            .buttonStyle(.plain).id(book.id)
                            .transition(.asymmetric(insertion: .move(edge: .leading).combined(with: .opacity),
                                removal: .offset(y: -36).combined(with: .opacity)))
                    }
                }.padding(14).frame(minHeight: 118, alignment: .topLeading)
            }
            .task(id: Update(ids: books.map(\.id), count: drawCount)) {
                guard initialized else { displayed = books; lastDrawCount = drawCount; initialized = true; return }
                let newDraw = lastDrawCount != drawCount
                lastDrawCount = drawCount
                let target = books
                guard let first = target.first else { displayed = []; return }
                guard newDraw || displayed.map(\.id) != target.map(\.id) else { displayed = target; return }
                if reduceMotion { displayed = target; return }
                // 不让同一本书横穿其他卡片：先移出旧位置，再从白卡左侧推入。
                withAnimation(.easeInOut(duration: 0.18)) {
                    displayed.removeAll { old in old.id == first.id || !target.contains(where: { $0.id == old.id }) }
                }
                do { try await Task.sleep(nanoseconds: 190_000_000) } catch { return }
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.24)) {
                    displayed = target
                    proxy.scrollTo(first.id, anchor: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, minHeight: 118, alignment: .leading)
        .clipped()
    }
}
