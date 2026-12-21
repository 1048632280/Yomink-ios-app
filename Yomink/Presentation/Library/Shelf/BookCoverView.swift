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
    private let ornament = UIImageView()
    private var mode = BookCoverMode.classic

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true
        clipsToBounds = true
        layer.cornerRadius = BookCoverStyle.cornerRadius
        initial.textAlignment = .center
        initial.adjustsFontSizeToFitWidth = true
        initial.minimumScaleFactor = 0.7
        addSubview(ornament)
        addSubview(initial)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(bookID: UUID, title: String, fontSize: CGFloat, mode: BookCoverMode) {
        self.mode = mode
        initial.text = title.shelfFirstBookCoverCharacter.map(String.init)
            ?? NSLocalizedString("library.cover.fallbackInitial", comment: "")
        initial.font = .systemFont(ofSize: fontSize, weight: mode == .landscape ? .medium : .semibold)
        let bytes = bookID.uuid
        let pair = mode == .classic ? (UIColor.systemGray5, UIColor.secondaryLabel)
            : Self.palette[Int(bytes.0) % Self.palette.count]
        backgroundColor = pair.0
        initial.textColor = pair.1
        ornament.tintColor = pair.1
        ornament.image = mode == .landscape ? Self.patterns[Int(bytes.1) % Self.patterns.count] : nil
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        ornament.frame = bounds
        initial.frame = mode == .landscape ? bounds.offsetBy(dx: 0, dy: -bounds.height * 0.14) : bounds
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

    // 三张透明模板只在第一次使用雅韵时生成，系统按当前外观着色，不生成单本位图。
    private static let patterns: [UIImage] = (0..<3).map { index in
        let size = CGSize(width: 108, height: 144)
        return UIGraphicsImageRenderer(size: size).image { renderer in
            let context = renderer.cgContext
            context.setFillColor(UIColor.black.cgColor)
            context.setAlpha(0.07)
            context.fill(CGRect(x: 0, y: 0, width: 6, height: size.height))
            context.fill(CGRect(x: 5, y: 0, width: 1, height: size.height))
            context.translateBy(x: 0, y: 86)
            context.setAlpha(0.33)
            context.fillEllipse(in: CGRect(x: index == 1 ? 23 : 72, y: 5, width: 13, height: 13))

            func layer(_ opacity: CGFloat, _ points: [(CGFloat, CGFloat)]) {
                context.setAlpha(opacity)
                context.beginPath()
                context.move(to: CGPoint(x: 0, y: 58))
                for (x, y) in points { context.addLine(to: CGPoint(x: x, y: y)) }
                context.addLine(to: CGPoint(x: 108, y: 58))
                context.fillPath()
            }

            switch index {
            case 0:
                for y in [CGFloat(25), 43] {
                    context.setAlpha(y == 25 ? 0.12 : 0.24)
                    context.move(to: CGPoint(x: 0, y: y))
                    context.addCurve(to: CGPoint(x: 108, y: y - 7), control1: CGPoint(x: 36, y: y - 17),
                                     control2: CGPoint(x: 61, y: y + 22))
                    context.addLine(to: CGPoint(x: 108, y: 58))
                    context.addLine(to: CGPoint(x: 0, y: 58))
                    context.fillPath()
                }
            case 1:
                layer(0.12, [(0,34),(24,16),(41,28),(72,6),(108,28)])
                layer(0.24, [(0,40),(35,21),(67,40),(91,28),(108,38)])
            default:
                layer(0.12, [(0,28),(16,18),(33,28),(33,35),(45,35),(45,24),(61,13),(78,24),(78,35),(108,35)])
                layer(0.24, [(0,41),(27,41),(27,36),(48,25),(68,36),(68,41),(76,41),(76,30),(91,20),(108,30)])
            }
        }.withRenderingMode(.alwaysTemplate)
    }
}
