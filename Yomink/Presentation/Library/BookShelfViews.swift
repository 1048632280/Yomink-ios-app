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

/// 容器和单元格共用测量结果，中文回落字体的高度不能仅按西文字体 lineHeight 估算。
struct BookShelfGridTextMetrics {
    let titleFont: UIFont
    let progressFont: UIFont
    let maximumTitleHeight: CGFloat
    let progressHeight: CGFloat

    init(width: CGFloat, traits: UITraitCollection) {
        titleFont = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .systemFont(ofSize: 14), compatibleWith: traits)
        let caption = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traits)
        progressFont = .monospacedDigitSystemFont(ofSize: caption.pointSize, weight: .regular)
        maximumTitleHeight = max(2 * ceil(titleFont.lineHeight), Self.height(of: "中\n中", font: titleFont, width: width))
        progressHeight = max(ceil(progressFont.lineHeight), Self.height(of: "中", font: progressFont, width: .greatestFiniteMagnitude))
    }

    private static func height(of text: String, font: UIFont, width: CGFloat) -> CGFloat {
        ceil((text as NSString).boundingRect(with: CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font], context: nil).height)
    }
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
    var bottomContentInset: CGFloat = 0

    func makeUIViewController(context: Context) -> BookShelfListController { BookShelfListController() }
    func updateUIViewController(_ controller: BookShelfListController, context: Context) { controller.render(self) }
}

@MainActor
class BookShelfListController: UITableViewController {
    private var model: BookShelfList?
    private var booksByID: [UUID: Book] = [:]
    private var source: UITableViewDiffableDataSource<Int, UUID>!
    private var selectionPress: UILongPressGestureRecognizer?
    private var isSwiping = false
    private var pendingSwipeAction: (() -> Void)?
    private var scrollInteractionGeneration = 0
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
        let press = BookShelfSelectionPressRecognizer(target: self, action: #selector(beginSelection(_:)))
        press.minimumPressDuration = BookShelfInteraction.selectionPressDuration
        press.delaysTouchesBegan = false
        press.delaysTouchesEnded = false
        selectionPress = press
        tableView.addGestureRecognizer(press)
    }

    func render(_ next: BookShelfList) {
        loadViewIfNeeded()
        let previous = model
        model = next
        let bottomInset = max(0, next.bottomContentInset)
        if tableView.contentInset.bottom != bottomInset {
            tableView.contentInset.bottom = bottomInset
            tableView.verticalScrollIndicatorInsets.bottom = bottomInset
        }
        let allowsLongPress = next.allowsSelection && !next.isSelecting && !next.isBusy
        if selectionPress?.state != .began && selectionPress?.state != .changed,
           selectionPress?.isEnabled != allowsLongPress { selectionPress?.isEnabled = allowsLongPress }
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
        let interaction = scrollInteractionGeneration
        let viewportSize = tableView.bounds.size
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
               self.scrollInteractionGeneration == interaction, self.tableView.bounds.size == viewportSize,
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

    override func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        scrollInteractionGeneration += 1
    }

    override func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        scrollInteractionGeneration += 1
        return true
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

/// 网格由原生集合视图处理点击、长按、多选和上下文菜单。
struct BookShelfGrid: UIViewControllerRepresentable {
    let books: [Book]
    let positionContext: String
    var isSelecting = false
    var selectedIDs: Set<UUID> = []
    var isBusy = false
    var isFavorites = false
    var onOpen: (Book) -> Void = { _ in }
    var onToggleSelection: (UUID) -> Void = { _ in }
    var onBeginSelection: (UUID) -> Void = { _ in }
    var onDetails: (Book) -> Void = { _ in }
    var onCancelFavorite: (Book) -> Void = { _ in }
    var bottomContentInset: CGFloat = 0

