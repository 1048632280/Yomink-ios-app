import Foundation
import SwiftUI
import UIKit

struct LibrarySettingsPage: View {
    @Environment(\.dismiss) private var dismiss

    let repository: any LibraryRepository
    let fileStore: AppFileStore
    let onOpenBook: (Book) -> Void
    let onLibraryChanged: () -> Void
    let onChange: (LibrarySettings) -> Void
    let currentSettings: LibrarySettings

    @State private var settings: LibrarySettings

    init(
        repository: any LibraryRepository,
        fileStore: AppFileStore,
        settings: LibrarySettings,
        onOpenBook: @escaping (Book) -> Void,
        onLibraryChanged: @escaping () -> Void,
        onChange: @escaping (LibrarySettings) -> Void
    ) {
        self.repository = repository
        self.fileStore = fileStore
        self.onOpenBook = onOpenBook
        self.onLibraryChanged = onLibraryChanged
        self.onChange = onChange
        self.currentSettings = settings
        _settings = State(initialValue: settings)
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            LibraryCardList(rowCount: 3) { settingsSection }
                .padding(.horizontal, LibraryPageStyle.horizontalInset)
                .padding(.top, LibraryPageStyle.topInset)

        }
        .navigationBarBackButtonHidden(true)
        .background(InteractivePopGestureRestorer())
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("settings.title")
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                BackTextButton {
                    dismiss()
                }
            }
        }
        .onChange(of: settings) { nextSettings in
            onChange(nextSettings)
        }
        .onChange(of: currentSettings) { nextSettings in
            settings = nextSettings
        }
    }

    private var settingsSection: some View {
        Group {
            NavigationLink {
                SettingsSortOrderPage(selection: $settings.sortOrder)
            } label: {
                SettingsListRow(
                    title: "settings.sortOrder",
                    value: settings.sortOrder.localizedTitle
                )
            }
            .buttonStyle(.plain)
            .libraryListRow()

            NavigationLink {
                SettingsViewModePage(selection: $settings.viewMode)
            } label: {
                SettingsListRow(
                    title: "settings.viewMode",
                    value: settings.viewMode.localizedTitle
                )
            }
            .buttonStyle(.plain)
            .libraryListRow()

            NavigationLink {
                StorageManagementPage(
                    repository: repository,
                    fileStore: fileStore,
                    onOpenBook: onOpenBook,
                    onLibraryChanged: onLibraryChanged
                )
            } label: {
                SettingsListRow(
                    title: "storage.title",
                    value: "settings.storage.open"
                )
            }
            .buttonStyle(.plain)
            .libraryListRow()
        }

    }

}


private struct SettingsSortOrderPage: View {
    @Binding var selection: LibrarySettings.SortOrder

    var body: some View {
        SettingsOptionListPage(title: "settings.sortOrder") {
            ForEach(LibrarySettings.SortOrder.allCases, id: \.self) { sortOrder in
                Button {
                    selection = sortOrder
                } label: {
                    SettingsOptionRow(
                        title: sortOrder.localizedTitle,
                        isSelected: selection == sortOrder
                    )
                }
                .buttonStyle(.plain)
                .libraryListRow()

            }
        }
    }
}

private struct SettingsViewModePage: View {
    @Binding var selection: LibrarySettings.ViewMode

    var body: some View {
        SettingsOptionListPage(title: "settings.viewMode") {
            ForEach(LibrarySettings.ViewMode.allCases, id: \.self) { viewMode in
                Button {
                    selection = viewMode
                } label: {
                    SettingsOptionRow(
                        title: viewMode.localizedTitle,
                        isSelected: selection == viewMode
                    )
                }
                .buttonStyle(.plain)
                .libraryListRow()

            }
        }
    }
}

private struct SettingsOptionListPage<Content: View>: View {
    let title: LocalizedStringKey
    private let content: () -> Content

    init(
        title: LocalizedStringKey,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.content = content
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            LibraryCardList(rowCount: 2) { content() }
                .padding(.horizontal, LibraryPageStyle.horizontalInset)
                .padding(.top, LibraryPageStyle.topInset)

        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}


private struct SettingsListRow: View {
    let title: LocalizedStringKey
    let value: LocalizedStringKey

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body)
                .foregroundColor(.primary)

            Spacer(minLength: 16)

            Text(value)
                .font(.body)
                .foregroundColor(.secondary)
                .lineLimit(1)

        }
        .padding(.horizontal, LibraryPageStyle.horizontalInset)
        .frame(maxWidth: .infinity, minHeight: SettingsPageStyle.rowHeight, alignment: .leading)
        .background(LibraryPageStyle.surface)
        .contentShape(Rectangle())
    }
}

private struct SettingsOptionRow: View {
    let title: LocalizedStringKey
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body)
                .foregroundColor(.primary)

            Spacer(minLength: 16)

            if isSelected {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundColor(.accentColor)
            }
        }
        .padding(.horizontal, LibraryPageStyle.horizontalInset)
        .frame(maxWidth: .infinity, minHeight: SettingsPageStyle.rowHeight, alignment: .leading)
        .background(LibraryPageStyle.surface)
        .contentShape(Rectangle())
    }
}

