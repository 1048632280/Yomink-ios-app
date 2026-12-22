import UIKit

enum ReaderPageTurnDirection {
    case forward
    case reverse

    var pageViewControllerDirection: UIPageViewController.NavigationDirection {
        switch self {
        case .forward:
            return .forward
        case .reverse:
            return .reverse
        }
    }
}

@MainActor
protocol ReaderContainerProtocol: AnyObject {
    var turnPageType: ReaderSettings.PageMode { get }
    var viewController: UIViewController { get }
    var currentPageModel: ReaderPageModel? { get }
    var onPageTurnCompleted: (@MainActor (ReaderPageModel) -> Void)? { get set }

    func apply(theme: ReaderTheme)
    func updateWidgetLayout(_ layout: ReaderLayout)
    func updateWidgetVisibility(_ visibility: ReaderSettings.WidgetVisibility)
}
