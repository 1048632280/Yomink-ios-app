import SwiftUI
import UIKit

struct ReaderV2HostView: UIViewControllerRepresentable {
    let book: Book
    let fileStore: AppFileStore
    let repository: any ReaderRepository
    let onClose: () -> Void
    let onStatusBarHiddenChange: (Bool) -> Void

    init(
        book: Book,
        fileStore: AppFileStore,
        repository: any ReaderRepository,
        onClose: @escaping () -> Void,
        onStatusBarHiddenChange: @escaping (Bool) -> Void = { _ in }
    ) {
        self.book = book
        self.fileStore = fileStore
        self.repository = repository
        self.onClose = onClose
        self.onStatusBarHiddenChange = onStatusBarHiddenChange
    }

    func makeUIViewController(context: Context) -> ReaderV2ViewController {
        return ReaderV2ViewController(
            book: book,
            fileStore: fileStore,
            repository: repository,
            onClose: onClose,
            onStatusBarHiddenChange: onStatusBarHiddenChange
        )
    }

    static func dismantleUIViewController(_ controller: ReaderV2ViewController, coordinator: ()) {
        controller.reconcileNavigationRemoval()
        controller.endSession()
    }

    // 宿主以阅读会话为标识，换书会创建新的控制器。
    func updateUIViewController(_ controller: ReaderV2ViewController, context: Context) {}
}
