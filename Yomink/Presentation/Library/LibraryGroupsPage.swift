import Foundation
import SwiftUI
import UIKit

struct LibraryGroupsPage: View {
    @Environment(\.dismiss) private var dismiss

    let repository: any LibraryRepository
    let onGroupsChanged: (UUID?) -> Void

    @State private var groups: [BookGroup] = []
    @State private var books: [Book] = []
    @State private var isEditing = false
    @State private var groupNameEditor: GroupNameEditor?
    @State private var groupPendingDeletion: BookGroup?
    @State private var nameDraft = ""
    @State private var errorMessage: String?
    @State private var groupCounts: [UUID: Int] = [:]
    @State private var ungroupedCount = 0
    @State private var orderSaveTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            LibraryPlainList {
                Text(groupTitle(name: NSLocalizedString("sidebar.ungrouped", comment: ""), count: ungroupedCount))
                    .font(.body)
                    .foregroundColor(.primary)
                    .padding(.horizontal, LibraryPageStyle.horizontalInset)
                    .frame(maxWidth: .infinity, minHeight: LibraryPageStyle.rowHeight, alignment: .leading)
                    .libraryListRow()
                ForEach(groups) { group in
                    Text(groupTitle(name: group.name, count: groupCounts[group.id, default: 0]))
                        .font(.body)
                        .foregroundColor(.primary)
                        .padding(.horizontal, LibraryPageStyle.horizontalInset)
                        .frame(maxWidth: .infinity, minHeight: LibraryPageStyle.rowHeight, alignment: .leading)
                        .contentShape(Rectangle())
                        .onLongPressGesture { if !isEditing { beginRename(group) } }
                        .contextMenu { Button("groups.rename") { beginRename(group) } }
                        .libraryListRow()
                }
                .onDelete { offsets in
                    if let index = offsets.first { groupPendingDeletion = groups[index] }
                }
                .onMove { offsets, destination in
                    groups.move(fromOffsets: offsets, toOffset: destination)
                    persistGroupOrder()
                }
            }
            .environment(\.editMode, .constant(isEditing ? .active : .inactive))

            if groupNameEditor != nil {
                groupNameOverlay
            }

        }
        .navigationBarBackButtonHidden(true)
        .background(InteractivePopGestureRestorer())
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("groups.page.title")
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                BackTextButton {
                    dismiss()
                }
            }

            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button("common.new") {
                    beginAdd()
                }

                Button(editButtonTitle) {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isEditing.toggle()
                    }
                }
            }
        }
        .task {
            await reloadGroups()
        }
        .alert(item: $groupPendingDeletion) { group in
            Alert(
                title: Text("groups.delete.title"), message: Text("groups.delete.message"),
                primaryButton: .destructive(Text("library.delete")) { deleteGroup(group) },
                secondaryButton: .cancel()
            )
        }
        .alert(
            "groups.error.title",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        errorMessage = nil
                    }
                }
            )
        ) {
            Button("common.ok", role: .cancel) {
                errorMessage = nil
            }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var editTitle: String {
        groupNameEditor?.title ?? "groups.new"
    }

    private var editButtonTitle: LocalizedStringKey {
        isEditing ? "common.done" : "common.edit"
    }

    private var groupNameOverlay: some View {
        LibraryTextPrompt(
            titleKey: editTitle, messageKey: "groups.name.message", text: $nameDraft,
            placeholder: NSLocalizedString("groups.name.placeholder", comment: ""),
            confirmAction: saveGroup, cancelAction: cancelEditing
        )
        .frame(width: 0, height: 0)
    }

    @MainActor
    private func reloadGroups() async {
        do {
            groups = try await repository.fetchGroups()
            books = try await repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
            groupCounts = Dictionary(grouping: books.compactMap(\.groupID), by: { $0 }).mapValues(\.count)
            ungroupedCount = books.filter { $0.groupID == nil }.count
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func beginAdd() {
        nameDraft = ""
        groupNameEditor = .new
    }

    private func beginRename(_ group: BookGroup) {
        nameDraft = group.name
        groupNameEditor = .rename(group)
    }

    private func cancelEditing() {
        groupNameEditor = nil
        nameDraft = ""
    }

    private func saveGroup() {
        let editor = groupNameEditor
        let name = nameDraft

        Task {
            do {
                if case let .rename(group) = editor {
                    try await repository.renameGroup(id: group.id, name: name)
                } else {
                    _ = try await repository.createGroup(name: name)
                }
                cancelEditing()
                await reloadGroups()
                onGroupsChanged(nil)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func deleteGroup(_ group: BookGroup) {
        Task {
            do {
                try await repository.deleteGroup(id: group.id)
                groupPendingDeletion = nil
                await reloadGroups()
                onGroupsChanged(group.id)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func persistGroupOrder() {
        let ids = groups.map(\.id)
        let previousSave = orderSaveTask
        orderSaveTask = Task {
            await previousSave?.value
            do {
                try await repository.reorderGroups(ids: ids)
                onGroupsChanged(nil)
            } catch {
                errorMessage = error.localizedDescription
                await reloadGroups()
            }
        }
    }

    private func groupTitle(name: String, count: Int) -> String {
        String(
            format: NSLocalizedString("sidebar.groupWithCount", comment: ""),
            name,
            count
        )
    }
}

private enum GroupNameEditor {
    case new
    case rename(BookGroup)

    var title: String {
        switch self {
        case .new:
            return "groups.new"
        case .rename:
            return "groups.rename"
        }
    }
}

