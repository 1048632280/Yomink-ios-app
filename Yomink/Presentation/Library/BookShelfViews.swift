import Foundation
import SwiftUI
import UIKit

enum BookShelfInteraction {
    static let selectionPressDuration: TimeInterval = 0.3
    static let reorderAnimation = Animation.easeInOut(duration: 0.32)
}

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
                .onLongPressGesture(minimumDuration: BookShelfInteraction.selectionPressDuration) {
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
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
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
        title.firstBookCoverCharacter.map(String.init)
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


/// 书架列表由系统表格处理安全区内的滚动、多选圆圈与原生推入动画。
struct BookShelfList: UIViewControllerRepresentable {
    let books: [Book]
    let isSelecting: Bool
    let selectedIDs: Set<UUID>
    let isBusy: Bool
    let allowsSelection: Bool
    let isFavorites: Bool
    let rowContent: (Book) -> AnyView
    let onOpen: (Book) -> Void
    let onToggleSelection: (UUID) -> Void
    let onBeginSelection: (UUID) -> Void
    let onDelete: (UUID) -> Void
    let onPin: (Book) -> Void
    var positionContext = ""

    func makeUIViewController(context: Context) -> BookShelfListController { BookShelfListController() }
    func updateUIViewController(_ controller: BookShelfListController, context: Context) { controller.render(self) }
}

@MainActor
final class BookShelfListController: UITableViewController {
    private var model: BookShelfList?
    private var booksByID: [UUID: Book] = [:]
    private var source: UITableViewDiffableDataSource<Int, UUID>!
    private var selectionPress: UILongPressGestureRecognizer?
    private var isSwiping = false
    private var pendingSwipeAction: (() -> Void)?
    private var renderedBooks: [Book] = []
    private var renderedContext: String?
    private var isApplyingBooks = false
    private var isInteracting: Bool { tableView.isDragging || tableView.isTracking || tableView.isDecelerating || isSwiping }

    init() { super.init(style: .plain) }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        // SwiftUI 已经为正文提供安全区，不再让 UIKit 叠加导航栏 inset。
        tableView.contentInsetAdjustmentBehavior = .never
        tableView.backgroundColor = .systemGray6
        tableView.separatorColor = .separator
        tableView.tableFooterView = UIView()
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = BookListStyle.coverHeight + 2 * BookListStyle.verticalPadding
        tableView.sectionHeaderTopPadding = 0
        tableView.allowsSelectionDuringEditing = true
        tableView.allowsMultipleSelectionDuringEditing = true
        tableView.tintColor = UIColor(named: "AccentColor")
        tableView.register(BookShelfHostingCell.self, forCellReuseIdentifier: "book")
        source = UITableViewDiffableDataSource<Int, UUID>(tableView: tableView) { [weak self] table, path, id in
            let cell = table.dequeueReusableCell(withIdentifier: "book", for: path)
            self?.configure(cell, id: id)
            return cell
        }
        let press = UILongPressGestureRecognizer(target: self, action: #selector(beginSelection(_:)))
        press.minimumPressDuration = BookShelfInteraction.selectionPressDuration
        selectionPress = press
        tableView.addGestureRecognizer(press)
    }

    func render(_ next: BookShelfList) {
        loadViewIfNeeded()
        let previous = model
        model = next
        selectionPress?.isEnabled = next.allowsSelection && !next.isSelecting && !next.isBusy
        // 忙碌、多选和回调立即更新；交互中只合并延迟书籍快照，始终读取最新 model。
        applyBooksIfPossible()
        if previous?.isSelecting != next.isSelecting, tableView.isEditing != next.isSelecting {
            tableView.setEditing(next.isSelecting, animated: !UIAccessibility.isReduceMotionEnabled)
        }
        if previous?.isSelecting != next.isSelecting || previous?.selectedIDs != next.selectedIDs
            || previous?.isFavorites != next.isFavorites {
            for case let cell as BookShelfHostingCell in tableView.visibleCells {
                if let id = cell.bookID { configure(cell, id: id) }
            }
        }
        synchronizeSelection()
    }

    private func applyBooksIfPossible() {
        guard let next = model, !isApplyingBooks,
              renderedBooks != next.books || renderedContext != next.positionContext else { return }
        let isSameContext = renderedContext == next.positionContext
        guard !isSameContext || !isInteracting else { return }
        let previousBooks = Dictionary(uniqueKeysWithValues: renderedBooks.map { ($0.id, $0) })
        let previousIDs = renderedBooks.map(\.id)
        let nextIDs = next.books.map(\.id)
        let retained = Set(source.snapshot().itemIdentifiers)
        let isInsertion = !previousIDs.isEmpty && nextIDs.count > previousIDs.count
            && nextIDs.filter { retained.contains($0) } == previousIDs
        let anchor = isInsertion && isSameContext ? visibleBookAnchor() : nil
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([0])
        snapshot.appendItems(nextIDs)
        snapshot.reconfigureItems(next.books.filter { retained.contains($0.id) && previousBooks[$0.id] != $0 }.map(\.id))
        let context = next.positionContext
        let animates = renderedContext != nil && !isInsertion && !UIAccessibility.isReduceMotionEnabled
        booksByID = Dictionary(uniqueKeysWithValues: next.books.map { ($0.id, $0) })
        renderedBooks = next.books
        renderedContext = context
        isApplyingBooks = true
        source.apply(snapshot, animatingDifferences: animates) { [weak self] in
            guard let self else { return }
            self.isApplyingBooks = false
            // 快照提交期间若用户开始新手势或切组，不再用旧锚点设置偏移。
            if !self.isInteracting, self.model?.positionContext == context,
               let anchor, let path = self.source.indexPath(for: anchor.id) {
                self.tableView.layoutIfNeeded()
                let y = self.tableView.rectForRow(at: path).minY - anchor.offset
                let minY = -self.tableView.adjustedContentInset.top
                let maxY = max(minY, self.tableView.contentSize.height - self.tableView.bounds.height + self.tableView.adjustedContentInset.bottom)
                self.tableView.setContentOffset(CGPoint(x: self.tableView.contentOffset.x, y: min(maxY, max(minY, y))), animated: false)
            }
            self.synchronizeSelection()
            self.scheduleBookUpdate()
        }
    }

    private func scheduleBookUpdate() {
        // 等 UIKit 完成手势状态复位再提交快照，避免结束回调内 isTracking 尚未归零。
        DispatchQueue.main.async { [weak self] in self?.applyBooksIfPossible() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scheduleBookUpdate()
    }

    override func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        scheduleBookUpdate()
    }

    override func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleBookUpdate() }
    }

    override func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        scheduleBookUpdate()
    }

    private func visibleBookAnchor() -> (id: UUID, offset: CGFloat)? {
        // 顶部用户应直接看到新书；已经向下浏览时保持同一本书在屏幕中的位置。
        guard tableView.contentOffset.y > -tableView.adjustedContentInset.top + 1,
              let path = tableView.indexPathsForVisibleRows?.sorted().first,
              let id = source.itemIdentifier(for: path) else { return nil }
        return (id, tableView.rectForRow(at: path).minY - tableView.contentOffset.y)
    }

    private func configure(_ cell: UITableViewCell, id: UUID) {
        guard let model, let book = booksByID[id], let cell = cell as? BookShelfHostingCell else { return }
        cell.render(model.rowContent(book), bookID: id, parent: self)
        cell.showsSelectionBackground = model.isSelecting
    }

    private func synchronizeSelection() {
        guard let model else { return }
        for path in tableView.indexPathsForSelectedRows ?? [] {
            if let id = source.itemIdentifier(for: path), !model.isSelecting || !model.selectedIDs.contains(id) {
                tableView.deselectRow(at: path, animated: false)
            }
        }
        if model.isSelecting {
            for id in model.selectedIDs {
                if let path = source.indexPath(for: id) { tableView.selectRow(at: path, animated: false, scrollPosition: .none) }
            }
        }
    }

    @objc private func beginSelection(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began, !isSwiping, let model, model.allowsSelection, !model.isSelecting, !model.isBusy,
              let path = tableView.indexPathForRow(at: press.location(in: tableView)),
              let id = source.itemIdentifier(for: path) else { return }
        model.onBeginSelection(id)
    }

    override func tableView(_ tableView: UITableView, willSelectRowAt indexPath: IndexPath) -> IndexPath? {
        model?.isBusy == true ? nil : indexPath
    }
    override func tableView(_ tableView: UITableView, willDeselectRowAt indexPath: IndexPath) -> IndexPath? {
        model?.isBusy == true ? nil : indexPath
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard let model, let id = source.itemIdentifier(for: indexPath), let book = model.books.first(where: { $0.id == id }) else { return }
        if model.isSelecting { model.onToggleSelection(id) }
        else { tableView.deselectRow(at: indexPath, animated: true); model.onOpen(book) }
    }
    override func tableView(_ tableView: UITableView, didDeselectRowAt indexPath: IndexPath) {
        guard let model, model.isSelecting, let id = source.itemIdentifier(for: indexPath) else { return }
        model.onToggleSelection(id)
    }
    override func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool { true }
    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard let model, !model.isBusy, !model.isSelecting,
              let id = source.itemIdentifier(for: indexPath), let book = model.books.first(where: { $0.id == id }) else { return nil }
        let delete = UIContextualAction(style: .normal, title: NSLocalizedString(model.isFavorites ? "library.favorite.cancel" : "library.delete", comment: "")) { [weak self] _, _, completion in
            guard let self else { completion(false); return }
            self.completeSwipe(completion) { [weak self] in
                guard let self, let current = self.model, current.isFavorites == model.isFavorites,
                      current.positionContext == model.positionContext,
                      !current.isBusy, !current.isSelecting, current.books.contains(where: { $0.id == id }) else { return }
                current.onDelete(id)
            }
        }
        delete.image = UIImage(systemName: model.isFavorites ? "star.slash" : "trash")
        delete.backgroundColor = .systemRed
        let pin = UIContextualAction(style: .normal, title: NSLocalizedString(book.pinnedAt == nil ? "library.pin" : "library.unpin", comment: "")) { [weak self] _, _, completion in
            guard let self else { completion(false); return }
            self.completeSwipe(completion) { [weak self] in
                guard let self, let currentModel = self.model,
                      currentModel.isFavorites == model.isFavorites,
                      currentModel.positionContext == model.positionContext,
                      !currentModel.isBusy, !currentModel.isSelecting,
                      let current = currentModel.books.first(where: { $0.id == id }) else { return }
                currentModel.onPin(current)
            }
        }
        pin.image = UIImage(systemName: book.pinnedAt == nil ? "pin" : "pin.slash")
        pin.backgroundColor = .systemOrange
        let actions = UISwipeActionsConfiguration(actions: [delete, pin])
        actions.performsFirstActionWithFullSwipe = false
        return actions
    }

    override func tableView(_ tableView: UITableView, willBeginEditingRowAt indexPath: IndexPath) {
        isSwiping = true
    }

    override func tableView(_ tableView: UITableView, didEndEditingRowAt indexPath: IndexPath?) {
        isSwiping = false
        scheduleBookUpdate()
        performPendingSwipeAction()
    }

    private func completeSwipe(_ completion: (Bool) -> Void, action: @escaping () -> Void) {
        pendingSwipeAction = action
        // 先让系统收回左滑按钮，再更新数据；不用固定延迟猜测系统动画时长。
        completion(true)
        if !isSwiping { performPendingSwipeAction() }
    }

    private func performPendingSwipeAction() {
        guard let action = pendingSwipeAction else { return }
        pendingSwipeAction = nil
        DispatchQueue.main.async(execute: action)
    }
}

