import Foundation
import SwiftUI
import UIKit

struct LibraryTagsPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let repository: any LibraryRepository
    let sortOrder: LibrarySettings.SortOrder
    let onOpenBook: (Book) -> Void

    @State private var tagUsages: [BookTagUsage] = []
    @State private var selectedUsage: BookTagUsage?
    @State private var nameEditor: TagNameEditor?
    @State private var nameDraft = ""
    @State private var nameEditorID = UUID()
    @State private var activeAlert: TagAlert?
    @State private var hasLoadedData = false
    @State private var isLoading = false
    @State private var needsTagReload = false
    @State private var tagReloadTask: Task<Void, Never>?
    @State private var loadError: String?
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
            LibraryGroupedList {
                if !hasLoadedData {
                    Section {
                        if let loadError {
                            TagLoadFailureView(message: loadError, isLoading: isLoading) { Task { await reloadTags() } }
                                .libraryGroupedRow()
                        } else {
                            ProgressView().frame(maxWidth: .infinity, minHeight: 120).libraryGroupedRow()
                        }
                    }
                } else {
                    // 空态与词云共用同一分区，首个标签不会把整页替换成另一棵列表结构。
                    Section {
                        if tagUsages.isEmpty {
                            emptyTagsView.libraryGroupedRow().id("empty-tags").transition(.opacity)
                        } else {
                            TagWordCloudView(tagUsages: tagUsages) { selectedUsage = $0 }
                                .frame(height: 200)
                                .padding(.vertical, 8)
                                .libraryGroupedRow()
                                .id("tag-cloud").transition(.opacity)
                        }
                    }

                    Section {
                        ForEach(tagUsages) { usage in
                            tagRow(usage)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button { if !isSaving { activeAlert = .delete(usage) } } label: {
                                        Label("tags.delete.action", systemImage: "trash")
                                    }.tint(.red).disabled(isSaving)
                                    Button { beginRenaming(usage.tag) } label: {
                                        Label("tags.rename", systemImage: "pencil")
                                    }.tint(.orange).disabled(isSaving)
                                }
                                .libraryGroupedRow()
                                .transition(.opacity)
                        }
                    } header: {
                        if !tagUsages.isEmpty { Text("tags.all.title").textCase(nil) }
                    }
                }
            }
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

    private func tagRow(_ usage: BookTagUsage) -> some View {
        // 可见内容独立于隐藏导航链接，避免 iOS 15 侧滑返回时链接标签变灰。
        Button { selectedUsage = usage } label: {
            HStack {
                Text(verbatim: usage.tag.name).foregroundColor(.primary).lineLimit(1)
                Spacer()
                Text(verbatim: countText(for: usage.bookCount))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(uiColor: .tertiaryLabel))
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var emptyTagsView: some View {
        VStack(spacing: 12) {
            Image(systemName: "tag").font(.system(size: 36)).foregroundColor(.secondary)
            Text("tags.empty.message").font(.subheadline).foregroundColor(.secondary)
            Button("tags.new") { beginCreatingTag() }.buttonStyle(.borderedProminent).disabled(isSaving)
        }.frame(maxWidth: .infinity, minHeight: 180)
    }

    private var tagRouteLink: some View {
        NavigationLink(isActive: Binding(get: { selectedUsage != nil }, set: { if !$0 { selectedUsage = nil } })) {
            if let selectedUsage {
                TaggedBooksPage(tag: selectedUsage.tag, repository: repository, sortOrder: sortOrder, onOpenBook: onOpenBook)
            }
        } label: { EmptyView() }.hidden().frame(width: 0, height: 0)
    }

    private func countText(for count: Int) -> String {
        String(format: NSLocalizedString("tags.count.format", comment: ""), count)
    }

    @MainActor private func reloadTags() async {
        needsTagReload = true
        if let task = tagReloadTask { await task.value; return }
        isLoading = true
        let task = Task { @MainActor in
            defer { isLoading = false; tagReloadTask = nil }
            repeat {
                needsTagReload = false
                do {
                    let loaded = try await repository.fetchTagsWithUsage()
                    // 初次加载直接呈现；增删改完成后用显式动画提交，异步 await 不会继承按钮的动画事务。
                    withAnimation(hasLoadedData && !reduceMotion ? .easeInOut(duration: 0.28) : nil) {
                        tagUsages = loaded
                        hasLoadedData = true
                        loadError = nil
                    }
                } catch is CancellationError {
                } catch {
                    loadError = error.localizedDescription
                    if hasLoadedData { activeAlert = .error(error.localizedDescription) }
                }
            } while needsTagReload
        }
        tagReloadTask = task
        // 写操作也等待合并后的最后一次刷新，不能在旧快照仍显示时解除保存保护。
        await task.value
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
                    let existing = try await repository.fetchTagsWithUsage()
                    let tag = try await repository.createTag(name: name)
                    if existing.contains(where: { $0.id == tag.id }) { activeAlert = .exists }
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
