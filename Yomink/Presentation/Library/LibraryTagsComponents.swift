import Foundation
import SwiftUI
import UIKit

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

final class TagWordCloudUIKitView: UIView {
    private var tagUsages: [BookTagUsage] = []
    private var wordLabels: [TagWordLabel] = []
    var emptyContentView: UIView? {
        didSet {
            oldValue?.removeFromSuperview()
            if let emptyContentView { addSubview(emptyContentView) }
            setNeedsLayout()
        }
    }
    private var outgoingContent: UIView?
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
        guard self.tagUsages != displayed else {
            emptyContentView?.isHidden = !displayed.isEmpty
            return
        }
        outgoingContent?.removeFromSuperview()
        outgoingContent = nil
        let animates = window != nil && bounds.width > 20 && bounds.height > 20 && !UIAccessibility.isReduceMotionEnabled
        let previous = animates ? snapshotView(afterScreenUpdates: false) : nil
        self.tagUsages = displayed
        minBookCount = displayed.map(\.bookCount).min() ?? 0
        maxBookCount = displayed.map(\.bookCount).max() ?? 0
        // 先完成最终坐标布局，不能让标签 frame 从零点随透明度一起插值。
        UIView.performWithoutAnimation {
            self.rebuildLabels()
            self.emptyContentView?.isHidden = !displayed.isEmpty
            self.emptyContentView?.frame = self.bounds
            if self.bounds.width > 20 && self.bounds.height > 20 {
                self.layoutWordLabels()
                self.lastLayoutBounds = self.bounds
            } else { self.lastLayoutBounds = .null }
            self.wordLabels.forEach { $0.alpha = previous == nil ? 1 : 0 }
            self.emptyContentView?.alpha = previous == nil ? 1 : 0
        }
        guard let previous else { setNeedsLayout(); return }
        previous.frame = bounds
        previous.isUserInteractionEnabled = false
        previous.isAccessibilityElement = false
        previous.accessibilityElementsHidden = true
        addSubview(previous)
        outgoingContent = previous
        UIView.animate(withDuration: 0.22, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            previous.alpha = 0
            self.wordLabels.forEach { $0.alpha = 1 }
            self.emptyContentView?.alpha = 1
        } completion: { [weak self, weak previous] _ in
            previous?.removeFromSuperview()
            if self?.outgoingContent === previous { self?.outgoingContent = nil }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        emptyContentView?.frame = bounds
        outgoingContent?.frame = bounds
        guard lastLayoutBounds != bounds, bounds.width > 20, bounds.height > 20 else { return }
        UIView.performWithoutAnimation { self.layoutWordLabels() }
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

/// 词云卡片和标签分区保持不变，行增删只使用原位淡入淡出。
struct LibraryTagsTable: UIViewControllerRepresentable {
    let tagUsages: [BookTagUsage]
    let hasLoadedData: Bool
    let isLoading: Bool
    let isSaving: Bool
    let loadError: String?
    let onSelect: (BookTagUsage) -> Void
    let onCreate: () -> Void
    let onRename: (BookTag) -> Void
    let onDelete: (BookTagUsage) -> Void
    let onRetry: () -> Void

    func makeUIViewController(context: Context) -> LibraryTagsTableController { LibraryTagsTableController() }
    func updateUIViewController(_ controller: LibraryTagsTableController, context: Context) { controller.render(self) }
}

@MainActor
final class LibraryTagsTableController: UITableViewController {
    private enum Row: Hashable { case cloud, tag(UUID) }
    private var model: LibraryTagsTable?
    private var renderedUsages: [BookTagUsage] = []
    private var source: UITableViewDiffableDataSource<Int, Row>!
    private var isApplying = false
    private let tagsHeader = LibraryTagsSectionHeader()
    private let cloudCell = UITableViewCell(style: .default, reuseIdentifier: nil)
    private let cloud = TagWordCloudUIKitView()
    private let emptyStack = UIStackView()
    private let emptyIcon = UIImageView(image: UIImage(systemName: "tag"))
    private let emptyLabel = UILabel()
    private let createButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let retryButton = UIButton(type: .system)

    init() { super.init(style: .insetGrouped) }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.backgroundColor = .systemGray6
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 50

        cloudCell.selectionStyle = .none
        cloudCell.backgroundColor = .secondarySystemGroupedBackground
        cloud.translatesAutoresizingMaskIntoConstraints = false
        cloudCell.contentView.addSubview(cloud)
        NSLayoutConstraint.activate([
            cloud.leadingAnchor.constraint(equalTo: cloudCell.contentView.layoutMarginsGuide.leadingAnchor),
            cloud.trailingAnchor.constraint(equalTo: cloudCell.contentView.layoutMarginsGuide.trailingAnchor),
            cloud.topAnchor.constraint(equalTo: cloudCell.contentView.topAnchor, constant: 8),
            cloud.bottomAnchor.constraint(equalTo: cloudCell.contentView.bottomAnchor, constant: -8),
            cloud.heightAnchor.constraint(equalToConstant: 200)
        ])
        emptyIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 36)
        emptyIcon.contentMode = .scaleAspectFit
        emptyIcon.tintColor = .secondaryLabel
        emptyLabel.text = NSLocalizedString("tags.empty.message", comment: "")
        emptyLabel.font = .preferredFont(forTextStyle: .subheadline)
        emptyLabel.adjustsFontForContentSizeCategory = true
        emptyLabel.textColor = .secondaryLabel
        emptyLabel.numberOfLines = 0
        emptyLabel.textAlignment = .center
        createButton.configuration = .filled()
        createButton.setTitle(NSLocalizedString("tags.new", comment: ""), for: .normal)
        createButton.addTarget(self, action: #selector(createTag), for: .touchUpInside)
        retryButton.setTitle(NSLocalizedString("common.retry", comment: ""), for: .normal)
        retryButton.addTarget(self, action: #selector(retry), for: .touchUpInside)
        emptyStack.axis = .vertical
        emptyStack.spacing = 12
        emptyStack.alignment = .center
        [emptyIcon, emptyLabel, createButton, spinner, retryButton].forEach(emptyStack.addArrangedSubview)
        let emptyContainer = UIView()
        emptyContainer.addSubview(emptyStack)
        emptyStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            emptyStack.centerXAnchor.constraint(equalTo: emptyContainer.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: emptyContainer.centerYAnchor),
            emptyStack.leadingAnchor.constraint(greaterThanOrEqualTo: emptyContainer.leadingAnchor, constant: 8),
            emptyStack.trailingAnchor.constraint(lessThanOrEqualTo: emptyContainer.trailingAnchor, constant: -8)
        ])
        cloud.emptyContentView = emptyContainer
        cloud.accessibilityIdentifier = "tags-cloud-card"
        source = UITableViewDiffableDataSource<Int, Row>(tableView: tableView) { [weak self] table, path, row in
            guard let self else { return nil }
            switch row {
            case .cloud: return self.cloudCell
            case .tag(let id):
                let cell = table.dequeueReusableCell(withIdentifier: "tag") ?? UITableViewCell(style: .value1, reuseIdentifier: "tag")
                self.configure(cell, id: id)
                return cell
            }
        }
        source.defaultRowAnimation = .fade
    }

