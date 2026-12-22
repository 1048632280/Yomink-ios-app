import Foundation
import SwiftUI
import UIKit

/// 列表和网格共用一次遍历，保留各自的滚动、动画和选区策略。
struct ShelfBookUpdate {
    let lookup: [UUID: Book]
    let snapshot: NSDiffableDataSourceSnapshot<Int, UUID>
    let isInsertion: Bool
    let changedRows: IndexSet

    init(previous: [Book], lookup: [UUID: Book], next: [Book], gridColumns: Int? = nil) {
        var updated = [UUID: Book](minimumCapacity: next.count)
        var identifiers: [UUID] = []
        identifiers.reserveCapacity(next.count)
        var changed: [UUID] = []
        var rows = IndexSet()
        var retained = 0
        var inOrder = true
        for (index, book) in next.enumerated() {
            identifiers.append(book.id)
            updated[book.id] = book
            if let previousBook = lookup[book.id] {
                if previousBook != book { changed.append(book.id) }
                if previous[retained].id != book.id { inOrder = false }
                retained += 1
            }
            if let gridColumns, index >= previous.count || previous[index].id != book.id || previous[index].title != book.title {
                rows.insert(index / gridColumns)
            }
        }
        // 截短尾行时，消失的最后一本可能曾经决定整行高度。
        if let gridColumns, next.count < previous.count, next.count % gridColumns != 0 {
            rows.insert(next.count / gridColumns)
        }
        changedRows = rows
        isInsertion = !previous.isEmpty && next.count > previous.count && retained == previous.count && inOrder
        self.lookup = updated
        var snapshot = NSDiffableDataSourceSnapshot<Int, UUID>()
        snapshot.appendSections([0])
        snapshot.appendItems(identifiers)
        snapshot.reconfigureItems(changed)
        self.snapshot = snapshot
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
    var coverMode: BookCoverMode = .classic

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
    private var renderedBooks: [Book] = []
    private var renderedContext: String?
    private var isApplyingBooks = false
    private let touchObserver = BookShelfTouchObserver(target: nil, action: nil)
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
        touchObserver.cancelsTouchesInView = false
        touchObserver.delaysTouchesEnded = false
        tableView.addGestureRecognizer(touchObserver)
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
        if previous?.coverMode != next.coverMode || previous?.isSelecting != next.isSelecting || previous?.selectedIDs != next.selectedIDs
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
        if isSameContext && isInteracting {
            if tableView.isTracking {
                touchObserver.onFinish = { [weak self] in self?.scheduleBookUpdate() }
            }
            return
        }
        let update = ShelfBookUpdate(previous: renderedBooks, lookup: booksByID, next: next.books)
        let animates = renderedContext != nil && !update.isInsertion && !UIAccessibility.isReduceMotionEnabled
        booksByID = update.lookup
        renderedBooks = next.books
        renderedContext = next.positionContext
        isApplyingBooks = true
        source.apply(update.snapshot, animatingDifferences: animates) { [weak self] in
            guard let self else { return }
            self.isApplyingBooks = false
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
        guard let model, !model.isBusy, !model.isSelecting, renderedContext == model.positionContext,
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
        delete.image = UIImage(systemName: model.isFavorites ? "heart.slash" : "trash")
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
