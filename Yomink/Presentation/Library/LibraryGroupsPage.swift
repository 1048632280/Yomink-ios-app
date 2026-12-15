import Foundation
import SwiftUI
import UIKit

/// 分组写入共用一条队列；最后一次写入落地后再刷新，避免旧快照覆盖新排序。
@MainActor
final class LibraryGroupsModel: ObservableObject {
    @Published private(set) var groups: [BookGroup] = []
    @Published private(set) var groupCounts: [UUID: Int] = [:]
    @Published private(set) var ungroupedCount = 0
    @Published private(set) var hasLoadedData = false
    @Published private(set) var isLoading = false
    @Published private(set) var isSaving = false
    @Published private(set) var loadError: String?
    @Published var errorMessage: String?
    private let repository: any LibraryRepository
    private let onGroupsChanged: (UUID?) -> Void
    private var writeTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var pendingWrites = 0

    init(repository: any LibraryRepository, onGroupsChanged: @escaping (UUID?) -> Void) {
        self.repository = repository
        self.onGroupsChanged = onGroupsChanged
    }

    func load() async {
        if let loadTask { await loadTask.value; return }
        guard pendingWrites == 0 else { return }
        isLoading = true
        loadError = nil
        let task = Task {
            await refreshSnapshot()
            loadTask = nil
            isLoading = false
        }
        loadTask = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
    }

    private func refreshSnapshot() async {
        do {
            async let fetchedGroups = repository.fetchGroups()
            async let fetchedBooks = repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
            let nextGroups = try await fetchedGroups
            let books = try await fetchedBooks
            try Task.checkCancellation()
            // 加载期间若又提交了写入，交给队列最后一次刷新，不能发布过期快照。
            guard pendingWrites == 0 else { return }
            var counts: [UUID: Int] = [:]
            var ungrouped = 0
            for book in books {
                if let id = book.groupID { counts[id, default: 0] += 1 }
                else { ungrouped += 1 }
            }
            groups = nextGroups
            groupCounts = counts
            ungroupedCount = ungrouped
            hasLoadedData = true
        } catch is CancellationError {
        } catch {
            loadError = error.localizedDescription
        }
    }

    func saveName(_ name: String, groupID: UUID?) {
        guard hasLoadedData, !isSaving else { return }
        isSaving = true
        enqueue(structural: true) { [repository] in
            if let groupID { try await repository.renameGroup(id: groupID, name: name) }
            else { _ = try await repository.createGroup(name: name) }
            return nil
        }
    }

    func delete(_ group: BookGroup) {
        guard hasLoadedData, !isSaving, groups.contains(where: { $0.id == group.id }) else { return }
        isSaving = true
        enqueue(structural: true) { [repository] in
            try await repository.deleteGroup(id: group.id)
            return group.id
        }
    }

    func move(from offsets: IndexSet, to destination: Int) {
        // 已有快照时允许在上次排序的刷新期间继续拖动；写队列会阻止旧刷新覆盖新顺序。
        guard hasLoadedData, !isSaving, !offsets.isEmpty,
              offsets.allSatisfy({ groups.indices.contains($0) }), (0...groups.count).contains(destination) else { return }
        groups.move(fromOffsets: offsets, toOffset: destination)
        let ids = groups.map(\.id)
        enqueue(structural: false) { [repository] in
            try await repository.reorderGroups(ids: ids)
            return nil
        }
    }

    private func enqueue(structural: Bool, operation: @escaping @MainActor () async throws -> UUID?) {
        let previous = writeTask
        let previousLoad = loadTask
        pendingWrites += 1
        writeTask = Task {
            await previous?.value
            await previousLoad?.value
            do {
                let deletedID = try await operation()
                onGroupsChanged(deletedID)
            } catch {
                errorMessage = error.localizedDescription
            }
            pendingWrites -= 1
            if pendingWrites == 0 { await load() }
            if structural { isSaving = false }
        }
    }

    func waitForPendingWrites() async { await writeTask?.value }
}

struct LibraryGroupsPage: View {
    @StateObject private var model: LibraryGroupsModel
    @State private var isSorting = false
    @State private var groupNameEditor: GroupNameEditor?
    @State private var groupPendingDeletion: BookGroup?
    @State private var nameDraft = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private enum GroupAlert: Identifiable {
        case delete(BookGroup)
        case error(String)
        var id: String {
            switch self {
            case .delete(let group): return "delete-" + group.id.uuidString
            case .error(let message): return "error-" + message
            }
        }
    }

