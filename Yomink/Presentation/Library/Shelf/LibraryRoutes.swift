import Foundation

enum LibraryRoute: Hashable {
    case groups
    case history
    case statistics
    case randomPicker
    case tags
    case search
    case settings
    case importBook
}

enum LibrarySheet: Identifiable {
    case export(ExportPayload)
    case favoriteDetail(Book)

    var id: String {
        switch self {
        case let .export(payload): return "export-" + payload.id.uuidString
        case let .favoriteDetail(book): return "favorite-" + book.id.uuidString
        }
    }
}

/// 导出文件跟随分享会话存活，尚未呈现就被取消时也会释放临时目录。
final class ExportPayload: Identifiable {
    let id = UUID()
    let urls: [URL]
    let directoryURL: URL
    private var needsCleanup = true

    init(urls: [URL], directoryURL: URL) {
        self.urls = urls
        self.directoryURL = directoryURL
    }

    func cleanup() {
        guard needsCleanup else { return }
        needsCleanup = false
        BookExportService.scheduleCleanup(of: directoryURL)
    }

    deinit {
        if needsCleanup { BookExportService.scheduleCleanup(of: directoryURL) }
    }
}

struct PendingBookDeletion: Identifiable {
    let id = UUID()
    let ids: Set<UUID>
    let revision: Int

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
    let preview: ImportBookPreview
    let onImported: () -> Void
    let onOpenExistingBook: (Book) -> Void
    let onRemoved: () -> Void
}
