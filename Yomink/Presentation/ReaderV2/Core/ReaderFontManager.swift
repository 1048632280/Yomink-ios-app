import UIKit

struct ReaderFontManager: Sendable {
    static let defaultFontSize: CGFloat = 20
    static let minimumFontSize: CGFloat = 8

    func font(size: CGFloat, weightValue: CGFloat = 0) -> UIFont {
        let normalizedSize = Self.normalizedFontSize(size)
        return UIFont.systemFont(
            ofSize: normalizedSize,
            weight: Self.systemWeight(for: weightValue)
        )
    }

    static func normalizedFontSize(_ value: CGFloat) -> CGFloat {
        guard value.isFinite else {
            return defaultFontSize
        }
        return max(minimumFontSize, value)
    }

    static func normalizedFontWeightValue(_ value: CGFloat) -> Int {
        guard value.isFinite else {
            return 0
        }
        return Int(min(max(value.rounded(), 0), 5))
    }

    private static func systemWeight(for value: CGFloat) -> UIFont.Weight {
        switch normalizedFontWeightValue(value) {
        case 0:
            return .regular
        case 1:
            return .medium
        case 2:
            return .semibold
        case 3:
            return .bold
        case 4:
            return .heavy
        default:
            return .black
        }
    }
}