    init(repository: any LibraryRepository, onGroupsChanged: @escaping (UUID?) -> Void) {
        _model = StateObject(wrappedValue: LibraryGroupsModel(repository: repository, onGroupsChanged: onGroupsChanged))
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background.ignoresSafeArea()
            LibraryGroupsTable(model: model, isSorting: isSorting,
                onRename: { group in
                    nameDraft = group.name
                    groupNameEditor = .rename(group)
                }, onDelete: { groupPendingDeletion = $0 })
            if let editor = groupNameEditor {
                LibraryTextPrompt(titleKey: editor.title, messageKey: "groups.name.message", text: $nameDraft,
                    placeholder: NSLocalizedString("groups.name.placeholder", comment: ""),
                    confirmAction: saveGroup, cancelAction: cancelNameEditor)
                    .frame(width: 0, height: 0)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("groups.page.title")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 8) {
                    Button {
                        nameDraft = ""
                        groupNameEditor = .new
                    } label: {
                        Image(systemName: "plus").font(.system(size: 20))
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(Text("groups.new"))
                    .disabled(isSorting || model.isSaving || model.isLoading || !model.hasLoadedData)
                    .opacity(isSorting ? 0 : 1)
                    .accessibilityHidden(isSorting)
                    if model.groups.count > 1 {
                        // 保持同一个按钮和固定右侧位置，图标与完成文字原位淡入淡出。
                        Button { isSorting.toggle() } label: {
                            ZStack {
                                Image(systemName: "arrow.up.arrow.down")
                                    .font(.system(size: 16, weight: .regular))
                                    .opacity(isSorting ? 0 : 1)
                                Text("common.done").font(.body.weight(.semibold))
                                    .opacity(isSorting ? 1 : 0)
                            }.frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel(Text(LocalizedStringKey(isSorting ? "common.done" : "groups.reorder")))
                        .disabled(!isSorting && (model.isSaving || model.isLoading))
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isSorting)
            }
        }
        .task { await model.load() }
        .onChange(of: model.groups.count) { if $0 < 2 { isSorting = false } }
        .alert(item: Binding<GroupAlert?>(get: {
            if let message = model.errorMessage { return .error(message) }
            return groupPendingDeletion.map(GroupAlert.delete)
        }, set: { if $0 == nil { groupPendingDeletion = nil; model.errorMessage = nil } })) { alert in
            switch alert {
            case .delete(let group):
                return Alert(title: Text("groups.delete.title"), message: Text("groups.delete.message"),
                    primaryButton: .destructive(Text("library.delete")) { model.delete(group) }, secondaryButton: .cancel())
            case .error(let message):
                return Alert(title: Text("groups.error.title"), message: Text(message), dismissButton: .default(Text("common.ok")))
            }
        }
    }

    private func saveGroup() {
        guard let editor = groupNameEditor else { return }
        let id: UUID?
        switch editor { case .new: id = nil; case .rename(let group): id = group.id }
        model.saveName(nameDraft, groupID: id)
    }

    private func cancelNameEditor() { groupNameEditor = nil; nameDraft = "" }
}

/// 仅分组列表使用 UIKit 公开的编辑缩进控制，不修改全局 List 或私有视图层级。
private struct LibraryGroupsTable: UIViewControllerRepresentable {
    let model: LibraryGroupsModel
    let isSorting: Bool
    let onRename: (BookGroup) -> Void
    let onDelete: (BookGroup) -> Void

    func makeUIViewController(context: Context) -> LibraryGroupsTableController {
        LibraryGroupsTableController(model: model)
    }

    func updateUIViewController(_ controller: LibraryGroupsTableController, context: Context) {
        controller.render(isSorting: isSorting, onRename: onRename, onDelete: onDelete)
    }
}

@MainActor
final class LibraryGroupsTableController: UITableViewController {
    private let model: LibraryGroupsModel
    private var groups: [BookGroup] = []
    private var counts: [UUID: Int] = [:]
    private var ungroupedCount = 0
    private var hasLoadedData = false
    private var loadError: String?
    private var showsLoading = true
    private var isSorting = false
    private var onRename: (BookGroup) -> Void = { _ in }
    private var onDelete: (BookGroup) -> Void = { _ in }

    init(model: LibraryGroupsModel) {
        self.model = model
        super.init(style: .insetGrouped)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.backgroundColor = .systemGray6
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 50
        tableView.allowsSelectionDuringEditing = false
    }

