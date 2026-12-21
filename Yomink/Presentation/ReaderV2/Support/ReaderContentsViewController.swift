import UIKit
import OSLog

private let readerContentsLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "Yomink",
    category: "ReaderContents"
)

// 删除只按已提交的 ID 通知外层，不用目录的旧快照覆盖离场后新增的书签。
enum ReaderBookmarkChange {
    case loaded([Bookmark])
    case deleted(UUID)
    case failed

    func applying(to current: [Bookmark]) -> [Bookmark] {
        switch self {
        case .loaded(let bookmarks): return bookmarks
        case .deleted(let id): return current.filter { $0.id != id }
        case .failed: return current
        }
    }
}

@MainActor
final class ReaderContentsViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate {
    private enum Mode: Int, CaseIterable {
        case chapters
        case bookmarks
    }

    private enum CatalogJumpTarget {
        case top
        case bottom

        var titleKey: String {
            switch self {
            case .top:
                return "reader.catalog.jumpTop"
            case .bottom:
                return "reader.catalog.jumpBottom"
            }
        }

        var opposite: CatalogJumpTarget {
            switch self {
            case .top:
                return .bottom
            case .bottom:
                return .top
            }
        }

        var scrollPosition: UITableView.ScrollPosition {
            switch self {
            case .top:
                return .top
            case .bottom:
                return .bottom
            }
        }

        func rowIndex(itemCount: Int) -> Int {
            switch self {
            case .top:
                return 0
            case .bottom:
                return max(itemCount - 1, 0)
            }
        }
    }

    private enum Layout {
        static let minimumSearchBarHeight: CGFloat = 56
        static let catalogEstimatedRowHeight: CGFloat = 52
        static let bookmarkEstimatedRowHeight: CGFloat = 118
        static let segmentedControlMinimumWidth: CGFloat = 128
        static let catalogDirectionVelocityThreshold: CGFloat = 20
    }

    private struct ChapterListItem {
        let chapter: Chapter
        let originalIndex: Int
    }

    private let bookID: UUID
    private let repository: any ReaderRepository
    private let chapters: [Chapter]
    private let selectedChapterIndex: Int
    private let chapterByID: [UUID: Chapter]
    private let onBookmarksChanged: (ReaderBookmarkChange) -> Void
    private let onSelect: (ReaderContentTarget) -> Void
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let searchContainerView = UIView()
    private var tableTopConstraint: NSLayoutConstraint?
    private let searchBar = ReaderSearchBar(frame: .zero)
    private lazy var emptyBookmarksLabel: UILabel = {
        let label = UILabel()
        label.text = NSLocalizedString("reader.bookmarks.empty", comment: "")
        label.textColor = .secondaryLabel
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        return label
    }()
    private lazy var segmentedControl = UISegmentedControl(items: [
        NSLocalizedString("reader.catalog.title", comment: ""),
        NSLocalizedString("reader.bookmarks.title", comment: "")
    ])
    private var bookmarks: [Bookmark]
    private var hasLoadedBookmarks: Bool
    private var isLoadingBookmarks = false
    private var bookmarkLoadError: String?
    private var bookmarkRevision = 0
    private var pendingBookmarkDeletions: Set<UUID> = []
    private var needsBookmarkReload = false
    private var catalogSearchTask: Task<Void, Never>?
    private var bookmarkLoadTask: Task<Void, Never>?
    private var currentMode: Mode = .chapters
    private var catalogJumpTarget: CatalogJumpTarget = .bottom
    private var ignoresCatalogScrollDirection = false
    private var searchText = ""
    private var appliedSearchText = ""
    private var needsSelectedChapterScroll = true

    private let allChapterItems: [ChapterListItem]
    private var displayedChapterItems: [ChapterListItem]

    private func updateDisplayedChapters() {
        appliedSearchText = searchText
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        displayedChapterItems = query.isEmpty ? allChapterItems : allChapterItems.filter {
            $0.chapter.title.localizedCaseInsensitiveContains(query)
        }
    }

