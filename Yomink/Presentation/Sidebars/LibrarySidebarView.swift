import SwiftUI

struct LibrarySidebarView: View {
    let groups: [BookGroup]
    let counts: LibraryCounts
    let selectedScope: LibraryScope
    let settings: LibrarySettings
    let onSelectScope: (LibraryScope) -> Void
    let onSettingsChanged: (LibrarySettings) -> Void
    let onOpenGroupsPage: () -> Void
    let onOpenSettingsPage: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            displayControls

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    groupHeader

                    if counts.favorites > 0 {
                        Button {
                            onSelectScope(.favorites)
                        } label: {
                            SidebarItemRow(
                                verbatimTitle: title(NSLocalizedString("sidebar.favorites", comment: ""), count: counts.favorites),
                                isSelected: selectedScope == .favorites
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        onSelectScope(.ungrouped)
                    } label: {
                        SidebarItemRow(
                            verbatimTitle: title(NSLocalizedString("sidebar.ungrouped", comment: ""), count: counts.ungrouped),
                            isSelected: selectedScope == .ungrouped
                        )
                    }
                    .buttonStyle(.plain)

                    ForEach(groups) { group in
                        Button {
                            onSelectScope(.group(group.id))
                        } label: {
                            SidebarItemRow(
                                verbatimTitle: title(group.name, count: counts.groups[group.id, default: 0]),
                                isSelected: selectedScope == .group(group.id)
                            )
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        onOpenGroupsPage()
                    } label: {
                        SidebarItemRow(
                            localizedTitle: "sidebar.manageGroups"
                        )
                    }
                    .buttonStyle(.plain)
                }
                .padding(.bottom, SidebarStyle.groupHeaderHeight)
            }

            sectionGap

            Button {
                onOpenSettingsPage()
            } label: {
                SidebarItemRow(
                    localizedTitle: "settings.title"
                )
            }
            .buttonStyle(.plain)
        }
        .background(SidebarStyle.background, ignoresSafeAreaEdges: [])
    }

    private var displayControls: some View {
        VStack(spacing: 0) {
            Button {
                toggleSortOrder()
            } label: {
                SidebarItemRow(
                    localizedTitle: sortOrderSidebarTitle
                )
            }
            .buttonStyle(.plain)

            Button {
                toggleViewMode()
            } label: {
                SidebarItemRow(
                    localizedTitle: settings.viewMode.toggleTargetTitle
                )
            }
            .buttonStyle(.plain)
        }
        .background(SidebarStyle.background, ignoresSafeAreaEdges: [])
    }

    private var groupHeader: some View {
        Text("sidebar.groups.section")
            .font(.footnote.weight(.semibold))
            .foregroundColor(SidebarStyle.secondaryText)
            .frame(maxWidth: .infinity, minHeight: SidebarStyle.groupHeaderHeight, alignment: .bottomLeading)
            .padding(.horizontal, 24)
            .padding(.bottom, 6)
            .background(SidebarStyle.background, ignoresSafeAreaEdges: [])
    }

    private var sectionGap: some View {
        SidebarStyle.background
            .frame(height: SidebarStyle.groupHeaderHeight)
    }

    private var sortOrderSidebarTitle: LocalizedStringKey {
        if selectedScope == .favorites,
           settings.sortOrder == .importedAt {
            return "library.sort.favoriteAt"
        }
        return settings.sortOrder.sidebarTitle
    }

    private func title(_ name: String, count: Int) -> String {
        String(format: NSLocalizedString("sidebar.groupWithCount", comment: ""), name, count)
    }

    private func toggleViewMode() {
        var next = settings
        next.viewMode = settings.viewMode == .list ? .grid : .list
        onSettingsChanged(next)
    }

    private func toggleSortOrder() {
        var next = settings
        next.sortOrder = settings.sortOrder == .lastReadAt ? .importedAt : .lastReadAt
        onSettingsChanged(next)
    }
}

struct SidebarItemRow: View {
    private enum Title {
        case localized(LocalizedStringKey)
        case verbatim(String)
    }

    private let title: Title
    let isSelected: Bool

    init(
        localizedTitle: LocalizedStringKey,
        isSelected: Bool = false
    ) {
        self.title = .localized(localizedTitle)
        self.isSelected = isSelected
    }

    init(
        verbatimTitle: String,
        isSelected: Bool = false
    ) {
        self.title = .verbatim(verbatimTitle)
        self.isSelected = isSelected
    }

    var body: some View {
        HStack(spacing: 12) {
            titleText
                .font(.body.weight(.medium))
                .foregroundColor(SidebarStyle.primaryText)
                .lineLimit(1)

            Spacer(minLength: 12)

            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(SidebarStyle.primaryText)
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, minHeight: SidebarStyle.itemHeight, alignment: .leading)
        .background(SidebarStyle.rowBackground, ignoresSafeAreaEdges: [])
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(SidebarStyle.separator)
                .frame(height: 0.5)
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var titleText: some View {
        switch title {
        case let .localized(title):
            Text(title)
        case let .verbatim(title):
            Text(verbatim: title)
        }
    }
}

extension LibrarySettings.SortOrder {
    var localizedTitle: LocalizedStringKey {
        switch self {
        case .importedAt:
            return "library.sort.importedAt"
        case .lastReadAt:
            return "library.sort.lastReadAt"
        }
    }

    var sidebarTitle: LocalizedStringKey {
        switch self {
        case .importedAt:
            return "library.sort.importedAt"
        case .lastReadAt:
            return "library.sort.lastReadAt"
        }
    }
}

extension LibrarySettings.ViewMode {
    var localizedTitle: LocalizedStringKey {
        switch self {
        case .list:
            return "settings.viewMode.list"
        case .grid:
            return "settings.viewMode.grid"
        }
    }

    var toggleTargetTitle: LocalizedStringKey {
        switch self {
        case .list:
            return "settings.viewMode.gridMode"
        case .grid:
            return "settings.viewMode.listMode"
        }
    }
}
