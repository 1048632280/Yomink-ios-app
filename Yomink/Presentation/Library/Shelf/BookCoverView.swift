import SwiftUI
import UIKit

private enum BookCoverModeKey: EnvironmentKey {
    static let defaultValue = BookCoverMode.classic
}

extension EnvironmentValues {
    var bookCoverMode: BookCoverMode {
        get { self[BookCoverModeKey.self] }
        set { self[BookCoverModeKey.self] = newValue }
    }
}

extension BookCoverMode {
    var title: LocalizedStringKey {
        switch self {
        case .classic: return "settings.cover.classic"
        case .pastel: return "settings.cover.pastel"
        case .landscape: return "settings.cover.landscape"
        }
    }
}

struct BookCoverPlaceholder: UIViewRepresentable {
    @Environment(\.bookCoverMode) private var mode
    let bookID: UUID
    let title: String
    let initialFontSize: CGFloat

    func makeUIView(context: Context) -> BookCoverView { BookCoverView() }

    func updateUIView(_ view: BookCoverView, context: Context) {
        view.configure(bookID: bookID, title: title, fontSize: initialFontSize, mode: mode)
    }
}

/// 所有入口共用同一个封面。颜色由书籍标识决定，改名、移动和排序都不会改变封面风格。
final class BookCoverView: UIView {
    private let initial = UILabel()
    private var initialFontSize = UIFont.labelFontSize
    private var ornament: LandscapeOrnamentView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        clipsToBounds = true
        layer.cornerRadius = BookCoverStyle.cornerRadius
        initial.textAlignment = .center
        initial.adjustsFontSizeToFitWidth = true
        initial.minimumScaleFactor = 0.7
        addSubview(initial)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(bookID: UUID, title: String, fontSize: CGFloat, mode: BookCoverMode) {
        initial.text = title.shelfFirstBookCoverCharacter.map(String.init)
            ?? NSLocalizedString("library.cover.fallbackInitial", comment: "")
        let bytes = bookID.uuid
        let pair = mode == .classic ? (UIColor.systemGray5, UIColor.secondaryLabel)
            : Self.palette[Int(bytes.0) % Self.palette.count]
        backgroundColor = pair.0
        initial.textColor = pair.1
        if mode == .landscape {
            initialFontSize = fontSize
            let view = ornament ?? LandscapeOrnamentView(frame: LandscapeOrnamentView.canvas)
            if ornament == nil {
                insertSubview(view, belowSubview: initial)
                ornament = view
            }
            view.configure(artwork: LandscapeArtwork(bookID: bookID), color: pair.1)
        } else {
            initial.font = .systemFont(ofSize: fontSize, weight: .semibold)
            ornament?.removeFromSuperview()
            ornament = nil
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if let ornament {
            ornament.center = CGPoint(x: bounds.midX, y: bounds.midY)
            ornament.transform = CGAffineTransform(scaleX: bounds.width / ornament.bounds.width,
                                                   y: bounds.height / ornament.bounds.height)
            // 限制缩略图字号，文字图层只占首字所需的空间。
            initial.font = .systemFont(ofSize: min(initialFontSize, bounds.width * 0.54), weight: .medium)
            initial.bounds.size = initial.intrinsicContentSize
            initial.center = CGPoint(x: bounds.midX, y: bounds.minY + bounds.height * 0.36)
        } else {
            initial.frame = bounds
        }
    }

    private static let palette: [(UIColor, UIColor)] = [
        (color(0xD9E6E8, 0x29434D), color(0x335E6B, 0xC5E1E7)),
        (color(0xDCE6DB, 0x304638), color(0x415D4A, 0xCFE6D5)),
        (color(0xF0DFD2, 0x513B30), color(0x80553E, 0xF6D8BF)),
        (color(0xE7E2D2, 0x494333), color(0x73603C, 0xEDE2BA)),
        (color(0xDFE1EC, 0x36394F), color(0x4B567B, 0xD8DCF8)),
        (color(0xE8DDE0, 0x503940), color(0x794E5D, 0xF1CED8))
    ]

    private static func color(_ light: Int, _ dark: Int) -> UIColor {
        UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }
}

/// 仅雅韵需要装饰层。重用书架单元格时只替换共享路径，缩放时不重新生成图案。
final class LandscapeOrnamentView: UIView {
    static let canvas = CGRect(x: 0, y: 0, width: 108, height: 144)
    private var strokes: [CAShapeLayer] = []
    private(set) var artwork: LandscapeArtwork?
    private var ink: UIColor = .clear

    func configure(artwork: LandscapeArtwork, color: UIColor) {
        let changed = self.artwork != artwork
        guard changed || ink !== color else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        ink = color
        if changed {
            self.artwork = artwork
            let scene = artwork.scene
            var count = 0
            func draw(_ part: LandscapeArtwork.Ink, at position: CGPoint = .zero) {
                if count == strokes.count {
                    let stroke = CAShapeLayer()
                    stroke.fillRule = .evenOdd
                    layer.addSublayer(stroke)
                    strokes.append(stroke)
                }
                let stroke = strokes[count]
                stroke.path = part.path
                stroke.bounds = part.bounds
                stroke.position = CGPoint(x: position.x + part.bounds.midX, y: position.y + bounds.midY + part.bounds.midY)
                stroke.opacity = part.opacity
                count += 1
            }
            for part in scene.layers { draw(part) }
            if let light = artwork.light { draw(light, at: scene.light) }
            if artwork.hasBirds { draw(LandscapeArtwork.birds, at: scene.flock) }
            draw(LandscapeArtwork.seam)
            draw(LandscapeArtwork.spine)
            while strokes.count > count { strokes.removeLast().removeFromSuperlayer() }
        }
        updateInk()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) { updateInk() }
    }

    private func updateInk() {
        let color = ink.resolvedColor(with: traitCollection).cgColor
        for stroke in strokes { stroke.fillColor = color }
    }
}
