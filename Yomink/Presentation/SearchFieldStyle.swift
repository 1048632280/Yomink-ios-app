import UIKit

/// 先合成不透明底色，避免系统搜索框再叠一层半透明底图。
enum SearchFieldStyle {
    static let height: CGFloat = 36
    static let cornerRadius: CGFloat = 10
    static let fillColor = UIColor { traits in
        let background = UIColor.systemBackground.resolvedColor(with: traits)
        let fill = UIColor.tertiarySystemFill.resolvedColor(with: traits)
        var br: CGFloat = 0, bg: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        var fr: CGFloat = 0, fg: CGFloat = 0, fb: CGFloat = 0, fa: CGFloat = 0
        background.getRed(&br, green: &bg, blue: &bb, alpha: &ba)
        fill.getRed(&fr, green: &fg, blue: &fb, alpha: &fa)
        return UIColor(red: fr * fa + br * (1 - fa), green: fg * fa + bg * (1 - fa),
            blue: fb * fa + bb * (1 - fa), alpha: 1)
    }

    @MainActor static func backgroundImage(traits: UITraitCollection) -> UIImage {
        // UISearchBar 会参考背景图高度布局输入框，不能用 22pt 方形切片压缩系统输入框。
        let size = CGSize(width: cornerRadius * 2 + 2, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(1, traits.displayScale)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            fillColor.resolvedColor(with: traits).setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size),
                cornerRadius: cornerRadius).fill()
        }
        return image.resizableImage(withCapInsets: UIEdgeInsets(top: cornerRadius, left: cornerRadius,
            bottom: cornerRadius, right: cornerRadius), resizingMode: .stretch)
    }
}

/// 保留系统输入、清除和取消行为，只通过公开背景图接口替换输入框底色。
final class ReaderSearchBar: UISearchBar {
    override init(frame: CGRect) {
        super.init(frame: frame)
        searchBarStyle = .minimal
        backgroundColor = .systemBackground
        barTintColor = .systemBackground
        backgroundImage = UIImage()
        searchTextField.adjustsFontForContentSizeCategory = true
        searchTextField.tintColor = UIColor(named: "AccentColor")
        searchTextField.clearButtonMode = .whileEditing
        searchTextField.backgroundColor = .clear
        searchTextField.layer.cornerRadius = SearchFieldStyle.cornerRadius
        searchTextField.clipsToBounds = true
        updateFieldBackground()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var onWindowChange: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // 挂入窗口后重新解析最终外观，不能沿用初始化时的默认浅色背景图。
        if window != nil { updateFieldBackground() }
        onWindowChange?()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.hasDifferentColorAppearance(comparedTo: traitCollection) != false {
            updateFieldBackground()
        }
    }

    func updateCancelButton(animated: Bool) {
        let show = searchTextField.isFirstResponder && !(text ?? "").isEmpty
        if showsCancelButton != show { setShowsCancelButton(show, animated: animated) }
    }

    private func updateFieldBackground() {
        let image = SearchFieldStyle.backgroundImage(traits: traitCollection)
        for state in [UIControl.State.normal, .highlighted, .selected, .disabled] {
            setSearchFieldBackgroundImage(image, for: state)
        }
    }
}
