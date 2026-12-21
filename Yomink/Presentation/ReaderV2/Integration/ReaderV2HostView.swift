import SwiftUI
import UIKit

struct ReaderV2HostView: UIViewControllerRepresentable {
    @Environment(\.bookCoverMode) private var coverMode
    let statistics: ReadingStatisticsStore?
    let book: Book
    let fileStore: AppFileStore
    let repository: any ReaderRepository
    let onClose: () -> Void
    let onStatusBarHiddenChange: (Bool) -> Void

    init(
        book: Book,
        fileStore: AppFileStore,
        repository: any ReaderRepository,
        statistics: ReadingStatisticsStore? = nil,
        onClose: @escaping () -> Void,
        onStatusBarHiddenChange: @escaping (Bool) -> Void = { _ in }
    ) {
        self.statistics = statistics
        self.book = book
        self.fileStore = fileStore
        self.repository = repository
        self.onClose = onClose
        self.onStatusBarHiddenChange = onStatusBarHiddenChange
    }

    func makeUIViewController(context: Context) -> ReaderV2ViewController {
        let controller = ReaderV2ViewController(
            book: book,
            fileStore: fileStore,
            repository: repository,
            onClose: onClose,
            onStatusBarHiddenChange: onStatusBarHiddenChange
        )
        controller.coverMode = coverMode
        controller.setStatisticsStore(statistics)
        return controller
    }

    static func dismantleUIViewController(_ controller: ReaderV2ViewController, coordinator: ()) {
        controller.reconcileNavigationRemoval()
        controller.endSession()
    }

    // 宿主以阅读会话为标识，换书会创建新的控制器。
    func updateUIViewController(_ controller: ReaderV2ViewController, context: Context) {
        controller.coverMode = coverMode
        controller.setStatisticsStore(statistics)
    }
}