    func render(_ next: LibraryTagsTable) {
        loadViewIfNeeded()
        model = next
        let showsLoading = !next.hasLoadedData && (next.isLoading || next.loadError == nil)
        createButton.isEnabled = !next.isSaving
        createButton.isHidden = !next.hasLoadedData || next.loadError != nil
        retryButton.isHidden = next.loadError == nil || next.isLoading
        emptyIcon.isHidden = !next.hasLoadedData || next.loadError != nil
        emptyLabel.isHidden = showsLoading
        spinner.isHidden = !showsLoading
        if spinner.isHidden { spinner.stopAnimating() } else { spinner.startAnimating() }
        emptyLabel.text = next.loadError ?? NSLocalizedString("tags.empty.message", comment: "")
        cloud.configure(tagUsages: next.tagUsages, onSelect: { [weak self] usage in self?.model?.onSelect(usage) })
        applyRows()
    }

    private func applyRows() {
        guard let model, !isApplying else { return }
        let previous = renderedUsages
        let oldIDs = previous.map(\.id)
        let newIDs = model.tagUsages.map(\.id)
        guard source.snapshot().sectionIdentifiers.isEmpty || previous != model.tagUsages else { return }
        var snapshot = NSDiffableDataSourceSnapshot<Int, Row>()
        snapshot.appendSections([0, 1])
        snapshot.appendItems([.cloud], toSection: 0)
        snapshot.appendItems(newIDs.map(Row.tag), toSection: 1)
        let retained = Set(oldIDs)
        snapshot.reconfigureItems(model.tagUsages.filter { usage in
            retained.contains(usage.id) && previous.first(where: { $0.id == usage.id }) != usage
        }.map { .tag($0.id) })
        let animates = !source.snapshot().sectionIdentifiers.isEmpty && !UIAccessibility.isReduceMotionEnabled && view.window != nil
        renderedUsages = model.tagUsages
        isApplying = true
        // 内部文字与删行同时淡出，不能控制会被 UITableView 转场重置的外层 alpha。
        tagsHeader.setTitleVisible(!renderedUsages.isEmpty, animated: animates)
        source.apply(snapshot, animatingDifferences: animates) { [weak self] in
            guard let self else { return }
            self.isApplying = false
            DispatchQueue.main.async { [weak self] in self?.applyRows() }
        }
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        section == 1 ? tagsHeader : nil
    }