private final class BookShelfHostingCell: UITableViewCell {
    private var host: UIHostingController<AnyView>?
    private(set) var bookID: UUID?
    var showsSelectionBackground = false {
        didSet { updateSelectionBackground() }
    }
    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        selectedBackgroundView = UIView()
        selectedBackgroundView?.backgroundColor = .clear
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func render(_ content: AnyView, bookID: UUID, parent: UIViewController) {
        self.bookID = bookID
        if let host {
            host.rootView = content
            host.view.invalidateIntrinsicContentSize()
            return
        }
        let host = UIHostingController(rootView: content)
        self.host = host
        parent.addChild(host)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: contentView.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
        host.didMove(toParent: parent)
    }

    private func updateSelectionBackground() {
        selectedBackgroundView?.backgroundColor = showsSelectionBackground ? UIColor { traits in
            let accent = UIColor(named: "AccentColor", in: .main, compatibleWith: traits) ?? .systemTeal
            return accent.withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.10 : 0.05)
        } : .clear
    }

    deinit {
        let host = host
        Task { @MainActor in
            host?.willMove(toParent: nil)
            host?.view.removeFromSuperview()
            host?.removeFromParent()
        }
    }
}

/// 网格使用系统集合视图排队提交快照；滚动手势与项目重排由 UIKit 同时处理。
struct BookShelfGrid: UIViewControllerRepresentable {
    let books: [Book]
    let positionContext: String
    var isSelecting = false
    var selectedIDs: Set<UUID> = []
    let itemContent: (Book) -> AnyView

