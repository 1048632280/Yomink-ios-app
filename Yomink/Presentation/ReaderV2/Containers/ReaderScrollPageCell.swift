import UIKit

@MainActor
final class ReaderScrollPageCell: UITableViewCell {
    static let reuseIdentifier = "ReaderScrollPageCell"

    private(set) var textView = TextReadView(frame: .zero)
    private(set) var pageModel: ReaderPageModel?
    private var layout = ReaderLayout.notchedPhone
    private var theme = ReaderTheme.standard
    private var textLeadingConstraint: NSLayoutConstraint?
    private var textTrailingConstraint: NSLayoutConstraint?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = .clear
        isOpaque = false
        contentView.backgroundColor = .clear
        contentView.isOpaque = false

        textView.translatesAutoresizingMaskIntoConstraints = false
        textView.usesBoundsAsContentRect = true
        contentView.addSubview(textView)
        let textLeadingConstraint = textView.leadingAnchor.constraint(
            equalTo: contentView.leadingAnchor,
            constant: layout.leftMargin
        )
        let textTrailingConstraint = textView.trailingAnchor.constraint(
            equalTo: contentView.trailingAnchor,
            constant: -layout.rightMargin
        )
        self.textLeadingConstraint = textLeadingConstraint
        self.textTrailingConstraint = textTrailingConstraint

        NSLayoutConstraint.activate([
            textView.topAnchor.constraint(equalTo: contentView.topAnchor),
            textLeadingConstraint,
            textTrailingConstraint,
            textView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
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
        theme: ReaderTheme,
        chapterTitle _: String = "",
        bookTitle _: String = "",
        fullProgress _: Double = 0,
        widgetVisibility _: ReaderSettings.WidgetVisibility = .default
    ) {
        self.pageModel = pageModel
        self.layout = layout
        self.theme = theme
        updateBackground(theme: theme)
        textLeadingConstraint?.constant = layout.leftMargin
        textTrailingConstraint?.constant = -layout.rightMargin
        textView.layout = layout
        textView.contentColor = theme.contentColor
        textView.contentRectOverride = nil
        textView.setAttributedText(attributedText)
        setNeedsLayout()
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
        self.theme = theme
        updateBackground(theme: theme)
        textView.contentColor = theme.contentColor
    }
}
