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

/// 短卡片按内容收缩，长卡片仍由系统列表滚动，避免空白行面板铺满屏幕。
struct LibraryCardList<Content: View>: View {
    let rowCount: Int
    @ScaledMetric(relativeTo: .body) private var rowHeight = LibraryPageStyle.rowHeight
    private let content: Content
    init(rowCount: Int, @ViewBuilder content: () -> Content) {
        self.rowCount = rowCount
        self.content = content()
    }
    var body: some View {
        GeometryReader { proxy in
            LibraryPlainList { content }
                .frame(height: min(CGFloat(max(rowCount, 1)) * rowHeight, max(proxy.size.height, 0)))
                .clipShape(RoundedRectangle(cornerRadius: LibraryPageStyle.cardRadius, style: .continuous))
        }
    }
}

struct BackTextButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                Text("common.back")
            }
        }
        .accessibilityLabel(Text("common.back"))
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
        controller.presentedViewController?.dismiss(animated: false)
    }

    final class Controller: UIViewController {
        var onAppear: (() -> Void)?
        override func viewDidLoad() { super.viewDidLoad(); view.backgroundColor = .clear }
        override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); onAppear?() }
    }
    final class Coordinator: NSObject {
        var parent: LibraryTextPrompt
        private var didPresent = false
        private weak var confirmButton: UIAlertAction?
        init(parent: LibraryTextPrompt) { self.parent = parent }
        func present(from controller: UIViewController) {
            guard !didPresent, controller.presentedViewController == nil else { return }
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
                guard let self else { return }
                self.parent.confirmAction()
                self.parent.cancelAction()
            }
            confirm.isEnabled = !parent.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            confirmButton = confirm
            alert.addAction(confirm)
            controller.present(alert, animated: true)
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
        controller.presentedViewController?.dismiss(animated: false)
    }
    final class Coordinator: NSObject, UIAdaptivePresentationControllerDelegate {
        var parent: LibrarySelectionSheet
        private weak var hosting: UIHostingController<Content>?
        init(parent: LibrarySelectionSheet) { self.parent = parent }
        func update(from controller: UIViewController) {
            if let hosting {
                hosting.rootView = parent.content
                if !parent.isPresented {
                    hosting.dismiss(animated: true)
                    self.hosting = nil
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
            controller.present(hosting, animated: true)
        }
        func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
            hosting = nil
            parent.isPresented = false
        }
    }
}

struct InteractivePopGestureRestorer: UIViewControllerRepresentable {
    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.onMoveToNavigationController = { navigationController in
            context.coordinator.restoreGesture(on: navigationController)
        }
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.onMoveToNavigationController = { navigationController in
            context.coordinator.restoreGesture(on: navigationController)
        }
        DispatchQueue.main.async {
            context.coordinator.restoreGesture(on: controller.navigationController)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        private weak var navigationController: UINavigationController?

        func restoreGesture(on navigationController: UINavigationController?) {
            guard let navigationController,
                  let gesture = navigationController.interactivePopGestureRecognizer
            else {
                return
            }

            self.navigationController = navigationController
            gesture.delegate = self
            gesture.isEnabled = true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            (navigationController?.viewControllers.count ?? 0) > 1
        }
    }

    final class Controller: UIViewController {
        var onMoveToNavigationController: ((UINavigationController?) -> Void)?

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
        }

        override func didMove(toParent parent: UIViewController?) {
            super.didMove(toParent: parent)
            onMoveToNavigationController?(navigationController)
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            onMoveToNavigationController?(navigationController)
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
    static let rowHeight: CGFloat = LibraryPageStyle.rowHeight

    static var separator: some View {
        Rectangle()
            .fill(Color(.systemGray4))
            .frame(height: 0.5)
            .padding(.leading, 16)
    }
}
