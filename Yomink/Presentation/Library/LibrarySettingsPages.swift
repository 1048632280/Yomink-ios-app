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

            LibraryGroupedList {
                Section { settingsSection }
            }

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
            .libraryGroupedRow()

            NavigationLink {
                SettingsViewModePage(selection: $settings.viewMode)
            } label: {
                SettingsListRow(
                    title: "settings.viewMode",
                    value: settings.viewMode.localizedTitle
                )
            }
            .buttonStyle(.plain)
            .libraryGroupedRow()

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
            .libraryGroupedRow()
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
                .libraryGroupedRow()

            }
        }
    }
}

struct SettingsViewModePage: View {
    @Binding var selection: LibrarySettings.ViewMode

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 16) {
                ForEach(LibrarySettings.ViewMode.allCases, id: \.self) { mode in
                    Button {
                        selection = mode
                    } label: {
                        VStack(spacing: 14) {
                            SettingsViewModeThumbnail(mode: mode, isSelected: selection == mode)
                            HStack(spacing: 8) {
                                Image(systemName: selection == mode ? "checkmark.circle.fill" : "circle")
                                    .foregroundColor(selection == mode ? .accentColor : Color(uiColor: .tertiaryLabel))
                                Text(mode.localizedTitle)
                                    .foregroundColor(selection == mode ? .accentColor : .primary)
                                    .fontWeight(selection == mode ? .semibold : .regular)
                            }
                            .font(.body)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: 220)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(mode.localizedTitle))
                    .accessibilityAddTraits(selection == mode ? .isSelected : [])
                    .accessibilityIdentifier("settings.viewMode.\(mode.rawValue)")
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.top, 30)
            .padding(.bottom, 24)
        }
        .background(LibraryPageStyle.background.ignoresSafeArea())
        .navigationTitle("settings.viewMode")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 只用封面矩形和横线示意布局，不加载真实书籍或进度。
private struct SettingsViewModeThumbnail: View {
    let mode: LibrarySettings.ViewMode
    let isSelected: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(LibraryPageStyle.surface)
            .aspectRatio(3.0 / 4.0, contentMode: .fit)
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(Color.accentColor.opacity(0.05))
                }
            }
            .overlay {
                if mode == .list {
                    VStack(spacing: 14) {
                        ForEach(0..<3, id: \.self) { _ in
                            HStack(spacing: 9) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color(uiColor: .systemGray3))
                                    .frame(width: 24, height: 32)
                                VStack(alignment: .leading, spacing: 6) {
                                    Capsule().fill(Color(uiColor: .systemGray3)).frame(height: 4)
                                    Capsule().fill(Color(uiColor: .systemGray4)).frame(height: 4)
                                        .padding(.trailing, 14)
                                }
                            }
                        }
                    }
                    .padding(16)
                } else {
                    VStack(spacing: 9) {
                        ForEach(0..<3, id: \.self) { _ in
                            HStack(spacing: 9) {
                                ForEach(0..<3, id: \.self) { _ in
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Color(uiColor: .systemGray3))
                                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
                                }
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor : Color(uiColor: .systemGray4), lineWidth: 2)
            }
            .accessibilityHidden(true)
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

            LibraryGroupedList {
                Section { content() }
            }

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
        .frame(maxWidth: .infinity, alignment: .leading)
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
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

