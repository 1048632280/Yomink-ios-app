import Foundation
import SwiftUI
import UIKit

struct ImportBookEditPage: View {
    let preview: ImportBookPreview
    let importService: ImportService
    let repository: any BookDetailsRepository
    let targetGroupID: UUID?
    let onCommitted: () -> Void
    let onImported: () -> Void
    let onOpenExistingBook: (Book) -> Void

    @State private var title: String
    @State private var author: String
    @State private var intro: String
    @StateObject private var tagSelection = BookTagSelection()
    @State private var isImporting = false
    @State private var activeAlert: ImportEditAlert?
    @State private var activeField: ImportField?
    @State private var importTask: Task<Void, Never>?

    init(
        preview: ImportBookPreview,
        importService: ImportService,
        repository: any BookDetailsRepository,
        targetGroupID: UUID? = nil,
        onCommitted: @escaping () -> Void,
        onImported: @escaping () -> Void,
        onOpenExistingBook: @escaping (Book) -> Void
    ) {
        self.preview = preview
        self.importService = importService
        self.repository = repository
        self.targetGroupID = targetGroupID
        self.onCommitted = onCommitted
        self.onImported = onImported
        self.onOpenExistingBook = onOpenExistingBook
        _title = State(initialValue: preview.title)
        _author = State(initialValue: preview.author ?? "")
        _intro = State(initialValue: preview.intro ?? "")
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            metadataRows

            if isImporting {
                importingOverlay
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle(navigationTitle)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("import.action") {
                    startImport()
                }
                .disabled(isImporting || tagSelection.isSaving)
            }
        }
        .onChange(of: tagSelection.errorMessage) { message in
            guard activeField != .tags, let message else { return }
            tagSelection.errorMessage = nil
            activeAlert = .error(message)
        }
        .alert(item: $activeAlert) { alert in
            switch alert {
            case let .existing(book, restored):
                return Alert(title: restored ? Text("import.restored.title") : Text("import.duplicate.title"),
                    message: restored ? Text("import.restored.message") : Text("import.duplicate.message"),
                    primaryButton: .default(Text("import.duplicate.openExisting")) { onOpenExistingBook(book) },
                    secondaryButton: .cancel(restored ? Text("common.done") : Text("import.duplicate.cancel")) {
                        if restored { onImported() }
                    })
            case let .error(message):
                return Alert(title: Text("import.error.title"), message: Text(verbatim: message),
                    dismissButton: .default(Text("common.ok")))
            }
        }
        .onDisappear {
            cancelImportTask()
        }
    }

    private var navigationTitle: String {
        String(
            format: NSLocalizedString("import.edit.title", comment: ""),
            preview.fileName
        )
    }

    private var metadataRows: some View {
        LibraryGroupedList {
            Section {
                metadataButton(.title, title: "import.field.title", value: title)
                metadataButton(.author, title: "import.field.author", value: author)
                metadataButton(.intro, title: "import.field.intro", value: intro)
                metadataButton(.tags, title: "tags.field.title", value: selectedTagsSummary)
                    .disabled(tagSelection.isSaving)
            }
        }
        .background {
            NavigationLink(tag: ImportField.title, selection: $activeField) {
                ImportMetadataFieldEditor(title: "import.field.title", text: $title)
            } label: { EmptyView() }
            NavigationLink(tag: ImportField.author, selection: $activeField) {
                ImportMetadataFieldEditor(title: "import.field.author", text: $author)
            } label: { EmptyView() }
            NavigationLink(tag: ImportField.intro, selection: $activeField) {
                ImportMetadataFieldEditor(title: "import.field.intro", text: $intro)
            } label: { EmptyView() }
            NavigationLink(tag: ImportField.tags, selection: $activeField) {
                BookTagPickerPage(repository: repository, selection: tagSelection)
            } label: { EmptyView() }
        }
    }

    private func metadataButton(_ field: ImportField, title: LocalizedStringKey, value: String) -> some View {
        Button { activeField = field } label: {
            HStack {
                ImportMetadataRow(title: title, value: value)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundColor(Color(uiColor: .tertiaryLabel))
            }
        }
        .buttonStyle(.plain)
        .libraryGroupedRow()
    }

    private var importingOverlay: some View {
        ZStack {
            Color.black.opacity(0.16)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                ProgressView()
                Text("import.progress.message")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .padding(20)
            .background(.regularMaterial)
            .cornerRadius(8)
        }
    }

    private func startImport() {
        guard !isImporting, let tagIDsToApply = tagSelection.submissionIDs else {
            return
        }

        isImporting = true
        let metadata = ImportBookMetadata(
            title: title,
            author: author,
            intro: intro
        )
        importTask = Task {
            do {
                let result = try await importService.importBookCheckingDuplicate(
                    from: preview.sourceURL, metadata: metadata,
                    targetGroupID: targetGroupID, tagIDs: tagIDsToApply
                )
                switch result {
                case let .duplicate(existingBook):
                    try Task.checkCancellation()
                    isImporting = false
                    activeAlert = .existing(existingBook, restored: false)
                case let .restored(book):
                    onCommitted()
                    try Task.checkCancellation()
                    isImporting = false
                    activeAlert = .existing(book, restored: true)
                case .imported:
                    // 事务已经落库。即使页面刚离场，书架也应收到提交事件，只有导航需要检查取消。
                    onCommitted()
                    try Task.checkCancellation()
                    isImporting = false
                    onImported()
                }
            } catch is CancellationError {
                isImporting = false
            } catch {
                guard !Task.isCancelled else { return }
                isImporting = false
                activeAlert = .error(error.localizedDescription)
            }
            importTask = nil
        }
    }

    private func cancelImportTask() {
        importTask?.cancel()
        importTask = nil
        isImporting = false
    }

    private var selectedTagsSummary: String {
        guard !tagSelection.ids.isEmpty else {
            return ""
        }

        return String(
            format: NSLocalizedString("tags.selected.count", comment: ""),
            tagSelection.ids.count
        )
    }
}

