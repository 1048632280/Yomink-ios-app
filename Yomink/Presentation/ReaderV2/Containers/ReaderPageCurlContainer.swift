import CoreText
import UIKit

@MainActor
final class ReaderPageCurlContainer: ReaderPageContainer {
    override var turnPageType: ReaderTurnPageType { .pageCurl }

    init() {
        super.init(transitionStyle: .pageCurl)
        // 左侧书脊初始化时必须有一页，手势开始后由数据源提供纸背。
        let placeholder = UIViewController()
        placeholder.view.backgroundColor = ReaderTheme.standard.backgroundColor
        pageViewController.setViewControllers([placeholder], direction: .forward, animated: false)
        pageViewController.isDoubleSided = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func apply(theme: ReaderTheme) {
        super.apply(theme: theme)
        for case let back as ReaderPageCurlBackViewController in pageViewController.children {
            back.refreshAppearance()
        }
        if currentPageModel == nil {
            pageViewController.viewControllers?.first?.view.backgroundColor = theme.backgroundColor
        }
    }

    override func readerViewControllerBefore(_ viewController: UIViewController) -> UIViewController? {
        if let back = viewController as? ReaderPageCurlBackViewController { return back.front }
        guard let current = viewController as? ReaderPageViewController,
              let previous = pageController(adjacentTo: current, delta: -1) else { return nil }
        return ReaderPageCurlBackViewController(front: previous, following: current)
    }

    override func readerViewControllerAfter(_ viewController: UIViewController) -> UIViewController? {
        if let back = viewController as? ReaderPageCurlBackViewController { return back.following }
        guard let current = viewController as? ReaderPageViewController,
              let next = pageController(adjacentTo: current, delta: 1) else { return nil }
        return ReaderPageCurlBackViewController(front: current, following: next)
    }

    func finishBoundarySwipe(to page: ReaderPageViewController, direction: ReaderPageTurnDirection) {
        guard !isTransitioning, let current = currentPageController(), let model = page.pageModel else { return }
        synchronizeAppearance(of: page)
        let back = direction == .forward
            ? ReaderPageCurlBackViewController(front: current, following: page)
            : ReaderPageCurlBackViewController(front: page, following: current)
        let transition = beginPageTransition()
        // 邻章加载期间手指已离开，补做动画时仅在目标页实际显示后提交。
        pageViewController.view.isUserInteractionEnabled = false
        pageViewController.setViewControllers(
            [page, back],
            direction: direction.pageViewControllerDirection,
            animated: true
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

// 一张纸背只连接前后两页，由 UIKit 持有到卷页结束，不缓存截图或复用控制器。
@MainActor
final class ReaderPageCurlBackViewController: UIViewController {
    let front: ReaderPageViewController
    let following: ReaderPageViewController
    private let ink = MirroredTextView()

    init(front: ReaderPageViewController, following: ReaderPageViewController) {
        self.front = front
        self.following = following
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        let paper = ReaderPageBackgroundView(frame: .zero)
        paper.apply(theme: front.theme)
        paper.accessibilityElementsHidden = true
        ink.backgroundColor = .clear
        ink.isOpaque = false
        ink.contentMode = .redraw
        paper.addSubview(ink)
        view = paper
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshAppearance()
    }

    func refreshAppearance() {
        guard let paper = viewIfLoaded as? ReaderPageBackgroundView else { return }
        let theme = front.theme
        if paper.currentTheme.backgroundColor != theme.backgroundColor
            || paper.currentTheme.backgroundImageName != theme.backgroundImageName
            || paper.currentTheme.backgroundImageStyle != theme.backgroundImageStyle {
            paper.apply(theme: theme)
        }
        paper.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let text = front.textView
        // 回翻时上一页尚未入场，只给正文提供排版尺寸，不改变已显示的正面布局。
        if text.window == nil, text.bounds.size != view.bounds.size {
            text.bounds.size = view.bounds.size
        }
        text.ensureFrameForCurrentLayout()
        ink.frame = view.bounds
        ink.textFrame = text.frameRef
    }

    private final class MirroredTextView: UIView {
        var textFrame: CTFrame? {
            didSet {
                if oldValue !== textFrame { setNeedsDisplay() }
            }
        }

        override func draw(_ rect: CGRect) {
            guard let textFrame, let context = UIGraphicsGetCurrentContext() else { return }
            context.saveGState()
            // 与正面共用原始字色和排版，卷曲时的明暗变化交给 UIKit。
            context.textMatrix = .identity
            context.translateBy(x: bounds.width, y: bounds.height)
            context.scaleBy(x: -1, y: -1)
            CTFrameDraw(textFrame, context)
            context.restoreGState()
        }
    }
}
