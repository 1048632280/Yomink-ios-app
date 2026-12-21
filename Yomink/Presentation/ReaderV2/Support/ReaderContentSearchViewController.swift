import SwiftUI
import UIKit

@MainActor
final class ReaderContentSearchViewController: UIViewController, UITableViewDataSource, UITableViewDelegate, UISearchBarDelegate {
    private enum SearchState {
        case idle
        case scanning
        case canLoadMore
        case failed
        case finished
    }

    typealias Batch = (results: [ReaderSearchResult], nextPosition: SearchPosition, cachedChapter: SearchChapterCache?)
    typealias Scan = @Sendable (String, SearchPosition, SearchChapterCache?) async throws -> Batch

    private let chapterCount: Int
    private let scan: Scan
    private let initialKeyword: String?
    private let onSelect: (ReaderContentTarget) -> Void
    private let searchBar = ReaderSearchBar(frame: .zero)
    private let tableView = UITableView(frame: .zero, style: .plain)
    private let footerButton = UIButton(type: .system)
    private let footerHeight: CGFloat = 44
    private let footerLabel = UILabel()
    private let footerSpinner = UIActivityIndicatorView(style: .medium)
    private let footerArrow = UIImageView(image: UIImage(systemName: "arrow.up"))
    private enum PullState { case resting, pulling, armed, settling }
    private var pullState: PullState = .resting
    private var pullAllowedForDrag = false
    private var pullInteraction = 0
    private let pullThreshold: CGFloat = 50
    private lazy var emptyResultsLabel: UILabel = {
        let label = UILabel()
        label.textColor = .secondaryLabel
        label.font = .preferredFont(forTextStyle: .body)
        label.adjustsFontForContentSizeCategory = true
        label.textAlignment = .center
        label.numberOfLines = 0
        return label
    }()
    private var resultSections: [SearchResultSection] = []
    private var searchGeneration = 0
    private(set) var searchTask: Task<Void, Never>?
    private var searchDebounceTask: Task<Void, Never>?
    private var keyword = ""
    private var resultHighlightKeyword = ""
    private var nextScanPosition = SearchPosition.start
    private var state: SearchState = .idle
    private var isClearingSearchTextForCancel = false
    private var scannedChapterCache: SearchChapterCache?

    private struct SearchResultSection {
        let chapterID: UUID
        let chapterTitle: String
        var results: [ReaderSearchResult]
    }

    convenience init(
        book: Book,
        fileStore: AppFileStore,
        chapters: [Chapter],
        filterRules: [TextFilterRule],
        initialKeyword: String? = nil,
        onSelect: @escaping (ReaderContentTarget) -> Void
    ) {
        self.init(chapterCount: chapters.count, initialKeyword: initialKeyword, scan: { keyword, position, cache in
            try Self.scanBatch(
                book: book, chapters: chapters, startPosition: position, limit: 20,
                keyword: keyword, filterRules: filterRules, cachedChapter: cache, fileStore: fileStore
            )
        }, onSelect: onSelect)
    }

    init(
        chapterCount: Int,
        initialKeyword: String?,
        scan: @escaping Scan,
        onSelect: @escaping (ReaderContentTarget) -> Void
    ) {
        self.chapterCount = chapterCount
        self.scan = scan
        self.initialKeyword = initialKeyword?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.onSelect = onSelect
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .never
        title = NSLocalizedString("reader.search.title", comment: "")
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
        configureCloseButtonIfNeeded()
        configureViews()
        updateFooter()
        applyInitialKeywordIfNeeded()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutFooter()
    }

    deinit {
        searchTask?.cancel()
        searchDebounceTask?.cancel()
    }

