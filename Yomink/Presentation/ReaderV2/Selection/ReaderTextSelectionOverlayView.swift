import UIKit

enum ReaderTextSelectionHandle: Equatable {
    case start
    case end
}

@MainActor
final class ReaderTextSelectionOverlayView: UIView, UIGestureRecognizerDelegate {
    private let startHandleView = ReaderSelectionHandleView(kind: .start)
    private let endHandleView = ReaderSelectionHandleView(kind: .end)
    private var selectionRects: [CGRect] = []
    private var draggedHandle: ReaderTextSelectionHandle?
    private var dragOffset = CGPoint.zero
    private lazy var handlePan = UIPanGestureRecognizer(target: self, action: #selector(handlePanned(_:)))

    var onClearRequested: (() -> Void)?
    var onMenuRequested: (() -> Void)?
    var onHandlePan: ((ReaderTextSelectionHandle, CGPoint, UIGestureRecognizer.State) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = true
        addSubview(startHandleView)
        addSubview(endHandleView)
        configureGestures()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(rects: [CGRect]) {
        // 仅在选区改变时排序并补齐行间空隙，绘制、命中和菜单共用同一份结果。
        selectionRects = rects.sorted {
            if $0.minY != $1.minY { return $0.minY < $1.minY }
            return $0.minX < $1.minX
        }
        startHandleView.isHidden = rects.isEmpty
        endHandleView.isHidden = rects.isEmpty
        if let first = selectionRects.first { startHandleView.place(lineRect: first) }
        if let last = selectionRects.last { endHandleView.place(lineRect: last) }
        fillLineGaps()
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext(),
              selectionRects.isEmpty == false else {
            return
        }

        context.saveGState()
        UIColor.systemBlue.withAlphaComponent(0.26).setFill()
        for selectionRect in selectionRects where selectionRect.intersects(rect) {
            UIBezierPath(
                roundedRect: selectionRect.integral,
                cornerRadius: 2
            ).fill()
        }
        context.restoreGState()
    }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        true
    }

    private func configureGestures() {
        let tapGesture = UITapGestureRecognizer(
            target: self,
            action: #selector(selectionOverlayTapped(_:))
        )
        addGestureRecognizer(tapGesture)

        handlePan.delegate = self
        handlePan.maximumNumberOfTouches = 1
        addGestureRecognizer(handlePan)
        tapGesture.require(toFail: handlePan)
    }

    @objc private func selectionOverlayTapped(_ recognizer: UITapGestureRecognizer) {
        guard recognizer.state == .ended else {
            return
        }
        let location = recognizer.location(in: self)
        if handle(at: location) != nil {
            return
        }
        if containsSelection(at: location) {
            DispatchQueue.main.async { [weak self] in
                self?.onMenuRequested?()
            }
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.onClearRequested?()
        }
    }

    @objc private func handlePanned(_ recognizer: UIPanGestureRecognizer) {
        guard let draggedHandle else { return }
        let location = recognizer.location(in: self)
        let point = CGPoint(x: location.x + dragOffset.x, y: location.y + dragOffset.y)
        onHandlePan?(draggedHandle, point, recognizer.state)
        if recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed {
            self.draggedHandle = nil
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer === handlePan else { return true }
        guard gestureRecognizer.numberOfTouches == 0 else { return false }
        let location = touch.location(in: self)
        draggedHandle = handle(at: location)
        guard let draggedHandle else { return false }
        let anchor = handleView(for: draggedHandle).textAnchor
        // 保留手指与文字落点的偏移，扩大热区后也不会在起拖时跳选。
        dragOffset = CGPoint(x: anchor.x - location.x, y: anchor.y - location.y)
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        // 手柄拖动优先于祖先的翻页、滚动手势；非手柄区域立即拒绝，不拦截正文滚动。
        gestureRecognizer === handlePan
            && otherGestureRecognizer is UIPanGestureRecognizer
            && otherGestureRecognizer.view.map { isDescendant(of: $0) } == true
    }

    func handle(at point: CGPoint) -> ReaderTextSelectionHandle? {
        let startHit = !startHandleView.isHidden && startHandleView.touchRect.contains(point)
        let endHit = !endHandleView.isHidden && endHandleView.touchRect.contains(point)
        if startHit && endHit {
            let start = startHandleView.textAnchor
            let end = endHandleView.textAnchor
            let startDistance = hypot(point.x - start.x, point.y - start.y)
            let endDistance = hypot(point.x - end.x, point.y - end.y)
            return startDistance <= endDistance ? .start : .end
        }
        if startHit { return .start }
        if endHit { return .end }
        return nil
    }

    func textAnchor(for handle: ReaderTextSelectionHandle) -> CGPoint {
        handleView(for: handle).textAnchor
    }

    private func handleView(for handle: ReaderTextSelectionHandle) -> ReaderSelectionHandleView {
        switch handle {
        case .start: return startHandleView
        case .end: return endHandleView
        }
    }

    private func containsSelection(at point: CGPoint) -> Bool {
        selectionRects.contains { rect in
            rect.insetBy(dx: -6, dy: -6).contains(point)
        }
    }

    var menuTargetRect: CGRect? {
        guard let first = selectionRects.first else { return nil }
        return selectionRects.dropFirst().reduce(first) { $0.union($1) }
    }

    private func fillLineGaps() {
        for index in selectionRects.indices.dropFirst() {
            let previousIndex = selectionRects.index(before: index)
            let previousMaxY = selectionRects[previousIndex].maxY
            guard selectionRects[index].minY > previousMaxY else {
                continue
            }

            let midpoint = (previousMaxY + selectionRects[index].minY) / 2
            selectionRects[previousIndex].size.height = midpoint - selectionRects[previousIndex].minY
            let currentMaxY = selectionRects[index].maxY
            selectionRects[index].origin.y = midpoint
            selectionRects[index].size.height = currentMaxY - midpoint
        }
    }
}

@MainActor
private final class ReaderSelectionHandleView: UIView {
    private enum Layout {
        static let knobDiameter: CGFloat = 11
        static let stemWidth: CGFloat = 2
    }

    private let kind: ReaderTextSelectionHandle

    init(kind: ReaderTextSelectionHandle) {
        self.kind = kind
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private(set) var textAnchor = CGPoint.zero

    var touchRect: CGRect {
        frame.insetBy(dx: -max(10, (44 - frame.width) / 2),
                      dy: -max(10, (44 - frame.height) / 2))
    }

    func place(lineRect: CGRect) {
        let x: CGFloat
        let y: CGFloat
        switch kind {
        case .start:
            x = lineRect.minX - Layout.stemWidth / 2
            y = lineRect.minY - Layout.knobDiameter
        case .end:
            x = lineRect.maxX + Layout.stemWidth / 2
            y = lineRect.minY
        }
        textAnchor = CGPoint(x: x, y: lineRect.midY)
        frame = CGRect(x: x - Layout.knobDiameter / 2, y: y,
                       width: Layout.knobDiameter, height: lineRect.height + Layout.knobDiameter)
    }

    override func draw(_ rect: CGRect) {
        UIColor.systemBlue.setFill()

        let stemX = (bounds.width - Layout.stemWidth) / 2
        let stemRect: CGRect
        let knobRect: CGRect
        switch kind {
        case .start:
            knobRect = CGRect(
                x: (bounds.width - Layout.knobDiameter) / 2,
                y: 0,
                width: Layout.knobDiameter,
                height: Layout.knobDiameter
            )
            stemRect = CGRect(
                x: stemX,
                y: Layout.knobDiameter,
                width: Layout.stemWidth,
                height: bounds.height - Layout.knobDiameter
            )
        case .end:
            knobRect = CGRect(
                x: (bounds.width - Layout.knobDiameter) / 2,
                y: bounds.height - Layout.knobDiameter,
                width: Layout.knobDiameter,
                height: Layout.knobDiameter
            )
            stemRect = CGRect(
                x: stemX,
                y: 0,
                width: Layout.stemWidth,
                height: bounds.height - Layout.knobDiameter
            )
        }

        UIBezierPath(roundedRect: stemRect, cornerRadius: Layout.stemWidth / 2).fill()
        UIBezierPath(ovalIn: knobRect).fill()
    }
}
