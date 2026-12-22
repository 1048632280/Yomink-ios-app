import UIKit

final class ReaderPageViewController: UIViewController {
    private(set) var backgroundView = ReaderPageBackgroundView()
    private(set) var textView = TextReadView()
    private(set) var chapterTitleLabel = UILabel()
    private(set) var bottomWidgetView = ReaderBottomWidgetView()
    private(set) var pageModel: ReaderPageModel?
    private var layout = ReaderLayout.notchedPhone
    private(set) var theme = ReaderTheme.standard
    private var chapterTitle = ""
    private var bookTitle = ""
    private var fullProgress: Double = 0
    private var widgetVisibility = ReaderSettings.WidgetVisibility.default

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = theme.backgroundColor
        view.isOpaque = true
        backgroundView.translatesAutoresizingMaskIntoConstraints = false
        textView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(backgroundView)
        view.addSubview(textView)
        configureWidgets()
        view.addSubview(chapterTitleLabel)
        view.addSubview(bottomWidgetView)
        NSLayoutConstraint.activate([
            backgroundView.topAnchor.constraint(equalTo: view.topAnchor),
            backgroundView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backgroundView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            backgroundView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            textView.topAnchor.constraint(equalTo: view.topAnchor),
            textView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            textView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        applyConfiguration()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateWidgetLayout(screenSize: view.bounds.size, layoutConfig: layout)
    }

    func configure(
        page: ReaderDivisionPage,
        pageModel: ReaderPageModel,
        layout: ReaderLayout,
        theme: ReaderTheme,
        chapterTitle: String = "",
        bookTitle: String = "",
        fullProgress: Double = 0,
        widgetVisibility: ReaderSettings.WidgetVisibility = .default
    ) {
        // 纸背与正面共享正文，反向卷页时无需提前加载整页视图。Core Text 仍在绘制时按需排版。
        textView.layout = layout
        textView.contentColor = theme.contentColor
        textView.setAttributedText(page.attributedText)
        self.pageModel = pageModel
        self.layout = layout
        self.theme = theme
        self.chapterTitle = chapterTitle
        self.bookTitle = bookTitle
        self.fullProgress = ReaderPageModel.clampedProgress(fullProgress)
        self.widgetVisibility = widgetVisibility
        applyConfiguration()
    }

    func apply(theme: ReaderTheme) {
        self.theme = theme
        textView.contentColor = theme.contentColor
        guard isViewLoaded else { return }
        view.backgroundColor = theme.backgroundColor
        backgroundView.apply(theme: theme)
        updateTheme(headerColor: theme.headerColor)
    }

    func updateBookTitle(_ title: String) {
        bookTitle = title
        guard isViewLoaded, let pageModel else { return }
        chapterTitleLabel.text = ReaderPageWidgetLayout.headerTitle(
            bookTitle: title, chapterTitle: chapterTitle, pageIndex: pageModel.pageIndex
        )
    }

    func updateWidgetLayout(_ layout: ReaderLayout) {
        self.layout = layout
        textView.layout = layout
        viewIfLoaded?.setNeedsLayout()
    }

    func updateWidgetVisibility(_ visibility: ReaderSettings.WidgetVisibility) {
        widgetVisibility = visibility
        updateSettings(showTime: visibility.time, showBatteryView: visibility.batteryIcon,
            showBatteryLabel: visibility.batteryPercentage, showChapterTitle: visibility.chapterTitle,
            showPageProgress: visibility.chapterPageProgress, showFullProgress: visibility.globalProgress)
    }

    func updateTheme(headerColor: UIColor) {
        chapterTitleLabel.textColor = headerColor
        bottomWidgetView.updateTheme(headerColor: headerColor)
    }

    func updateFont(_ font: UIFont) {
        chapterTitleLabel.font = font
        bottomWidgetView.updateFont(font)
    }

    func updateWidgetLayout(
        screenSize: CGSize,
        layoutConfig: ReaderLayout
    ) {
        chapterTitleLabel.frame = ReaderPageWidgetLayout.titleFrame(
            screenSize: screenSize,
            layout: layoutConfig
        )
        bottomWidgetView.frame = ReaderPageWidgetLayout.bottomFrame(
            screenSize: screenSize,
            layout: layoutConfig
        )
        bottomWidgetView.setNeedsLayout()
    }

    func updateContent(
        chapterTitle: String,
        bookTitle: String? = nil,
        pageIndex: Int,
        pageCount: Int,
        fullProgress: Double
    ) {
        self.chapterTitle = chapterTitle
        if let bookTitle {
            self.bookTitle = bookTitle
        }
        self.fullProgress = ReaderPageModel.clampedProgress(fullProgress)
        chapterTitleLabel.text = ReaderPageWidgetLayout.headerTitle(
            bookTitle: self.bookTitle,
            chapterTitle: chapterTitle,
            pageIndex: pageIndex
        )
        bottomWidgetView.updateContent(
            pageIndex: pageIndex,
            pageCount: pageCount,
            fullProgress: self.fullProgress
        )
    }

    func updateSettings(
        showTime: Bool,
        showBatteryView: Bool,
        showBatteryLabel: Bool,
        showChapterTitle: Bool,
        showPageProgress: Bool,
        showFullProgress: Bool
    ) {
        chapterTitleLabel.isHidden = !showChapterTitle
        bottomWidgetView.updateSettings(
            showTime: showTime,
            showBatteryView: showBatteryView,
            showBatteryLabel: showBatteryLabel,
            showPageProgress: showPageProgress,
            showFullProgress: showFullProgress
        )
    }

    private func configureWidgets() {
        chapterTitleLabel.backgroundColor = .clear
        chapterTitleLabel.textAlignment = .left
        chapterTitleLabel.font = ReaderPageWidgetLayout.font
        chapterTitleLabel.numberOfLines = 1
        chapterTitleLabel.lineBreakMode = .byTruncatingTail
        chapterTitleLabel.isUserInteractionEnabled = false
        bottomWidgetView.isUserInteractionEnabled = false
    }

    private func applyConfiguration() {
        guard isViewLoaded else { return }
        view.backgroundColor = theme.backgroundColor
        view.isOpaque = true
        backgroundView.apply(theme: theme)
        let visibility = widgetVisibility
        updateTheme(headerColor: theme.headerColor)
        updateFont(ReaderPageWidgetLayout.font)
        updateSettings(
            showTime: visibility.time,
            showBatteryView: visibility.batteryIcon,
            showBatteryLabel: visibility.batteryPercentage,
            showChapterTitle: visibility.chapterTitle,
            showPageProgress: visibility.chapterPageProgress,
            showFullProgress: visibility.globalProgress
        )
        updateContent(
            chapterTitle: chapterTitle,
            bookTitle: bookTitle,
            pageIndex: pageModel?.pageIndex ?? 0,
            pageCount: pageModel?.pageCount ?? 1,
            fullProgress: fullProgress
        )
        updateWidgetLayout(screenSize: view.bounds.size, layoutConfig: layout)
    }
}

enum ReaderPageWidgetLayout {
    static let height: CGFloat = 14
    static let font = UIFont.systemFont(ofSize: 12)