    private func configureCloseButtonIfNeeded() {
        guard navigationController?.viewControllers.first === self else {
            return
        }

        navigationItem.leftBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .close,
            target: self,
            action: #selector(closeButtonTapped)
        )
    }

    private func configureViews() {
        view.backgroundColor = .systemBackground

        searchBar.delegate = self
        searchBar.placeholder = NSLocalizedString("reader.search.placeholder", comment: "")
        searchBar.translatesAutoresizingMaskIntoConstraints = false

        tableView.backgroundColor = .systemBackground
        tableView.dataSource = self
        tableView.delegate = self
        tableView.keyboardDismissMode = .onDrag
        tableView.alwaysBounceVertical = true
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 72
        tableView.sectionHeaderTopPadding = 0
        tableView.translatesAutoresizingMaskIntoConstraints = false

        footerLabel.font = .preferredFont(forTextStyle: .subheadline)
        footerLabel.adjustsFontForContentSizeCategory = true
        footerLabel.textColor = .secondaryLabel
        footerLabel.numberOfLines = 2
        footerLabel.accessibilityIdentifier = "reader-search-footer-label"
        footerSpinner.hidesWhenStopped = true
        footerArrow.tintColor = .secondaryLabel
        footerArrow.contentMode = .scaleAspectFit
        footerArrow.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16)
        let footerContent = UIStackView(arrangedSubviews: [footerSpinner, footerArrow, footerLabel])
        footerContent.axis = .horizontal
        footerContent.alignment = .center
        footerContent.spacing = 8
        footerContent.isUserInteractionEnabled = false
        footerContent.translatesAutoresizingMaskIntoConstraints = false
        footerButton.addSubview(footerContent)
        NSLayoutConstraint.activate([
            footerContent.centerXAnchor.constraint(equalTo: footerButton.centerXAnchor),
            footerContent.centerYAnchor.constraint(equalTo: footerButton.centerYAnchor),
            footerContent.leadingAnchor.constraint(greaterThanOrEqualTo: footerButton.leadingAnchor, constant: 16),
            footerContent.trailingAnchor.constraint(lessThanOrEqualTo: footerButton.trailingAnchor, constant: -16)
        ])
        footerButton.addTarget(self, action: #selector(loadMoreButtonTapped), for: .touchUpInside)
        footerButton.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 0)
        tableView.tableFooterView = footerButton

        view.addSubview(searchBar)
        view.addSubview(tableView)
        NSLayoutConstraint.activate([
            searchBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            searchBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            searchBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),

            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.topAnchor.constraint(equalTo: searchBar.bottomAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func applyInitialKeywordIfNeeded() {
        guard let initialKeyword,
              !initialKeyword.isEmpty else {
            return
        }
        keyword = initialKeyword
        searchBar.text = initialKeyword
        resultHighlightKeyword = initialKeyword
        restartSearch()
    }

    func numberOfSections(in tableView: UITableView) -> Int {
        resultSections.count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        resultSections[section].results.count
    }

    func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(
            withIdentifier: ReaderSearchResultCell.reuseIdentifier
        ) as? ReaderSearchResultCell
            ?? ReaderSearchResultCell(
                style: .default,
                reuseIdentifier: ReaderSearchResultCell.reuseIdentifier
            )
        let result = resultSections[indexPath.section].results[indexPath.row]
        cell.configure(snippet: result.snippet, keyword: resultHighlightKeyword)
        cell.accessoryType = .none
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let result = resultSections[indexPath.section].results[indexPath.row]
        onSelect(ReaderContentTarget(chapterID: result.chapterID, offset: result.offset,
                                     replacementOffset: result.replacementOffset))
    }

    func tableView(
        _ tableView: UITableView,
        viewForHeaderInSection section: Int
    ) -> UIView? {
        guard resultSections.indices.contains(section) else {
            return nil
        }

        let label = UILabel()
        label.text = resultSections[section].chapterTitle
        label.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(
            for: .systemFont(ofSize: 15, weight: .medium), compatibleWith: tableView.traitCollection
        )
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .secondaryLabel
        label.numberOfLines = 2
        label.translatesAutoresizingMaskIntoConstraints = false

        let container = UIView()
        container.backgroundColor = .systemBackground
        let separator = UIView()
        separator.backgroundColor = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(separator)
        NSLayoutConstraint.activate([
            separator.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1 / max(1, tableView.traitCollection.displayScale))
        ])
        container.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: 0,
            leading: ReaderSearchResultCell.textHorizontalInset,
            bottom: 0,
            trailing: ReaderSearchResultCell.textHorizontalInset
        )
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.layoutMarginsGuide.leadingAnchor),
            label.trailingAnchor.constraint(equalTo: container.layoutMarginsGuide.trailingAnchor),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6)
        ])
        return container
    }

    func tableView(
        _ tableView: UITableView,
        heightForHeaderInSection section: Int
    ) -> CGFloat {
        UITableView.automaticDimension
    }

    func tableView(
        _ tableView: UITableView,
        estimatedHeightForHeaderInSection section: Int
    ) -> CGFloat {
        36
    }

    private func bottomOffset(in scrollView: UIScrollView) -> CGFloat {
        max(-scrollView.adjustedContentInset.top,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        resetPull()
        pullAllowedForDrag = state == .canLoadMore
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard state == .canLoadMore, pullAllowedForDrag, scrollView.isDragging else { return }
        let distance = scrollView.contentOffset.y - bottomOffset(in: scrollView)
        let next: PullState = distance >= pullThreshold ? .armed : (distance > 0 ? .pulling : .resting)
        if next != pullState { pullState = next; updateFooter() }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        pullAllowedForDrag = false
        guard state == .canLoadMore, pullState == .armed else { resetPull(); return }
        pullState = .settling
        updateFooter()
        // 松手后先回弹，只有回弹完成才开始下一批；惯性越过底部不会进入 armed。
        if !decelerate {
            UIView.animate(withDuration: 0.22, animations: {
                scrollView.contentOffset.y = self.bottomOffset(in: scrollView)
            }, completion: makePullReboundCompletion())
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        finishPull()
    }

    func makePullReboundCompletion() -> (Bool) -> Void {
        let interaction = pullInteraction
        return { [weak self] finished in
            guard let self, self.pullInteraction == interaction else { return }
            if finished {
                self.finishPull()
            } else {
                self.resetPull()
            }
        }
    }

    private func finishPull() {
        guard pullState == .settling, state == .canLoadMore else { return }
        resetPull()
        loadNextBatch()
    }

    private func resetPull() {
        pullInteraction += 1
        pullState = .resting
        pullAllowedForDrag = false
        updateFooter()
    }

    func searchBarTextDidBeginEditing(_ searchBar: UISearchBar) {
        updateSearchCancelButton(animated: true)
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        updateSearchCancelButton(animated: true)
        guard !isClearingSearchTextForCancel else {
            return
        }
        guard searchBar.searchTextField.markedTextRange == nil else {
            searchGeneration += 1
            searchDebounceTask?.cancel()
            searchTask?.cancel()
            state = .idle
            resetPull()
            updateFooter()
            return
        }
        if keyword.isEmpty {
            restartSearch()
        } else {
            scheduleSearchRestart()
        }
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        searchBar.resignFirstResponder()
        updateSearchCancelButton(animated: true)
    }

    func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        keyword = ""
        isClearingSearchTextForCancel = true
        searchBar.text = nil
        isClearingSearchTextForCancel = false
        searchBar.resignFirstResponder()
        updateSearchCancelButton(animated: true)
        restartSearch()
    }

    func searchBarTextDidEndEditing(_ searchBar: UISearchBar) {
        updateSearchCancelButton(animated: true)
    }

    private func restartSearch() {
        searchGeneration += 1
        searchDebounceTask?.cancel()
        searchTask?.cancel()
        resultSections = []
        scannedChapterCache = nil
        nextScanPosition = .start
        state = .idle
        resetPull()
        tableView.reloadData()
        guard !keyword.isEmpty else {
            resultHighlightKeyword = ""
            state = .idle
            updateFooter()
            updateBackgroundView()
            return
        }
        resultHighlightKeyword = keyword
        loadNextBatch()
    }

    private func scheduleSearchRestart() {
        searchGeneration += 1
        searchDebounceTask?.cancel()
        searchTask?.cancel()
        state = .idle
        resetPull()
        let keyword = keyword
        searchDebounceTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 250_000_000)
                try Task.checkCancellation()
                await MainActor.run {
                    guard let self,
                          self.keyword == keyword,
                          self.searchBar.searchTextField.markedTextRange == nil
                    else {
                        return
                    }
                    self.restartSearch()
                }
            } catch {
            }
        }
    }

    @objc private func loadMoreButtonTapped() {
        guard state == .canLoadMore || state == .failed else {
            return
        }
        loadNextBatch()
    }

    private func loadNextBatch() {
        guard state != .scanning,
              searchBar.searchTextField.markedTextRange == nil,
              !keyword.isEmpty,
              nextScanPosition.chapterIndex < chapterCount
        else {
            return
        }

        state = .scanning
        resetPull()
        updateFooter()
        updateBackgroundView()
        let generation = searchGeneration
        let startPosition = nextScanPosition
        let keyword = keyword
        let scan = scan
        let cachedChapter = scannedChapterCache
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let worker = Task.detached(priority: .userInitiated) {
                    try await scan(keyword, startPosition, cachedChapter)
                }
                let batch = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                await MainActor.run {
                    guard !Task.isCancelled,
                          let self,
                          self.searchGeneration == generation,
                          self.keyword == keyword
                    else {
                        return
                    }
                    self.nextScanPosition = batch.nextPosition
                    self.scannedChapterCache = batch.cachedChapter
                    self.appendResults(batch.results)
                    self.state = batch.nextPosition.chapterIndex >= self.chapterCount
                        ? .finished
                        : .canLoadMore
                    self.updateFooter()
                    self.updateBackgroundView()
                }
            } catch is CancellationError {
            } catch {
                await MainActor.run {
                    guard !Task.isCancelled,
                          let self,
                          self.searchGeneration == generation,
                          self.keyword == keyword
                    else {
                        return
                    }
                    self.state = .failed
                    self.updateFooter()
                    self.updateBackgroundView()
                    self.showError(error)
                }
            }
        }
    }

    private func updateSearchCancelButton(animated: Bool) {
        searchBar.setShowsCancelButton(
            searchBar.isFirstResponder && !(searchBar.text ?? "").isEmpty,
            animated: animated
        )
    }

    private func appendResults(_ results: [ReaderSearchResult]) {
        guard !results.isEmpty else { return }
        // 重启搜索后表格可能还没布局，首批直接建立分区，避免把新分区又插入一次。
        guard !resultSections.isEmpty, tableView.window != nil else {
            mergeResults(results)
            tableView.reloadData()
            return
        }
        let lastSection = resultSections.count - 1
        let previousRows = resultSections[lastSection].results.count
        tableView.performBatchUpdates {
            self.mergeResults(results)
            let rows = previousRows..<self.resultSections[lastSection].results.count
            if !rows.isEmpty {
                self.tableView.insertRows(at: rows.map { IndexPath(row: $0, section: lastSection) }, with: .none)
            }
            let sections = (lastSection + 1)..<self.resultSections.count
            if !sections.isEmpty {
                self.tableView.insertSections(IndexSet(integersIn: sections), with: .none)
            }
        }
    }

    private func mergeResults(_ results: [ReaderSearchResult]) {
        for result in results {
            if resultSections.last?.chapterID == result.chapterID {
                resultSections[resultSections.count - 1].results.append(result)
            } else {
                resultSections.append(SearchResultSection(
                    chapterID: result.chapterID, chapterTitle: result.chapterTitle, results: [result]
                ))
            }
        }
    }

    private func updateFooter() {
        let loading = state == .scanning || (state == .canLoadMore && pullState == .settling)
        if loading { footerSpinner.startAnimating() } else { footerSpinner.stopAnimating() }
        footerArrow.isHidden = state != .canLoadMore || (pullState != .pulling && pullState != .armed)
        footerArrow.transform = pullState == .armed ? CGAffineTransform(rotationAngle: .pi) : .identity
        let key: String
        switch state {
        case .idle: key = ""
        case .scanning: key = "reader.search.loadingMore"
        case .canLoadMore:
            switch pullState {
            case .resting: key = "reader.search.loadMore"
            case .pulling: key = "reader.search.pullMore"
            case .armed: key = "reader.search.releaseMore"
            case .settling: key = "reader.search.loadingMore"
            }
        case .failed: key = "common.retry"
        case .finished: key = resultSections.isEmpty ? "" : "reader.search.allLoaded"
        }
        footerLabel.text = key.isEmpty ? nil : NSLocalizedString(key, comment: "")
        footerButton.accessibilityLabel = footerLabel.text
        footerButton.isEnabled = (state == .canLoadMore || state == .failed) && pullState != .settling
        footerButton.isHidden = state == .idle || (state == .finished && (keyword.isEmpty || resultSections.isEmpty))
        layoutFooter()
    }

    private func updateBackgroundView() {
        guard state == .finished,
              resultSections.isEmpty,
              !resultHighlightKeyword.isEmpty
        else {
            tableView.backgroundView = nil
            return
        }

        emptyResultsLabel.text = String(
            format: NSLocalizedString("reader.search.empty", comment: ""),
            resultHighlightKeyword
        )
        tableView.backgroundView = emptyResultsLabel
    }

    private func layoutFooter() {
        footerLabel.font = .preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        let textWidth = max(1, tableView.bounds.width - 68)
        let textHeight = footerLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
        let targetHeight = footerButton.isHidden ? 0 : max(footerHeight, ceil(textHeight) + 16)
        let targetFrame = CGRect(
            x: 0,
            y: 0,
            width: tableView.bounds.width,
            height: targetHeight
        )
        guard footerButton.frame != targetFrame else {
            return
        }
        footerButton.frame = targetFrame
        tableView.tableFooterView = footerButton
    }

    @objc private func closeButtonTapped() {
        readerPopOrDismiss(animated: true)
    }

    private func showError(_ error: Error) {
        let alert = UIAlertController(
            title: NSLocalizedString("reader.error.title", comment: ""),
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default))
        present(alert, animated: true)
    }

    nonisolated static func scanBatch(
        book: Book,
        chapters: [Chapter],
        startPosition: SearchPosition,
        limit: Int,
        keyword: String,
        filterRules: [TextFilterRule],
        cachedChapter: SearchChapterCache?,
        fileStore: AppFileStore
    ) throws -> Batch {
        try Task.checkCancellation()
        var handle: FileHandle?
        defer { try? handle?.close() }
        func openFile() throws -> FileHandle {
            if let handle { return handle }
            let file = try FileHandle(forReadingFrom: fileStore.url(forRelativePath: book.sourcePath))
            handle = file
            return file
        }
        var results: [ReaderSearchResult] = []
        var position = startPosition
        var cachedChapter = cachedChapter
        while position.chapterIndex < chapters.count,
              results.count < limit {
            try Task.checkCancellation()
            let chapter = chapters[position.chapterIndex]
            let loadedChapter = try filteredChapter(
                at: position.chapterIndex,
                chapter: chapter,
                keyword: keyword,
                filterRules: filterRules,
                openFile: openFile,
                cache: cachedChapter
            )
            cachedChapter = loadedChapter.cachedChapter

            if let filtered = loadedChapter.filtered {
                try Task.checkCancellation()
                let matchBatch = try matches(
                    keyword: keyword,
                    filtered: filtered,
                    chapter: chapter,
                    startDisplayUTF16Index: position.displayUTF16Index,
                    remainingLimit: limit - results.count
                )
                results.append(contentsOf: matchBatch.results)
                if matchBatch.reachedChapterEnd {
                    position = SearchPosition(
                        chapterIndex: position.chapterIndex + 1,
                        displayUTF16Index: 0
                    )
                } else {
                    position = SearchPosition(
                        chapterIndex: position.chapterIndex,
                        displayUTF16Index: matchBatch.nextDisplayUTF16Index
                    )
                }
            } else {
                position = SearchPosition(
                    chapterIndex: position.chapterIndex + 1,
                    displayUTF16Index: 0
                )
            }
        }
        return (results, position, cachedChapter?.chapterIndex == position.chapterIndex ? cachedChapter : nil)
    }

    private nonisolated static func filteredChapter(
        at index: Int,
        chapter: Chapter,
        keyword: String,
        filterRules: [TextFilterRule],
        openFile: () throws -> FileHandle,
        cache: SearchChapterCache?
    ) throws -> (
        filtered: FilteredReaderText?,
        cachedChapter: SearchChapterCache?
    ) {
        if let cache, cache.chapterIndex == index { return (cache.filtered, cache) }
        let text = try ChapterTextReader.readText(chapter: chapter, using: openFile())
        try Task.checkCancellation()
        // 跨段选区使用排版后的换行，不能用带缩进和空行的原文排除整章。
        if filterRules.isEmpty, !keyword.contains(where: { $0.isNewline }),
           text.range(of: keyword, options: [.caseInsensitive, .diacriticInsensitive]) == nil {
            return (nil, nil)
        }
        let body = try ReaderTextFilter.readingFilteredText(
            rules: filterRules, to: text, chapterTitle: chapter.title
        )
        guard !body.displayText.isEmpty else { return (nil, nil) }
        let filtered = try ReaderTextFilter.paginationText(from: body, chapterTitle: chapter.title)
        let cache = SearchChapterCache(chapterIndex: index, filtered: filtered)
        return (filtered, cache)
    }

    private nonisolated static func matches(
        keyword: String,
        filtered: FilteredReaderText,
        chapter: Chapter,
        startDisplayUTF16Index: Int,
        remainingLimit: Int
    ) throws -> SearchMatchBatch {
        guard remainingLimit > 0,
              !keyword.isEmpty
        else {
            return SearchMatchBatch(
                results: [],
                nextDisplayUTF16Index: startDisplayUTF16Index,
                reachedChapterEnd: false
            )
        }

        let text = filtered.displayText
        var searchStart = stringIndex(
            in: text,
            atUTF16Offset: max(startDisplayUTF16Index, filtered.syntheticPrefixLength)
        )
        var results: [ReaderSearchResult] = []
        while searchStart < text.endIndex,
              results.count < remainingLimit {
            try Task.checkCancellation()
            guard let range = text.range(
                of: keyword,
                options: [.caseInsensitive, .diacriticInsensitive],
                range: searchStart..<text.endIndex
            ) else {
                return SearchMatchBatch(
                    results: results,
                    nextDisplayUTF16Index: text.utf16.count,
                    reachedChapterEnd: true
                )
            }
            let utf16Index = range.lowerBound.utf16Offset(in: text)
            let offset = filtered.originalByteOffset(atDisplayUTF16Index: utf16Index)
            results.append(
                ReaderSearchResult(
                    chapterID: chapter.id,
                    chapterTitle: filtered.chapterTitle ?? chapter.title,
                    offset: offset,
                    replacementOffset: filtered.replacementOffset(atDisplayUTF16Index: utf16Index),
                    snippet: snippet(in: text, around: range)
                )
            )
            searchStart = range.upperBound
        }
        return SearchMatchBatch(
            results: results,
            nextDisplayUTF16Index: searchStart.utf16Offset(in: text),
            reachedChapterEnd: searchStart >= text.endIndex
        )
    }

    private nonisolated static func stringIndex(
        in text: String,
        atUTF16Offset offset: Int
    ) -> String.Index {
        let clampedOffset = min(max(offset, 0), text.utf16.count)
        var candidateOffset = clampedOffset
        while candidateOffset <= text.utf16.count {
            let utf16Index = text.utf16.index(
                text.utf16.startIndex,
                offsetBy: candidateOffset
            )
            if let index = String.Index(utf16Index, within: text) {
                return index
            }
            candidateOffset += 1
        }
        return text.endIndex
    }

    nonisolated static func snippet(in text: String, around range: Range<String.Index>) -> String {
        let prefixLimit = min(12, max(4, 14 - text[range].count / 2))
        var start = range.lowerBound
        var end = range.upperBound
        for _ in 0..<prefixLimit {
            guard start > text.startIndex else { break }
            let previous = text.index(before: start)
            guard !text[previous].isNewline else { break }
            start = previous
        }
        for _ in 0..<56 {
            guard end < text.endIndex, !text[end].isNewline else { break }
            end = text.index(after: end)
        }
        // 只判断同段前文是否被截断，段首全角缩进不算被省略的内容。
        var prefix = start
        while prefix > text.startIndex {
            let previous = text.index(before: prefix)
            guard text[previous].isWhitespace, !text[previous].isNewline else { break }
            prefix = previous
        }
        let truncated = prefix > text.startIndex && !text[text.index(before: prefix)].isNewline
        let body = text[start..<end].trimmingCharacters(in: .whitespacesAndNewlines)
        return (truncated ? "…" : "") + body
    }

    static func highlightedSnippet(
        _ snippet: String,
        keyword: String,
        compatibleWith traits: UITraitCollection
    ) -> NSAttributedString {
        let baseFont = UIFontMetrics(forTextStyle: .headline).scaledFont(
            for: .systemFont(ofSize: 17, weight: .regular), compatibleWith: traits
        )
        let attributed = NSMutableAttributedString(
            string: snippet,
            attributes: [
                .font: baseFont,
                .foregroundColor: UIColor.label
            ]
        )
        let keyword = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else {
            return attributed
        }

        var searchRange = snippet.startIndex..<snippet.endIndex
        while let matchRange = snippet.range(
            of: keyword,
            options: [.caseInsensitive, .diacriticInsensitive],
            range: searchRange
        ) {
            let nsRange = NSRange(matchRange, in: snippet)
            attributed.addAttribute(
                .foregroundColor,
                value: UIColor.systemRed,
                range: nsRange
            )
            searchRange = matchRange.upperBound..<snippet.endIndex
        }
        return attributed
    }

}