private enum ImportField: Hashable { case title, author, intro, tags }

private enum ImportEditAlert: Identifiable {
    case existing(Book, restored: Bool)
    case error(String)
    var id: String {
        switch self {
        case let .existing(book, restored): return (restored ? "restored-" : "duplicate-") + book.id.uuidString
        case let .error(message): return "error-" + message
        }
    }
}

private struct ImportMetadataRow: View {
    let title: LocalizedStringKey
    let value: String

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body)
                .foregroundColor(.primary)

            Spacer(minLength: 16)

            if !trimmedValue.isEmpty {
                Text(verbatim: trimmedValue)
                    .font(.body)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var trimmedValue: String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct ImportMetadataFieldEditor: View {
    let title: LocalizedStringKey
    @Binding var text: String

    var body: some View {
        TextEditor(text: $text)
            .font(.body)
            .foregroundColor(.primary)
            .padding(.horizontal, 8)
            .padding(.top, 20)
            .background(Color(uiColor: .systemBackground))
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(title)
    }
}

/// 观察真实导航移除，字段子页与取消侧滑都不提前结束共享交付。
struct ImportNavigationLifetimeObserver: UIViewControllerRepresentable {
    let onRemoved: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(onRemoved: onRemoved) }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.notifyIfRemoved()
    }

    final class Controller: UIViewController {
        private let onRemoved: () -> Void
        private weak var page: UIViewController?
        private weak var navigation: UINavigationController?
        private var didNotify = false

        init(onRemoved: @escaping () -> Void) {
            self.onRemoved = onRemoved
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            navigation = navigationController
            var ancestor = parent
            while let current = ancestor, !(current.parent is UINavigationController) { ancestor = current.parent }
            page = ancestor
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            notifyIfRemoved()
        }

        func notifyIfRemoved() {
            guard !didNotify, let navigation else { return }
            if let page, navigation.viewControllers.contains(where: { $0 === page }) { return }
            if let transition = navigation.transitionCoordinator,
               transition.animate(alongsideTransition: nil, completion: { [self] context in
                   guard !context.isCancelled else { return }
                   DispatchQueue.main.async { self.notifyIfRemoved() }
               }) { return }
            didNotify = true
            onRemoved()
        }
    }
}
