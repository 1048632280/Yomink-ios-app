import Foundation
import SwiftUI
import UIKit

final class BookTagPickerNavigationActions: NSObject {
    var beginCreatingTag: (() -> Void)?

    @objc func createTagButtonTapped() {
        beginCreatingTag?()
    }
}

enum BookTagPickerNavigationChrome: Equatable {
    case dedicated
    case system
}

struct BookTagPickerPage: View {
    @Environment(\.dismiss) private var dismiss

    let repository: any LibraryRepository
    @Binding var selectedTagIDs: Set<UUID>
    let onCatalogChanged: () -> Void
    let onSelectionFinished: (Set<UUID>) -> Void
    let navigationChrome: BookTagPickerNavigationChrome
    let navigationActions: BookTagPickerNavigationActions?

    @State private var tagUsages: [BookTagUsage] = []
    @State private var tagNameEditorPresented = false
    @State private var tagNameDraft = ""
    @State private var errorMessage: String?
    @State private var hasLoadedData = false

    init(
        repository: any LibraryRepository,
        selectedTagIDs: Binding<Set<UUID>>,
        onCatalogChanged: @escaping () -> Void = {},
        onSelectionFinished: @escaping (Set<UUID>) -> Void = { _ in },
        navigationChrome: BookTagPickerNavigationChrome = .dedicated,
        navigationActions: BookTagPickerNavigationActions? = nil
    ) {
        self.repository = repository
        _selectedTagIDs = selectedTagIDs
        self.onCatalogChanged = onCatalogChanged
        self.onSelectionFinished = onSelectionFinished
        self.navigationChrome = navigationChrome
        self.navigationActions = navigationActions
    }

    var body: some View {
        Group {
            if navigationChrome == .dedicated {
                pageContent
                    .navigationBarBackButtonHidden(true)
                    .background(InteractivePopGestureRestorer())
                    .navigationBarTitleDisplayMode(.inline)
                    .navigationTitle("tags.select.title")
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            BackTextButton {
                                dismiss()
                            }
                        }

                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("common.new") {
                                beginCreatingTag()
                            }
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
            onSelectionFinished(selectedTagIDs)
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

            LibraryCardList(rowCount: tagUsages.isEmpty ? 3 : tagUsages.count) {
                if !hasLoadedData {
                    EmptyView()
                } else if tagUsages.isEmpty {
                    Text("tags.empty.message")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 140)
                        .libraryListRow()
                } else {
                    ForEach(tagUsages) { usage in
                        Button { toggleTag(usage.tag) } label: {
                            BookTagSelectionRow(usage: usage, isSelected: selectedTagIDs.contains(usage.id))
                        }
                        .buttonStyle(.plain)
                        .libraryListRow()
                    }
                }
            }
            .padding(.horizontal, LibraryPageStyle.horizontalInset)
            .padding(.top, LibraryPageStyle.topInset)

            if tagNameEditorPresented {
                LibraryTextPrompt(
                    titleKey: "tags.new", messageKey: "tags.name.message", text: $tagNameDraft,
                    placeholder: NSLocalizedString("tags.name.placeholder", comment: ""),
                    confirmAction: createTag, cancelAction: cancelCreatingTag
                )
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
        do {
            tagUsages = try await repository.fetchTagsWithUsage()
            hasLoadedData = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func beginCreatingTag() {
        tagNameDraft = ""
        tagNameEditorPresented = true
    }

    private func cancelCreatingTag() {
        tagNameDraft = ""
        tagNameEditorPresented = false
    }

    private func createTag() {
        let name = tagNameDraft

        Task {
            do {
                let tag = try await repository.createTag(name: name)
                selectedTagIDs.insert(tag.id)
                cancelCreatingTag()
                await reloadTags()
                onCatalogChanged()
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
        .padding(.horizontal, LibraryPageStyle.horizontalInset)
        .frame(maxWidth: .infinity, minHeight: LibraryPageStyle.rowHeight, alignment: .leading)
        .background(LibraryPageStyle.surface)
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