struct ReaderSearchResult: Sendable {
    let chapterID: UUID
    let chapterTitle: String
    let offset: Int
    let replacementOffset: Int
    let snippet: String
}

struct SearchChapterCache: Sendable {
    let chapterIndex: Int
    let filtered: FilteredReaderText
}

private final class ReaderSearchResultCell: UITableViewCell {
    static let reuseIdentifier = "readerSearchResult"
    static let textHorizontalInset: CGFloat = 20

    private let snippetLabel = UILabel()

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
        snippetLabel.attributedText = nil
    }

    func configure(
        snippet: String,
        keyword: String
    ) {
        snippetLabel.attributedText = ReaderContentSearchViewController.highlightedSnippet(
            snippet,
            keyword: keyword,
            compatibleWith: traitCollection
        )
    }

    private func configureViews() {
        selectionStyle = .default
        backgroundColor = .systemBackground
        contentView.backgroundColor = .systemBackground
        contentView.directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: 8,
            leading: Self.textHorizontalInset,
            bottom: 8,
            trailing: Self.textHorizontalInset
        )

        snippetLabel.numberOfLines = 2
        snippetLabel.adjustsFontForContentSizeCategory = true
        snippetLabel.lineBreakMode = .byTruncatingTail
        snippetLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(snippetLabel)

        let guide = contentView.layoutMarginsGuide
        NSLayoutConstraint.activate([
            snippetLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            snippetLabel.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            snippetLabel.topAnchor.constraint(equalTo: guide.topAnchor, constant: 4),
            snippetLabel.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -4)
        ])
    }
}

struct SearchPosition: Sendable {
    var chapterIndex: Int
    var displayUTF16Index: Int

    static let start = SearchPosition(chapterIndex: 0, displayUTF16Index: 0)
}

private struct SearchMatchBatch: Sendable {
    var results: [ReaderSearchResult]
    var nextDisplayUTF16Index: Int
    var reachedChapterEnd: Bool
}

