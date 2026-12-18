import XCTest
import Combine
import CoreText
import UIKit
import SwiftUI
import UniformTypeIdentifiers
@testable import Yomink


struct NativeLibraryReturnTestPage: View {
    @ObservedObject var state: LibraryDrawerNavigationTestState
    let screen: AnyView

    var body: some View {
        LibraryNavigationContainer(drawerOffset: 0, opensFromLeft: false, onRootCovered: {}, onNavigationBarHeightChange: { _ in }) { _ in
            Text("书架").navigationTitle("Yomink")
        } destinations: {
            NavigationLink(isActive: $state.isActive) { screen } label: { EmptyView() }
                .hidden().frame(width: 0, height: 0)
        }
    }
}

final class LibraryDrawerNavigationTestState: ObservableObject {
    @Published var isActive = false
    @Published var drawerIsOpen = true
    @Published var navigationBarHeight: CGFloat = 0
    var coveredCount = 0
}

@MainActor
final class ReaderAuxiliaryReturnTestDriver: NSObject, UINavigationControllerDelegate, UIViewControllerAnimatedTransitioning {
    var interaction: UIPercentDrivenInteractiveTransition?
    weak var previousDelegate: UINavigationControllerDelegate?

    func navigationController(_ navigationController: UINavigationController, willShow viewController: UIViewController, animated: Bool) {
        previousDelegate?.navigationController?(navigationController, willShow: viewController, animated: animated)
    }

    func navigationController(_ navigationController: UINavigationController, didShow viewController: UIViewController, animated: Bool) {
        previousDelegate?.navigationController?(navigationController, didShow: viewController, animated: animated)
    }

    func navigationController(_ navigationController: UINavigationController,
                              animationControllerFor operation: UINavigationController.Operation,
                              from fromVC: UIViewController, to toVC: UIViewController) -> UIViewControllerAnimatedTransitioning? {
        operation == .pop ? self : nil
    }

    func navigationController(_ navigationController: UINavigationController,
                              interactionControllerFor animationController: UIViewControllerAnimatedTransitioning) -> UIViewControllerInteractiveTransitioning? {
        interaction
    }

    func transitionDuration(using transitionContext: UIViewControllerContextTransitioning?) -> TimeInterval { 0.2 }

    func animateTransition(using context: UIViewControllerContextTransitioning) {
        guard let source = context.viewController(forKey: .from), let destination = context.viewController(forKey: .to) else {
            context.completeTransition(false)
            return
        }
        let container = context.containerView
        destination.view.frame = context.finalFrame(for: destination)
        container.insertSubview(destination.view, belowSubview: source.view)
        UIView.animate(withDuration: transitionDuration(using: context), animations: {
            source.view.transform = CGAffineTransform(translationX: container.bounds.width, y: 0)
        }, completion: { _ in
            let completed = !context.transitionWasCancelled
            source.view.transform = .identity
            context.completeTransition(completed)
        })
    }
}

struct LocalTextImportRouteTestPage: View {
    @EnvironmentObject private var environment: AppEnvironment
    @State private var route: LocalTextImportRoute?
    @State private var isActive = false

    var body: some View {
        NavigationView {
            Text("书架").navigationTitle("返回")
                .background {
                    NavigationLink(isActive: $isActive) {
                        if let route, case let .ready(services) = environment.bootstrapState {
                            ImportBookEditPage(preview: route.preview, importService: services.importService,
                                               repository: services.libraryRepository,
                                               onCommitted: {}, onImported: route.onImported, onOpenExistingBook: route.onOpenExistingBook)
                                .background(ImportNavigationLifetimeObserver(onRemoved: route.onRemoved).frame(width: 0, height: 0))
                                .id(route.id)
                        }
                    } label: { EmptyView() }
                    .hidden().frame(width: 0, height: 0)
                }
        }
        .navigationViewStyle(.stack)
        .onChange(of: environment.localTextImport?.id) { _ in
            if let request = environment.localTextImport { route = request; isActive = true }
            else { isActive = false }
        }
    }
}

@MainActor
final class ReaderSelectionLongPressTestGesture: UILongPressGestureRecognizer {
    var testPoint = CGPoint.zero

    override var state: UIGestureRecognizer.State {
        get { .began }
        set { }
    }

    override func location(in view: UIView?) -> CGPoint { testPoint }
}

@MainActor
final class AutoReadTrackingTestScrollView: UIScrollView {
    var simulatedTracking = false
    override var isTracking: Bool { simulatedTracking }
}