    init(
        bookID: UUID,
        repository: any ReaderRepository,
        chapters: [Chapter],
        selectedChapterIndex: Int,
        initialBookmarks: [Bookmark]? = nil,
        onBookmarksChanged: @escaping (ReaderBookmarkChange) -> Void,
        onSelect: @escaping (ReaderContentTarget) -> Void
    ) {
        self.bookID = bookID
        self.repository = repository
        self.chapters = chapters
        self.chapterByID = Dictionary(chapters.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.bookmarks = initialBookmarks ?? []
        self.hasLoadedBookmarks = initialBookmarks != nil
        let items = chapters.enumerated().map { ChapterListItem(chapter: $0.element, originalIndex: $0.offset) }
        self.allChapterItems = items
        self.displayedChapterItems = items
        self.selectedChapterIndex = selectedChapterIndex
        self.onBookmarksChanged = onBookmarksChanged
        self.onSelect = onSelect
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
        title = NSLocalizedString("reader.contents.title", comment: "")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // 导航栏随本页入场，不在点击阅读菜单时提前改变底层安全区。
        navigationController?.setNavigationBarHidden(false, animated: animated)
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        view.backgroundColor = .systemGroupedBackground
        configureNavigationBar()
        configureSearchBar()
        configureTableView()
        updateModeChrome()

        reloadBookmarks()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        guard needsSelectedChapterScroll, tableView.bounds.height > 0, tableView.bounds.width > 0 else {
            return
        }

        needsSelectedChapterScroll = false
        scrollToSelectedChapter(animated: false)
    }

    deinit {
        catalogSearchTask?.cancel()
        bookmarkLoadTask?.cancel()
    }

    private func configureNavigationBar() {
        if navigationController?.viewControllers.first === self {
            navigationItem.leftBarButtonItem = UIBarButtonItem(
                barButtonSystemItem: .close,
                target: self,
                action: #selector(closeButtonTapped)
            )
        }

        segmentedControl.selectedSegmentIndex = currentMode.rawValue
        segmentedControl.addTarget(
            self,
            action: #selector(segmentChanged),
            for: .valueChanged
        )
        segmentedControl.setTitleTextAttributes(
            [.font: UIFont.preferredFont(forTextStyle: .footnote)],
            for: .normal
        )
        segmentedControl.widthAnchor.constraint(
            greaterThanOrEqualToConstant: Layout.segmentedControlMinimumWidth
        ).isActive = true
        navigationItem.titleView = segmentedControl

        updateCatalogJumpButton()
    }

    private func configureSearchBar() {
        searchContainerView.backgroundColor = .systemBackground
        searchContainerView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(searchContainerView)

        searchBar.delegate = self
        searchBar.placeholder = NSLocalizedString("reader.catalog.search.placeholder", comment: "")
        searchBar.autocapitalizationType = .none
        searchBar.autocorrectionType = .no
        searchBar.returnKeyType = .search
        searchBar.translatesAutoresizingMaskIntoConstraints = false
        searchContainerView.addSubview(searchBar)

        // 保留原有栏位，辅助字号下让容器随系统搜索框增高。
        let preferredHeight = searchContainerView.heightAnchor.constraint(equalToConstant: Layout.minimumSearchBarHeight)
        preferredHeight.priority = .defaultLow
        NSLayoutConstraint.activate([
            preferredHeight,
            searchContainerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            searchContainerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            searchContainerView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            searchBar.topAnchor.constraint(greaterThanOrEqualTo: searchContainerView.topAnchor),
            searchBar.leadingAnchor.constraint(equalTo: searchContainerView.leadingAnchor),
            searchBar.trailingAnchor.constraint(equalTo: searchContainerView.trailingAnchor),
            searchBar.centerYAnchor.constraint(equalTo: searchContainerView.centerYAnchor)
        ])
    }

    private func configureTableView() {
        tableView.backgroundColor = .systemGroupedBackground
        tableView.separatorStyle = .singleLine
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = Layout.catalogEstimatedRowHeight
        tableView.keyboardDismissMode = .onDrag
        tableView.dataSource = self
        tableView.delegate = self
        tableView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tableView)
        // 搜索栏与列表互为同级视图，切换书签时列表直接回到安全区顶部，不保留空栏。
        NSLayoutConstraint.activate([
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    @objc private func closeButtonTapped() {
        readerPopOrDismiss(animated: true)
    }

    @objc private func segmentChanged() {
        guard let mode = Mode(rawValue: segmentedControl.selectedSegmentIndex) else {
            return
        }

        currentMode = mode
        catalogSearchTask?.cancel()
        catalogJumpTarget = .bottom
        if mode == .bookmarks {
            clearCatalogSearch(animated: true)
        }
        updateModeChrome()
        tableView.reloadData()
        updateBackgroundView()
        if mode == .chapters {
            view.layoutIfNeeded()
            scrollToSelectedChapter()
        }
    }

    @objc private func catalogJumpButtonTapped() {
        guard currentMode == .chapters,
              displayedChapterItems.isEmpty == false
        else {
            return
        }

        let target = catalogJumpTarget
        catalogJumpTarget = target.opposite
        ignoresCatalogScrollDirection = true
        scrollToChapterRow(
            target.rowIndex(itemCount: displayedChapterItems.count),
            at: target.scrollPosition,
            animated: true
        )
        updateCatalogJumpButton()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.ignoresCatalogScrollDirection = false
        }
    }

    @objc private func reloadBookmarks() {
        guard !isLoadingBookmarks else { return }
        guard pendingBookmarkDeletions.isEmpty else { needsBookmarkReload = true; return }
        isLoadingBookmarks = true
        bookmarkLoadError = nil
        updateBackgroundView()
        let revision = bookmarkRevision
        let repository = repository
        let bookID = bookID
        bookmarkLoadTask = Task { [weak self] in
            do {
                await repository.readerWrites.wait(for: .bookmark, bookID: bookID)
                try Task.checkCancellation()
                let loaded = try await repository.fetchBookmarks(bookID: bookID)
                try Task.checkCancellation()
                guard let self else { return }
                self.isLoadingBookmarks = false
                guard self.bookmarkRevision == revision else {
                    self.needsBookmarkReload = true
                    self.reloadBookmarksIfNeeded()
                    return
                }
                self.bookmarks = loaded
                self.hasLoadedBookmarks = true
                self.bookmarkLoadError = nil
                if self.currentMode == .bookmarks { self.tableView.reloadData() }
                self.updateBackgroundView()
                self.onBookmarksChanged(.loaded(loaded))
            } catch is CancellationError {
            } catch {
                guard let self else { return }
                self.isLoadingBookmarks = false
                self.bookmarkLoadError = error.localizedDescription
                self.updateBackgroundView()
                // 读取失败保留原列表，不把空数据传播回阅读器。
                if !self.bookmarks.isEmpty { self.showBookmarkLoadError(error) }
            }
        }
    }

    private func reloadBookmarksIfNeeded() {
        guard pendingBookmarkDeletions.isEmpty, needsBookmarkReload else { updateBackgroundView(); return }
        needsBookmarkReload = false
        reloadBookmarks()
    }

    private func deleteBookmark(_ bookmark: Bookmark, completion: @escaping (Bool) -> Void) {
        guard currentMode == .bookmarks,
              let index = bookmarks.firstIndex(where: { $0.id == bookmark.id }),
              !pendingBookmarkDeletions.contains(bookmark.id) else { completion(false); return }
        pendingBookmarkDeletions.insert(bookmark.id)
        bookmarkRevision += 1
        if tableView.window == nil {
            bookmarks.remove(at: index)
            tableView.reloadData()
        } else {
            tableView.performBatchUpdates {
                self.bookmarks.remove(at: index)
                self.tableView.deleteRows(at: [IndexPath(row: index, section: 0)], with: .automatic)
            }
        }
        completion(true)
        updateBackgroundView()
        let repository = repository
        let notify = onBookmarksChanged
        repository.readerWrites.save(.bookmark, bookID: bookID, onFailure: { notify(.failed) }) { [weak self] in
            do {
                try await repository.deleteBookmark(id: bookmark.id)
                notify(.deleted(bookmark.id))
                guard let self else { return }
                self.pendingBookmarkDeletions.remove(bookmark.id)
                self.reloadBookmarksIfNeeded()
            } catch {
                guard let self else { throw error }
                self.pendingBookmarkDeletions.remove(bookmark.id)
                self.bookmarkRevision += 1
                if !self.bookmarks.contains(where: { $0.id == bookmark.id }) {
                    let restoredIndex = self.bookmarks.firstIndex { $0.createdAt < bookmark.createdAt } ?? self.bookmarks.count
                    self.bookmarks.insert(bookmark, at: restoredIndex)
                    if self.currentMode == .bookmarks { self.tableView.reloadData() }
                }
                self.updateBackgroundView()
                self.reloadBookmarksIfNeeded()
                guard self.viewIfLoaded?.window != nil, self.presentedViewController == nil,
                      !self.isMovingFromParent, !self.isBeingDismissed,
                      self.navigationController?.transitionCoordinator == nil else { throw error }
                self.showError(error)
            }
        }
    }

    private func showBookmarkLoadError(_ error: Error) {
        guard currentMode == .bookmarks, presentedViewController == nil else { return }
        let alert = UIAlertController(title: NSLocalizedString("reader.error.title", comment: ""), message: error.localizedDescription, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.retry", comment: ""), style: .default) { [weak self] _ in self?.reloadBookmarks() })
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.cancel", comment: ""), style: .cancel))
        present(alert, animated: true)
    }

    private func updateCatalogJumpButton() {
        guard currentMode == .chapters,
              displayedChapterItems.isEmpty == false
        else {
            navigationItem.rightBarButtonItem = nil
            return
        }

        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: NSLocalizedString(
                catalogJumpTarget.titleKey,
                comment: ""
            ),
            style: .plain,
            target: self,
            action: #selector(catalogJumpButtonTapped)
        )
    }

    private func updateCatalogJumpTarget(_ target: CatalogJumpTarget) {
        guard catalogJumpTarget != target else {
            return
        }
        catalogJumpTarget = target
        updateCatalogJumpButton()
    }

    private func updateModeChrome() {
        updateSearchBarAvailability()
        updateCatalogJumpButton()
        updateBackgroundView()
    }

    private func updateSearchBarAvailability() {
        let showsSearch = currentMode == .chapters
        searchContainerView.isHidden = !showsSearch
        tableTopConstraint?.isActive = false
        let top = showsSearch ? searchContainerView.bottomAnchor : view.safeAreaLayoutGuide.topAnchor
        tableTopConstraint = tableView.topAnchor.constraint(equalTo: top)
        tableTopConstraint?.isActive = true
    }

    private func clearCatalogSearch(animated: Bool) {
        catalogSearchTask?.cancel()
        searchText = ""
        updateDisplayedChapters()
        searchBar.text = nil
        searchBar.resignFirstResponder()
        searchBar.setShowsCancelButton(false, animated: animated)
    }

    private func updateBackgroundView() {
        if currentMode == .bookmarks, !bookmarks.isEmpty, bookmarkLoadError != nil {
            let retry = UIButton(type: .system)
            retry.setTitle(NSLocalizedString("common.retry", comment: ""), for: .normal)
            retry.frame = CGRect(x: 0, y: 0, width: tableView.bounds.width, height: 44)
            retry.addTarget(self, action: #selector(reloadBookmarks), for: .touchUpInside)
            tableView.tableFooterView = retry
        } else {
            tableView.tableFooterView = nil
        }
        guard currentMode == .bookmarks, bookmarks.isEmpty else { tableView.backgroundView = nil; return }
        if let bookmarkLoadError {
            let message = UILabel()
            message.text = bookmarkLoadError
            message.textColor = .secondaryLabel
            message.font = .preferredFont(forTextStyle: .body)
            message.numberOfLines = 0
            message.textAlignment = .center
            let retry = UIButton(type: .system)
            retry.setTitle(NSLocalizedString("common.retry", comment: ""), for: .normal)
            retry.addTarget(self, action: #selector(reloadBookmarks), for: .touchUpInside)
            let stack = UIStackView(arrangedSubviews: [message, retry])
            stack.axis = .vertical
            stack.spacing = 12
            let background = UIView()
            stack.translatesAutoresizingMaskIntoConstraints = false
            background.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.centerYAnchor.constraint(equalTo: background.centerYAnchor),
                stack.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 24),
                stack.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -24)
            ])
            tableView.backgroundView = background
        } else if isLoadingBookmarks || !hasLoadedBookmarks {
            let spinner = UIActivityIndicatorView(style: .medium)
            spinner.startAnimating()
            tableView.backgroundView = spinner
        } else {
            tableView.backgroundView = emptyBookmarksLabel
        }
    }

