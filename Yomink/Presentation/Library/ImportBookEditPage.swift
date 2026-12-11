import Foundation
import SwiftUI
import UIKit

/// AppDelegate 在系统确认窗之后打开此页，先异步读取，再展示现有元信息表单。
struct LocalTextImportPage: View {
    @EnvironmentObject private var environment: AppEnvironment
    let sourceURL: URL
    let onImported: () -> Void
    let onOpenExistingBook: (Book) -> Void
    let onClose: () -> Void
    @State private var document: LocalTextDocument?
    @State private var errorMessage: String?

    var body: some View {
        Group {
            if let document, case let .ready(services) = environment.bootstrapState {
                ImportBookEditPage(preview: document.preview, importService: services.importService,
                                   repository: services.libraryRepository, localDocument: document,
                                   onImported: onImported, onOpenExistingBook: onOpenExistingBook)
            } else {
                ZStack {
                    LibraryPageStyle.background.ignoresSafeArea()
                    if let errorMessage {
                        Text(errorMessage).foregroundColor(.secondary).padding(24)
                    } else if case let .failed(message) = environment.bootstrapState {
                        Text(message).foregroundColor(.secondary).padding(24)
                    } else {
                        ProgressView("import.local.loading")
                    }
                }
                .navigationTitle(String(format: NSLocalizedString("import.edit.title", comment: ""), sourceURL.lastPathComponent))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("common.close", action: onClose)
                    }
                }
            }
        }
        .task(id: canLoadDocument) {
            guard canLoadDocument, document == nil, errorMessage == nil else { return }
            do {
                let reading = Task.detached(priority: .userInitiated) {
                    try LocalTextDocument.read(from: sourceURL)
                }
                let loaded = try await withTaskCancellationHandler(operation: {
                    try await reading.value
                }, onCancel: { reading.cancel() })
                try Task.checkCancellation()
                guard canLoadDocument else { return }
                document = loaded
                // 仅在就绪页面接纳结果后清理副本，取消或启动失败不消费来源。
                LocalTextDocument.removeInboxCopy(sourceURL)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = String(format: NSLocalizedString("import.local.readError", comment: ""), error.localizedDescription)
            }
        }
    }

    private var canLoadDocument: Bool {
        if case .ready = environment.bootstrapState { return true }
        return false
    }
}

struct ImportBookEditPage: View {
    let preview: ImportBookPreview
    let localDocument: LocalTextDocument?
    let importService: ImportService
    let repository: any LibraryRepository
    let targetGroupID: UUID?
    let onImported: () -> Void
    let onOpenExistingBook: (Book) -> Void

    @State private var title: String
    @State private var author: String
    @State private var intro: String
    @State private var selectedTagIDs: Set<UUID> = []
    @State private var isImporting = false
    @State private var duplicateBook: Book?
    @State private var errorMessage: String?
    @State private var importTask: Task<Void, Never>?

    init(
        preview: ImportBookPreview,
        importService: ImportService,
        repository: any LibraryRepository,
        targetGroupID: UUID? = nil,
        localDocument: LocalTextDocument? = nil,
        onImported: @escaping () -> Void,
        onOpenExistingBook: @escaping (Book) -> Void
    ) {
        self.preview = preview
        self.localDocument = localDocument
        self.importService = importService
        self.repository = repository
        self.targetGroupID = targetGroupID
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
                .disabled(isImporting)
                .accessibilityIdentifier("import.confirm")
            }
        }
        .alert(item: $duplicateBook) { book in
            Alert(
                title: Text("import.duplicate.title"),
                message: Text("import.duplicate.message"),
                primaryButton: .default(Text("import.duplicate.openExisting")) {
                    isImporting = false
                    onOpenExistingBook(book)
                },
                secondaryButton: .cancel(Text("import.duplicate.cancel")) {
                    isImporting = false
                }
            )
        }
        .alert(
            "import.error.title",
            isPresented: Binding(
                get: { errorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        errorMessage = nil
                    }
                }
            )
        ) {
            Button("common.ok", role: .cancel) {
                errorMessage = nil
            }
        } message: {
            Text(errorMessage ?? "")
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
                NavigationLink {
                    ImportMetadataFieldEditor(
                        title: "import.field.title",
                        text: $title
                    )
                } label: {
                    ImportMetadataRow(
                        title: "import.field.title",
                        value: title
                    )
                }
                .buttonStyle(.plain)
                .libraryGroupedRow()

                NavigationLink {
                    ImportMetadataFieldEditor(
                        title: "import.field.author",
                        text: $author
                    )
                } label: {
                    ImportMetadataRow(
                        title: "import.field.author",
                        value: author
                    )
                }
                .buttonStyle(.plain)
                .libraryGroupedRow()

                NavigationLink {
                    ImportMetadataFieldEditor(
                        title: "import.field.intro",
                        text: $intro
                    )
                } label: {
                    ImportMetadataRow(
                        title: "import.field.intro",
                        value: intro
                    )
                }
                .buttonStyle(.plain)
                .libraryGroupedRow()

                NavigationLink {
                    BookTagPickerPage(
                        repository: repository,
                        selectedTagIDs: $selectedTagIDs
                    )
                } label: {
                    ImportMetadataRow(
                        title: "tags.field.title",
                        value: selectedTagsSummary
                    )
                }
                .buttonStyle(.plain)
                .libraryGroupedRow()
            }
        }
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
        guard !isImporting else {
            return
        }

        isImporting = true
        let tagIDsToApply = selectedTagIDs
        let metadata = ImportBookMetadata(
            title: title,
            author: author,
            intro: intro
        )
        importTask = Task {
            do {
                let result: ImportService.ImportResult
                if let localDocument {
                    result = try await importService.importLocalTextCheckingDuplicate(
                        localDocument, metadata: metadata, tagIDs: tagIDsToApply
                    )
                } else {
                    result = try await importService.importBookCheckingDuplicate(
                        from: preview.sourceURL, metadata: metadata,
                        targetGroupID: targetGroupID, tagIDs: tagIDsToApply
                    )
                }
                switch result {
                case let .duplicate(existingBook):
                    try Task.checkCancellation()
                    isImporting = false
                    duplicateBook = existingBook
                case .imported:
                    try Task.checkCancellation()
                    isImporting = false
                    onImported()
                }
            } catch is CancellationError {
                isImporting = false
            } catch {
                isImporting = false
                errorMessage = error.localizedDescription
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
        guard !selectedTagIDs.isEmpty else {
            return ""
        }

        return String(
            format: NSLocalizedString("tags.selected.count", comment: ""),
            selectedTagIDs.count
        )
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
            .background(LibraryPageStyle.surface)
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(title)
    }
}

/// 观察真实导航移除，字段子页与取消侧滑都不提前结束共享交付。
struct ImportNavigationLifetimeObserver: UIViewControllerRepresentable {
    let onRemoved: () -> Void

    func makeUIViewController(context: Context) -> Controller { Controller(onRemoved: onRemoved) }
    func updateUIViewController(_ controller: Controller, context: Context) {}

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
            guard !didNotify, let navigation, let page,
                  !navigation.viewControllers.contains(where: { $0 === page }) else { return }
            didNotify = true
            onRemoved()
        }
    }
}