    func makeUIViewController(context: Context) -> BookShelfGridController { BookShelfGridController() }
    func updateUIViewController(_ controller: BookShelfGridController, context: Context) { controller.render(self) }
}

@MainActor
class BookShelfGridController: UICollectionViewController, UICollectionViewDelegateFlowLayout {
    private var model: BookShelfGrid?
    private var source: UICollectionViewDiffableDataSource<Int, UUID>!
    private var renderedBooks: [Book] = []
    private var booksByID: [UUID: Book] = [:]
    private var renderedContext: String?
    private var scrollInteractionGeneration = 0
    private var isApplyingBooks = false
    private var isInteracting: Bool { collectionView.isDragging || collectionView.isTracking || collectionView.isDecelerating }
    private var selectionPress: UILongPressGestureRecognizer?
    private let gridLayout = UICollectionViewFlowLayout()
    private var rowHeights: [CGFloat] = []
    private var titleHeights: [String: CGFloat] = [:]
    private var layoutCategory: UIContentSizeCategory?

    init() { super.init(collectionViewLayout: gridLayout) }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGray6
        collectionView.backgroundColor = .systemGray6
        collectionView.backgroundView = UIView()
        collectionView.backgroundView?.backgroundColor = .systemGray6
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.alwaysBounceVertical = true
        collectionView.register(BookShelfGridCell.self, forCellWithReuseIdentifier: "book")
        gridLayout.minimumInteritemSpacing = BookGridStyle.columnSpacing
        gridLayout.minimumLineSpacing = BookGridStyle.rowSpacing
        gridLayout.sectionInset = UIEdgeInsets(top: 24, left: 20, bottom: 24, right: 20)
        source = UICollectionViewDiffableDataSource<Int, UUID>(collectionView: collectionView) { [weak self] collection, path, id in
            let cell = collection.dequeueReusableCell(withReuseIdentifier: "book", for: path)
            self?.configure(cell, id: id)
            return cell
        }
        let press = BookShelfSelectionPressRecognizer(target: self, action: #selector(beginSelection(_:)))
        press.minimumPressDuration = BookShelfInteraction.selectionPressDuration
        press.delaysTouchesBegan = false
        press.delaysTouchesEnded = false
        selectionPress = press
        collectionView.addGestureRecognizer(press)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateItemSize()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            updateItemSize()
            refreshVisibleCells()
        }
    }

    private func updateItemSize() {
        guard isViewLoaded, collectionView.bounds.width > 0 else { return }
        let scale = view.window?.screen.scale ?? UIScreen.main.scale
        let available = collectionView.bounds.width - 40
        let spacing = BookGridStyle.columnSpacing
        var width = floor((available - 2 * spacing) / 3 * scale) / scale
        // 3× 屏上像素取整后仍可能累加超界，必要时再让出一个物理像素。
        if width + spacing + width + spacing + width > available { width -= 1 / scale }
        guard width > 0 else { return }
        if gridLayout.itemSize.width != width || layoutCategory != traitCollection.preferredContentSizeCategory {
            layoutCategory = traitCollection.preferredContentSizeCategory
            titleHeights.removeAll()
            let contentWidth = max(1, width - 2 * BookGridStyle.coverHorizontalInset)
            let metrics = BookShelfGridTextMetrics(width: contentWidth, traits: traitCollection)
            let standardHeight = contentWidth / BookCoverStyle.aspectRatio + 12 + metrics.maximumTitleHeight + metrics.progressHeight
            gridLayout.itemSize = CGSize(width: width, height: standardHeight)
            rebuildRowHeights()
            gridLayout.invalidateLayout()
        }
    }

    private func rebuildRowHeights() {
        let width = max(1, gridLayout.itemSize.width - 2 * BookGridStyle.coverHorizontalInset)
        let metrics = BookShelfGridTextMetrics(width: width, traits: traitCollection)
        let label = UILabel()
        label.font = metrics.titleFont
        label.numberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        rowHeights = stride(from: 0, to: renderedBooks.count, by: 3).map { start in
            let height = renderedBooks[start..<min(start + 3, renderedBooks.count)].map { book -> CGFloat in
                let title = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayed = title.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : title
                if let cached = titleHeights[displayed] { return cached }
                label.text = displayed
                let measured = min(metrics.maximumTitleHeight, ceil(label.sizeThatFits(
                    CGSize(width: width, height: .greatestFiniteMagnitude)).height))
                titleHeights[displayed] = measured
                return measured
            }.max() ?? 0
            return width / BookCoverStyle.aspectRatio + 12 + height + metrics.progressHeight
        }
    }

