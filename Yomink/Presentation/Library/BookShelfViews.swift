import Foundation
import SwiftUI
import UIKit

struct BookShelfItemButton<Content: View>: View {
    private let isSelected: Bool
    @State private var suppressNextTap = false
    private let content: () -> Content
    private let action: () -> Void
    private let longPressAction: (() -> Void)?

    init(
        isSelected: Bool,
        @ViewBuilder content: @escaping () -> Content,
        action: @escaping () -> Void,
        longPressAction: (() -> Void)? = nil
    ) {
        self.isSelected = isSelected
        self.content = content
        self.action = action
        self.longPressAction = longPressAction
    }

    var body: some View {
        if let longPressAction {
            tappableContent
                .onLongPressGesture(minimumDuration: 0.18) {
                    suppressNextTap = true
                    longPressAction()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        suppressNextTap = false
                    }
                }
        } else {
            tappableContent
        }
    }

    private var tappableContent: some View {
        content()
            .contentShape(Rectangle())
            .onTapGesture {
                guard !suppressNextTap else {
                    suppressNextTap = false
                    return
                }
                action()
            }
            .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct BookRowView: View {
    private let book: Book
    private let isSelecting: Bool
    private let isSelected: Bool
    private let hasSelection: Bool
    @Environment(\.colorScheme) private var colorScheme

    init(book: Book, isSelecting: Bool, isSelected: Bool, hasSelection: Bool = false) {
        self.book = book
        self.isSelecting = isSelecting
        self.isSelected = isSelected
        self.hasSelection = hasSelection
    }

    private var contentOpacity: Double { isSelecting && !isSelected && hasSelection ? 0.62 : 1 }

    var body: some View {
        HStack(alignment: .center, spacing: BookListStyle.coverTrailingSpacing) {
            if isSelecting { SelectionCheckmark(isSelected: isSelected, onCover: false) }
            bookContent.opacity(contentOpacity)
        }
        .padding(.horizontal, LibraryPageStyle.horizontalInset)
        .padding(.vertical, BookListStyle.verticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelecting && isSelected ? Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.08) : Color.clear)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var bookContent: some View {
        HStack(alignment: .top, spacing: BookListStyle.coverTrailingSpacing) {
            thumbnailView

            VStack(alignment: .leading, spacing: 8) {
                Text(displayTitle)
                    .font(.body)
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                HStack(spacing: 8) {
                    PreciseProgressBar(value: clampedProgress)
                        .frame(maxWidth: 120)
                        .frame(height: BookListStyle.progressHeight)

                    Text(progressText)
                        .font(.footnote)
                        .foregroundColor(BookCoverStyle.progressText)
                        .lineLimit(1)
                        .monospacedDigit()
                }
            }
            .frame(maxWidth: .infinity, minHeight: BookListStyle.coverHeight, alignment: .topLeading)
            .padding(.top, BookListStyle.textTopOffset)
        }
    }

    private var thumbnailView: some View {
        BookCoverPlaceholder(
            title: book.title,
            initialFontSize: BookListStyle.coverInitialFontSize
        )
        .frame(
            width: BookListStyle.coverWidth,
            height: BookListStyle.coverHeight
        )
    }

    private var displayTitle: String {
        let trimmed = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : trimmed
    }

    private var clampedProgress: Double {
        min(max(book.progressPercentage, 0), 1)
    }

    private var progressText: String {
        ReadingProgressFormatter.percentString(from: clampedProgress)
    }
}

struct BookGridItemView: View {
    @ScaledMetric(relativeTo: .subheadline) private var titleFontSize: CGFloat = 14
    private let book: Book
    private let isSelecting: Bool
    private let isSelected: Bool
    private let hasSelection: Bool
    @Environment(\.colorScheme) private var colorScheme

    init(book: Book, isSelecting: Bool, isSelected: Bool, hasSelection: Bool = false) {
        self.book = book
        self.isSelecting = isSelecting
        self.isSelected = isSelected
        self.hasSelection = hasSelection
    }

    private var contentOpacity: Double { isSelecting && !isSelected && hasSelection ? 0.62 : 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            coverView

            Text(displayTitle)
                .font(.system(size: titleFontSize))
                .foregroundColor(.primary)
                .lineLimit(2)
                .truncationMode(.tail)
                .fixedSize(horizontal: false, vertical: true)
                .opacity(contentOpacity)

            Text(progressText)
                .font(.caption)
                .foregroundColor(BookCoverStyle.progressText)
                .lineLimit(1)
                .truncationMode(.tail)
                .monospacedDigit()
                .opacity(contentOpacity)
        }
        .padding(.horizontal, BookGridStyle.coverHorizontalInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var coverView: some View {
        BookCoverPlaceholder(
            title: book.title,
            initialFontSize: BookGridStyle.coverInitialFontSize
        )
        .aspectRatio(BookCoverStyle.aspectRatio, contentMode: .fit)
        .overlay {
            if isSelecting && isSelected {
                RoundedRectangle(cornerRadius: BookCoverStyle.cornerRadius)
                    .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.10))
                    .allowsHitTesting(false)
            }
        }
        .opacity(contentOpacity)
        .overlay(alignment: .bottomTrailing) {
            if isSelecting {
                SelectionCheckmark(isSelected: isSelected, onCover: true).padding(6)
            }
        }
    }

    private var displayTitle: String {
        let trimmed = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : trimmed
    }

    private var clampedProgress: Double {
        min(max(book.progressPercentage, 0), 1)
    }

    private var progressText: String {
        let progress = ReadingProgressFormatter.percentString(from: clampedProgress)
        return String(
            format: NSLocalizedString("library.grid.progress", comment: ""),
            progress
        )
    }
}

