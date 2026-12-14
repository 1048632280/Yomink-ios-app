import Foundation
import SwiftUI
import UIKit

struct LibraryTagListRow: View {
    let usage: BookTagUsage
    let countText: String

    var body: some View {
        HStack(spacing: 10) {
            Text(verbatim: usage.tag.name)
                .font(.body)
                .foregroundColor(.primary)
                .lineLimit(1)

            Spacer(minLength: 10)

            Text(verbatim: countText)
                .font(.footnote.weight(.semibold))
                .foregroundColor(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .frame(minWidth: 44, alignment: .trailing)

        }
        .frame(maxWidth: .infinity, minHeight: LibraryPageStyle.rowHeight, alignment: .leading)
        .contentShape(Rectangle())
    }

}

struct TagLoadFailureView: View {
    let message: String
    let isLoading: Bool
    let retry: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text(message).font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
            if isLoading { ProgressView() } else {
                Button("common.retry", action: retry).buttonStyle(.bordered)
                    .accessibilityIdentifier("tags-load-retry")
            }
        }.frame(maxWidth: .infinity, minHeight: 140).padding(.vertical, 12)
    }
}

struct TaggedBooksPage: View {
    let tag: BookTag
    let repository: any LibraryRepository
    let sortOrder: LibrarySettings.SortOrder
    let onOpenBook: (Book) -> Void

    @AppStorage("tags.books.grid") private var showsGrid = false
    @State private var books: [Book] = []
    @State private var loadError: String?
    @State private var hasLoadedData = false
    @State private var isLoading = false

    var body: some View {
        ZStack {
            LibraryPageStyle.background.ignoresSafeArea()
            if let loadError {
                TagLoadFailureView(message: loadError, isLoading: isLoading) { Task { await reloadBooks() } }
            } else if !hasLoadedData {
                ProgressView()
            } else if books.isEmpty {
                Text("tags.books.empty").font(.subheadline).foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if showsGrid {
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: BookGridStyle.columnSpacing, alignment: .top), count: 3),
                              spacing: BookGridStyle.rowSpacing) {
                        ForEach(books) { book in
                            Button { onOpenBook(book) } label: {
                                BookGridItemView(book: book, isSelecting: false, isSelected: false)
                            }.buttonStyle(.plain)
                        }
                    }.padding(.horizontal, 20).padding(.vertical, 24)
                }.accessibilityIdentifier("tagged-books-grid")
            } else {
                LibraryPlainList {
                    ForEach(books) { book in
                        Button { onOpenBook(book) } label: {
                            BookRowView(book: book, isSelecting: false, isSelected: false)
                        }.buttonStyle(.plain).libraryListRow()
                    }
                }.accessibilityIdentifier("tagged-books-list")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(tag.name)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showsGrid.toggle() } label: {
                    Image(systemName: showsGrid ? "list.bullet" : "square.grid.2x2")
                }
                .accessibilityLabel(Text(LocalizedStringKey(showsGrid ? "settings.viewMode.listMode" : "settings.viewMode.gridMode")))
                .accessibilityIdentifier("tagged-books-view-mode")
            }
        }
        .task { await reloadBooks() }
    }

    @MainActor private func reloadBooks() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            books = try await repository.fetchBooks(scope: .tag(tag.id), sortOrder: sortOrder)
            hasLoadedData = true
            loadError = nil
        } catch is CancellationError {
        } catch { loadError = error.localizedDescription }
    }
}

struct TagWordCloudView: UIViewRepresentable {
    let tagUsages: [BookTagUsage]
    let onSelect: (BookTagUsage) -> Void

    func makeUIView(context: Context) -> TagWordCloudUIKitView {
        let view = TagWordCloudUIKitView()
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ view: TagWordCloudUIKitView, context: Context) {
        view.configure(
            tagUsages: tagUsages,
            onSelect: onSelect
        )
    }
}

final class TagWordCloudUIKitView: UIView {
    private var tagUsages: [BookTagUsage] = []
    private var wordLabels: [TagWordLabel] = []
    private var onSelect: ((BookTagUsage) -> Void)?
    private var lastLayoutBounds = CGRect.null
    private var minBookCount = 0
    private var maxBookCount = 0
    private struct CollisionCell: Hashable {
        let x: Int
        let y: Int
    }
    private var collisionCells: [CollisionCell: [CGRect]] = [:]
    private let collisionCellSize: CGFloat = 48

