import Foundation

enum LibraryRoute: Hashable {
    case groups
    case history
    case randomPicker
    case tags
    case search
    case settings
    case importBook
}

struct ExportPayload: Identifiable, Equatable {
    let id = UUID()
    let urls: [URL]
    let directoryURL: URL
}

struct PendingBookDeletion: Identifiable {
    let id: String
    let ids: Set<UUID>

    init(ids: Set<UUID>) {
        self.ids = ids
        self.id = ids.map(\.uuidString).sorted().joined(separator: "-")
    }

    var message: String {
        if ids.count <= 1 {
            return NSLocalizedString("library.delete.confirm.single.message", comment: "")
        }
        return String(
            format: NSLocalizedString("library.delete.confirm.multiple.message", comment: ""),
            ids.count
        )
    }
}


/// 外部文件仅交付给书架现有导航栈，元信息表单与内部导入共用。
struct LocalTextImportRoute: Identifiable {
    let id = UUID()
    let sourceURL: URL
    let onImported: () -> Void
    let onOpenExistingBook: (Book) -> Void
    let onClose: () -> Void
    let onRemoved: () -> Void
}