    static func resolved(layout: ReaderLayout, size: CGSize, safeArea: UIEdgeInsets,
                         visibility: ReaderSettings.WidgetVisibility) -> ReaderLayout {
        var result = layout
        result.leftMargin = max(layout.leftMargin, safeArea.left)
        result.rightMargin = max(layout.rightMargin, safeArea.right)
        result.widgetTitleTop = max(layout.widgetTitleTop, safeArea.top)
        result.widgetBottom = max(layout.widgetBottom, safeArea.bottom)
        result.widgetTitleLeft = max(layout.widgetTitleLeft, safeArea.left, safeArea.right)
        result.widgetLeft = max(layout.widgetLeft, safeArea.left)
        result.widgetRight = max(layout.widgetRight, safeArea.right)
        // 挂件和安全区优先。横屏不足一行时，按比例收回可选留白，设置值保持原样。
        let top = visibility.chapterTitle ? titleFrame(screenSize: size, layout: result).maxY : safeArea.top
        let hasFooter = visibility.time || visibility.batteryIcon || visibility.batteryPercentage
            || visibility.chapterPageProgress || visibility.globalProgress
        let bottom = hasFooter ? size.height - bottomFrame(screenSize: size, layout: result).minY : safeArea.bottom
        let extraTop = max(0, layout.topMargin - top)
        let extraBottom = max(0, layout.bottomMargin - bottom)
        let fonts = ReaderFontManager()
        let body = fonts.font(size: layout.fontSize, weightValue: layout.fontWeight)
        let title = fonts.font(size: layout.fontSize + layout.titleFontSizeOffset, weightValue: layout.titleFontWeight)
        let lineHeight = ceil(max(body.lineHeight + layout.lineSpacing, title.lineHeight + layout.titleLineSpacing))
        let available = max(0, floor(size.height) - ceil(top) - ceil(bottom) - lineHeight)
        let extra = extraTop + extraBottom
        if extra > available {
            let topShare = floor(available * extraTop / extra)
            result.topMargin = ceil(top) + topShare
            result.bottomMargin = ceil(bottom) + available - topShare
        } else {
            result.topMargin = max(layout.topMargin, top)
            result.bottomMargin = max(layout.bottomMargin, bottom)
        }
        return result
    }

