import Foundation
import SwiftUI

struct LibraryTagsPage: View {
    let repository: any LibraryRepository
    let sortOrder: LibrarySettings.SortOrder
    let onOpenBook: (Book) -> Void

    @StateObject private var catalog = TagCatalogModel()
    @State private var selectedUsage: BookTagUsage?
    @State private var nameEditor: TagNameEditor?
    @State private var nameDraft = ""
    @State private var nameEditorID = UUID()
    @State private var activeAlert: TagAlert?
    @State private var isSaving = false

    private enum TagNameEditor {
        case new
        case rename(BookTag)
        var titleKey: String {
            switch self { case .new: return "tags.new"; case .rename: return "tags.rename" }
        }
    }

    private enum TagAlert: Identifiable {
        case delete(BookTagUsage)
        case error(String)
        case exists
        var id: String {
            switch self {
            case .delete(let usage): return "delete-" + usage.id.uuidString
            case .error(let message): return "error-" + message
            case .exists: return "exists"
            }
        }
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background.ignoresSafeArea()
            LibraryTagsTable(tagUsages: catalog.usages, hasLoadedData: catalog.hasLoadedData, isLoading: catalog.isLoading,
                isSaving: isSaving, loadError: catalog.loadError, onSelect: { selectedUsage = $0 },
                onCreate: beginCreatingTag, onRename: beginRenaming,
                onDelete: { if !isSaving { activeAlert = .delete($0) } },
                onRetry: { Task { await reloadTags() } })
            tagRouteLink
            if let nameEditor {
                LibraryTextPrompt(
                    titleKey: nameEditor.titleKey, messageKey: "tags.name.message", text: $nameDraft,
                    placeholder: NSLocalizedString("tags.name.placeholder", comment: ""),
                    confirmAction: saveName, cancelAction: cancelNameEditor
                ).id(nameEditorID).frame(width: 0, height: 0)
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("tags.page.title")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { beginCreatingTag() } label: {
                    Label("tags.new", systemImage: "plus")
                }.labelStyle(.iconOnly).disabled(isSaving)
            }
        }
        .task { await reloadTags() }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case .delete(let usage):
                return Alert(title: Text("tags.delete.title"), message: Text("tags.delete.message"),
                    primaryButton: .destructive(Text("tags.delete.action")) { deleteTag(usage) }, secondaryButton: .cancel())
            case .error(let message):
                return Alert(title: Text("tags.error.title"), message: Text(message), dismissButton: .default(Text("common.ok")))
            case .exists:
                return Alert(title: Text("tags.alreadyExists"), dismissButton: .default(Text("common.ok")))
            }
        }
    }

    private var tagRouteLink: some View {
        NavigationLink(isActive: Binding(get: { selectedUsage != nil }, set: { if !$0 { selectedUsage = nil } })) {
            if let selectedUsage {
                TaggedBooksPage(tag: selectedUsage.tag, repository: repository, sortOrder: sortOrder, onOpenBook: onOpenBook)
            }
        } label: { EmptyView() }.hidden().frame(width: 0, height: 0)
    }

    @MainActor private func reloadTags() async {
        await catalog.reload(repository: repository) { activeAlert = .error($0) }
    }

    private func beginCreatingTag() {
        guard !isSaving else { return }
        nameDraft = ""
        nameEditorID = UUID()
        nameEditor = .new
    }

    private func beginRenaming(_ tag: BookTag) {
        guard !isSaving else { return }
        nameDraft = tag.name
        nameEditorID = UUID()
        nameEditor = .rename(tag)
    }

    private func cancelNameEditor() { nameEditor = nil; nameDraft = "" }

    private func saveName() {
        guard !isSaving, let editor = nameEditor else { return }
        let name = nameDraft
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                switch editor {
                case .rename(let tag):
                    try await repository.renameTag(id: tag.id, name: name)
                case .new:
                    let result = try await repository.createTag(name: name)
                    if !result.created {
                        activeAlert = .exists
                        if catalog.usages.contains(where: { $0.id == result.tag.id }) { return }
                    }
                }
                await reloadTags()
            } catch { activeAlert = .error(error.localizedDescription) }
        }
    }

    private func deleteTag(_ usage: BookTagUsage) {
        guard !isSaving else { return }
        isSaving = true
        Task {
            defer { isSaving = false }
            do {
                try await repository.deleteTag(id: usage.id)
                if selectedUsage?.id == usage.id { selectedUsage = nil }
                await reloadTags()
            } catch { activeAlert = .error(error.localizedDescription) }
        }
    }
}

/// 写操作等待合并后的最后一次刷新，旧查询返回后不能覆盖更新的标签。
@MainActor
final class TagCatalogModel: ObservableObject {
    @Published private(set) var usages: [BookTagUsage] = []
    @Published private(set) var hasLoadedData = false
    @Published private(set) var loadError: String?
    @Published private(set) var isLoading = false
    private var needsReload = false
    private var task: Task<Void, Never>?

    func reload(repository: any BookDetailsRepository, onError: @escaping (String) -> Void) async {
        needsReload = true
        if let task { await task.value; return }
        isLoading = true
        let reload = Task {
            defer { isLoading = false; task = nil }
            repeat {
                needsReload = false
                do {
                    let result = try await repository.fetchTagsWithUsage()
                    guard !needsReload else { continue }
                    usages = result
                    hasLoadedData = true
                    loadError = nil
                } catch is CancellationError {
                } catch {
                    guard !needsReload else { continue }
                    loadError = error.localizedDescription
                    if hasLoadedData { onError(error.localizedDescription) }
                }
            } while needsReload
        }
        task = reload
        await reload.value
    }
}
