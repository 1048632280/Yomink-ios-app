import UIKit

final class ReaderPageBackgroundView: UIView {
    private let textureView = UIView()

    private(set) var currentTheme = ReaderTheme.standard
    private(set) var usesPatternImage = false
    private(set) var displayedImageName: String?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = true

        textureView.translatesAutoresizingMaskIntoConstraints = false
        textureView.isUserInteractionEnabled = false
        textureView.isOpaque = false

        addSubview(textureView)
        NSLayoutConstraint.activate([
            textureView.topAnchor.constraint(equalTo: topAnchor),
            textureView.leadingAnchor.constraint(equalTo: leadingAnchor),
            textureView.trailingAnchor.constraint(equalTo: trailingAnchor),
            textureView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        apply(theme: currentTheme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(theme: ReaderTheme) {
        currentTheme = theme
        backgroundColor = theme.backgroundColor
        isOpaque = true
        displayedImageName = theme.backgroundImageName

        let texture = theme.backgroundImageName.flatMap { UIImage(named: $0) }
        usesPatternImage = texture != nil
        textureView.backgroundColor = texture.map { UIColor(patternImage: $0) }
        textureView.isHidden = texture == nil
    }
}