    func makeUIViewController(context: Context) -> BookShelfGridController { BookShelfGridController() }
    func updateUIViewController(_ controller: BookShelfGridController, context: Context) { controller.render(self) }
}

@MainActor
final class BookShelfGridController: UICollectionViewController {
    private var model: BookShelfGrid?
    private var source: UICollectionViewDiffableDataSource<Int, UUID>!
    private var renderedBooks: [Book] = []
    private var booksByID: [UUID: Book] = [:]
    private var renderedContext: String?
    private var isApplyingBooks = false
    private let gridLayout = BookShelfGridLayout()

    init() { super.init(collectionViewLayout: gridLayout) }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        collectionView.backgroundColor = UIColor.systemGray6
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.alwaysBounceVertical = true
        collectionView.allowsSelection = false
        collectionView.register(BookShelfGridCell.self, forCellWithReuseIdentifier: "book")
        gridLayout.minimumInteritemSpacing = BookGridStyle.columnSpacing
        gridLayout.minimumLineSpacing = BookGridStyle.rowSpacing
        gridLayout.sectionInset = UIEdgeInsets(top: 24, left: 20, bottom: 24, right: 20)
        source = UICollectionViewDiffableDataSource<Int, UUID>(collectionView: collectionView) { [weak self] collection, path, id in
            let cell = collection.dequeueReusableCell(withReuseIdentifier: "book", for: path)
            self?.configure(cell, id: id)
            return cell
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateItemSize()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            updateItemSize()
        }
    }

    private func updateItemSize() {
        guard isViewLoaded, collectionView.bounds.width > 0 else { return }
        let scale = view.window?.screen.scale ?? UIScreen.main.scale
        let width = floor((collectionView.bounds.width - 40 - 2 * BookGridStyle.columnSpacing) / 3 * scale) / scale
        guard width > 0 else { return }
        let title = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14), compatibleWith: traitCollection)
        let caption = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        // 为标题保留两行，三列具有相同的行高，插入时不会因标题长短来回改变网格高度。
        let height = ceil((width - 2 * BookGridStyle.coverHorizontalInset) / BookCoverStyle.aspectRatio + 12
            + 2 * title.lineHeight + caption.lineHeight)
        let size = CGSize(width: width, height: height)
        guard gridLayout.itemSize != size else { return }
        gridLayout.itemSize = size
    }

    func render(_ next: BookShelfGrid) {
        loadViewIfNeeded()
        let previous = model
        model = next
        updateItemSize()
        // 进度计数更新不重建可见封面；多选状态即时同步，书籍变化由快照配置。
        if previous?.isSelecting != next.isSelecting || previous?.selectedIDs != next.selectedIDs {
            for cell in collectionView.visibleCells {
                if let path = collectionView.indexPath(for: cell), let id = source.itemIdentifier(for: path) { configure(cell, id: id) }
            }
        }
        applyBooksIfPossible()
    }

    private func applyBooksIfPossible() {
        guard let next = model, !isApplyingBooks,
              renderedBooks != next.books || renderedContext != next.positionContext else { return }
        let sameContext = renderedContext == next.positionContext
        let previousIDs = renderedBooks.map(\.id)
        let nextIDs = next.books.map(\.id)
        let retained = Set(previousIDs)
        let isInsertion = !previousIDs.isEmpty && nextIDs.count > previousIDs.count
            && nextIDs.filter { retained.contains($0) } == previousIDs
        if sameContext, isInsertion, collectionView.contentOffset.y > -collectionView.adjustedContentInset.top + 1,
           let path = collectionView.indexPathsForVisibleItems.sorted().first,
           let id = source.itemIdentifier(for: path), let newIndex = nextIDs.firstIndex(of: id) {
            // 只补偿内容坐标增长量，不记录或恢复某个旧 contentOffset，手指和惯性可以继续移动。
            gridLayout.preserveVisibleRow(from: path.item, to: newIndex)
        } else { gridLayout.clearPendingAdjustment() }
        let previous = booksByID
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([0])
        snapshot.appendItems(nextIDs)
        snapshot.reconfigureItems(next.books.filter { retained.contains($0.id) && previous[$0.id] != $0 }.map(\.id))
        let animates = sameContext && !UIAccessibility.isReduceMotionEnabled && collectionView.window != nil
        renderedBooks = next.books
        renderedContext = next.positionContext
        booksByID = Dictionary(uniqueKeysWithValues: next.books.map { ($0.id, $0) })
        isApplyingBooks = true
        source.apply(snapshot, animatingDifferences: animates) { [weak self] in
            guard let self else { return }
            self.gridLayout.clearPendingAdjustment()
            self.isApplyingBooks = false
            // 完整等待本轮系统动画结束，再合并提交期间收到的最新模型，绝不覆盖在途动画。
            DispatchQueue.main.async { [weak self] in self?.applyBooksIfPossible() }
        }
    }

    private func configure(_ cell: UICollectionViewCell, id: UUID) {
        guard let model, let book = booksByID[id], let cell = cell as? BookShelfGridCell else { return }
        cell.render(AnyView(model.itemContent(book).id(id)), parent: self)
    }
}