    private func scrollToSelectedChapter(animated: Bool = false) {
        guard currentMode == .chapters,
              displayedChapterItems.isEmpty == false,
              let row = displayedChapterItems.firstIndex(where: { item in
                  item.originalIndex == selectedChapterIndex
              })
        else {
            return
        }

        scrollToChapterRow(row, at: .middle, animated: animated)
        tableView.layoutIfNeeded()
        let bottom = max(-tableView.adjustedContentInset.top,
            tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
        updateCatalogJumpTarget(tableView.contentOffset.y >= bottom - 1 ? .top : .bottom)
    }

    private func scrollToChapterRow(
        _ row: Int,
        at position: UITableView.ScrollPosition,
        animated: Bool
    ) {
        guard displayedChapterItems.indices.contains(row) else {
            return
        }

        tableView.layoutIfNeeded()
        tableView.scrollToRow(
            at: IndexPath(row: row, section: 0),
            at: position,
            animated: animated
        )
    }

    private func scrollCatalogToTop(animated: Bool) {
        guard currentMode == .chapters else { return }
        tableView.layoutIfNeeded()
        tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: animated)
    }

    func numberOfSections(in tableView: UITableView) -> Int {
        1
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        switch currentMode {
        case .chapters:
            return max(displayedChapterItems.count, 1)
        case .bookmarks:
            return bookmarks.count
        }
    }

