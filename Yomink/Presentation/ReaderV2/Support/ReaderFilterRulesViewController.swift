import UIKit

@MainActor
final class ReaderFilterRulesViewController: UITableViewController {
    typealias ApplyRules = @MainActor ([TextFilterRule]) -> Void
    typealias PrepareChange = @MainActor ([TextFilterRule]) async throws -> ApplyRules
    private let bookID: UUID
    private let repository: any ReaderRepository
    private let initialSource: String?
    // 页面按新到旧展示；交回阅读器时恢复旧到新的执行顺序。
    private var rules: [TextFilterRule]
    private let prepareChange: PrepareChange
    var onErrorAfterReturn: ((Error) -> Void)?
    private var didShowInitialRuleEditor = false
    private var isSaving: Bool { repository.readerWrites.isSavingFilters(bookID: bookID) }

    init(
        bookID: UUID,
        repository: any ReaderRepository,
        rules: [TextFilterRule],
        initialSource: String? = nil,
        prepareChange: @escaping PrepareChange
    ) {
        self.bookID = bookID
        self.repository = repository
        self.initialSource = initialSource?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rules = Array(rules.reversed())
        self.prepareChange = prepareChange
        super.init(style: .plain)
        navigationItem.largeTitleDisplayMode = .never
        title = NSLocalizedString("reader.filter.title", comment: "")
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
        tableView.backgroundColor = .systemGroupedBackground
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 44
        configureCloseButtonIfNeeded()
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .add,
            target: self,
            action: #selector(addButtonTapped)
        )
        updateEmptyState()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        showInitialRuleEditorIfNeeded()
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

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        rules.count
    }

    override func tableView(
        _ tableView: UITableView,
        cellForRowAt indexPath: IndexPath
    ) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "filterRule") as? ReaderFilterRuleCell
            ?? ReaderFilterRuleCell(style: .default, reuseIdentifier: "filterRule")
        guard rules.indices.contains(indexPath.row) else { return cell }
        cell.configure(rules[indexPath.row])
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        guard !isSaving, rules.indices.contains(indexPath.row) else {
            return
        }

        showRuleEditor(rule: rules[indexPath.row])
    }

    override func tableView(
        _ tableView: UITableView,
        trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
    ) -> UISwipeActionsConfiguration? {
        guard !isSaving, indexPath.section == 0, rules.indices.contains(indexPath.row) else { return nil }
        let ruleID = rules[indexPath.row].id
        return tableView.swipeDeleteConfiguration { [weak self] in
            guard let self, !isSaving, let row = rules.firstIndex(where: { $0.id == ruleID }) else { return nil }
            setSaving(true)
            let original = rules
            rules.remove(at: row)
            Task {
                defer { self.setSaving(false) }
                // 先让整行随手势滑出，试排或写入失败时按最新快照恢复。
                var latest = Array(original.reversed())
                do {
                    latest = try await self.repository.fetchFilterRules(bookID: self.bookID)
                    guard latest.contains(where: { $0.id == ruleID }) else {
                        self.displayRules(latest)
                        return
                    }
                    let remaining = latest.filter { $0.id != ruleID }
                    let apply = try await self.prepareChange(remaining)
                    try await self.repository.deleteFilterRule(id: ruleID)
                    self.displayRules(remaining)
                    apply(remaining)
                } catch {
                    self.displayRules(latest)
                    if !(error is CancellationError) { self.showError(error) }
                }
            }
            return IndexPath(row: row, section: 0)
        }
    }

    private func setSaving(_ saving: Bool) {
        if saving { repository.readerWrites.beginFilterChange(bookID: bookID) }
        else { repository.readerWrites.endFilterChange(bookID: bookID) }
        // 与足迹页一致，写入期间只禁用右侧操作，返回和关闭始终可用。
        navigationItem.rightBarButtonItem?.isEnabled = !saving
    }

    // 试排、写入和应用共用同一份最新规则，旧页面只按规则 ID 定位操作目标。
    private func displayRules(_ latest: [TextFilterRule]) {
        if !rules.reversed().elementsEqual(latest) {
            rules = Array(latest.reversed())
            tableView.reloadData()
        }
        updateEmptyState()
    }

    @objc private func closeButtonTapped() {
        readerPopOrDismiss(animated: true)
    }

    @objc private func addButtonTapped() {
        showRuleEditor(rule: nil)
    }

    private func showRuleEditor(rule: TextFilterRule?, initialSource: String? = nil) {
        guard !isSaving, presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: NSLocalizedString(
                rule == nil ? "reader.filter.addTitle" : "reader.filter.editTitle",
                comment: ""
            ),
            message: nil,
            preferredStyle: .alert
        )
        alert.addTextField { textField in
            textField.placeholder = NSLocalizedString("reader.filter.source", comment: "")
            textField.text = rule?.source ?? initialSource
        }
        alert.addTextField { textField in
            textField.placeholder = NSLocalizedString("reader.filter.replacement", comment: "")
            textField.text = rule?.replacement
        }
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.cancel", comment: ""), style: .cancel))
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default) { [weak self, weak alert] _ in
            guard let self,
                  let source = alert?.textFields?.first?.text
            else {
                return
            }
            let replacement = alert?.textFields?[safe: 1]?.text
            Task {
                do { try await self.saveRule(rule, source: source, replacement: replacement) }
                catch is CancellationError { return }
                catch { self.showError(error) }
            }
        })
        guard initialSource != nil, let source = alert.textFields?.first,
              let replacement = alert.textFields?[safe: 1] else {
            present(alert, animated: true)
            return
        }

        // 从正文带入原文时，让系统跳过第一个输入框。弹窗入场后仍可手动修改原文。
        source.isEnabled = false
        present(alert, animated: true) {
            if !replacement.isFirstResponder { replacement.becomeFirstResponder() }
            source.isEnabled = true
        }
        alert.transitionCoordinator?.animate(alongsideTransition: { _ in
            if replacement.window != nil, !replacement.isFirstResponder { replacement.becomeFirstResponder() }
        }, completion: nil)
    }

    private func showInitialRuleEditorIfNeeded() {
        guard !didShowInitialRuleEditor,
              let initialSource,
              !initialSource.isEmpty else {
            return
        }
        didShowInitialRuleEditor = true
        showRuleEditor(rule: nil, initialSource: initialSource)
    }

    func saveRule(_ rule: TextFilterRule?, source: String, replacement: String?) async throws {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = replacement?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let replacement = trimmed.isEmpty ? nil : trimmed
        guard !isSaving, !source.isEmpty else { return }
        setSaving(true)
        defer { setSaving(false) }

        displayRules(try await repository.fetchFilterRules(bookID: bookID))
        var candidates = rules
        let index: Int
        if let rule {
            guard let row = candidates.firstIndex(where: { $0.id == rule.id }) else { return }
            guard candidates[row].source != source || candidates[row].replacement != replacement else { return }
            index = row
            candidates[row].source = source
            candidates[row].replacement = replacement
        } else {
            index = 0
            candidates.insert(TextFilterRule(id: UUID(), bookID: bookID, source: source,
                                             replacement: replacement, createdAt: Date()), at: 0)
        }
        // 先用候选规则排版，数据库提交成功后才更新列表和阅读器。
        let apply = try await prepareChange(Array(candidates.reversed()))
        if let rule {
            rules[index] = try await repository.updateFilterRule(id: rule.id, source: source, replacement: replacement)
        } else {
            let saved = try await repository.createFilterRule(bookID: bookID, source: source, replacement: replacement)
            rules.insert(saved, at: 0)
            updateEmptyState()
        }
        let path = IndexPath(row: index, section: 0)
        if tableView.window == nil {
            tableView.reloadData()
        } else if rule == nil {
            tableView.insertRows(at: [path], with: .automatic)
        } else {
            tableView.reloadRows(at: [path], with: .automatic)
        }
        apply(Array(rules.reversed()))
    }

    private func updateEmptyState() {
        if rules.isEmpty {
            guard tableView.backgroundView == nil else { return }
            let label = UILabel()
            label.text = NSLocalizedString("reader.filter.empty", comment: "")
            label.textColor = .secondaryLabel
            label.textAlignment = .center
            tableView.backgroundView = label
        } else if tableView.backgroundView != nil {
            tableView.backgroundView = nil
        }
    }

    private func showError(_ error: Error) {
        // 校验可能在编辑弹窗的关闭动画结束前返回。
        if let editor = presentedViewController as? UIAlertController, editor.isBeingDismissed,
           let transition = editor.transitionCoordinator,
           transition.animate(alongsideTransition: nil, completion: { [weak self] _ in
               self?.showError(error)
           }) { return }
        // 写入期间可以随时返回。等交互式返回结束，再由仍在屏幕上的页面报告错误。
        if (isMovingFromParent || navigationController?.isBeingDismissed == true),
           let transition = transitionCoordinator,
           transition.animate(alongsideTransition: nil, completion: { [self] _ in showError(error) }) { return }
        guard viewIfLoaded?.window != nil else {
            onErrorAfterReturn?(error)
            return
        }
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: NSLocalizedString("reader.error.title", comment: ""),
            message: error.localizedDescription,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: NSLocalizedString("common.ok", comment: ""), style: .default))
        present(alert, animated: true)
    }
}


private extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

final class ReaderFilterRuleCell: UITableViewCell {
    private let source = UILabel()
    private let replacement = UILabel()

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        let margins = contentView.layoutMarginsGuide
        let minimumHeight = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        minimumHeight.priority = .defaultHigh
        minimumHeight.isActive = true
        for label in [source, replacement] {
            label.font = .preferredFont(forTextStyle: .body)
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            label.translatesAutoresizingMaskIntoConstraints = false
            contentView.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
                label.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: 11)
            ])
        }
        source.textAlignment = .left
        replacement.textAlignment = .right
        replacement.textColor = .secondaryLabel
        NSLayoutConstraint.activate([
            source.leadingAnchor.constraint(equalTo: margins.leadingAnchor),
            replacement.leadingAnchor.constraint(equalTo: source.trailingAnchor, constant: 12),
            replacement.trailingAnchor.constraint(equalTo: margins.trailingAnchor),
            source.widthAnchor.constraint(equalTo: replacement.widthAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(_ rule: TextFilterRule) {
        source.text = rule.source
        replacement.text = rule.replacement
        accessibilityLabel = rule.source
        accessibilityValue = rule.replacement
    }
}