    static func headerTitle(
        bookTitle: String,
        chapterTitle: String,
        pageIndex: Int
    ) -> String {
        let normalizedBookTitle = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if pageIndex == 0,
           normalizedBookTitle.isEmpty == false {
            return normalizedBookTitle
        }
        return chapterTitle
    }

    static func titleFrame(
        screenSize: CGSize,
        layout: ReaderLayout
    ) -> CGRect {
        CGRect(
            x: layout.widgetTitleLeft,
            y: layout.widgetTitleTop,
            width: max(0, screenSize.width - layout.widgetTitleLeft * 2),
            height: height
        ).integral
    }

    static func bottomFrame(
        screenSize: CGSize,
        layout: ReaderLayout
    ) -> CGRect {
        CGRect(
            x: layout.widgetLeft,
            y: screenSize.height - layout.widgetBottom - height,
            width: max(0, screenSize.width - layout.widgetLeft - layout.widgetRight),
            height: height
        ).integral
    }
}

@MainActor
final class ReaderBottomWidgetView: UIView {
    let timeLabel = UILabel()
    let batteryView = WKJBatteryView()
    let batteryLabel = UILabel()
    let progressLabel = UILabel()

    private var showTime = false
    private var showBatteryView = false
    private var showBatteryLabel = false
    private var showPageProgress = true
    private var showFullProgress = false
    private var pageIndex = 0
    private var pageCount = 1
    private var fullProgress: Double = 0
    private var widgetFont = ReaderPageWidgetLayout.font
    private var headerColor = ReaderTheme.standard.headerColor
    private static let leftWidgetSpacing: CGFloat = 3
    private static let batteryIconSize = CGSize(width: 17, height: 8)

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        [timeLabel, batteryLabel, progressLabel].forEach(configureLabel)
        progressLabel.textAlignment = .right
        progressLabel.adjustsFontSizeToFitWidth = true
        progressLabel.minimumScaleFactor = 0.7
        addSubview(timeLabel)
        addSubview(batteryView)
        addSubview(batteryLabel)
        addSubview(progressLabel)
        updateTheme(headerColor: headerColor)
        updateSettings(
            showTime: false,
            showBatteryView: false,
            showBatteryLabel: false,
            showPageProgress: true,
            showFullProgress: false
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let leftWidth = layoutLeftWidgets()
        let availableWidth = max(0, bounds.width - leftWidth - (leftWidth > 0 ? Self.leftWidgetSpacing : 0))
        let progressWidth = min(availableWidth, ceil(progressLabel.intrinsicContentSize.width))
        progressLabel.frame = CGRect(
            x: max(0, bounds.width - progressWidth),
            y: 0,
            width: progressWidth,
            height: ReaderPageWidgetLayout.height
        )
    }

    func updateTheme(headerColor: UIColor) {
        self.headerColor = headerColor
        [timeLabel, batteryLabel, progressLabel].forEach {
            $0.textColor = headerColor
        }
        batteryView.color = headerColor
    }

    func updateFont(_ font: UIFont) {
        widgetFont = font
        [timeLabel, batteryLabel, progressLabel].forEach {
            $0.font = font
        }
        setNeedsLayout()
    }

