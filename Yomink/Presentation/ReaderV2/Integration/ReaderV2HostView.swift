import SwiftUI
import UIKit

struct ReaderV2HostView: UIViewControllerRepresentable {
    var book: Book
    let fileStore: AppFileStore
    let repository: any LibraryRepository
    let onClose: () -> Void
    let onStatusBarHiddenChange: (Bool) -> Void

    init(
        book: Book,
        fileStore: AppFileStore,
        repository: any LibraryRepository,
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
            onStatusBarHiddenChange: { isHidden in
                onStatusBarHiddenChange(isHidden)
            }
        )
    }

    static func dismantleUIViewController(_ controller: ReaderV2ViewController, coordinator: ()) {
        controller.reconcileNavigationRemoval()
    }

    func updateUIViewController(
        _ uiViewController: ReaderV2ViewController,
        context: Context
    ) {
        uiViewController.update(book: book)
    }
}
