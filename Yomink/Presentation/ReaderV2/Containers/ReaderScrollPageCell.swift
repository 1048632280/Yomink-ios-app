import UIKit

@MainActor
final class ReaderScrollPageCell: UITableViewCell {
    static let reuseIdentifier = "ReaderScrollPageCell"

    private(set) var textView = TextReadView(frame: .zero)
    private(set) var pageModel: ReaderPageModel?
    private var layout = ReaderLayout.notchedPhone

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        isOpaque = false
        contentView.backgroundColor = .clear
        contentView.isOpaque = false

        textView.usesBoundsAsContentRect = true
        contentView.addSubview(textView)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let bounds = contentView.bounds
        let rect = layout.contentRect(in: bounds)
        textView.frame = CGRect(x: rect.minX, y: 0, width: rect.width, height: bounds.height)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        pageModel = nil
        textView.contentRectOverride = nil
        textView.setAttributedText(NSAttributedString(string: ""))
        textView.setHighlightedRanges([])
    }

    func configure(
        attributedText: NSAttributedString,
        pageModel: ReaderPageModel,
        layout: ReaderLayout,
        theme: ReaderTheme
    ) {
        self.pageModel = pageModel
        updateMargins(layout)
        updateBackground(theme: theme)
        textView.contentColor = theme.contentColor
        textView.contentRectOverride = nil
        textView.setAttributedText(attributedText)
        setNeedsLayout()
    }

    func updateMargins(_ layout: ReaderLayout) {
        self.layout = layout
        setNeedsLayout()
        textView.layout = layout
    }

    private func updateBackground(theme: ReaderTheme) {
        // 背景图由容器统一绘制；纯色主题让整行和正文直接使用不透明底色。
        let opaque = theme.backgroundImageName == nil
            && theme.backgroundColor.resolvedColor(with: traitCollection).cgColor.alpha == 1
        let color: UIColor = opaque ? theme.backgroundColor : .clear
        backgroundColor = color
        contentView.backgroundColor = color
        textView.backgroundColor = color
        isOpaque = opaque
        contentView.isOpaque = opaque
        textView.isOpaque = opaque
    }

    func apply(theme: ReaderTheme) {
        updateBackground(theme: theme)
        textView.contentColor = theme.contentColor
    }
}
