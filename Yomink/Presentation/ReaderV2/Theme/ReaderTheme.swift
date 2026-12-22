import UIKit

struct ReaderTheme: @unchecked Sendable {
    var contentColor: UIColor
    var headerColor: UIColor
    var backgroundColor: UIColor
    var backgroundImageName: String?

    static let standard = ReaderTheme(
        contentColor: UIColor(white: 62 / 255, alpha: 1),
        headerColor: UIColor(white: 176 / 255, alpha: 1),
        backgroundColor: UIColor(white: 249 / 255, alpha: 1),
        backgroundImageName: "theme_bg5"
    )

    static let dark = ReaderTheme(
        contentColor: UIColor(red: 147 / 255, green: 151 / 255, blue: 158 / 255, alpha: 1),
        headerColor: UIColor(red: 109 / 255, green: 113 / 255, blue: 121 / 255, alpha: 1),
        backgroundColor: UIColor(white: 22 / 255, alpha: 1),
        backgroundImageName: nil
    )
}
