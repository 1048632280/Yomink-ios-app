import UIKit

@MainActor
final class ReaderV2AutoReadPanelView: UIView {
    static let preferredContentHeight: CGFloat = 190

    let speedSlider = ReaderV2VoiceSlider()
    let exitButton = UIButton(type: .system)

    private let stackView = UIStackView()
    private(set) var isPanelVisible = false
    private var panelTransitionID = 0
    private var isAnimatingPanel = false

    var onSpeedChange: ((Double) -> Void)?
    var onSpeedChangeFinished: ((Double) -> Void)?
    var onExit: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        configureViews()
        setSpeed(ReaderSettings.default.autoReadSpeed)
        setPanelVisible(false, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !isAnimatingPanel { applyPanelPosition() }
    }

    func setSpeed(_ speed: Double) {
        let normalized = ReaderSettings.normalizedAutoReadSpeed(speed)
        speedSlider.value = Self.sliderValue(forSpeed: normalized)
        updateSpeedAccessibilityValue(normalized)
    }

    func applyMenuStyle() {
        backgroundColor = MenuStyle.barBackgroundColor
        exitButton.setTitleColor(MenuStyle.primaryTextColor, for: .normal)
        exitButton.setTitleColor(MenuStyle.secondaryTextColor, for: .highlighted)
        exitButton.backgroundColor = MenuStyle.settingsControlBackgroundColor
    }