    func collectionView(_ collectionView: UICollectionView, layout collectionViewLayout: UICollectionViewLayout,
        sizeForItemAt indexPath: IndexPath) -> CGSize {
        CGSize(width: gridLayout.itemSize.width, height: rowHeights.indices.contains(indexPath.item / 3)
            ? rowHeights[indexPath.item / 3] : gridLayout.itemSize.height)
    }

    func render(_ next: BookShelfGrid) {
        loadViewIfNeeded()
        let previous = model
        model = next
        let bottomInset = max(0, next.bottomContentInset)
        if collectionView.contentInset.bottom != bottomInset {
            collectionView.contentInset.bottom = bottomInset
            collectionView.verticalScrollIndicatorInsets.bottom = bottomInset
        }
        let allowsLongPress = !next.isBusy && !next.isFavorites && !next.isSelecting
        if selectionPress?.state != .began && selectionPress?.state != .changed,
           selectionPress?.isEnabled != allowsLongPress { selectionPress?.isEnabled = allowsLongPress }
        updateItemSize()
        if previous?.isSelecting != next.isSelecting || previous?.selectedIDs != next.selectedIDs
            || previous?.isBusy != next.isBusy || previous?.isFavorites != next.isFavorites {
            refreshVisibleCells()
        }
        applyBooksIfPossible()
    }

    private func applyBooksIfPossible() {
        guard let next = model, !isApplyingBooks,
              renderedBooks != next.books || renderedContext != next.positionContext else { return }
        let sameContext = renderedContext == next.positionContext
        guard !sameContext || !isInteracting else { return }
        let displayed = next.books
        let previousIDs = renderedBooks.map(\.id)
        let nextIDs = displayed.map(\.id)
        let retained = Set(previousIDs)
        let isInsertion = !previousIDs.isEmpty && nextIDs.count > previousIDs.count
            && nextIDs.filter { retained.contains($0) } == previousIDs
        let anchor = sameContext && isInsertion ? visibleBookAnchor() : nil
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([0])
        snapshot.appendItems(displayed.map(\.id))
        snapshot.reconfigureItems(displayed.filter { retained.contains($0.id) && booksByID[$0.id] != $0 }.map(\.id))
        let animates = sameContext && !isInsertion && !UIAccessibility.isReduceMotionEnabled && collectionView.window != nil
        renderedBooks = displayed
        let previousRowHeights = rowHeights
        rebuildRowHeights()
        if rowHeights != previousRowHeights { gridLayout.invalidateLayout() }
        renderedContext = next.positionContext
        booksByID = Dictionary(uniqueKeysWithValues: displayed.map { ($0.id, $0) })
        isApplyingBooks = true
        let context = next.positionContext
        let interaction = scrollInteractionGeneration
        let viewportSize = collectionView.bounds.size
        source.apply(snapshot, animatingDifferences: animates) { [weak self] in
            guard let self else { return }
            self.isApplyingBooks = false
            // 静默新增只在手势仍停稳且分组未改变时还原锚点，不能覆盖新一轮拖动。
            if !self.isInteracting, self.model?.positionContext == context,
               self.collectionView.bounds.size == viewportSize, self.scrollInteractionGeneration == interaction,
               let anchor, let path = self.source.indexPath(for: anchor.id) {
                self.collectionView.layoutIfNeeded()
                if let attributes = self.collectionView.layoutAttributesForItem(at: path) {
                    let minimum = -self.collectionView.adjustedContentInset.top
                    let maximum = max(minimum, self.collectionView.contentSize.height - self.collectionView.bounds.height
                        + self.collectionView.adjustedContentInset.bottom)
                    let y = min(maximum, max(minimum, attributes.frame.minY - anchor.offset))
                    self.collectionView.setContentOffset(CGPoint(x: self.collectionView.contentOffset.x, y: y), animated: false)
                }
            }
            self.refreshVisibleCells()
            self.scheduleBookUpdate()
        }
    }