    func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        switch currentMode {
        case .chapters:
            guard chapters.isEmpty == false else {
                return emptyCell(
                    text: NSLocalizedString("reader.catalog.empty", comment: "")
                )
            }
            guard displayedChapterItems.isEmpty == false else {
                return emptyCell(
                    text: NSLocalizedString("reader.catalog.search.empty", comment: "")
                )
            }
            return chapterCell(for: indexPath)
        case .bookmarks:
            return bookmarkCell(for: indexPath)
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        switch currentMode {
        case .chapters:
            // 拼音尚未确认时可选择当前列表，确认换词后等待新结果。
            guard searchBar.searchTextField.markedTextRange != nil || appliedSearchText == searchText else { return }
            let items = displayedChapterItems
            guard items.indices.contains(indexPath.row) else {
                return
            }
            let chapter = items[indexPath.row].chapter
            onSelect(ReaderContentTarget(chapterID: chapter.id, offset: 0))
        case .bookmarks:
            guard bookmarks.indices.contains(indexPath.row) else {
                return
            }
            let bookmark = bookmarks[indexPath.row]
            guard let chapterID = bookmark.chapterID,
                  chapterByID[chapterID] != nil
            else {
                showMissingBookmarkChapterAlert()
                return
            }
            onSelect(ReaderContentTarget(chapterID: chapterID, offset: bookmark.offset, replacementOffset: bookmark.replacementOffset))
        }
    }