    func setPanelVisible(_ visible: Bool, animated: Bool) {
        panelTransitionID += 1
        let transitionID = panelTransitionID
        isAnimatingPanel = true
        isPanelVisible = visible
        isHidden = false
        isUserInteractionEnabled = visible
        layoutIfNeeded()
        let changes = { self.applyPanelPosition() }
        let completion: (Bool) -> Void = { [weak self] _ in
            guard let self, self.panelTransitionID == transitionID else { return }
            self.isAnimatingPanel = false
            self.applyPanelPosition()
            self.isHidden = !self.isPanelVisible
            self.setNeedsLayout()
        }
        if animated && !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.24, delay: 0,
                options: [.beginFromCurrentState, .curveEaseOut, .allowUserInteraction], animations: changes, completion: completion)
        } else {
            layer.removeAllAnimations()
            UIView.performWithoutAnimation { changes() }
            completion(true)
        }
    }

    private func configureViews() {
        backgroundColor = MenuStyle.barBackgroundColor
        clipsToBounds = true

        speedSlider.minimumValue = 0
        speedSlider.maximumValue = 1
        speedSlider.accessibilityLabel = NSLocalizedString("reader.autoRead.speed", comment: "")
        speedSlider.addTarget(self, action: #selector(speedChanged), for: [.touchDown, .valueChanged])
        speedSlider.addTarget(
            self,
            action: #selector(speedChangeFinished),
            for: [.touchUpInside, .touchUpOutside, .touchCancel]
        )
        speedSlider.translatesAutoresizingMaskIntoConstraints = false

        exitButton.setTitle(NSLocalizedString("reader.autoRead.exit", comment: ""), for: .normal)
        exitButton.titleLabel?.font = .preferredFont(forTextStyle: .callout)
        exitButton.titleLabel?.adjustsFontForContentSizeCategory = true
        exitButton.layer.cornerRadius = Layout.autoReadExitButtonHeight / 2
        exitButton.layer.masksToBounds = true
        exitButton.addTarget(self, action: #selector(exitTapped), for: .touchUpInside)
        exitButton.translatesAutoresizingMaskIntoConstraints = false

        let speedRow = UIStackView(arrangedSubviews: [
            autoReadIcon(named: "tortoise.fill", fallbackName: "tortoise"),
            speedSlider,
            autoReadIcon(named: "hare.fill", fallbackName: "hare")
        ])
        speedRow.axis = .horizontal
        speedRow.alignment = .center
        speedRow.spacing = 14

        stackView.axis = .vertical
        stackView.alignment = .fill
        stackView.spacing = 22
        stackView.translatesAutoresizingMaskIntoConstraints = false
        stackView.addArrangedSubview(speedRow)
        stackView.addArrangedSubview(exitButton)
        addSubview(stackView)

        NSLayoutConstraint.activate([
            stackView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Layout.autoReadPanelHorizontalInset),
            stackView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Layout.autoReadPanelHorizontalInset),
            stackView.topAnchor.constraint(equalTo: topAnchor, constant: Layout.autoReadPanelTopInset),
            stackView.bottomAnchor.constraint(
                lessThanOrEqualTo: safeAreaLayoutGuide.bottomAnchor,
                constant: -Layout.autoReadPanelBottomInset
            ),
            exitButton.heightAnchor.constraint(equalToConstant: Layout.autoReadExitButtonHeight)
        ])

        applyMenuStyle()
    }

    private func autoReadIcon(
        named imageName: String,
        fallbackName: String
    ) -> UIImageView {
        let imageView = UIImageView(image: UIImage(systemName: imageName) ?? UIImage(systemName: fallbackName))
        imageView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
            pointSize: Layout.autoReadIconSize,
            weight: .regular
        )
        imageView.tintColor = MenuStyle.secondaryTextColor
        imageView.contentMode = .scaleAspectFit
        imageView.setContentHuggingPriority(.required, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.required, for: .horizontal)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            imageView.widthAnchor.constraint(equalToConstant: Layout.autoReadIconSize),
            imageView.heightAnchor.constraint(equalToConstant: Layout.autoReadIconSize)
        ])
        return imageView
    }

    private func applyPanelPosition() {
        let hiddenOffset = bounds.height + 1
        transform = isPanelVisible
            ? .identity
            : CGAffineTransform(translationX: 0, y: hiddenOffset)
    }

    // 对数映射给常用低速区间更多调节空间，实际保存与滚动始终使用点/秒。
    static func speed(forSliderValue value: Float) -> Double {
        let fraction = Double(min(max(value, 0), 1))
        let minimum = ReaderSettings.minimumAutoReadSpeed
        return ReaderSettings.normalizedAutoReadSpeed(
            min(ReaderSettings.maximumAutoReadSpeed,
                max(minimum, minimum * pow(ReaderSettings.maximumAutoReadSpeed / minimum, fraction)))
        )
    }

    static func sliderValue(forSpeed speed: Double) -> Float {
        let normalized = ReaderSettings.normalizedAutoReadSpeed(speed)
        let minimum = ReaderSettings.minimumAutoReadSpeed
        return Float(log(normalized / minimum) / log(ReaderSettings.maximumAutoReadSpeed / minimum))
    }

    private func updateSpeedAccessibilityValue(_ speed: Double) {
        speedSlider.accessibilityValue = String(
            format: NSLocalizedString("reader.autoRead.speedValue", comment: ""), speed
        )
    }

    @objc private func speedChanged() {
        let speed = Self.speed(forSliderValue: speedSlider.value)
        updateSpeedAccessibilityValue(speed)
        onSpeedChange?(speed)
    }

    @objc private func exitTapped() {
        onExit?()
    }

    @objc private func speedChangeFinished() {
        let speed = Self.speed(forSliderValue: speedSlider.value)
        setSpeed(speed)
        onSpeedChangeFinished?(speed)
    }
}

private extension ReaderV2AutoReadPanelView {
    enum Layout {
        static let autoReadPanelHorizontalInset: CGFloat = 22
        static let autoReadPanelTopInset: CGFloat = 28
        static let autoReadPanelBottomInset: CGFloat = 18
        static let autoReadIconSize: CGFloat = 24
        static let autoReadExitButtonHeight: CGFloat = 42
    }

    enum MenuStyle {
        static let barBackgroundColor = UIColor(red: 0.165, green: 0.165, blue: 0.165, alpha: 1)
        static let primaryTextColor = UIColor(white: 0.82, alpha: 1)
        static let secondaryTextColor = UIColor(white: 0.58, alpha: 1)
        static let settingsControlBackgroundColor = UIColor(red: 0.216, green: 0.216, blue: 0.216, alpha: 1)
    }
}
