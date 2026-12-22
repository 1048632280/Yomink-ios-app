import Foundation
import SwiftUI
import UIKit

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
    var coverMode: BookCoverMode = .classic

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
    private var isApplyingBooks = false
    private let touchObserver = BookShelfTouchObserver(target: nil, action: nil)
    private var isInteracting: Bool { collectionView.isDragging || collectionView.isTracking || collectionView.isDecelerating }
    private var selectionPress: UILongPressGestureRecognizer?
    private let gridLayout = UICollectionViewFlowLayout()
    private var rowHeights: [CGFloat] = []
    private var titleHeights: [UUID: CGFloat] = [:]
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
        touchObserver.cancelsTouchesInView = false
        touchObserver.delaysTouchesEnded = false
        collectionView.addGestureRecognizer(touchObserver)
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
            updateRowHeights(IndexSet(integersIn: 0..<((renderedBooks.count + 2) / 3)))
            gridLayout.invalidateLayout()
        }
    }

    private func updateRowHeights(_ rows: IndexSet) {
        let count = (renderedBooks.count + 2) / 3
        if rowHeights.count > count { rowHeights.removeLast(rowHeights.count - count) }
        if rowHeights.count < count { rowHeights.append(contentsOf: repeatElement(0, count: count - rowHeights.count)) }
        guard !rows.isEmpty else { return }
        let width = max(1, gridLayout.itemSize.width - 2 * BookGridStyle.coverHorizontalInset)
        let metrics = BookShelfGridTextMetrics(width: width, traits: traitCollection)
        let label = UILabel()
        label.font = metrics.titleFont
        label.numberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        for row in rows {
            let start = row * 3
            var height: CGFloat = 0
            for book in renderedBooks[start..<min(start + 3, renderedBooks.count)] {
                if let cached = titleHeights[book.id] {
                    height = max(height, cached)
                    continue
                }
                let title = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let displayed = title.isEmpty ? NSLocalizedString("library.untitledBook", comment: "") : title
                label.text = displayed
                let measured = min(metrics.maximumTitleHeight, ceil(label.sizeThatFits(
                    CGSize(width: width, height: .greatestFiniteMagnitude)).height))
                titleHeights[book.id] = measured
                height = max(height, measured)
            }
            rowHeights[row] = width / BookCoverStyle.aspectRatio + 12 + height + metrics.progressHeight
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
        if previous?.coverMode != next.coverMode || previous?.isSelecting != next.isSelecting || previous?.selectedIDs != next.selectedIDs
            || previous?.isBusy != next.isBusy || previous?.isFavorites != next.isFavorites {
            refreshVisibleCells()
        }
        applyBooksIfPossible()
    }

    private func applyBooksIfPossible() {
        guard let next = model, !isApplyingBooks,
              renderedBooks != next.books || renderedContext != next.positionContext else { return }
        let sameContext = renderedContext == next.positionContext
        if sameContext && isInteracting {
            if collectionView.isTracking {
                touchObserver.onFinish = { [weak self] in self?.scheduleBookUpdate() }
            }
            return
        }
        let update = ShelfBookUpdate(previous: renderedBooks, lookup: booksByID, next: next.books, gridColumns: 3)
        let animates = sameContext && !update.isInsertion && !UIAccessibility.isReduceMotionEnabled && collectionView.window != nil
        if !update.changedRows.isEmpty || renderedBooks.count != next.books.count {
            for book in renderedBooks where update.lookup[book.id]?.title != book.title {
                titleHeights[book.id] = nil
            }
            renderedBooks = next.books
            updateRowHeights(update.changedRows)
            gridLayout.invalidateLayout()
        } else {
            renderedBooks = next.books
        }
        renderedContext = next.positionContext
        booksByID = update.lookup
        isApplyingBooks = true
        source.apply(update.snapshot, animatingDifferences: animates) { [weak self] in
            guard let self else { return }
            self.isApplyingBooks = false
            self.refreshVisibleCells()
            self.scheduleBookUpdate()
        }
    }

    private func scheduleBookUpdate() {
        DispatchQueue.main.async { [weak self] in self?.applyBooksIfPossible() }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        scheduleBookUpdate()
    }

    override func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { scheduleBookUpdate() }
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
            isSelected: model.selectedIDs.contains(id), hasSelection: !model.selectedIDs.isEmpty, isBusy: model.isBusy,
            coverMode: model.coverMode)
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
            let cancel = UIAction(title: NSLocalizedString("library.favorite.cancel", comment: ""), image: UIImage(systemName: "heart.slash"), attributes: .destructive) { _ in
                if let (model, book) = currentBook() { model.onCancelFavorite(book) }
            }
            return UIMenu(children: [details, cancel])
        }
    }
}