    private func visibleBookAnchor() -> (id: UUID, offset: CGFloat)? {
        guard collectionView.contentOffset.y > -collectionView.adjustedContentInset.top + 1,
              let path = collectionView.indexPathsForVisibleItems.sorted().first,
              let id = source.itemIdentifier(for: path),
              let attributes = collectionView.layoutAttributesForItem(at: path) else { return nil }
        return (id, attributes.frame.minY - collectionView.contentOffset.y)
    }

    private func scheduleBookUpdate() {
        DispatchQueue.main.async { [weak self] in self?.applyBooksIfPossible() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scheduleBookUpdate()
    }

    override func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        scrollInteractionGeneration += 1
    }

    override func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleBookUpdate() }
    }

    override func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        scrollInteractionGeneration += 1
        return true
    }

    override func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { scheduleBookUpdate() }
    override func scrollViewDidScrollToTop(_ scrollView: UIScrollView) { scheduleBookUpdate() }

    override func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if let id = source.itemIdentifier(for: indexPath) { configure(cell, id: id) }
    }

    private func refreshVisibleCells() {
        for cell in collectionView.visibleCells {
            if let path = collectionView.indexPath(for: cell), let id = source.itemIdentifier(for: path) { configure(cell, id: id) }
        }
    }

    private func configure(_ cell: UICollectionViewCell, id: UUID) {
        guard let model, let book = booksByID[id], let cell = cell as? BookShelfGridCell else { return }
        cell.configure(book: book, isSelecting: model.isSelecting && !model.isFavorites,
            isSelected: model.selectedIDs.contains(id), hasSelection: !model.selectedIDs.isEmpty, isBusy: model.isBusy)
    }

    override func collectionView(_ collectionView: UICollectionView, shouldSelectItemAt indexPath: IndexPath) -> Bool {
        model?.isBusy == false
    }

    override func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        collectionView.deselectItem(at: indexPath, animated: false)
        guard let model, !model.isBusy, let id = source.itemIdentifier(for: indexPath),
              let book = model.books.first(where: { $0.id == id }) else { return }
        if model.isSelecting && !model.isFavorites { model.onToggleSelection(id) }
        else { model.onOpen(book) }
    }

    @objc private func beginSelection(_ press: UILongPressGestureRecognizer) {
        guard press.state == .began, let model, !model.isBusy, !model.isSelecting, !model.isFavorites,
              let path = collectionView.indexPathForItem(at: press.location(in: collectionView)),
              let id = source.itemIdentifier(for: path), model.books.contains(where: { $0.id == id }),
              let cell = collectionView.cellForItem(at: path) as? BookShelfGridCell,
              cell.containsBookContent(press.location(in: cell)) else { return }
        model.onBeginSelection(id)
    }

    override func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemAt indexPath: IndexPath,
        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let model, !model.isBusy, model.isFavorites, !model.isSelecting,
              let id = source.itemIdentifier(for: indexPath) else { return nil }
        let context = model.positionContext
        return UIContextMenuConfiguration(identifier: id as NSUUID, previewProvider: nil) { [weak self] _ in
            @MainActor func currentBook() -> (BookShelfGrid, Book)? {
                guard let model = self?.model, model.positionContext == context, model.isFavorites,
                      !model.isBusy, !model.isSelecting, let book = model.books.first(where: { $0.id == id }) else { return nil }
                return (model, book)
            }
            guard currentBook() != nil else { return nil }
            let details = UIAction(title: NSLocalizedString("library.bookDetail.view", comment: ""), image: UIImage(systemName: "info.circle")) { _ in
                if let (model, book) = currentBook() { model.onDetails(book) }
            }
            let cancel = UIAction(title: NSLocalizedString("library.favorite.cancel", comment: ""), image: UIImage(systemName: "star.slash"), attributes: .destructive) { _ in
                if let (model, book) = currentBook() { model.onCancelFavorite(book) }
            }
            return UIMenu(children: [details, cancel])
        }
    }
}