    func tableView(
        _ tableView: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        guard currentMode == .bookmarks,
              bookmarks.indices.contains(indexPath.row)
        else {
            return nil
        }

        let bookmark = bookmarks[indexPath.row]
        let action = UIContextualAction(
            style: .normal,
            title: NSLocalizedString("library.delete", comment: "")
        ) { [weak self] _, _, completion in
            guard let self else {
                completion(false)
                return
            }

            self.deleteBookmark(bookmark, completion: completion)
        }
        // 由数据源显式删行，红色普通动作避免系统 destructive 同时隐式删行。
        action.backgroundColor = .systemRed
        return UISwipeActionsConfiguration(actions: [action])
    }

    func tableView(
        _ tableView: UITableView,
        estimatedHeightForRowAt indexPath: IndexPath
    ) -> CGFloat {
        switch currentMode {
        case .chapters:
            return Layout.catalogEstimatedRowHeight
        case .bookmarks:
            return Layout.bookmarkEstimatedRowHeight
        }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard scrollView === tableView,
              currentMode == .chapters,
              displayedChapterItems.isEmpty == false,
              scrollView.isDragging,
              ignoresCatalogScrollDirection == false
        else {
            return
        }

        let velocityY = scrollView.panGestureRecognizer.velocity(in: scrollView).y
        if velocityY > Layout.catalogDirectionVelocityThreshold {
            updateCatalogJumpTarget(.top)
        } else if velocityY < -Layout.catalogDirectionVelocityThreshold {
            updateCatalogJumpTarget(.bottom)
        }
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        guard scrollView === tableView else {
            return
        }
        ignoresCatalogScrollDirection = false
    }