/// 快照插入前方内容时，用系统布局的目标偏移补偿行增长，不发起 scrollTo 或滚动动画。
@MainActor
final class BookShelfGridLayout: UICollectionViewFlowLayout {
    private var pendingOffsetAdjustment: CGFloat = 0

    func preserveVisibleRow(from previousIndex: Int, to nextIndex: Int) {
        pendingOffsetAdjustment = CGFloat(nextIndex / 3 - previousIndex / 3) * (itemSize.height + minimumLineSpacing)
    }

    func clearPendingAdjustment() { pendingOffsetAdjustment = 0 }

    override func targetContentOffset(forProposedContentOffset proposedContentOffset: CGPoint) -> CGPoint {
        let proposed = super.targetContentOffset(forProposedContentOffset: proposedContentOffset)
        let adjustment = pendingOffsetAdjustment
        pendingOffsetAdjustment = 0
        return CGPoint(x: proposed.x, y: proposed.y + adjustment)
    }
}

private final class BookShelfGridCell: UICollectionViewCell {
    private var host: UIHostingController<AnyView>?

    func render(_ content: AnyView, parent: UIViewController) {
        let alignedContent = AnyView(content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading))
        if let host { host.rootView = alignedContent; return }
        let host = UIHostingController(rootView: alignedContent)
        self.host = host
        parent.addChild(host)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: contentView.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
        host.didMove(toParent: parent)
    }

    deinit {
        let host = host
        Task { @MainActor in
            host?.willMove(toParent: nil)
            host?.view.removeFromSuperview()
            host?.removeFromParent()
        }
    }
}
