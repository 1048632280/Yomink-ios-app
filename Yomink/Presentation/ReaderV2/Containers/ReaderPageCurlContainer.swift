import UIKit

@MainActor
final class ReaderPageCurlContainer: ReaderPageContainer {
    override var turnPageType: ReaderTurnPageType { .pageCurl }

    init() {
        super.init(transitionStyle: .pageCurl)
        // 左侧书脊初始化时必须有一页。单面模式下纸背和卷边都由 UIKit 绘制。
        let placeholder = UIViewController()
        placeholder.view.backgroundColor = ReaderTheme.standard.backgroundColor
        pageViewController.setViewControllers([placeholder], direction: .forward, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func apply(theme: ReaderTheme) {
        super.apply(theme: theme)
        if currentPageModel == nil {
            pageViewController.viewControllers?.first?.view.backgroundColor = theme.backgroundColor
        }
    }

    func turnPage(to page: ReaderPageViewController, direction: ReaderPageTurnDirection) {
        guard !isTransitioning, let model = page.pageModel else { return }
        synchronizeAppearance(of: page)
        let transition = beginPageTransition()
        // 点击翻页期间不允许 UIKit 再启动一次拖动。与手势翻页一样，只提交实际到达的页。
        pageViewController.view.isUserInteractionEnabled = false
        pageViewController.setViewControllers(
            [page],
            direction: direction.pageViewControllerDirection,
            animated: !UIAccessibility.isReduceMotionEnabled
        ) { [weak self] finished in
            guard let self else { return }
            self.pageViewController.view.isUserInteractionEnabled = true
            guard self.finishPageTransition(generation: transition) else { return }
            self.refreshPrioritizedReturnGesture()
            guard finished, self.currentPageController() === page else { return }
            self.commitPageTurn(to: model)
        }
    }
}