    func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
        searchBar.setShowsCancelButton(true, animated: true)
    }

    func searchBar(
        _ searchBar: UISearchBar,
        textDidChange searchText: String
    ) {
        self.searchText = searchText
        catalogSearchTask?.cancel()
        guard searchBar.searchTextField.markedTextRange == nil else { return }
        if searchText.isEmpty {
            applyCatalogSearch()
        } else {
            catalogSearchTask = Task { [weak self] in
                do {
                    try await Task.sleep(nanoseconds: 120_000_000)
                    try Task.checkCancellation()
                    self?.applyCatalogSearch()
                } catch { }
            }
        }
    }

    private func applyCatalogSearch() {
        updateDisplayedChapters()
        catalogJumpTarget = .bottom
        tableView.reloadData()
        updateCatalogJumpButton()
        scrollCatalogToTop(animated: false)
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        catalogSearchTask?.cancel()
        if searchBar.searchTextField.markedTextRange != nil {
            searchBar.searchTextField.unmarkText()
            searchText = searchBar.text ?? ""
        }
        applyCatalogSearch()
        searchBar.resignFirstResponder()
        if searchText.isEmpty {
            searchBar.setShowsCancelButton(false, animated: true)
        }
    }

    func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        clearCatalogSearch(animated: true)
        catalogJumpTarget = .bottom
        tableView.reloadData()
        updateCatalogJumpButton()
        scrollToSelectedChapter(animated: false)
    }

    func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
        guard searchText.isEmpty else {
            return
        }

        searchBar.setShowsCancelButton(false, animated: true)
    }

    private func emptyCell(text: String) -> UITableViewCell {
        let reuseIdentifier = "empty"
        let cell = tableView.dequeueReusableCell(withIdentifier: reuseIdentifier)
            ?? UITableViewCell(style: .default, reuseIdentifier: reuseIdentifier)
        cell.textLabel?.text = text
        cell.textLabel?.numberOfLines = 0
        cell.textLabel?.textColor = .secondaryLabel
        cell.selectionStyle = .none
        cell.accessoryType = .none
        return cell
    }

    private func chapterCell(for indexPath: IndexPath) -> UITableViewCell {
        let reuseIdentifier = "chapter"
        let cell = tableView.dequeueReusableCell(withIdentifier: reuseIdentifier)
            ?? UITableViewCell(style: .default, reuseIdentifier: reuseIdentifier)
        let item = displayedChapterItems[indexPath.row]
        cell.textLabel?.text = "\(item.originalIndex + 1).\(item.chapter.title)"
        cell.textLabel?.numberOfLines = 2
        cell.textLabel?.font = .preferredFont(forTextStyle: .body)
        cell.textLabel?.adjustsFontForContentSizeCategory = true
        cell.textLabel?.textColor = item.originalIndex == selectedChapterIndex
            ? .systemRed
            : .label
        cell.accessoryType = .none
        cell.selectionStyle = .default
        return cell
    }

    private func bookmarkCell(for indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(
            withIdentifier: ReaderBookmarkCell.reuseIdentifier
        ) as? ReaderBookmarkCell
            ?? ReaderBookmarkCell(
                style: .default,
                reuseIdentifier: ReaderBookmarkCell.reuseIdentifier
            )
        let bookmark = bookmarks[indexPath.row]
        let chapter = bookmark.chapterID.flatMap { chapterByID[$0] }
        let chapterTitle = chapter?.title ?? NSLocalizedString("reader.bookmark.unknownChapter", comment: "")
        let isAvailable = chapter != nil
        cell.configure(
            chapterTitle,
            time: Self.dateFormatter.string(from: bookmark.createdAt),
            preview: bookmark.preview,
            isAvailable: isAvailable
        )
        return cell
    }

    private func showMissingBookmarkChapterAlert() {
        let alert = UIAlertController(
            title: NSLocalizedString("reader.error.title", comment: ""),
            message: NSLocalizedString("reader.bookmark.missingChapter", comment: ""),
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default))
        present(alert, animated: true)
    }

    private func showError(_ error: Error) {
        guard presentedViewController == nil else {
            readerContentsLogger.error("Reader contents error while another controller is presented: \(error.localizedDescription, privacy: .public)")
            return
        }
        let alert = UIAlertController(
            title: NSLocalizedString("reader.error.title", comment: ""),
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default))
        present(alert, animated: true)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()
}

