import UIKit

enum ReaderThemeManager {
    static func turnPageType(from settings: ReaderSettings) -> ReaderTurnPageType {
        switch settings.normalized.pageMode {
        case .paged:
            return .horizontalScroll
        case .curl:
            return .pageCurl
        case .scroll:
            return .verticalContinuous
        }
    }

    static func layout(from settings: ReaderSettings) -> ReaderLayout {
        let normalized = settings.normalized
        let values = layoutValues(from: normalized)

        return ReaderLayout(
            topMargin: CGFloat(values.bodyTopMargin),
            bottomMargin: CGFloat(values.bodyBottomMargin),
            leftMargin: CGFloat(values.bodyLeftMargin),
            rightMargin: CGFloat(values.bodyRightMargin),
            lineSpacing: CGFloat(values.bodyLineSpacing),
            paragraphSpacing: CGFloat(values.bodyParagraphSpacing),
            wordSpacing: CGFloat(values.bodyKern),
            headIndent: CGFloat(values.firstLineIndentEms),
            fontSize: CGFloat(normalized.fontSize),
            fontWeight: CGFloat(values.bodyFontWeightValue),
            titleFontWeight: CGFloat(values.titleFontWeightValue),
            titleFontSizeOffset: CGFloat(values.titleFontSizeDelta),
            titleLineSpacing: CGFloat(values.titleLineSpacing),
            titleParagraphSpacing: CGFloat(values.titleParagraphSpacing),
            titleWordSpacing: CGFloat(values.titleKern),
            widgetTitleTop: CGFloat(values.widgetTitleTopMargin),
            widgetTitleLeft: CGFloat(values.widgetTitleLeftMargin),
            widgetBottom: CGFloat(values.widgetBottomMargin),
            widgetLeft: CGFloat(values.widgetHorizontalMargin),
            widgetRight: CGFloat(values.widgetHorizontalMargin)
        )
    }

    static func theme(from settings: ReaderSettings) -> ReaderTheme {
        switch settings.normalized.theme {
        case .white:
            return .standard
        case .eyeCare:
            return ReaderTheme(
                contentColor: UIColor(red: 0.11, green: 0.18, blue: 0.12, alpha: 1),
                headerColor: UIColor(red: 0.35, green: 0.43, blue: 0.35, alpha: 1),
                backgroundColor: UIColor(red: 0.92, green: 0.97, blue: 0.90, alpha: 1),
                backgroundImageName: nil,
                backgroundImageStyle: nil
            )
        case .paper:
            return ReaderTheme(
                contentColor: UIColor(red: 0.18, green: 0.13, blue: 0.08, alpha: 1),
                headerColor: UIColor(red: 0.46, green: 0.39, blue: 0.29, alpha: 1),
                backgroundColor: UIColor(red: 0.97, green: 0.94, blue: 0.86, alpha: 1),
                backgroundImageName: nil,
                backgroundImageStyle: nil
            )
        case .dark:
            return .dark
        }
    }

    static func needsRepagination(
        from previous: ReaderSettings,
        to next: ReaderSettings
    ) -> Bool {
        let previous = previous.normalized
        let next = next.normalized
        return previous.pageMode != next.pageMode
            || previous.layoutPreset != next.layoutPreset
            || previous.customLayoutValues != next.customLayoutValues
            || previous.fontSize != next.fontSize
    }

    static func layoutValues(from settings: ReaderSettings) -> ReaderSettings.LayoutValues {
        let normalized = settings.normalized
        if normalized.layoutPreset == .custom {
            return normalized.customLayoutValues?.normalized ?? .standard
        }

        switch normalized.layoutPreset {
        case .compact:
            return .compact
        case .standard:
            return .standard
        case .relaxed:
            return .relaxed
        case .custom:
            return .standard
        }
    }
}

extension ReaderTheme {
    var isDark: Bool {
        var white: CGFloat = 0
        var alpha: CGFloat = 0
        if backgroundColor.getWhite(&white, alpha: &alpha) {
            return white < 0.5
        }

        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        if backgroundColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha) {
            return ((red * 0.299) + (green * 0.587) + (blue * 0.114)) < 0.5
        }
        return false
    }
}