    func updateContent(
        pageIndex: Int,
        pageCount: Int,
        fullProgress: Double
    ) {
        self.pageIndex = max(0, pageIndex)
        self.pageCount = max(1, pageCount)
        self.fullProgress = ReaderPageModel.clampedProgress(fullProgress)
        updateProgressText()
        setNeedsLayout()
    }

    func updateSettings(
        showTime: Bool,
        showBatteryView: Bool,
        showBatteryLabel: Bool,
        showPageProgress: Bool,
        showFullProgress: Bool
    ) {
        self.showTime = showTime
        self.showBatteryView = showBatteryView
        self.showBatteryLabel = showBatteryLabel
        self.showPageProgress = showPageProgress
        self.showFullProgress = showFullProgress
        timeLabel.isHidden = !showTime
        batteryView.isHidden = !showBatteryView
        batteryLabel.isHidden = !showBatteryLabel
        progressLabel.isHidden = !(showPageProgress || showFullProgress)
        updateProgressText()
        setNeedsLayout()
    }

    private func configureLabel(_ label: UILabel) {
        label.backgroundColor = .clear
        label.font = widgetFont
        label.textColor = headerColor
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.isUserInteractionEnabled = false
    }

    private func layoutLeftWidgets() -> CGFloat {
        var nextX: CGFloat = 0
        var hasPlacedWidget = false

        func place(_ view: UIView, width: CGFloat, height: CGFloat) {
            if hasPlacedWidget {
                nextX = min(bounds.width, nextX + Self.leftWidgetSpacing)
            }
            view.frame = CGRect(
                x: nextX,
                y: (bounds.height - height) / 2,
                width: min(width, max(0, bounds.width - nextX)),
                height: height
            )
            nextX = view.frame.maxX
            hasPlacedWidget = true
        }

        if showBatteryLabel {
            let width = ceil((batteryLabel.text ?? "").size(withAttributes: [.font: widgetFont]).width)
            place(
                batteryLabel,
                width: width,
                height: ReaderPageWidgetLayout.height
            )
        }
        if showBatteryView {
            place(
                batteryView,
                width: Self.batteryIconSize.width,
                height: Self.batteryIconSize.height
            )
        }
        if showTime {
            let width = ceil((timeLabel.text ?? "").size(withAttributes: [.font: widgetFont]).width)
            place(
                timeLabel,
                width: width,
                height: ReaderPageWidgetLayout.height
            )
        }
        return min(nextX, bounds.width)
    }

    func applyStatus(time: Date?, battery: ReaderBatterySnapshot?) {
        if let time { timeLabel.text = Self.timeFormatter.string(from: time) }
        if let battery {
            batteryView.batteryState = battery.state
            batteryView.value = battery.level
            batteryLabel.textColor = headerColor
            batteryLabel.text = String(format: "%.0f%%", Double(battery.level * 100))
        }
        setNeedsLayout()
    }

    private func updateProgressText() {
        var text = ""
        if showPageProgress {
            text = "\(min(pageIndex + 1, pageCount))/\(pageCount)"
        }
        if showFullProgress {
            let fullText = String(format: "%.2f%%", fullProgress * 100)
            text = text.isEmpty ? fullText : "\(text)  \(fullText)"
        }
        progressLabel.text = text
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

}

/// 单次阅读共用页脚快照。预排的邻页只绘制已有值，真正翻入后才取样。
struct ReaderPageStatus {
    private var chapterIndex: Int?
    private var pageIndex: Int?
    private(set) var time: Date?
    private(set) var battery: ReaderBatterySnapshot?

    @MainActor
    mutating func update(page: ReaderPageModel, visibility: ReaderSettings.WidgetVisibility,
                         readBattery: @MainActor () -> ReaderBatterySnapshot = { .current }) -> Bool {
        let changed = page.chapterIndex != chapterIndex || page.pageIndex != pageIndex
        let needsBattery = visibility.batteryIcon || visibility.batteryPercentage
        guard changed || visibility.time != (time != nil) || needsBattery != (battery != nil) else { return false }
        chapterIndex = page.chapterIndex
        pageIndex = page.pageIndex
        if !visibility.time { time = nil }
        else if changed || time == nil { time = Date() }
        if !needsBattery { battery = nil }
        else if changed || battery == nil { battery = readBattery() }
        return true
    }
}

struct ReaderBatterySnapshot {
    var level: CGFloat
    var state: UIDevice.BatteryState

