import Foundation
import SwiftUI
import UIKit

enum LibraryPageStyle {
    static let background = Color(uiColor: .systemGray6)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let horizontalInset: CGFloat = 16
    static let topInset: CGFloat = 20
    static let cardInset: CGFloat = 14
    static let cardRadius: CGFloat = 8
    static let rowHeight: CGFloat = 50
    static let rowSpacing: CGFloat = 12
}

extension View {
    func libraryCardStyle() -> some View {
        padding(LibraryPageStyle.cardInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(LibraryPageStyle.surface)
            .clipShape(RoundedRectangle(cornerRadius: LibraryPageStyle.cardRadius, style: .continuous))
    }

    func libraryGroupedRow() -> some View {
        listRowBackground(LibraryPageStyle.surface)
            .listRowSeparatorTint(Color(uiColor: .separator))
    }

    func libraryListRow() -> some View {
        listRowInsets(EdgeInsets())
            .listRowBackground(LibraryPageStyle.surface)
            .listRowSeparatorTint(Color(uiColor: .separator))
    }
}

/// 原生列表负责复用和滚动，内容行沿用现有的封面、文字和留白。
struct LibraryPlainList<Content: View>: View {
    @ScaledMetric(relativeTo: .body) private var rowHeight = LibraryPageStyle.rowHeight
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        List { content }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, rowHeight)
            .background(LibraryPageStyle.background)
    }
}

/// 分组卡片的高度、圆角和末行边界由系统 Section 统一管理。
struct LibraryGroupedList<Content: View>: View {
    private let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        List { content }
            .listStyle(.insetGrouped)
            .background(LibraryPageStyle.background)
    }
}

