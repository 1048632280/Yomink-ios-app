import Foundation
import SwiftUI
import UIKit

enum BookShelfInteraction {
    static let selectionPressDuration: TimeInterval = 0.3
    static let reorderAnimation = Animation.easeInOut(duration: 0.32)
}

/// 自定义多选长按不等待系统上下文菜单的长按失败；滚动平移仍可正常取消本识别器。
final class BookShelfSelectionPressRecognizer: UILongPressGestureRecognizer {
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        if preventingGestureRecognizer is UILongPressGestureRecognizer { return false }
        return super.canBePrevented(by: preventingGestureRecognizer)
    }
}

struct BookRowView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let book: Book
    private let isSelecting: Bool
    private let isSelected: Bool
    private let hasSelection: Bool

    init(book: Book, isSelecting: Bool, isSelected: Bool, hasSelection: Bool = false) {
        self.book = book
        self.isSelecting = isSelecting
        self.isSelected = isSelected
        self.hasSelection = hasSelection
    }

    private var contentOpacity: Double { isSelecting && !isSelected && hasSelection ? 0.82 : 1 }

    var body: some View {
        bookContent
        .opacity(contentOpacity)
        .padding(.horizontal, LibraryPageStyle.horizontalInset)
        .padding(.vertical, BookListStyle.verticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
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

            Image(systemName: "pin.fill")
                .font(.caption)
                .foregroundColor(.secondary)
                .frame(minHeight: BookListStyle.coverHeight)
                .opacity(book.pinnedAt == nil ? 0 : 1)
                .animation(reduceMotion ? nil : BookShelfInteraction.reorderAnimation, value: book.pinnedAt != nil)
                .accessibilityLabel(Text("library.pin"))
                .accessibilityHidden(book.pinnedAt == nil)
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
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .subheadline) private var titleFontSize: CGFloat = 14
    private let book: Book
    private let isSelecting: Bool
    private let isSelected: Bool
    private let hasSelection: Bool

    init(book: Book, isSelecting: Bool, isSelected: Bool, hasSelection: Bool = false) {
        self.book = book
        self.isSelecting = isSelecting
        self.isSelected = isSelected
        self.hasSelection = hasSelection
    }

    private var contentOpacity: Double { isSelecting && !isSelected && hasSelection ? 0.82 : 1 }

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
                    .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.08 : 0.04))
                    .allowsHitTesting(false)
            }
        }
        .opacity(contentOpacity)
        .overlay(alignment: .topLeading) {
            if book.pinnedAt != nil {
                Image(systemName: "pin.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(5)
                    .background(Color(uiColor: .systemBackground).opacity(0.9), in: Circle())
                    .padding(5)
                    .accessibilityLabel(Text("library.pin"))
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if isSelecting {
                SelectionCheckmark(isSelected: isSelected).padding(6)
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
        title.shelfFirstBookCoverCharacter.map(String.init)
            ?? NSLocalizedString("library.cover.fallbackInitial", comment: "")
    }
}

private struct SelectionCheckmark: View {
    let isSelected: Bool

    var body: some View {
        Group {
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(Color.white, Color.accentColor)
                    .background(Circle().fill(Color.accentColor))
                    .overlay { Circle().strokeBorder(Color(uiColor: .systemBackground), lineWidth: 1.5) }
                    .shadow(color: .black.opacity(0.1), radius: 1, y: 1)
            } else {
                Image(systemName: "circle")
                    .foregroundColor(Color(uiColor: .secondaryLabel))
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

enum BookListStyle {
    static let coverWidth: CGFloat = 60
    static let coverHeight: CGFloat = 84
    static let coverInitialFontSize: CGFloat = 32
    static let coverTrailingSpacing: CGFloat = 14
    static let progressHeight: CGFloat = 4
    static let textTopOffset: CGFloat = 5
    static let verticalPadding: CGFloat = 12
}

enum BookCoverStyle {
    static let aspectRatio: CGFloat = 3.0 / 4.0
    static let cornerRadius: CGFloat = 5
    static let background = Color(.systemGray5)
    static let coverText = Color(.secondaryLabel)
    static let progressText = Color(.systemGray)
}

extension String {
    var shelfFirstBookCoverCharacter: Character? {
        trimmingCharacters(in: .whitespacesAndNewlines)
            .first { character in
                character.unicodeScalars.contains { scalar in
                    CharacterSet.letters.contains(scalar)
                }
            }
    }
}