    @MainActor
    static var current: ReaderBatterySnapshot {
        let device = UIDevice.current
        let wasEnabled = device.isBatteryMonitoringEnabled
        if !wasEnabled { device.isBatteryMonitoringEnabled = true }
        defer { if !wasEnabled { device.isBatteryMonitoringEnabled = false } }
        let rawLevel = device.batteryLevel
        let level = rawLevel >= 0 ? CGFloat(min(max(rawLevel, 0), 1)) : 0
        return ReaderBatterySnapshot(
            level: level,
            state: device.batteryState
        )
    }
}

@MainActor
final class WKJBatteryView: UIView {
    private static let defaultColor = UIColor(white: 0.5490196078431373, alpha: 1)
    private static let chargeColor = UIColor(red: 48.0 / 255.0, green: 208.0 / 255.0, blue: 88.0 / 255.0, alpha: 1)

    private let batteryView = UIView()
    private let frameLayer = CAShapeLayer()
    private let arrowLayer = CAShapeLayer()
    private var lastBatViewColor: UIColor?
    private var storedValue: CGFloat = 0
    private var bWidth: CGFloat {
        max(0, bounds.width - 1)
    }
    private var bHeight: CGFloat {
        max(0, bounds.height)
    }

    var value: CGFloat {
        get {
            storedValue
        }
        set {
            guard newValue.isNaN == false else {
                return
            }
            storedValue = min(max(newValue, 0), 1)
            resetColor()
            updateBatteryFrame()
        }
    }

    var color = WKJBatteryView.defaultColor {
        didSet {
            updateLayerColor()
            resetColor()
        }
    }

    var batteryState: UIDevice.BatteryState = .unknown {
        didSet {
            resetColor()
        }
    }

    private(set) var fillColor = WKJBatteryView.defaultColor {
        didSet {
            batteryView.backgroundColor = fillColor
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        configureLayers()
        addSubview(batteryView)
        updateLayerColor()
        resetColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateBatteryPath()
        updateBatteryFrame()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        guard traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) else { return }
        updateLayerColor()
        resetColor()
    }

    private func configureLayers() {
        frameLayer.lineWidth = 1
        frameLayer.fillColor = UIColor.clear.cgColor
        layer.addSublayer(frameLayer)

        arrowLayer.lineWidth = 1
        arrowLayer.fillColor = UIColor.clear.cgColor
        layer.addSublayer(arrowLayer)
    }

    private func updateLayerColor() {
        let resolvedColor = color.resolvedColor(with: traitCollection)
        frameLayer.strokeColor = resolvedColor.cgColor
        arrowLayer.strokeColor = resolvedColor.cgColor
    }

    private func updateBatteryPath() {
        let bodyRect = CGRect(x: 0, y: 0, width: bWidth, height: bHeight)
        frameLayer.path = UIBezierPath(
            roundedRect: bodyRect,
            cornerRadius: 1
        ).cgPath

        let capRect = CGRect(
            x: bWidth,
            y: bHeight * 0.25,
            width: 1,
            height: bHeight * 0.5
        )
        arrowLayer.path = UIBezierPath(
            roundedRect: capRect,
            cornerRadius: 0
        ).cgPath
    }

    private func updateBatteryFrame() {
        batteryView.frame = CGRect(
            x: 1,
            y: 1,
            width: max(0, bWidth - 2) * value,
            height: max(0, bHeight - 2)
        )
    }

    private func resetColor() {
        let nextFillColor: UIColor
        if batteryState == .charging {
            nextFillColor = Self.chargeColor
        } else if value < 0.1 {
            nextFillColor = .red
        } else {
            nextFillColor = color.resolvedColor(with: traitCollection)
        }

        if lastBatViewColor?.isEqual(nextFillColor) != true {
            lastBatViewColor = nextFillColor
            fillColor = nextFillColor
        }
    }
}
