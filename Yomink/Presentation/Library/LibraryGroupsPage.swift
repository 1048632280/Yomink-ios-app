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
        guard hasLoadedData, !isLoading, !isSaving, !offsets.isEmpty,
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
    @State private var editMode: EditMode = .inactive
    @State private var groupNameEditor: GroupNameEditor?
    @State private var groupPendingDeletion: BookGroup?
    @State private var nameDraft = ""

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

    private var isSorting: Bool { editMode == .active }
    private var sortingButtonTitle: LocalizedStringKey { isSorting ? "common.done" : "groups.reorder" }

    var body: some View {
        ZStack {
            LibraryPageStyle.background.ignoresSafeArea()
            LibraryGroupedList {
                if model.hasLoadedData {
                    Section {
                        groupRow(name: NSLocalizedString("sidebar.ungrouped", comment: ""), count: model.ungroupedCount)
                            .deleteDisabled(true)
                            .moveDisabled(true)
                            .libraryGroupedRow()
                    }
                    Section {
                        if model.groups.isEmpty {
                            Text("groups.empty.message").foregroundColor(.secondary).libraryGroupedRow()
                        } else {
                            ForEach(model.groups) { group in
                                managedGroupRow(group)
                                    .moveDisabled(!isSorting || model.isSaving || model.isLoading)
                                    .libraryGroupedRow()
                            }
                            .onMove { offsets, destination in
                                guard isSorting else { return }
                                model.move(from: offsets, to: destination)
                            }
                        }
                    } header: {
                        HStack {
                            Text("groups.section.custom")
                            Spacer()
                            if model.groups.count > 1 {
                                Button(sortingButtonTitle) {
                                    withAnimation { editMode = isSorting ? .inactive : .active }
                                }
                                .buttonStyle(.borderless)
                                .font(.subheadline)
                                .disabled(model.isSaving || model.isLoading)
                            }
                        }.textCase(nil)
                    }
                }
                if !model.hasLoadedData || model.loadError != nil {
                    Section {
                        if let message = model.loadError {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(message).foregroundColor(.secondary)
                                if model.isLoading { ProgressView() }
                                else { Button("common.retry") { Task { await model.load() } } }
                            }.libraryGroupedRow()
                        } else {
                            ProgressView().frame(maxWidth: .infinity, minHeight: 120).libraryGroupedRow()
                        }
                    }
                }
            }
            .environment(\.editMode, $editMode)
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
                Button {
                    guard !isSorting, !model.isSaving else { return }
                    nameDraft = ""
                    groupNameEditor = .new
                } label: {
                    Label("groups.new", systemImage: "plus")
                }
                .labelStyle(.iconOnly)
                .disabled(isSorting || model.isSaving || model.isLoading || !model.hasLoadedData)
            }
        }
        .task { await model.load() }
        .onChange(of: model.groups.count) { if $0 < 2 { editMode = .inactive } }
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

    private func groupRow(name: String, count: Int) -> some View {
        HStack {
            Text(verbatim: name).foregroundColor(.primary).lineLimit(1)
            Spacer()
            Text(String(format: NSLocalizedString("groups.count.format", comment: ""), count))
                .foregroundColor(.secondary).monospacedDigit().lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }.contentShape(Rectangle())
    }

    private func managedGroupRow(_ group: BookGroup) -> some View {
        // 行与修饰符保持同一结构，切换排序只改变系统编辑态和可用的左滑动作。
        groupRow(name: group.name, count: model.groupCounts[group.id, default: 0])
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                if !isSorting {
                    Button { groupPendingDeletion = group } label: {
                        Label("library.delete", systemImage: "trash")
                    }.tint(.red).disabled(model.isSaving || model.isLoading)
                    Button {
                        guard !isSorting, !model.isSaving, !model.isLoading else { return }
                        nameDraft = group.name
                        groupNameEditor = .rename(group)
                    } label: {
                        Label("groups.rename", systemImage: "pencil")
                    }.tint(.orange).disabled(model.isSaving || model.isLoading)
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

private enum GroupNameEditor {
    case new
    case rename(BookGroup)
    var title: String {
        switch self { case .new: return "groups.new"; case .rename: return "groups.rename" }
    }
}