    func render(isSorting: Bool, onRename: @escaping (BookGroup) -> Void, onDelete: @escaping (BookGroup) -> Void) {
        self.onRename = onRename
        self.onDelete = onDelete
        self.isSorting = isSorting
        loadViewIfNeeded()
        let statusLoading = (!model.hasLoadedData || model.loadError != nil) && model.isLoading
        let oldRows = groupRows(groups)
        let newRows = groupRows(model.groups)
        let stableSections = hasLoadedData && model.hasLoadedData
            && loadError == model.loadError && showsLoading == statusLoading
        let changed = oldRows != newRows || groups.map(\.name) != model.groups.map(\.name)
            || counts != model.groupCounts || ungroupedCount != model.ungroupedCount
            || hasLoadedData != model.hasLoadedData || loadError != model.loadError
            || showsLoading != statusLoading
        groups = model.groups
        counts = model.groupCounts
        ungroupedCount = model.ungroupedCount
        hasLoadedData = model.hasLoadedData
        loadError = model.loadError
        showsLoading = statusLoading
        if changed {
            if stableSections {
                // 首个/最后一个分组与空态行同样参与差异，保持行数和数据源一致。
                let difference = newRows.difference(from: oldRows)
                let deletes = difference.removals.compactMap { change -> IndexPath? in
                    if case .remove(let offset, _, _) = change { return IndexPath(row: offset, section: 1) }
                    return nil
                }
                let inserts = difference.insertions.compactMap { change -> IndexPath? in
                    if case .insert(let offset, _, _) = change { return IndexPath(row: offset, section: 1) }
                    return nil
                }
                let animation: UITableView.RowAnimation = UIAccessibility.isReduceMotionEnabled ? .none : .automatic
                if !difference.isEmpty {
                    tableView.performBatchUpdates {
                        tableView.deleteRows(at: deletes, with: animation)
                        tableView.insertRows(at: inserts, with: animation)
                    }
                }
                for cell in tableView.visibleCells {
                    if let path = tableView.indexPath(for: cell),
                       path.section != 1 || newRows.indices.contains(path.row) {
                        configure(cell, at: path)
                    }
                }
            } else {
                tableView.reloadData()
            }
        }
        if tableView.isEditing != isSorting {
            tableView.setEditing(isSorting, animated: tableView.window != nil)
        }
    }

    private enum GroupRow: Equatable {
        case empty
        case group(UUID)
    }

    private func groupRows(_ groups: [BookGroup]) -> [GroupRow] {
        groups.isEmpty ? [.empty] : groups.map { .group($0.id) }
    }