struct LibraryTextPrompt: UIViewControllerRepresentable {
    let titleKey: String
    let messageKey: String
    @Binding var text: String
    let placeholder: String
    let confirmAction: () -> Void
    let cancelAction: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.onAppear = { [weak coordinator = context.coordinator, weak controller] in
            if let controller { coordinator?.present(from: controller) }
        }
        return controller
    }
    func updateUIViewController(_ controller: Controller, context: Context) {
        context.coordinator.parent = self
        if controller.viewIfLoaded?.window != nil { context.coordinator.present(from: controller) }
    }
    static func dismantleUIViewController(_ controller: Controller, coordinator: Coordinator) {
        coordinator.tearDown()
    }

    final class Controller: UIViewController {
        var onAppear: (() -> Void)?
        override func viewDidLoad() { super.viewDidLoad(); view.backgroundColor = .clear }
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); onAppear?() }
    }
    final class Coordinator: NSObject {
        var parent: LibraryTextPrompt
        private var didPresent = false
        private var isTornDown = false
        private var isRetryScheduled = false
        private weak var presentedAlert: UIAlertController?
        private weak var confirmButton: UIAlertAction?
        init(parent: LibraryTextPrompt) { self.parent = parent }
        func present(from controller: UIViewController) {
            guard !didPresent, !isTornDown else { return }
            guard controller.viewIfLoaded?.window != nil, controller.transitionCoordinator == nil else {
                retryPresentation(from: controller)
                return
            }
            var ancestor: UIViewController? = controller
            while let current = ancestor {
                guard current.presentedViewController == nil, !current.isBeingDismissed else {
                    retryPresentation(from: controller)
                    return
                }
                ancestor = current.parent
            }
            didPresent = true
            let alert = UIAlertController(
                title: NSLocalizedString(parent.titleKey, comment: ""),
                message: NSLocalizedString(parent.messageKey, comment: ""), preferredStyle: .alert
            )
            alert.addTextField { field in
                field.text = self.parent.text
                field.placeholder = self.parent.placeholder
                field.autocapitalizationType = .none
                field.autocorrectionType = .no
                field.addTarget(self, action: #selector(self.textChanged(_:)), for: .editingChanged)
            }
            alert.addAction(UIAlertAction(title: NSLocalizedString("common.cancel", comment: ""), style: .cancel) { [weak self] _ in
                self?.parent.cancelAction()
            })
            let confirm = UIAlertAction(title: NSLocalizedString("common.save", comment: ""), style: .default) { [weak self] _ in
                self?.confirm()
            }
            confirm.isEnabled = !parent.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            confirmButton = confirm
            alert.addAction(confirm)
            presentedAlert = alert
            controller.present(alert, animated: true)
        }
        private func retryPresentation(from controller: UIViewController) {
            guard !isRetryScheduled, !isTornDown else { return }
            isRetryScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak controller] in
                guard let self else { return }
                self.isRetryScheduled = false
                if let controller { self.present(from: controller) }
            }
        }
        func tearDown() {
            isTornDown = true
            presentedAlert?.dismiss(animated: false)
        }
        func confirm() {
            // 关闭弹窗由 UIKit 负责，保存与清理不依赖二次 dismiss 的完成回调。
            let request = parent
            DispatchQueue.main.async {
                request.confirmAction()
                request.cancelAction()
            }
        }
        @objc private func textChanged(_ field: UITextField) {
            parent.text = field.text ?? ""
            confirmButton?.isEnabled = !parent.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

struct LibrarySelectionSheet<Content: View>: UIViewControllerRepresentable {
    @Binding var isPresented: Bool
    let content: Content
    init(isPresented: Binding<Bool>, @ViewBuilder content: () -> Content) {
        _isPresented = isPresented
        self.content = content()
    }
    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }
    func makeUIViewController(context: Context) -> LibraryTextPrompt.Controller {
        let controller = LibraryTextPrompt.Controller()
        controller.onAppear = { [weak coordinator = context.coordinator, weak controller] in
            if let controller { coordinator?.update(from: controller) }
        }
        return controller
    }
    func updateUIViewController(_ controller: LibraryTextPrompt.Controller, context: Context) {
        context.coordinator.parent = self
        if controller.viewIfLoaded?.window != nil { context.coordinator.update(from: controller) }
    }
    static func dismantleUIViewController(_ controller: LibraryTextPrompt.Controller, coordinator: Coordinator) {
        coordinator.stop(from: controller)
    }
    final class Coordinator: NSObject, UIAdaptivePresentationControllerDelegate {
        var parent: LibrarySelectionSheet
        private weak var hosting: UIHostingController<Content>?
        private var isPresenting = false
        private var isDismissing = false
        private var isActive = true
        init(parent: LibrarySelectionSheet) { self.parent = parent }
        func update(from controller: UIViewController) {
            guard isActive, controller.viewIfLoaded?.window != nil else { return }
            if let hosting {
                hosting.rootView = parent.content
                guard !parent.isPresented, !isPresenting, !isDismissing else { return }
                isDismissing = true
                hosting.dismiss(animated: true) { [weak self, weak controller] in
                    guard let self, self.isActive, self.hosting === hosting else { return }
                    self.hosting = nil
                    self.isDismissing = false
                    // 动画期间可能收到重新打开的意图，完成后按最新绑定再协调。
                    if let controller { self.update(from: controller) }
                }
                return
            }
            guard parent.isPresented, controller.presentedViewController == nil else { return }
            let hosting = UIHostingController(rootView: parent.content)
            hosting.modalPresentationStyle = .pageSheet
            hosting.view.backgroundColor = .secondarySystemGroupedBackground
            if let sheet = hosting.sheetPresentationController {
                sheet.detents = [.medium(), .large()]
                sheet.prefersGrabberVisible = true
                sheet.preferredCornerRadius = 16
            }
            hosting.presentationController?.delegate = self
            self.hosting = hosting
            isPresenting = true
            controller.present(hosting, animated: true) { [weak self, weak controller] in
                guard let self, self.isActive, self.hosting === hosting else { return }
                self.isPresenting = false
                if let controller { self.update(from: controller) }
            }
        }
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            guard isActive, !isDismissing, hosting === presentationController.presentedViewController else { return }
            hosting = nil
            isPresenting = false
            parent.isPresented = false
        }
        func stop(from controller: UIViewController) {
            isActive = false
            hosting = nil
            controller.presentedViewController?.dismiss(animated: false)
        }
    }
}

enum DedicatedPageStyle {

    static var separator: some View {
        Rectangle()
            .fill(Color(.systemGray4))
            .frame(height: 0.5)
    }
}

extension String {
    var dedicatedFirstBookCoverCharacter: Character? {
        trimmingCharacters(in: .whitespacesAndNewlines)
            .first { character in
                character.unicodeScalars.contains { scalar in
                    CharacterSet.letters.contains(scalar)
                }
            }
    }
}


enum SettingsPageStyle {
    static var separator: some View {
        Rectangle()
            .fill(Color(.systemGray4))
            .frame(height: 0.5)
            .padding(.leading, 16)
    }
}
