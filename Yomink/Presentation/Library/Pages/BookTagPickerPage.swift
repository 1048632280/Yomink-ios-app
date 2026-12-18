import Foundation
import SwiftUI
import UIKit

final class BookTagPickerNavigationActions: NSObject {
    var beginCreatingTag: (() -> Void)?
    weak var createButton: UIBarButtonItem?
    var isSaving = false { didSet { createButton?.isEnabled = !isSaving } }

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
    @Binding var selectedTagIDs: Set<UUID>
    let onCatalogChanged: () -> Void
    let navigationChrome: BookTagPickerNavigationChrome
    let navigationActions: BookTagPickerNavigationActions?

    @StateObject private var catalog = TagCatalogModel()
    @State private var tagNameEditorPresented = false
    @State private var tagNameEditorID = UUID()
    @State private var tagNameDraft = ""
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(
        repository: any BookDetailsRepository,
        selectedTagIDs: Binding<Set<UUID>>,
        onCatalogChanged: @escaping () -> Void = {},
        navigationChrome: BookTagPickerNavigationChrome = .dedicated,
        navigationActions: BookTagPickerNavigationActions? = nil
    ) {
        self.repository = repository
        _selectedTagIDs = selectedTagIDs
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
                            }.disabled(isSaving)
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
        .onChange(of: isSaving) { navigationActions?.isSaving = $0 }
        .onDisappear {
            navigationActions?.beginCreatingTag = nil
        }
        .alert(
            "tags.error.title",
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
                                    BookTagSelectionRow(usage: usage, isSelected: selectedTagIDs.contains(usage.id))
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
                    titleKey: "tags.new", messageKey: "tags.name.message", text: $tagNameDraft,
                    placeholder: NSLocalizedString("tags.name.placeholder", comment: ""),
                    confirmAction: createTag, cancelAction: cancelCreatingTag
                )
                .id(tagNameEditorID)
                .frame(width: 0, height: 0)
            }
        }
    }

    private func toggleTag(_ tag: BookTag) {
        if selectedTagIDs.contains(tag.id) {
            selectedTagIDs.remove(tag.id)
        } else {
            selectedTagIDs.insert(tag.id)
        }
    }

    @MainActor
    private func reloadTags() async {
        await catalog.reload(repository: repository) { errorMessage = $0 }
    }

    private func beginCreatingTag() {
        guard !isSaving else { return }
        tagNameDraft = ""
        // 即使快速关闭再打开被 SwiftUI 合并，也必须创建新的输入会话。
        tagNameEditorID = UUID()
        tagNameEditorPresented = true
    }

    private func cancelCreatingTag() {
        tagNameDraft = ""
        tagNameEditorPresented = false
    }

    private func createTag() {
        guard !isSaving else { return }
        let name = tagNameDraft
        isSaving = true
        navigationActions?.isSaving = true
        Task {
            defer { isSaving = false; navigationActions?.isSaving = false }
            do {
                let result = try await repository.createTag(name: name)
                selectedTagIDs.insert(result.tag.id)
                if result.created || !catalog.usages.contains(where: { $0.id == result.tag.id }) {
                    await reloadTags()
                    onCatalogChanged()
                }
            } catch {
                errorMessage = error.localizedDescription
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