final class BookShelfGridCell: UICollectionViewCell {
    private let cover = UIView()
    private let initialLabel = UILabel()
    private let selectionHighlight = UIView()
    private let titleLabel = UILabel()
    private let progressLabel = UILabel()
    private let pinBackground = UIView()
    private let pinImage = UIImageView(image: UIImage(systemName: "pin.fill"))
    private let selectionBackground = UIView()
    private let selectionImage = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        cover.backgroundColor = .systemGray5
        cover.layer.cornerRadius = BookCoverStyle.cornerRadius
        initialLabel.textAlignment = .center
        initialLabel.textColor = .secondaryLabel
        initialLabel.font = .systemFont(ofSize: BookGridStyle.coverInitialFontSize, weight: .semibold)
        initialLabel.adjustsFontSizeToFitWidth = true
        initialLabel.minimumScaleFactor = 0.7
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.textColor = .label
        progressLabel.textColor = .systemGray
        progressLabel.lineBreakMode = .byTruncatingTail
        titleLabel.adjustsFontForContentSizeCategory = true
        progressLabel.adjustsFontForContentSizeCategory = true
        pinBackground.backgroundColor = .systemBackground
        pinBackground.layer.cornerRadius = 12
        pinImage.tintColor = .secondaryLabel
        pinImage.contentMode = .scaleAspectFit
        selectionBackground.backgroundColor = .white
        selectionBackground.layer.borderWidth = 1.5
        selectionBackground.layer.shadowColor = UIColor.black.cgColor
        selectionBackground.layer.shadowOpacity = 0.1
        selectionBackground.layer.shadowRadius = 1
        selectionBackground.layer.shadowOffset = CGSize(width: 0, height: 1)
        selectionHighlight.layer.cornerRadius = BookCoverStyle.cornerRadius
        selectionImage.contentMode = .scaleAspectFit
        [cover, initialLabel, selectionHighlight, titleLabel, progressLabel, pinBackground, pinImage, selectionBackground, selectionImage].forEach(contentView.addSubview)
        isAccessibilityElement = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(book: Book, isSelecting: Bool, isSelected: Bool, hasSelection: Bool, isBusy: Bool) {
        let title = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        titleLabel.text = title.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : title
        initialLabel.text = title.firstBookCoverCharacter.map(String.init) ?? NSLocalizedString("library.cover.fallbackInitial", comment: "")
        let metrics = BookShelfGridTextMetrics(width: max(1, bounds.width - 2 * BookGridStyle.coverHorizontalInset), traits: traitCollection)
        titleLabel.font = metrics.titleFont
        progressLabel.font = metrics.progressFont
        let progress = ReadingProgressFormatter.percentString(from: min(max(book.progressPercentage, 0), 1))
        progressLabel.text = String(format: NSLocalizedString("library.grid.progress", comment: ""), progress)
        pinBackground.isHidden = book.pinnedAt == nil
        pinImage.isHidden = pinBackground.isHidden
        selectionImage.isHidden = !isSelecting
        selectionBackground.isHidden = !isSelecting || !isSelected
        let accent = UIColor(named: "AccentColor") ?? .systemBlue
        if isSelected {
            let palette = UIImage.SymbolConfiguration(paletteColors: [.white, accent])
            selectionImage.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: palette)
        } else { selectionImage.image = UIImage(systemName: "circle") }
        selectionImage.tintColor = isSelected ? accent : .secondaryLabel
        selectionBackground.layer.borderColor = UIColor.systemBackground.resolvedColor(with: traitCollection).cgColor
        selectionHighlight.isHidden = !isSelecting || !isSelected
        selectionHighlight.backgroundColor = accent.withAlphaComponent(traitCollection.userInterfaceStyle == .dark ? 0.08 : 0.04)
        let opacity: CGFloat = isSelecting && !isSelected && hasSelection ? 0.82 : 1
        [cover, initialLabel, titleLabel, progressLabel].forEach { $0.alpha = opacity }
        contentView.alpha = 1
        accessibilityLabel = [titleLabel.text, book.pinnedAt == nil ? nil : NSLocalizedString("library.pin", comment: "")].compactMap { $0 }.joined(separator: "，")
        accessibilityValue = progressLabel.text
        accessibilityTraits = [.button]
        if isSelecting && isSelected { accessibilityTraits.insert(.selected) }
        if isBusy { accessibilityTraits.insert(.notEnabled) }
        setNeedsLayout()
    }

    func containsBookContent(_ point: CGPoint) -> Bool {
        layoutIfNeeded()
        return point.x >= 0 && point.x <= bounds.width && point.y >= 0 && point.y <= progressLabel.frame.maxY
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) && containsBookContent(point)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        selectionImage.isHidden = true
        selectionImage.image = nil
        selectionBackground.isHidden = true
        selectionHighlight.isHidden = true
        pinImage.isHidden = true
        pinBackground.isHidden = true
        contentView.alpha = 1
        [cover, initialLabel, titleLabel, progressLabel].forEach { $0.alpha = 1 }
        accessibilityTraits = [.button]
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        selectionBackground.layer.borderColor = UIColor.systemBackground.resolvedColor(with: traitCollection).cgColor
        selectionHighlight.backgroundColor = (UIColor(named: "AccentColor") ?? .systemBlue)
            .withAlphaComponent(traitCollection.userInterfaceStyle == .dark ? 0.08 : 0.04)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let inset = BookGridStyle.coverHorizontalInset
        let width = max(0, contentView.bounds.width - 2 * inset)
        let coverHeight = width / BookCoverStyle.aspectRatio
        cover.frame = CGRect(x: inset, y: 0, width: width, height: coverHeight)
        initialLabel.frame = cover.frame
        selectionHighlight.frame = cover.frame
        let metrics = BookShelfGridTextMetrics(width: width, traits: traitCollection)
        let fittedTitleHeight = min(metrics.maximumTitleHeight,
            ceil(titleLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height))
        titleLabel.frame = CGRect(x: inset, y: coverHeight + 6, width: width, height: fittedTitleHeight)
        progressLabel.frame = CGRect(x: inset, y: titleLabel.frame.maxY + 6, width: width, height: metrics.progressHeight)
        let pinFont = UIFont.preferredFont(forTextStyle: .caption1, compatibleWith: traitCollection)
        pinImage.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: pinFont)
        let pinSize = pinImage.intrinsicContentSize
        let pinBounds = CGRect(x: inset + 5, y: 5, width: pinSize.width + 10, height: pinSize.height + 10)
        let diameter = min(pinBounds.width, pinBounds.height)
        pinBackground.frame = CGRect(x: pinBounds.midX - diameter / 2, y: pinBounds.midY - diameter / 2,
            width: diameter, height: diameter)
        pinBackground.layer.cornerRadius = diameter / 2
        pinBackground.backgroundColor = UIColor.systemBackground.withAlphaComponent(0.9)
        pinImage.frame = CGRect(x: pinBounds.midX - pinSize.width / 2,
            y: pinBounds.midY - pinSize.height / 2, width: pinSize.width, height: pinSize.height)
        selectionImage.preferredSymbolConfiguration = UIImage.SymbolConfiguration(font: UIFont.preferredFont(forTextStyle: .title3, compatibleWith: traitCollection))
        let selectionSize = selectionImage.intrinsicContentSize
        selectionImage.frame = CGRect(x: cover.frame.maxX - selectionSize.width - 6,
            y: cover.frame.maxY - selectionSize.height - 6, width: selectionSize.width, height: selectionSize.height)
        selectionBackground.frame = selectionImage.frame
        selectionBackground.layer.cornerRadius = selectionBackground.bounds.width / 2
    }
}