    override func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        section == 1 ? UITableView.automaticDimension : CGFloat.leastNormalMagnitude
    }

    override func tableView(_ tableView: UITableView, estimatedHeightForHeaderInSection section: Int) -> CGFloat {
        section == 1 ? 38 : CGFloat.leastNormalMagnitude
    }
    private func configure(_ cell: UITableViewCell, id: UUID) {
        guard let usage = renderedUsages.first(where: { $0.id == id }) else { return }
        var content = cell.defaultContentConfiguration()
        content.text = usage.tag.name
        content.textProperties.numberOfLines = 1
        content.secondaryText = String(format: NSLocalizedString("tags.count.format", comment: ""), usage.bookCount)
        content.secondaryTextProperties.color = .secondaryLabel
        content.secondaryTextProperties.font = .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
        cell.contentConfiguration = content
        cell.backgroundConfiguration = .listGroupedCell()
        cell.accessoryType = .disclosureIndicator
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard let row = source.itemIdentifier(for: indexPath), case .tag(let id) = row,
              let usage = model?.tagUsages.first(where: { $0.id == id }) else { return }
        model?.onSelect(usage)
    }
    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let model, !model.isSaving, let row = source.itemIdentifier(for: indexPath), case .tag(let id) = row,
              model.tagUsages.contains(where: { $0.id == id }) else { return nil }
        let delete = UIContextualAction(style: .normal, title: NSLocalizedString("tags.delete.action", comment: "")) { [weak self] _, _, completion in
            completion(true)
            guard let model = self?.model, !model.isSaving, let current = model.tagUsages.first(where: { $0.id == id }) else { return }
            DispatchQueue.main.async { model.onDelete(current) }
        }
        delete.image = UIImage(systemName: "trash")
        delete.backgroundColor = .systemRed
        let rename = UIContextualAction(style: .normal, title: NSLocalizedString("tags.rename", comment: "")) { [weak self] _, _, completion in
            completion(true)
            guard let model = self?.model, !model.isSaving, let current = model.tagUsages.first(where: { $0.id == id }) else { return }
            DispatchQueue.main.async { model.onRename(current.tag) }
        }
        rename.image = UIImage(systemName: "pencil")
        rename.backgroundColor = .systemOrange
        let configuration = UISwipeActionsConfiguration(actions: [delete, rename])
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }
    @objc private func createTag() { if model?.isSaving == false { model?.onCreate() } }
    @objc private func retry() { model?.onRetry() }
}

/// 系统负责分区的布局，标题内部透明度由自己管理，避免删行重置外层视图状态。
@MainActor
final class LibraryTagsSectionHeader: UITableViewHeaderFooterView {
    let titleLabel = UILabel()

    init() {
        super.init(reuseIdentifier: nil)
        titleLabel.text = NSLocalizedString("tags.all.title", comment: "")
        titleLabel.font = .preferredFont(forTextStyle: .footnote)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = .secondaryLabel
        titleLabel.accessibilityTraits.insert(.header)
        titleLabel.numberOfLines = 0
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.leadingAnchor),
            titleLabel.trailingAnchor.constraint(equalTo: contentView.layoutMarginsGuide.trailingAnchor),
            titleLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 16),
            titleLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -8)
        ])
        setTitleVisible(false, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setTitleVisible(_ visible: Bool, animated: Bool) {
        accessibilityElementsHidden = !visible
        UIView.animate(withDuration: animated ? 0.18 : 0, delay: 0,
            options: [.beginFromCurrentState, .allowUserInteraction]) { self.titleLabel.alpha = visible ? 1 : 0 }
    }
}
