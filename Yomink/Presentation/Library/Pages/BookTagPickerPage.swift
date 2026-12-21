import Foundation
import SwiftUI
import UIKit

/// 导入表单和详情编辑器各自持有选择状态，标签页返回后，创建结果仍写回原来的表单。
@MainActor
final class BookTagSelection: ObservableObject {
    @Published var ids: Set<UUID> = []
    @Published var isSaving = false
    @Published var nameDraft = ""
    @Published var errorMessage: String?

    var submissionIDs: Set<UUID>? { isSaving ? nil : ids }
}

@MainActor
final class BookTagPickerNavigationActions: NSObject {
    var beginCreatingTag: (() -> Void)?
    weak var createButton: UIBarButtonItem?
    weak var doneButton: UIBarButtonItem?
    var isSaving = false {
        didSet {
            createButton?.isEnabled = !isSaving
            doneButton?.isEnabled = !isSaving
        }
    }

    @objc func createTagButtonTapped() {
        guard !isSaving else { return }
        beginCreatingTag?()
    }
}

enum BookTagPickerNavigationChrome: Equatable {
    case dedicated
    case system
}

struct BookTagPickerPage: View {
    let repository: any BookDetailsRepository
    @ObservedObject var selection: BookTagSelection
    let onCatalogChanged: (BookTag) -> Void
    let navigationChrome: BookTagPickerNavigationChrome
    let navigationActions: BookTagPickerNavigationActions?

    @StateObject private var catalog = TagCatalogModel()
    @State private var tagNameEditorPresented = false
    @State private var tagNameEditorID = UUID()

    init(
        repository: any BookDetailsRepository,
        selection: BookTagSelection,
        onCatalogChanged: @escaping (BookTag) -> Void = { _ in },
        navigationChrome: BookTagPickerNavigationChrome = .dedicated,
        navigationActions: BookTagPickerNavigationActions? = nil
    ) {
        self.repository = repository
        self.selection = selection
        self.onCatalogChanged = onCatalogChanged
        self.navigationChrome = navigationChrome
        self.navigationActions = navigationActions
    }

    var body: some View {
        Group {
            if navigationChrome == .dedicated {
                pageContent
                    .navigationBarTitleDisplayMode(.inline)
                    .navigationTitle("tags.select.title")
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("common.new") {
                                beginCreatingTag()
                            }.disabled(selection.isSaving)
                        }
                    }
            } else {
                pageContent
                    .navigationBarBackButtonHidden(false)
            }
        }
        .task {
            await reloadTags()
        }
        .onAppear {
            navigationActions?.beginCreatingTag = {
                beginCreatingTag()
            }
        }
        .onDisappear {
            navigationActions?.beginCreatingTag = nil
        }
        .alert(
            "tags.error.title",
            isPresented: Binding(
                get: { selection.errorMessage != nil },
                set: { if !$0 { selection.errorMessage = nil } }
            )
        ) {
            Button("common.ok", role: .cancel) {
                selection.errorMessage = nil
            }
        } message: {
            Text(selection.errorMessage ?? "")
        }
    }

    private var pageContent: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            if !catalog.hasLoadedData {
                if let loadError = catalog.loadError {
                    TagLoadFailureView(message: loadError, isLoading: catalog.isLoading) { Task { await reloadTags() } }.padding(20)
                } else { ProgressView() }
            } else {
                LibraryGroupedList {
                    Section {
                        if catalog.usages.isEmpty {
                            Text("tags.empty.message")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 140)
                                .listRowSeparator(.hidden)
                                .libraryGroupedRow()
                        } else {
                            ForEach(catalog.usages) { usage in
                                Button { toggleTag(usage.tag) } label: {
                                    BookTagSelectionRow(usage: usage, isSelected: selection.ids.contains(usage.id))
                                }
                                .buttonStyle(.plain)
                                .libraryGroupedRow()
                            }
                        }
                    }
                }
            }

            if tagNameEditorPresented {
                LibraryTextPrompt(
                    titleKey: "tags.new", messageKey: "tags.name.message", text: $selection.nameDraft,
                    placeholder: NSLocalizedString("tags.name.placeholder", comment: ""),
                    confirmAction: createTag, cancelAction: cancelCreatingTag
                )
                .id(tagNameEditorID)
                .frame(width: 0, height: 0)
            }
        }
    }

    private func toggleTag(_ tag: BookTag) {
        if selection.ids.contains(tag.id) {
            selection.ids.remove(tag.id)
        } else {
            selection.ids.insert(tag.id)
        }
    }

    @MainActor
    private func reloadTags() async {
        await catalog.reload(repository: repository) { selection.errorMessage = $0 }
    }

    private func beginCreatingTag() {
        guard !selection.isSaving else { return }
        // 即使快速关闭再打开被 SwiftUI 合并，也必须创建新的输入会话。
        tagNameEditorID = UUID()
        tagNameEditorPresented = true
    }

    private func cancelCreatingTag() {
        tagNameEditorPresented = false
        // 确认后输入框也会关闭；仅在真正取消或写入成功后清空草稿。
        if !selection.isSaving { selection.nameDraft = "" }
    }

    private func createTag() {
        guard !selection.isSaving else { return }
        let selection = selection
        let catalog = catalog
        let name = selection.nameDraft
        selection.isSaving = true
        navigationActions?.isSaving = true
        Task {
            defer {
                selection.isSaving = false
                navigationActions?.isSaving = false
            }
            do {
                let result = try await repository.createTag(name: name)
                selection.ids.insert(result.tag.id)
                selection.nameDraft = ""
                if result.created || !catalog.usages.contains(where: { $0.id == result.tag.id }) {
                    await catalog.reload(repository: repository) { selection.errorMessage = $0 }
                    onCatalogChanged(result.tag)
                }
            } catch {
                selection.errorMessage = error.localizedDescription
            }
        }
    }
}

private struct BookTagSelectionRow: View {
    let usage: BookTagUsage
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Text(verbatim: usage.tag.name)
                .font(.body)
                .foregroundColor(.primary)
                .lineLimit(1)

            Spacer(minLength: 12)

            Text(countText)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .monospacedDigit()

            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.body.weight(.semibold))
                .foregroundColor(isSelected ? .accentColor : Color(.tertiaryLabel))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var countText: String {
        String(
            format: NSLocalizedString("tags.count.format", comment: ""),
            usage.bookCount
        )
    }
}

struct BookTagBubble: View {
    let name: String

    var body: some View {
        Text(verbatim: name)
            .font(.subheadline.weight(.medium))
            .foregroundColor(.accentColor)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.accentColor.opacity(0.12))
            .cornerRadius(8)
    }
}