    override init(frame: CGRect) {
        super.init(frame: frame)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(cloudTapped(_:))))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        tagUsages: [BookTagUsage],
        onSelect: @escaping (BookTagUsage) -> Void
    ) {
        self.onSelect = onSelect
        let displayed = Array(tagUsages.sorted {
            if $0.bookCount != $1.bookCount { return $0.bookCount > $1.bookCount }
            return $0.tag.name.localizedCaseInsensitiveCompare($1.tag.name) == .orderedAscending
        }.prefix(40))
        guard self.tagUsages != displayed else { return }
        self.tagUsages = displayed
        minBookCount = displayed.map(\.bookCount).min() ?? 0
        maxBookCount = displayed.map(\.bookCount).max() ?? 0
        rebuildLabels()
        lastLayoutBounds = .null
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard lastLayoutBounds != bounds, bounds.width > 20, bounds.height > 20 else { return }
        layoutWordLabels()
        lastLayoutBounds = bounds
    }

    private func rebuildLabels() {
        wordLabels.forEach { $0.removeFromSuperview() }
        wordLabels = tagUsages
            .map { usage in
                let label = TagWordLabel()
                label.usage = usage
                label.text = usage.tag.name
                label.textAlignment = .center
                label.numberOfLines = 1
                label.textColor = TagWordCloudPalette.color(for: usage.tag.id)
                label.font = .systemFont(
                    ofSize: fontSize(for: usage),
                    weight: usage.bookCount == maxBookCount ? .bold : .semibold
                )
                label.adjustsFontForContentSizeCategory = false
                label.adjustsFontSizeToFitWidth = true
                label.minimumScaleFactor = 0.7
                label.isUserInteractionEnabled = false
                label.isAccessibilityElement = true
                label.accessibilityTraits = .button
                label.onActivate = { [weak self] in self?.onSelect?(usage) }
                addSubview(label)
                return label
            }
    }

    private func layoutWordLabels() {
        guard bounds.width > 20,
              bounds.height > 20
        else {
            return
        }

        var placedFrames: [CGRect] = []
        collisionCells.removeAll(keepingCapacity: true)
        let cloudBounds = bounds.insetBy(dx: 3, dy: 3)
        let center = CGPoint(
            x: cloudBounds.midX,
            y: cloudBounds.midY
        )

        for label in wordLabels {
            let targetSize = label.sizeThatFits(
                CGSize(
                    width: cloudBounds.width * 0.88,
                    height: CGFloat.greatestFiniteMagnitude
                )
            )
            let size = CGSize(
                width: min(max(targetSize.width, 12), cloudBounds.width),
                height: min(max(targetSize.height, 16), cloudBounds.height)
            )

            let frame: CGRect
            if placedFrames.isEmpty {
                frame = clampedFrame(centeredAt: center, size: size, in: cloudBounds)
            } else {
                guard let placement = placementFrame(
                    for: label, size: size, center: center, in: cloudBounds, avoiding: placedFrames
                ) else {
                    label.isHidden = true
                    label.frame = .zero
                    continue
                }
                frame = placement
            }

            label.isHidden = false
            label.frame = frame.integral
            let collisionFrame = frame.insetBy(dx: -4, dy: -2)
            placedFrames.append(collisionFrame)
            for cell in cells(intersecting: collisionFrame) {
                collisionCells[cell, default: []].append(collisionFrame)
            }
        }
    }

    private func placementFrame(
        for label: TagWordLabel,
        size: CGSize,
        center: CGPoint,
        in bounds: CGRect,
        avoiding placedFrames: [CGRect]
    ) -> CGRect? {
        let seed = TagWordCloudPalette.stableHash(for: label.usage?.tag.id ?? UUID())
        let candidates = edgeCandidates(
            size: size,
            avoiding: placedFrames,
            seed: seed
        ) + gridCandidates(
            size: size,
            in: bounds,
            seed: seed
        )

        if let bestFrame = candidates
            .filter({ bounds.contains($0) && !intersects($0, with: placedFrames) })
            .min(by: {
                placementScore(for: $0, center: center, in: bounds, seed: seed)
                    < placementScore(for: $1, center: center, in: bounds, seed: seed)
            }) {
            return bestFrame
        }

        return fallbackFrame(
            size: size,
            in: bounds,
            avoiding: placedFrames
        )
    }

    private func edgeCandidates(
        size: CGSize,
        avoiding placedFrames: [CGRect],
        seed: UInt64
    ) -> [CGRect] {
        let offsets: [CGFloat] = [-0.58, -0.34, -0.16, 0, 0.16, 0.34, 0.58]
        var candidates: [CGRect] = []

        for (placedIndex, baseFrame) in placedFrames.enumerated() {
            let xJitter = jitter(seed: seed, salt: UInt64(placedIndex * 19 + 5), amplitude: 3)
            let yJitter = jitter(seed: seed, salt: UInt64(placedIndex * 23 + 11), amplitude: 3)

            for offset in offsets {
                let yOffset = offset * max(baseFrame.height, size.height) + yJitter
                candidates.append(
                    CGRect(
                        x: baseFrame.minX - size.width - 4,
                        y: baseFrame.midY - size.height / 2 + yOffset,
                        width: size.width,
                        height: size.height
                    )
                )
                candidates.append(
                    CGRect(
                        x: baseFrame.maxX + 4,
                        y: baseFrame.midY - size.height / 2 + yOffset,
                        width: size.width,
                        height: size.height
                    )
                )

                let xOffset = offset * max(baseFrame.width, size.width) + xJitter
                candidates.append(
                    CGRect(
                        x: baseFrame.midX - size.width / 2 + xOffset,
                        y: baseFrame.minY - size.height - 2,
                        width: size.width,
                        height: size.height
                    )
                )
                candidates.append(
                    CGRect(
                        x: baseFrame.midX - size.width / 2 + xOffset,
                        y: baseFrame.maxY + 2,
                        width: size.width,
                        height: size.height
                    )
                )
            }
        }

        return candidates
    }

    private func gridCandidates(
        size: CGSize,
        in bounds: CGRect,
        seed: UInt64
    ) -> [CGRect] {
        let stepX = max(size.width + 4, 14)
        let stepY = max(size.height + 2, 12)
        let rowOffset = CGFloat(seed % 11)
        var candidates: [CGRect] = []
        var y = bounds.minY

        while y <= bounds.maxY - size.height {
            var x = bounds.minX + rowOffset
            while x <= bounds.maxX - size.width {
                candidates.append(
                    CGRect(
                        origin: CGPoint(x: x, y: y),
                        size: size
                    )
                )
                x += stepX
            }
            y += stepY
        }

        return candidates
    }

    private func placementScore(
        for frame: CGRect,
        center: CGPoint,
        in bounds: CGRect,
        seed: UInt64
    ) -> CGFloat {
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let dx = (point.x - center.x) / max(bounds.width, 1)
        let dy = (point.y - center.y) / max(bounds.height, 1)
        let distance = sqrt(dx * dx + dy * dy)
        let jitter = abs(jitter(seed: seed, salt: 97, amplitude: 0.018))
        return distance + jitter
    }

    private func cells(intersecting rect: CGRect) -> [CollisionCell] {
        let left = Int(floor(rect.minX / collisionCellSize))
        let right = Int(floor(rect.maxX / collisionCellSize))
        let top = Int(floor(rect.minY / collisionCellSize))
        let bottom = Int(floor(rect.maxY / collisionCellSize))
        return (left...right).flatMap { x in
            (top...bottom).map { CollisionCell(x: x, y: $0) }
        }
    }

    private func intersects(
        _ frame: CGRect,
        with _: [CGRect]
    ) -> Bool {
        let hitFrame = frame.insetBy(dx: -3, dy: -1)
        // 保持原碰撞边距，只查询候选框附近的已排布标签。
        return cells(intersecting: hitFrame).contains { cell in
            collisionCells[cell]?.contains(where: { $0.intersects(hitFrame) }) == true
        }
    }

    private func fallbackFrame(
        size: CGSize,
        in bounds: CGRect,
        avoiding placedFrames: [CGRect]
    ) -> CGRect? {
        let stepX = max(size.width + 4, 14)
        let stepY = max(size.height + 2, 12)
        var y = bounds.minY

        while y <= bounds.maxY - size.height {
            var x = bounds.minX
            while x <= bounds.maxX - size.width {
                let candidate = CGRect(origin: CGPoint(x: x, y: y), size: size)
                if !intersects(candidate, with: placedFrames) {
                    return candidate
                }
                x += stepX
            }
            y += stepY
        }

        return nil
    }

    private func jitter(
        seed: UInt64,
        salt: UInt64,
        amplitude: CGFloat
    ) -> CGFloat {
        let mixed = TagWordCloudPalette.mix(seed &+ (salt &* 97))
        let unit = CGFloat(Int(mixed % 2_001) - 1_000) / 1_000
        return unit * amplitude
    }

    private func clampedFrame(
        centeredAt point: CGPoint,
        size: CGSize,
        in bounds: CGRect
    ) -> CGRect {
        let x = min(
            max(point.x - size.width / 2, bounds.minX),
            bounds.maxX - size.width
        )
        let y = min(
            max(point.y - size.height / 2, bounds.minY),
            bounds.maxY - size.height
        )
        return CGRect(
            origin: CGPoint(x: x, y: y),
            size: size
        )
    }

    private func fontSize(for usage: BookTagUsage) -> CGFloat {
        guard maxBookCount > minBookCount else {
            return 22
        }

        let progress = CGFloat(usage.bookCount - minBookCount) / CGFloat(maxBookCount - minBookCount)
        return 15 + progress * 20
    }

    func usage(at point: CGPoint) -> BookTagUsage? {
        let visible = wordLabels.filter { !$0.isHidden }
        // 原文字区域优先；外围热区至少 44pt，重叠时取离文字矩形最近的一项。
        if let direct = visible.first(where: { $0.frame.contains(point) }) { return direct.usage }
        return visible.filter {
            $0.frame.insetBy(dx: -max(8, (44 - $0.frame.width) / 2),
                            dy: -max(8, (44 - $0.frame.height) / 2)).contains(point)
        }.min { left, right in
            func distance(_ rect: CGRect) -> CGFloat {
                let dx = max(rect.minX - point.x, point.x - rect.maxX, 0)
                let dy = max(rect.minY - point.y, point.y - rect.maxY, 0)
                return dx * dx + dy * dy
            }
            return distance(left.frame) < distance(right.frame)
        }?.usage
    }

    @objc private func cloudTapped(_ recognizer: UITapGestureRecognizer) {
        if let usage = usage(at: recognizer.location(in: self)) { onSelect?(usage) }
    }

    private final class TagWordLabel: UILabel {
        var usage: BookTagUsage?
        var onActivate: (() -> Void)?
        override func accessibilityActivate() -> Bool { onActivate?(); return true }
    }

}

