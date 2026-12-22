import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct DocumentPickerPresenter: UIViewControllerRepresentable {
    @Binding fileprivate var isPresented: Bool
    fileprivate let allowedContentTypes: [UTType]
    fileprivate var asCopy = true
    fileprivate let onPresented: () -> Void
    fileprivate let onCompletion: (URL) -> Void

    init(
        isPresented: Binding<Bool>,
        allowedContentTypes: [UTType],
        asCopy: Bool = true,
        onPresented: @escaping () -> Void,
        onCompletion: @escaping (URL) -> Void
    ) {
        self._isPresented = isPresented
        self.allowedContentTypes = allowedContentTypes
        self.asCopy = asCopy
        self.onPresented = onPresented
        self.onCompletion = onCompletion
    }

    func makeUIViewController(context: Context) -> UIViewController {
        UIViewController()
    }

    func updateUIViewController(
        _ uiViewController: UIViewController,
        context: Context
    ) {
        context.coordinator.parent = self

        if isPresented {
            context.coordinator.presentPickerIfNeeded(from: uiViewController)
        } else {
            context.coordinator.dismissPickerIfNeeded()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate, UIAdaptivePresentationControllerDelegate {
        var parent: DocumentPickerPresenter
        private weak var picker: UIDocumentPickerViewController?
        private let readiness = LibraryPresentationReadiness()

        init(parent: DocumentPickerPresenter) {
            self.parent = parent
        }

        func presentPickerIfNeeded(from viewController: UIViewController) {
            guard picker == nil, parent.isPresented else { return }
            guard readiness.canPresent(from: viewController, retry: { [weak self, weak viewController] in
                if let viewController { self?.presentPickerIfNeeded(from: viewController) }
            }) else { return }

            let picker = UIDocumentPickerViewController(
                forOpeningContentTypes: parent.allowedContentTypes,
                asCopy: parent.asCopy
            )
            picker.delegate = self
            picker.presentationController?.delegate = self
            self.picker = picker
            viewController.present(picker, animated: true) { [weak self] in
                self?.parent.onPresented()
            }
        }

        func dismissPickerIfNeeded() {
            readiness.cancel()
            picker?.dismiss(animated: true)
            picker = nil
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController,
            didPickDocumentsAt urls: [URL]
        ) {
            guard picker === controller, parent.isPresented else { return }
            picker = nil
            parent.isPresented = false
            if let url = urls.first { parent.onCompletion(url) }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            guard picker === controller else { return }
            picker = nil
            parent.isPresented = false
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            guard picker === presentationController.presentedViewController else { return }
            picker = nil
            parent.isPresented = false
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

    /// 准备阶段由发起页面取消。交付后由分享面板持有文件，直到系统完成分享。
    @MainActor
    static func prepare(books: [Book], fileStore: AppFileStore,
                        completion: @escaping @MainActor (Result<ExportPayload, Error>) -> Void) -> Task<Void, Never> {
        Task {
            guard !Task.isCancelled else { return }
            do {
                let files = try await BookExportService.prepareExport(for: books, fileStore: fileStore)
                let payload = ExportPayload(urls: files.urls, directoryURL: files.directoryURL)
                guard !Task.isCancelled else { return }
                completion(.success(payload))
            } catch {
                guard !Task.isCancelled else { return }
                completion(.failure(error))
            }
        }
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

struct ActivityPresenter: UIViewControllerRepresentable {
    let payload: ExportPayload

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let viewController = UIActivityViewController(
            activityItems: payload.urls,
            applicationActivities: nil
        )
        viewController.completionWithItemsHandler = { _, _, _, _ in
            payload.cleanup()
        }
        return viewController
    }

    func updateUIViewController(
        _ uiViewController: UIActivityViewController,
        context: Context
    ) {
    }
}

/// 只使用系统公开的弹窗与模态呈现，不手工拼接 Alert 的背景或按钮。
struct LibraryImportAlertPresenter: UIViewControllerRepresentable {
    let presentationID: UUID?
    let progress: ImportBatchProgress?
    let countText: String?
    let statusText: String
    let isCancelling: Bool
    var isPaused = false
    let outcome: LibraryBatchImportOutcome?
    let onCancel: () -> Void
    let onMinimize: () -> Void
    let onDone: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.onReady = { [weak coordinator = context.coordinator, weak controller] in
            guard let controller else { return }
            coordinator?.schedule(from: controller)
        }
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        context.coordinator.parent = self
        context.coordinator.schedule(from: controller)
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: Coordinator) {
        controller.onReady = nil
        coordinator.tearDown()
    }

    final class Controller: UIViewController {
        var onReady: (() -> Void)?
        override func loadView() {
            view = UIView()
            view.backgroundColor = .clear
        }
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            onReady?()
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIAdaptivePresentationControllerDelegate {
        var parent: LibraryImportAlertPresenter
        private var presented: UIViewController?
        private var kind: Kind?
        private var showsDetails = false
        private var lastFileName: String?
        private var isDismissing = false
        private var awaitsActionDismissal = false
        private var dismissedID: UUID?
        private let readiness = LibraryPresentationReadiness()
        private var isScheduled = false
        private var isTornDown = false
        private enum Kind { case progress, summary, details }

        init(parent: LibraryImportAlertPresenter) { self.parent = parent }

        func schedule(from controller: UIViewController) {
            guard !isScheduled, !isTornDown else { return }
            isScheduled = true
            DispatchQueue.main.async { [weak self, weak controller] in
                guard let self else { return }
                self.isScheduled = false
                if let controller { self.synchronize(from: controller) }
            }
        }

        func synchronize(from controller: UIViewController) {
            guard !isTornDown, !isDismissing else { return }
            if awaitsActionDismissal {
                // UIAlertAction 会自动收起弹窗，必须等系统转场结束再展开详情，不能重复 dismiss。
                if let presented, presented.presentingViewController != nil || presented.isBeingDismissed {
                    readiness.afterDismissal(of: presented) { [weak self, weak controller] in
                        if let controller { self?.schedule(from: controller) }
                    }
                    return
                }
                presented = nil
                kind = nil
                awaitsActionDismissal = false
            }
            let isPresented = parent.presentationID != nil && parent.presentationID != dismissedID
            if parent.outcome != nil || (!isPresented && parent.progress == nil) { lastFileName = nil }
            if !isPresented { showsDetails = false }
            let desired: Kind = parent.outcome == nil ? .progress : (showsDetails ? .details : .summary)
            if let presented {
                if presented.isBeingDismissed {
                    readiness.afterDismissal(of: presented) { [weak self, weak controller] in
                        if let controller { self?.schedule(from: controller) }
                    }
                    return
                }
                if presented.isBeingPresented { return }
                if presented.presentingViewController == nil {
                    // 系统可能先收回弹窗再回调按钮；同一次展示不允许自动重建。
                    if presented is UIAlertController { dismissedID = parent.presentationID }
                    self.presented = nil
                    kind = nil
                    return
                }
                if !isPresented || desired != kind {
                    isDismissing = true
                    presented.dismiss(animated: true) { [weak self, weak controller] in
                        guard let self else { return }
                        self.presented = nil
                        self.kind = nil
                        self.isDismissing = false
                        if let controller { self.synchronize(from: controller) }
                    }
                } else if let alert = presented as? UIAlertController {
                    update(alert)
                }
                return
            }
            guard isPresented else { return }
            guard readiness.canPresent(from: controller, retry: { [weak self, weak controller] in
                if let controller { self?.schedule(from: controller) }
            }) else { return }
            let target: UIViewController
            if desired == .details, let outcome = parent.outcome {
                let details = LibraryImportDetailsController(outcome: outcome)
                details.onDone = { [weak self] in self?.parent.onMinimize() }
                let navigation = UINavigationController(rootViewController: details)
                navigation.modalPresentationStyle = .pageSheet
                navigation.sheetPresentationController?.detents = [.large()]
                target = navigation
            } else {
                let alert = UIAlertController(title: nil, message: nil, preferredStyle: .alert)
                // 避免文件选择器收起时继承底层视图的临时变暗状态。
                alert.view.tintAdjustmentMode = .normal
                alert.view.tintColor = UIColor(named: "AccentColor") ?? .systemBlue
                if desired == .progress {
                    let cancel = UIAlertAction(title: NSLocalizedString("common.cancel", comment: ""), style: .cancel) { [weak self, weak controller] _ in
                        if let self, let controller { self.waitForActionDismissal(from: controller) }
                        self?.parent.onCancel()
                        self?.parent.onMinimize()
                    }
                    let minimize = UIAlertAction(title: NSLocalizedString("import.batch.background", comment: ""), style: .default) { [weak self, weak controller] _ in
                        if let self, let controller { self.waitForActionDismissal(from: controller) }
                        self?.parent.onMinimize()
                    }
                    alert.addAction(cancel)
                    alert.addAction(minimize)
                } else if desired == .summary {
                    alert.addAction(UIAlertAction(title: NSLocalizedString("common.done", comment: ""), style: .cancel) { [weak self, weak controller] _ in
                        if let self, let controller { self.waitForActionDismissal(from: controller) }
                        self?.parent.onDone()
                    })
                    if parent.outcome?.hasDetails == true {
                        let details = UIAlertAction(title: NSLocalizedString("import.batch.viewDetails", comment: ""), style: .default) { [weak self, weak controller] _ in
                            guard let self, let controller else { return }
                            self.waitForActionDismissal(from: controller, opensDetails: true)
                            self.showDetails(from: controller)
                        }
                        alert.addAction(details)
                    }
                }
                update(alert)
                target = alert
            }
            presented = target
            kind = desired
            controller.present(target, animated: true) { [weak self, weak controller] in
                if let controller { self?.schedule(from: controller) }
            }
            // UIAlertController 的呈现代理由 UIKit 独占，修改会直接抛异常；只监听详情 sheet 的下拉关闭。
            if let detailsNavigation = target as? UINavigationController {
                detailsNavigation.presentationController?.delegate = self
            }
        }

        func showDetails(from controller: UIViewController) {
            guard parent.outcome != nil else { return }
            showsDetails = true
            schedule(from: controller)
        }

        func waitForActionDismissal(from controller: UIViewController, opensDetails: Bool = false) {
            readiness.cancel()
            dismissedID = opensDetails ? nil : parent.presentationID
            awaitsActionDismissal = true
            schedule(from: controller)
        }

        private func update(_ alert: UIAlertController) {
            // 扫描、导入共用同一按钮和主题色，不依赖文件选择器转场时的继承 tint。
            alert.view.tintColor = UIColor(named: "AccentColor") ?? .systemBlue
            alert.view.tintAdjustmentMode = .normal
            if let outcome = parent.outcome {
                alert.title = outcome.title
                alert.message = outcome.summaryMessage
            } else {
                alert.title = NSLocalizedString("import.batch.alert.title", comment: "")
                if parent.progress?.phase == .scanning { lastFileName = nil }
                if let name = parent.progress?.currentFileName { lastFileName = name }
                var lines: [String] = []
                if parent.progress?.phase != .scanning, let name = lastFileName {
                    lines.append(Self.shortFileName(name))
                }
                if parent.isCancelling || parent.isPaused || parent.progress?.phase == .scanning {
                    lines.append(parent.statusText)
                } else if let count = parent.countText {
                    lines.append(count)
                } else { lines.append(parent.statusText) }
                alert.message = lines.joined(separator: "\n")
                if let cancel = alert.actions.first, cancel.isEnabled == parent.isCancelling {
                    cancel.isEnabled = !parent.isCancelling
                }
            }
        }

        private static func shortFileName(_ name: String) -> String {
            let text = name.components(separatedBy: .newlines).joined(separator: " ")
            // 系统 Alert 无行数接口，按保守的正文宽度预先省略；保留完整字符，不拆分组合字形。
            let font = UIFont.preferredFont(forTextStyle: .body)
            let width: CGFloat = min(220, max(80, UIScreen.main.bounds.width - 80))
            let attributes: [NSAttributedString.Key: Any] = [.font: font]
            guard (text as NSString).size(withAttributes: attributes).width > width else { return text }
            let characters = Array(text)
            var lower = 0
            var upper = characters.count
            while lower < upper {
                let middle = (lower + upper + 1) / 2
                let candidate = String(characters.prefix(middle)) + "…"
                if (candidate as NSString).size(withAttributes: attributes).width <= width { lower = middle }
                else { upper = middle - 1 }
            }
            return String(characters.prefix(lower)) + "…"
        }

        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            presented = nil
            kind = nil
            showsDetails = false
            dismissedID = parent.presentationID
            parent.onMinimize()
        }

        func tearDown() {
            isTornDown = true
            readiness.cancel()
            presented?.dismiss(animated: false)
            presented = nil
        }
    }
}

/// 全部失败文件使用系统表格展示，长名称换行，长列表由系统处理滚动。
final class LibraryImportDetailsController: UITableViewController {
    let outcome: LibraryBatchImportOutcome
    private let failureGroups: [(reason: String, fileNames: [String])]
    var onDone: (() -> Void)?

    init(outcome: LibraryBatchImportOutcome) {
        self.outcome = outcome
        // 按首次出现顺序分组；同一原因只显示一次，组内保留原文件顺序和全部名称。
        var groups: [(reason: String, fileNames: [String])] = []
        var groupIndexes: [String: Int] = [:]
        for failure in outcome.summary.failures {
            let reason = failure.errorDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if let index = groupIndexes[reason] {
                groups[index].fileNames.append(failure.fileName)
            } else {
                groupIndexes[reason] = groups.count
                groups.append((reason, [failure.fileName]))
            }
        }
        if !outcome.summary.scanFailures.isEmpty {
            let title = String(format: NSLocalizedString("import.batch.scanFailures", comment: ""), outcome.summary.scanFailures.count)
            groups.append((title, outcome.summary.scanFailures.map { "\($0.fileName)\n\($0.errorDescription)" }))
        }
        failureGroups = groups
        super.init(style: .insetGrouped)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = NSLocalizedString("import.batch.detailsTitle", comment: "")
        navigationItem.rightBarButtonItem = UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(done))
        tableView.allowsSelection = false
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 60
        tableView.accessibilityIdentifier = "batch-import-failures"
    }

    override func numberOfSections(in tableView: UITableView) -> Int { 1 + max(failureGroups.count, 1) }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        section == 0 || failureGroups.isEmpty ? 1 : failureGroups[section - 1].fileNames.count
    }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard section > 0 else { return nil }
        guard !failureGroups.isEmpty, !failureGroups[section - 1].reason.isEmpty else {
            return NSLocalizedString("import.batch.result.failures", comment: "")
        }
        return failureGroups[section - 1].reason
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "detail") ?? UITableViewCell(style: .default, reuseIdentifier: "detail")
        var content = cell.defaultContentConfiguration()
        if indexPath.section == 0 { content.text = outcome.summaryMessage }
        else if !failureGroups.isEmpty { content.text = failureGroups[indexPath.section - 1].fileNames[indexPath.row] }
        else { content.text = NSLocalizedString("import.batch.noFailures", comment: "") }
        content.textProperties.numberOfLines = 0
        cell.contentConfiguration = content
        return cell
    }
    @objc private func done() { onDone?() }
}
