import SwiftUI

struct AddBookSidebarView: View {
    let isFolderImportEnabled: Bool
    let onImportFromFile: () -> Void
    let onImportFromFolder: () -> Void
    let onOpenTagsPage: () -> Void
    let onOpenHistoryPage: () -> Void
    let onOpenStatisticsPage: () -> Void
    let onOpenRandomPickerPage: () -> Void

    init(
        isFolderImportEnabled: Bool = true,
        onImportFromFile: @escaping () -> Void = {},
        onImportFromFolder: @escaping () -> Void = {},
        onOpenTagsPage: @escaping () -> Void = {},
        onOpenHistoryPage: @escaping () -> Void = {},
        onOpenStatisticsPage: @escaping () -> Void = {},
        onOpenRandomPickerPage: @escaping () -> Void = {}
    ) {
        self.isFolderImportEnabled = isFolderImportEnabled
        self.onImportFromFile = onImportFromFile
        self.onImportFromFolder = onImportFromFolder
        self.onOpenTagsPage = onOpenTagsPage
        self.onOpenHistoryPage = onOpenHistoryPage
        self.onOpenStatisticsPage = onOpenStatisticsPage
        self.onOpenRandomPickerPage = onOpenRandomPickerPage
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Button {
                    onImportFromFile()
                } label: {
                    SidebarItemRow(localizedTitle: "add.import.file")
                }
                .buttonStyle(.plain)

                Button {
                    onImportFromFolder()
                } label: {
                    SidebarItemRow(localizedTitle: "add.import.folder")
                }
                .buttonStyle(.plain)
                .disabled(!isFolderImportEnabled)

                Button {
                    onOpenTagsPage()
                } label: {
                    SidebarItemRow(localizedTitle: "tags.page.title")
                }
                .buttonStyle(.plain)

                Button {
                    onOpenHistoryPage()
                } label: {
                    SidebarItemRow(localizedTitle: "add.reading.history")
                }
                .buttonStyle(.plain)

                Button {
                    onOpenStatisticsPage()
                } label: {
                    SidebarItemRow(localizedTitle: "statistics.title")
                }
                .buttonStyle(.plain)

                Button {
                    onOpenRandomPickerPage()
                } label: {
                    SidebarItemRow(localizedTitle: "randomPicker.title")
                }
                .buttonStyle(.plain)
            }
            .padding(.bottom, SidebarStyle.groupHeaderHeight)
        }
        .background(SidebarStyle.background)
    }
}
