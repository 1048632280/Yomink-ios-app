import SwiftUI
import UIKit

@MainActor
final class ReaderFilterRulesViewController: UITableViewController {
    private let bookID: UUID
    private let repository: any LibraryRepository
    private let initialSource: String?
    // 页面按新到旧展示；交回阅读器时恢复旧到新的执行顺序。
    private var rules: [TextFilterRule]
    private let onRulesChanged: ([TextFilterRule]) -> Void
    private var didShowInitialRuleEditor = false
    private var isSaving = false

    init(
        bookID: UUID,
        repository: any LibraryRepository,
        rules: [TextFilterRule],
        initialSource: String? = nil,
        onRulesChanged: @escaping ([TextFilterRule]) -> Void
    ) {
        self.bookID = bookID
        self.repository = repository
        self.initialSource = initialSource?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.rules = Array(rules.reversed())
        self.onRulesChanged = onRulesChanged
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
        let reuseIdentifier = "filterRule"
        let cell = tableView.dequeueReusableCell(withIdentifier: reuseIdentifier)
            ?? UITableViewCell(style: .value1, reuseIdentifier: reuseIdentifier)
        guard rules.indices.contains(indexPath.row) else { return cell }
        let rule = rules[indexPath.row]
        cell.textLabel?.text = rule.source
        cell.detailTextLabel?.text = rule.replacement ?? ""
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.selectionStyle = .default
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
        let action = UIContextualAction(style: .normal, title: NSLocalizedString("library.delete", comment: "")) { [weak self] _, _, completion in
            guard let self, !self.isSaving, self.rules.contains(where: { $0.id == ruleID }) else {
                completion(false)
                return
            }
            self.setSaving(true)
            Task {
                defer { self.setSaving(false) }
                do {
                    try await self.repository.deleteFilterRule(id: ruleID)
                    guard let currentIndex = self.rules.firstIndex(where: { $0.id == ruleID }) else {
                        completion(false)
                        return
                    }
                    // 由数据源完成唯一一次删行，系统仅负责关闭普通侧滑动作。
                    completion(true)
                    self.rules.remove(at: currentIndex)
                    self.tableView.deleteRows(at: [IndexPath(row: currentIndex, section: 0)], with: .automatic)
                    self.updateEmptyState()
                    self.onRulesChanged(Array(self.rules.reversed()))
                } catch is CancellationError {
                    completion(false)
                } catch {
                    completion(false)
                    self.showError(error)
                }
            }
        }
        action.backgroundColor = .systemRed
        let configuration = UISwipeActionsConfiguration(actions: [action])
        configuration.performsFirstActionWithFullSwipe = false
        return configuration
    }

    private func setSaving(_ saving: Bool) {
        isSaving = saving
        navigationItem.rightBarButtonItem?.isEnabled = !saving
    }

    @objc private func closeButtonTapped() {
        readerPopOrDismiss(animated: true)
    }

    @objc private func addButtonTapped() {
        showRuleEditor(rule: nil)
    }

    private func showRuleEditor(rule: TextFilterRule?) {
        showRuleEditor(rule: rule, initialSource: nil)
    }

    private func showRuleEditor(rule: TextFilterRule?, initialSource: String?) {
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
            if let rule {
                self.updateRule(id: rule.id, source: source, replacement: replacement)
            } else {
                self.createRule(source: source, replacement: replacement)
            }
        })
        present(alert, animated: true) {
            if initialSource != nil {
                DispatchQueue.main.async {
                    alert.textFields?[safe: 1]?.becomeFirstResponder()
                }
            }
        }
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

    private func createRule(source: String, replacement: String?) {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isSaving, !source.isEmpty else {
            return
        }

        setSaving(true)
        Task { [weak self] in
            guard let self else {
                return
            }
            defer { self.setSaving(false) }
            do {
                let rule = try await repository.createFilterRule(
                    bookID: bookID,
                    source: source,
                    replacement: replacement
                )
                await MainActor.run {
                    self.rules.insert(rule, at: 0)
                    self.tableView.insertRows(
                        at: [IndexPath(row: 0, section: 0)],
                        with: .automatic
                    )
                    self.updateEmptyState()
                    self.onRulesChanged(Array(self.rules.reversed()))
                }
            } catch {
                await MainActor.run {
                    self.showError(error)
                }
            }
        }
    }

    private func updateRule(id: UUID, source: String, replacement: String?) {
        let source = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isSaving, !source.isEmpty else {
            return
        }

        setSaving(true)
        Task { [weak self] in
            guard let self else {
                return
            }
            defer { self.setSaving(false) }
            do {
                let rule = try await repository.updateFilterRule(
                    id: id,
                    source: source,
                    replacement: replacement
                )
                await MainActor.run {
                    guard let index = self.rules.firstIndex(where: { $0.id == id }) else {
                        return
                    }
                    self.rules[index] = rule
                    self.tableView.reloadRows(
                        at: [IndexPath(row: index, section: 0)],
                        with: .automatic
                    )
                    self.onRulesChanged(Array(self.rules.reversed()))
                }
            } catch {
                await MainActor.run {
                    self.showError(error)
                }
            }
        }
    }

    private func updateEmptyState() {
        if rules.isEmpty {
            let label = UILabel()
            label.text = NSLocalizedString("reader.filter.empty", comment: "")
            label.textColor = .secondaryLabel
            label.textAlignment = .center
            tableView.backgroundView = label
        } else {
            tableView.backgroundView = nil
        }
    }

    private func showError(_ error: Error) {
        guard presentedViewController == nil, viewIfLoaded?.window != nil else { return }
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

