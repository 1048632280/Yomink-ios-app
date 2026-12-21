import QuartzCore
import UIKit

@MainActor
final class ReaderAutoReadController {
    private weak var scrollView: UIScrollView?
    private var displayLink: CADisplayLink?
    private var maintenanceElapsed: TimeInterval = 0.1
    private var progressSaveElapsed: TimeInterval = 0
    private var pendingStartTask: Task<Void, Never>?
    private var lastFrameTimestamp: CFTimeInterval?
    private var offsetRemainder: CGFloat = 0
    private(set) var isReading = false
    private(set) var isPausedForBackground = false
    private(set) var isPausedForPagination = false {
        didSet {
            if oldValue != isPausedForPagination { onPaginationPauseChange?() }
        }
    }
    var onPaginationPauseChange: (() -> Void)?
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
        invalidateDisplayLink()
        self.scrollView = scrollView
        offsetRemainder = 0
        self.speed = Self.normalizedSpeed(speed)
        isReading = true
        isPausedForBackground = false
        isPausedForPagination = false
        maintenanceElapsed = 0.1
        progressSaveElapsed = 0
        scheduleDisplayLinkStart()
    }

    func stop() {
        pendingStartTask?.cancel()
        pendingStartTask = nil
        invalidateDisplayLink()
        isReading = false
        isPausedForBackground = false
        isPausedForPagination = false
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
        if !isPausedForPagination {
            startDisplayLinkIfNeeded()
        }
    }

    func pauseForPagination() {
        guard isReading else { return }
        pendingStartTask?.cancel()
        pendingStartTask = nil
        invalidateDisplayLink()
        offsetRemainder = 0
        isPausedForPagination = true
    }

    func resumeAfterPaginationIfNeeded(scrollView: UIScrollView) {
        guard isReading, isPausedForPagination else { return }
        self.scrollView = scrollView
        offsetRemainder = 0
        isPausedForPagination = false
        if !isPausedForBackground { startDisplayLinkIfNeeded() }
    }

    func updateSpeed(_ speed: Double) {
        self.speed = Self.normalizedSpeed(speed)
    }

    func advance(elapsedTime: TimeInterval = 1.0 / 60) {
        guard isReading,
              let scrollView,
              !isPausedForPagination,
              !isPausedForBackground,
              elapsedTime.isFinite, elapsedTime > 0,
              !scrollView.isDragging,
              !scrollView.isTracking,
              !scrollView.isDecelerating else {
            offsetRemainder = 0
            return
        }

        // 正常帧按时间推进；卡顿后最多补偿一帧 30 Hz 位移，避免突然追赶跳动。
        let distance = speed * CGFloat(min(elapsedTime, 1.0 / 30))
        guard distance > 0,
              scrollView.contentSize.height > 0 else {
            return
        }

        let minOffsetY = Self.minOffsetY(for: scrollView)
        let maxOffsetY = Self.maxOffsetY(for: scrollView)
        let proposedY = scrollView.contentOffset.y + distance + offsetRemainder
        let rawOffsetY = min(maxOffsetY, max(minOffsetY, proposedY))
        let scale = max(scrollView.window?.screen.scale ?? UIScreen.main.scale, 1)
        let nextOffsetY = rawOffsetY >= maxOffsetY ? maxOffsetY
            : min(maxOffsetY, max(minOffsetY, (rawOffsetY * scale).rounded() / scale))
        // 主动对齐物理像素，并累积未走满的余量；速度仍按时间推进，不按跳帧计速。
        offsetRemainder = rawOffsetY - nextOffsetY
        if scrollView.contentOffset.y != nextOffsetY {
            scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: nextOffsetY), animated: false)
        }
        // 显示帧只移动内容；章节预取、页码通知降到每秒十次，精确进度每五秒保存一次。
        maintenanceElapsed += elapsedTime
        progressSaveElapsed += elapsedTime
        if maintenanceElapsed >= 0.1 - 0.000_001 {
            maintenanceElapsed = 0
            onScrollTick?()
            guard isReading, !isPausedForPagination else { return }
            // 预取回调可能刚追加章节，必须按追加后的实际内容高度判断。
            if scrollView.contentOffset.y >= Self.maxOffsetY(for: scrollView) - 0.5 {
                onReachedEnd?()
            }
        }
        if isReading, !isPausedForPagination, progressSaveElapsed >= 5 - 0.000_001 {
            progressSaveElapsed = 0
            onProgressSaveNeeded?()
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

    static func normalizedSpeed(_ speed: Double) -> CGFloat {
        CGFloat(ReaderSettings.normalizedAutoReadSpeed(speed))
    }

    private func scheduleDisplayLinkStart() {
        pendingStartTask?.cancel()
        pendingStartTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 350_000_000) }
            catch { return }
            guard let self, !Task.isCancelled else { return }
            self.pendingStartTask = nil
            guard self.isReading,
                  !self.isPausedForBackground,
                  !self.isPausedForPagination else {
                return
            }
            self.startDisplayLinkIfNeeded()
        }
    }

    private func startDisplayLinkIfNeeded() {
        guard displayLink == nil else {
            return
        }
        maintenanceElapsed = 0.1
        progressSaveElapsed = 0
        lastFrameTimestamp = nil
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
}
