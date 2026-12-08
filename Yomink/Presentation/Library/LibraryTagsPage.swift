import Foundation
import SwiftUI
import UIKit

struct LibraryTagsPage: View {
    @Environment(\.dismiss) private var dismiss

    let repository: any LibraryRepository
    let sortOrder: LibrarySettings.SortOrder
    let onOpenBook: (Book) -> Void

    @State private var tagUsages: [BookTagUsage] = []
    @State private var selectedUsage: BookTagUsage?
    @State private var tagNameEditorPresented = false
    @State private var isEditingTags = false
    @State private var tagPendingDeletion: BookTagUsage?
    @State private var tagNameDraft = ""
    @State private var errorMessage: String?
    @State private var hasLoadedData = false

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            LibraryPlainList {
                if !hasLoadedData {
                    EmptyView()
                } else if tagUsages.isEmpty {
                    emptyTagsView
                        .listRowInsets(EdgeInsets(top: 20, leading: 16, bottom: 20, trailing: 16))
                        .listRowBackground(LibraryPageStyle.background)
                        .listRowSeparator(.hidden)
                } else {
                    tagCloudCard
                        .listRowInsets(EdgeInsets(top: 20, leading: 16, bottom: 16, trailing: 16))
                        .listRowBackground(LibraryPageStyle.background)
                        .listRowSeparator(.hidden)
                    Section {
                        ForEach(tagUsages) { usage in
                            Button { selectedUsage = usage } label: {
                                LibraryTagListRow(usage: usage, countText: countText(for: usage.bookCount))
                                    .padding(.horizontal, LibraryPageStyle.horizontalInset)
                            }
                            .buttonStyle(.plain)
                            .libraryListRow()
                        }
                        .onDelete { offsets in
                            if let index = offsets.first { tagPendingDeletion = tagUsages[index] }
                        }
                    } header: {
                        Text("tags.all.title").font(.headline).foregroundColor(.primary).textCase(nil)
                    }
                }
            }
            .environment(\.editMode, .constant(isEditingTags ? .active : .inactive))

            tagRouteLink

            if tagNameEditorPresented {
                LibraryTextPrompt(
                    titleKey: "tags.new", messageKey: "tags.name.message", text: $tagNameDraft,
                    placeholder: NSLocalizedString("tags.name.placeholder", comment: ""),
                    confirmAction: createTag, cancelAction: cancelCreatingTag
                )
                .frame(width: 0, height: 0)
            }


        }
        .navigationBarBackButtonHidden(true)
        .background(InteractivePopGestureRestorer())
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("tags.page.title")
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                BackTextButton {
                    dismiss()
                }
            }

            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button("common.new") {
                    beginCreatingTag()
                }

                if !tagUsages.isEmpty {
                    Button(tagEditButtonTitle) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            isEditingTags.toggle()
                        }
                    }
                }
            }
        }
        .task {
            await reloadTags()
        }
        .alert(item: $tagPendingDeletion) { usage in
            Alert(
                title: Text("tags.delete.title"), message: Text("tags.delete.message"),
                primaryButton: .destructive(Text("tags.delete.action")) { deleteTag(usage) },
                secondaryButton: .cancel()
            )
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

    private var emptyTagsView: some View {
        VStack(spacing: 12) {
            Image(systemName: "tag")
                .font(.system(size: 42))
                .foregroundColor(.secondary)

            Text("tags.empty.message")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)

            Button("tags.new") {
                beginCreatingTag()
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, minHeight: 260)
        .libraryCardStyle()
    }

    private var tagCloudCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("tags.cloud.title")
                .font(.headline)
                .foregroundColor(.primary)

            TagWordCloudView(tagUsages: tagUsages) { usage in
                selectedUsage = usage
            }
            .frame(height: 260)
            Text("tags.cloud.listHint")
                .font(.footnote).foregroundColor(.secondary)
        }
        .libraryCardStyle()
    }

    private var tagEditButtonTitle: LocalizedStringKey {
        isEditingTags ? "common.done" : "common.edit"
    }

    private var tagRouteLink: some View {
        NavigationLink(
            isActive: Binding(
                get: { selectedUsage != nil },
                set: { isActive in
                    if !isActive {
                        selectedUsage = nil
                    }
                }
            )
        ) {
            if let selectedUsage {
                TaggedBooksPage(
                    tag: selectedUsage.tag,
                    repository: repository,
                    sortOrder: sortOrder,
                    onOpenBook: onOpenBook
                )
            } else {
                EmptyView()
            }
        } label: {
            EmptyView()
        }
        .hidden()
        .frame(width: 0, height: 0)
    }

    private func countText(for count: Int) -> String {
        String(
            format: NSLocalizedString("tags.count.format", comment: ""),
            count
        )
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
                _ = try await repository.createTag(name: name)
                cancelCreatingTag()
                await reloadTags()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func deleteTag(_ usage: BookTagUsage) {
        Task {
            do {
                try await repository.deleteTag(id: usage.id)
                if selectedUsage?.id == usage.id {
                    selectedUsage = nil
                }
                tagPendingDeletion = nil
                await reloadTags()
                if tagUsages.isEmpty {
                    isEditingTags = false
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