/// 共用封面只呈现书籍外观，多选装饰由列表和网格自己定位。
struct BookCoverPlaceholder: View {
    let title: String
    let initialFontSize: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: BookCoverStyle.cornerRadius)
            .fill(BookCoverStyle.background)
            .overlay {
                Text(verbatim: coverInitial)
                    .font(.system(size: initialFontSize, weight: .semibold))
                    .foregroundColor(BookCoverStyle.coverText)
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            }
    }

    private var coverInitial: String {
        title.firstBookCoverCharacter.map(String.init)
            ?? NSLocalizedString("library.cover.fallbackInitial", comment: "")
    }
}

private struct SelectionCheckmark: View {
    let isSelected: Bool
    let onCover: Bool

    var body: some View {
        Group {
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, Color.accentColor)
                    .background(Circle().fill(Color.accentColor))
                    .overlay {
                        if onCover { Circle().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 1.5) }
                    }
                    .shadow(color: onCover ? .black.opacity(0.1) : .clear, radius: 1, y: 1)
            } else {
                Image(systemName: "circle")
                    .foregroundColor(Color(uiColor: onCover ? .secondaryLabel : .tertiaryLabel))
            }
        }
        .font(.title3)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct PreciseProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { proxy in
            let clampedValue = min(max(value, 0), 1)
            let fillWidth = proxy.size.width * clampedValue

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(.systemGray5))

                if fillWidth > 0 {
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: fillWidth)
                }
            }
        }
        .accessibilityValue(Text(progressText))
    }

    private var progressText: String {
        ReadingProgressFormatter.percentString(from: value)
    }
}

private enum BookListStyle {
    static let coverWidth: CGFloat = 60
    static let coverHeight: CGFloat = 84
    static let coverInitialFontSize: CGFloat = 32
    static let coverTrailingSpacing: CGFloat = 14
    static let progressHeight: CGFloat = 4
    static let textTopOffset: CGFloat = 5
    static let verticalPadding: CGFloat = 12
}

enum BookGridStyle {
    static let columnSpacing: CGFloat = 14
    static let rowSpacing: CGFloat = 22
    fileprivate static let coverHorizontalInset: CGFloat = 6
    fileprivate static let coverInitialFontSize: CGFloat = 40
}

enum BookCoverStyle {
    static let aspectRatio: CGFloat = 3.0 / 4.0
    static let cornerRadius: CGFloat = 5
    static let background = Color(.systemGray5)
    static let coverText = Color(.secondaryLabel)
    static let progressText = Color(.systemGray)
}

struct FixedWidthImportBatchCountText: View {
    private let text: String

    init(text: String) {
        self.text = text
    }

    var body: some View {
        ZStack(alignment: .center) {
            Text(verbatim: "999/999")
                .font(.subheadline.monospacedDigit())
                .hidden()

            Text(verbatim: text)
                .font(.subheadline.monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: 22, alignment: .center)
    }
}

private extension String {
    var firstBookCoverCharacter: Character? {
        trimmingCharacters(in: .whitespacesAndNewlines)
            .first { character in
                character.unicodeScalars.contains { scalar in
                    CharacterSet.letters.contains(scalar)
                }
            }
    }
}