private final class ReaderBookmarkCell: UITableViewCell {
    static let reuseIdentifier = "readerBookmark"

    private let chapterLabel = UILabel()
    private let timeLabel = UILabel()
    private let previewLabel = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        configureViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        chapterLabel.text = nil
        timeLabel.text = nil
        previewLabel.text = nil
        chapterLabel.textColor = .label
        previewLabel.textColor = .secondaryLabel
    }

    func configure(
        _ chapterTitle: String,
        time: String,
        preview: String,
        isAvailable: Bool
    ) {
        chapterLabel.text = chapterTitle
        timeLabel.text = time
        previewLabel.text = preview
        chapterLabel.textColor = isAvailable ? .label : .tertiaryLabel
        previewLabel.textColor = isAvailable ? .secondaryLabel : .tertiaryLabel
        isUserInteractionEnabled = true
    }

    private func configureViews() {
        selectionStyle = .default
        accessoryType = .none

        chapterLabel.font = .preferredFont(forTextStyle: .subheadline)
        chapterLabel.adjustsFontForContentSizeCategory = true
        chapterLabel.textColor = .label
        chapterLabel.numberOfLines = 1
        chapterLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        timeLabel.font = .preferredFont(forTextStyle: .caption1)
        timeLabel.adjustsFontForContentSizeCategory = true
        timeLabel.textColor = .secondaryLabel
        timeLabel.textAlignment = .right
        timeLabel.numberOfLines = 1
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        previewLabel.font = .preferredFont(forTextStyle: .callout)
        previewLabel.adjustsFontForContentSizeCategory = true
        previewLabel.textColor = .secondaryLabel
        previewLabel.numberOfLines = 3
        previewLabel.lineBreakMode = .byTruncatingTail

        let headerStackView = UIStackView(arrangedSubviews: [
            chapterLabel,
            timeLabel
        ])
        headerStackView.axis = .horizontal
        headerStackView.alignment = .firstBaseline
        headerStackView.spacing = 12

        let contentStackView = UIStackView(arrangedSubviews: [
            headerStackView,
            previewLabel
        ])
        contentStackView.axis = .vertical
        contentStackView.spacing = 6
        contentStackView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(contentStackView)

        let guide = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            contentStackView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            contentStackView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            contentStackView.topAnchor.constraint(equalTo: guide.topAnchor, constant: 6),
            contentStackView.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -6)
        ])
    }
}