    override func numberOfSections(in tableView: UITableView) -> Int {
        (hasLoadedData ? 2 : 0) + ((!hasLoadedData || loadError != nil) ? 1 : 0)
    }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if hasLoadedData, section == 0 { return 1 }
        if hasLoadedData, section == 1 { return max(1, groups.count) }
        return loadError != nil && !showsLoading ? 2 : 1
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        hasLoadedData && section == 1 ? NSLocalizedString("groups.section.custom", comment: "") : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "group") ?? LibraryGroupCell(style: .value1, reuseIdentifier: "group")
        configure(cell, at: indexPath)
        return cell
    }

    private func configure(_ cell: UITableViewCell, at indexPath: IndexPath) {
        cell.selectionStyle = .none
        cell.shouldIndentWhileEditing = false
        cell.showsReorderControl = hasLoadedData && indexPath.section == 1 && groups.indices.contains(indexPath.row)
        cell.indentationWidth = 0
        cell.accessoryView = nil
        cell.textLabel?.font = .preferredFont(forTextStyle: .body)
        cell.textLabel?.adjustsFontForContentSizeCategory = true
        cell.textLabel?.textColor = .label
        cell.textLabel?.numberOfLines = 1
        cell.textLabel?.lineBreakMode = .byTruncatingTail
        cell.detailTextLabel?.font = UIFont.monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .regular)
        cell.detailTextLabel?.adjustsFontForContentSizeCategory = true
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.detailTextLabel?.numberOfLines = 1
        cell.detailTextLabel?.setContentCompressionResistancePriority(.required, for: .horizontal)
        cell.detailTextLabel?.text = nil
        if hasLoadedData, indexPath.section == 0 {
            cell.textLabel?.text = NSLocalizedString("sidebar.ungrouped", comment: "")
            cell.detailTextLabel?.text = countText(ungroupedCount)
        } else if hasLoadedData, indexPath.section == 1 {
            if groups.isEmpty {
                cell.textLabel?.text = NSLocalizedString("groups.empty.message", comment: "")
                cell.textLabel?.textColor = .secondaryLabel
            } else {
                let group = groups[indexPath.row]
                cell.textLabel?.text = group.name
                cell.detailTextLabel?.text = countText(counts[group.id, default: 0])
            }
        } else if indexPath.row == 1 {
            cell.textLabel?.text = NSLocalizedString("common.retry", comment: "")
            cell.textLabel?.textColor = view.tintColor
            cell.selectionStyle = .default
        } else {
            cell.textLabel?.text = loadError
            cell.textLabel?.numberOfLines = 0
            cell.textLabel?.textColor = .secondaryLabel
            if loadError == nil || showsLoading {
                let spinner = UIActivityIndicatorView(style: .medium)
                spinner.startAnimating()
                cell.accessoryView = spinner
            }
        }
    }

    private func countText(_ count: Int) -> String {
        String(format: NSLocalizedString("groups.count.format", comment: ""), count)
    }

    override func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        hasLoadedData && indexPath.section == 1 && groups.indices.contains(indexPath.row)
    }

    override func tableView(_ tableView: UITableView, editingStyleForRowAt indexPath: IndexPath) -> UITableViewCell.EditingStyle { .none }

    override func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool { false }

    override func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
        isSorting && groups.count > 1 && !model.isSaving
            && self.tableView(tableView, canEditRowAt: indexPath)
    }

    override func tableView(_ tableView: UITableView, targetIndexPathForMoveFromRowAt sourceIndexPath: IndexPath,
                            toProposedIndexPath proposedDestinationIndexPath: IndexPath) -> IndexPath {
        guard proposedDestinationIndexPath.section == 1 else {
            return IndexPath(row: proposedDestinationIndexPath.section < 1 ? 0 : groups.count - 1, section: 1)
        }
        return proposedDestinationIndexPath
    }

    override func tableView(_ tableView: UITableView, moveRowAt sourceIndexPath: IndexPath, to destinationIndexPath: IndexPath) {
        guard isSorting, sourceIndexPath.section == 1, destinationIndexPath.section == 1,
              groups.indices.contains(sourceIndexPath.row), groups.indices.contains(destinationIndexPath.row),
              !model.isSaving else { return }
        let destination = destinationIndexPath.row > sourceIndexPath.row ? destinationIndexPath.row + 1 : destinationIndexPath.row
        // UIKit 已完成可见行移动；先同步桥接快照，后续 SwiftUI 更新不会再刷新整张表。
        groups.move(fromOffsets: IndexSet(integer: sourceIndexPath.row), toOffset: destination)
        model.move(from: IndexSet(integer: sourceIndexPath.row), to: destination)
    }

    override func tableView(_ tableView: UITableView, trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        guard !tableView.isEditing, !model.isSaving, !model.isLoading,
              hasLoadedData, indexPath.section == 1, groups.indices.contains(indexPath.row) else { return nil }
        let group = groups[indexPath.row]
        let delete = UIContextualAction(style: .normal, title: NSLocalizedString("library.delete", comment: "")) { [weak self] _, _, completion in
            guard let self, !isSorting, !model.isSaving, !model.isLoading,
                  model.groups.contains(where: { $0.id == group.id }) else { completion(false); return }
            onDelete(group)
            completion(true)
        }
        delete.image = UIImage(systemName: "trash")
        delete.backgroundColor = .systemRed
        let rename = UIContextualAction(style: .normal, title: NSLocalizedString("groups.rename", comment: "")) { [weak self] _, _, completion in
            guard let self, !isSorting, !model.isSaving, !model.isLoading,
                  let current = model.groups.first(where: { $0.id == group.id }) else { completion(false); return }
            onRename(current)
            completion(true)
        }
        rename.image = UIImage(systemName: "pencil")
        rename.backgroundColor = .systemOrange
        let actions = UISwipeActionsConfiguration(actions: [delete, rename])
        actions.performsFirstActionWithFullSwipe = false
        return actions
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        let statusSection = hasLoadedData ? 2 : 0
        guard indexPath.section == statusSection, indexPath.row == 1, !showsLoading, loadError != nil else { return }
        Task { await model.load() }
    }
}

/// 使用系统分组背景的状态配置，抬起时由 UIKit 一起更新背景和圆角。
private final class LibraryGroupCell: UITableViewCell {
    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        backgroundConfiguration = UIBackgroundConfiguration.listGroupedCell().updated(for: state)
    }
}

private enum GroupNameEditor {
    case new
    case rename(BookGroup)
    var title: String {
        switch self { case .new: return "groups.new"; case .rename: return "groups.rename" }
    }
}
