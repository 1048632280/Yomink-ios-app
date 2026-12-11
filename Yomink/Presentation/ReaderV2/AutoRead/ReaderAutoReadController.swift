import QuartzCore
import UIKit

@MainActor
final class ReaderAutoReadController {
    private weak var scrollView: UIScrollView?
    private var displayLink: CADisplayLink?
    private var lastProgressSaveTimestamp: CFTimeInterval = 0
    private var pendingStartTask: Task<Void, Never>?
    private var pointsPerSecond: CGFloat = 0
    private var lastFrameTimestamp: CFTimeInterval?
    private var offsetRemainder: CGFloat = 0
    private(set) var isReading = false
    private(set) var isPausedForBackground = false
    private(set) var isPausedForUserInteraction = false
    private(set) var speed: CGFloat = CGFloat(ReaderSettings.default.autoReadSpeed)

    var onScrollTick: (() -> Void)?
    var onProgressSaveNeeded: (() -> Void)?
    var onReachedEnd: (() -> Void)?

    var hasDisplayLink: Bool {
        displayLink != nil
    }

    deinit {
        pendingStartTask?.cancel()
        displayLink?.invalidate()
    }

    func start(
        scrollView: UIScrollView,
        speed: Double
    ) {
        self.scrollView = scrollView
        offsetRemainder = 0
        self.speed = Self.normalizedSpeed(speed)
        isReading = true
        isPausedForBackground = false
        isPausedForUserInteraction = false
        rebuildAutoReadStep()
        scheduleDisplayLinkStart()
    }

    func stop() {
        pendingStartTask?.cancel()
        pendingStartTask = nil
        invalidateDisplayLink()
        isReading = false
        isPausedForBackground = false
        isPausedForUserInteraction = false
        scrollView = nil
    }

    func pauseForBackground() {
        guard isReading else {
            return
        }
        pendingStartTask?.cancel()
        pendingStartTask = nil
        invalidateDisplayLink()
        isPausedForBackground = true
        onProgressSaveNeeded?()
    }

    func resumeAfterBackgroundIfNeeded(scrollView: UIScrollView) {
        guard isReading,
              isPausedForBackground else {
            return
        }
        self.scrollView = scrollView
        offsetRemainder = 0
        isPausedForBackground = false
        if !isPausedForUserInteraction {
            startDisplayLinkIfNeeded()
        }
    }

    func pauseForUserInteraction() {
        guard isReading else {
            return
        }
        isPausedForUserInteraction = true
        offsetRemainder = 0
    }

    func resumeAfterUserInteractionIfNeeded(scrollView: UIScrollView) {
        guard isReading,
              isPausedForUserInteraction else {
            return
        }
        self.scrollView = scrollView
        offsetRemainder = 0
        isPausedForUserInteraction = false
        if !isPausedForBackground {
            startDisplayLinkIfNeeded()
        }
    }

    func updateSpeed(_ speed: Double) {
        self.speed = Self.normalizedSpeed(speed)
        rebuildAutoReadStep()
    }

    func advance(elapsedTime: TimeInterval = 1.0 / 60) {
        guard isReading,
              let scrollView,
              !isPausedForUserInteraction,
              !isPausedForBackground,
              elapsedTime.isFinite, elapsedTime > 0,
              !scrollView.isDragging,
              !scrollView.isTracking,
              !scrollView.isDecelerating else {
            offsetRemainder = 0
            return
        }

        // 丢帧按经过时间补偿；异常长间隔最多补一小段，避免恢复时突然跳页。
        let distance = pointsPerSecond * CGFloat(min(elapsedTime, 0.1))
        guard distance > 0,
              scrollView.contentSize.height > 0 else {
            return
        }

        let minOffsetY = Self.minOffsetY(for: scrollView)
        let maxOffsetY = Self.maxOffsetY(for: scrollView)
        let proposedY = scrollView.contentOffset.y + distance + offsetRemainder
        let nextOffsetY = min(maxOffsetY, max(minOffsetY, proposedY))
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: nextOffsetY),
            animated: false
        )
        // UIScrollView 会按物理像素取整，保留未消耗的小数位移，低速时也不随帧率改变速度。
        offsetRemainder = nextOffsetY - scrollView.contentOffset.y
        onScrollTick?()

        if needsProgressSave() {
            onProgressSaveNeeded?()
        }

        let pageHeight = Self.autoReadPageHeight(for: scrollView)
        let nearBottom = nextOffsetY + pageHeight >= scrollView.contentSize.height
        if nearBottom {
            onReachedEnd?()
        }
    }

    private static func minOffsetY(for scrollView: UIScrollView) -> CGFloat {
        -scrollView.adjustedContentInset.top
    }

    private static func maxOffsetY(for scrollView: UIScrollView) -> CGFloat {
        return max(
            minOffsetY(for: scrollView),
            scrollView.contentSize.height
                + scrollView.adjustedContentInset.bottom
                - scrollView.bounds.height
        )
    }

    private static func autoReadPageHeight(for scrollView: UIScrollView) -> CGFloat {
        let footerHeight = (scrollView as? UITableView)?.tableFooterView?.bounds.height ?? 0
        return max(
            1,
            scrollView.bounds.height
                - scrollView.adjustedContentInset.bottom
                - footerHeight
                - 5
        )
    }

    static func normalizedSpeed(_ speed: Double) -> CGFloat {
        CGFloat(ReaderSettings.normalizedAutoReadSpeed(speed))
    }

    private func scheduleDisplayLinkStart() {
        pendingStartTask?.cancel()
        pendingStartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard let self,
                  !Task.isCancelled,
                  self.isReading,
                  !self.isPausedForBackground,
                  !self.isPausedForUserInteraction else {
                return
            }
            self.startDisplayLinkIfNeeded()
        }
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil else {
            return
        }
        lastProgressSaveTimestamp = 0
        lastFrameTimestamp = nil
        rebuildAutoReadStep()
        let displayLink = CADisplayLink(target: self, selector: #selector(displayLinkDidTick(_:)))
        displayLink.preferredFrameRateRange = CAFrameRateRange(
            minimum: 30,
            maximum: 60,
            preferred: 60
        )
        displayLink.add(to: .main, forMode: .common)
        self.displayLink = displayLink
    }

    private func invalidateDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastFrameTimestamp = nil
    }

    @objc private func displayLinkDidTick(_ link: CADisplayLink) {
        guard isReading else {
            invalidateDisplayLink()
            return
        }
        let elapsed = lastFrameTimestamp.map { link.timestamp - $0 }
            ?? (link.targetTimestamp - link.timestamp)
        lastFrameTimestamp = link.timestamp
        advance(elapsedTime: elapsed)
    }

    private func rebuildAutoReadStep() {
        let grade = Int(Self.normalizedSpeed(Double(speed)))
        let onePixel = 1.0 / max(UIScreen.main.scale, 1)
        if grade <= 4 {
            let interval = 5 - grade
            pointsPerSecond = 60 * onePixel / CGFloat(interval + 1)
        } else {
            pointsPerSecond = 60 * CGFloat(grade - 4) * onePixel
        }
    }

    private func needsProgressSave() -> Bool {
        let now = CACurrentMediaTime()
        guard now - lastProgressSaveTimestamp >= 0.35 else {
            return false
        }
        lastProgressSaveTimestamp = now
        return true
    }
}