private enum TagWordCloudPalette {
    private static let colors: [UIColor] = [
        makeColor(red: 0xA3, green: 0x41, blue: 0x58),
        makeColor(red: 0x38, green: 0x52, blue: 0x7A),
        makeColor(red: 0xB5, green: 0x9A, blue: 0x45),
        makeColor(red: 0x6B, green: 0x7D, blue: 0x53),
        makeColor(red: 0x84, green: 0x74, blue: 0xA1),
        makeColor(red: 0xB8, green: 0x63, blue: 0x41),
        makeColor(red: 0x54, green: 0x63, blue: 0x6D),
        makeColor(red: 0x5C, green: 0x6E, blue: 0x58),
        makeColor(red: 0x8D, green: 0x4A, blue: 0x5B),
        makeColor(red: 0x4D, green: 0x80, blue: 0x76)
    ]

    static func color(for id: UUID) -> UIColor {
        colors[Int(stableHash(for: id) % UInt64(colors.count))]
    }

    private static func makeColor(
        red: CGFloat,
        green: CGFloat,
        blue: CGFloat
    ) -> UIColor {
        UIColor { traits in
            // 深色保留原色相并提高亮度，避免低饱和暗色融入卡片背景。
            let mix: CGFloat = traits.userInterfaceStyle == .dark ? 0.52 : 0
            return UIColor(red: red / 255 * (1 - mix) + mix,
                           green: green / 255 * (1 - mix) + mix,
                           blue: blue / 255 * (1 - mix) + mix, alpha: 1)
        }
    }

    static func stableHash(for id: UUID) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in id.uuidString.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }

    static func mix(_ value: UInt64) -> UInt64 {
        var mixed = value
        mixed ^= mixed >> 33
        mixed = mixed &* 0xff51afd7ed558ccd
        mixed ^= mixed >> 33
        mixed = mixed &* 0xc4ceb9fe1a85ec53
        mixed ^= mixed >> 33
        return mixed
    }
}
