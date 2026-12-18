import Foundation

struct ReaderSettings: Codable, Equatable, Sendable {
    enum PageMode: String, Codable, CaseIterable, Sendable {
        case paged
        case curl
        case scroll
    }

    enum Theme: String, Codable, CaseIterable, Sendable {
        case white
        case eyeCare
        case paper
        case dark
    }

    enum LayoutPreset: String, Codable, CaseIterable, Sendable {
        case compact
        case standard
        case relaxed
        case custom
    }

    enum LayoutAdjustment: CaseIterable, Hashable, Sendable {
        case bodyKern
        case bodyLineSpacing
        case bodyParagraphSpacing
        case bodyTopMargin
        case bodyBottomMargin
        case bodyLeftMargin
        case bodyRightMargin
        case bodyFontWeight
        case firstLineIndent
        case titleKern
        case titleLineSpacing
        case titleParagraphSpacing
        case titleFontWeight
        case titleFontSizeDelta
        case widgetHorizontalMargin
        case widgetBottomMargin
        case widgetTitleTopMargin
        case widgetTitleLeftMargin

        enum Group: CaseIterable, Hashable {
            case body, title, widget
            var titleKey: String {
                switch self {
                case .body: return "reader.settings.layout.bodyGroup"
                case .title: return "reader.settings.layout.titleGroup"
                case .widget: return "reader.settings.layout.widgetGroup"
                }
            }
        }

        var group: Group {
            switch self {
            case .bodyKern, .bodyLineSpacing, .bodyParagraphSpacing, .bodyTopMargin, .bodyBottomMargin,
                 .bodyLeftMargin, .bodyRightMargin, .bodyFontWeight, .firstLineIndent:
                return .body
            case .titleKern, .titleLineSpacing, .titleParagraphSpacing, .titleFontWeight, .titleFontSizeDelta:
                return .title
            case .widgetHorizontalMargin, .widgetBottomMargin, .widgetTitleTopMargin, .widgetTitleLeftMargin:
                return .widget
            }
        }

        var range: ClosedRange<Double> {
            switch self {
            case .bodyKern, .titleKern: return -1...3
            case .bodyLineSpacing, .titleLineSpacing: return 0...28
            case .bodyParagraphSpacing: return 0...36
            case .bodyTopMargin: return 0...160
            case .bodyBottomMargin: return 0...140
            case .bodyLeftMargin, .bodyRightMargin, .widgetHorizontalMargin, .widgetTitleLeftMargin: return 0...80
            case .bodyFontWeight, .titleFontWeight: return 0...5
            case .firstLineIndent: return 0...4
            case .titleParagraphSpacing: return 0...40
            case .titleFontSizeDelta: return 0...8
            case .widgetBottomMargin: return 0...90
            case .widgetTitleTopMargin: return 0...120
            }
        }

        var titleKey: String {
            switch self {
            case .bodyKern:
                return "reader.settings.layout.bodyKern"
            case .bodyLineSpacing:
                return "reader.settings.layout.bodyLineSpacing"
            case .bodyParagraphSpacing:
                return "reader.settings.layout.bodyParagraphSpacing"
            case .bodyTopMargin:
                return "reader.settings.layout.bodyTopMargin"
            case .bodyBottomMargin:
                return "reader.settings.layout.bodyBottomMargin"
            case .bodyLeftMargin:
                return "reader.settings.layout.bodyLeftMargin"
            case .bodyRightMargin:
                return "reader.settings.layout.bodyRightMargin"
            case .bodyFontWeight:
                return "reader.settings.layout.bodyFontWeight"
            case .firstLineIndent:
                return "reader.settings.layout.firstLineIndent"
            case .titleKern:
                return "reader.settings.layout.titleKern"
            case .titleLineSpacing:
                return "reader.settings.layout.titleLineSpacing"
            case .titleParagraphSpacing:
                return "reader.settings.layout.titleParagraphSpacing"
            case .titleFontWeight:
                return "reader.settings.layout.titleFontWeight"
            case .titleFontSizeDelta:
                return "reader.settings.layout.titleFontSizeDelta"
            case .widgetHorizontalMargin:
                return "reader.settings.layout.widgetHorizontalMargin"
            case .widgetBottomMargin:
                return "reader.settings.layout.widgetBottomMargin"
            case .widgetTitleTopMargin:
                return "reader.settings.layout.widgetTitleTopMargin"
            case .widgetTitleLeftMargin:
                return "reader.settings.layout.widgetTitleLeftMargin"
            }
        }

        var step: Double {
            switch self {
            case .bodyKern, .titleKern, .firstLineIndent:
                return 0.5
            default:
                return 1
            }
        }

        var keyPath: WritableKeyPath<LayoutValues, Double> {
            switch self {
            case .bodyKern: return \.bodyKern
            case .bodyLineSpacing: return \.bodyLineSpacing
            case .bodyParagraphSpacing: return \.bodyParagraphSpacing
            case .bodyTopMargin: return \.bodyTopMargin
            case .bodyBottomMargin: return \.bodyBottomMargin
            case .bodyLeftMargin: return \.bodyLeftMargin
            case .bodyRightMargin: return \.bodyRightMargin
            case .bodyFontWeight: return \.bodyFontWeightValue
            case .firstLineIndent: return \.firstLineIndentEms
            case .titleKern: return \.titleKern
            case .titleLineSpacing: return \.titleLineSpacing
            case .titleParagraphSpacing: return \.titleParagraphSpacing
            case .titleFontWeight: return \.titleFontWeightValue
            case .titleFontSizeDelta: return \.titleFontSizeDelta
            case .widgetHorizontalMargin: return \.widgetHorizontalMargin
            case .widgetBottomMargin: return \.widgetBottomMargin
            case .widgetTitleTopMargin: return \.widgetTitleTopMargin
            case .widgetTitleLeftMargin: return \.widgetTitleLeftMargin
            }
        }

        func value(in values: LayoutValues) -> Double { values[keyPath: keyPath] }

        func apply(delta: Double, to values: inout LayoutValues) {
            let next = value(in: values) + delta
            let number = next.isFinite ? next : value(in: .standard)
            let rounded = self == .bodyFontWeight || self == .titleFontWeight ? number.rounded() : number
            values[keyPath: keyPath] = min(max(rounded, range.lowerBound), range.upperBound)
        }

        func formattedValue(_ value: Double) -> String {
            String(format: step == 0.5 ? "%.1f" : "%.0f", value)
        }
    }

    struct LayoutValues: Codable, Equatable, Sendable {
        var bodyKern: Double
        var bodyLineSpacing: Double
        var bodyParagraphSpacing: Double
        var bodyTopMargin: Double
        var bodyBottomMargin: Double
        var bodyLeftMargin: Double
        var bodyRightMargin: Double
        var bodyFontWeightValue: Double
        var firstLineIndentEms: Double
        var titleKern: Double
        var titleLineSpacing: Double
        var titleParagraphSpacing: Double
        var titleFontWeightValue: Double
        var titleFontSizeDelta: Double
        var widgetHorizontalMargin: Double
        var widgetBottomMargin: Double
        var widgetTitleTopMargin: Double
        var widgetTitleLeftMargin: Double

        private enum CodingKeys: String, CodingKey {
            case bodyKern
            case bodyLineSpacing
            case bodyParagraphSpacing
            case bodyTopMargin
            case bodyBottomMargin
            case bodyLeftMargin
            case bodyRightMargin
            case bodyFontWeightValue
            case firstLineIndentEms
            case titleKern
            case titleLineSpacing
            case titleParagraphSpacing
            case titleFontWeightValue
            case titleFontSizeDelta
            case widgetHorizontalMargin
            case widgetBottomMargin
            case widgetTitleTopMargin
            case widgetTitleLeftMargin
        }

        init(
            bodyKern: Double,
            bodyLineSpacing: Double,
            bodyParagraphSpacing: Double,
            bodyTopMargin: Double,
            bodyBottomMargin: Double,
            bodyLeftMargin: Double,
            bodyRightMargin: Double,
            bodyFontWeightValue: Double,
            firstLineIndentEms: Double,
            titleKern: Double,
            titleLineSpacing: Double,
            titleParagraphSpacing: Double,
            titleFontWeightValue: Double,
            titleFontSizeDelta: Double,
            widgetHorizontalMargin: Double,
            widgetBottomMargin: Double,
            widgetTitleTopMargin: Double,
            widgetTitleLeftMargin: Double
        ) {
            self.bodyKern = bodyKern
            self.bodyLineSpacing = bodyLineSpacing
            self.bodyParagraphSpacing = bodyParagraphSpacing
            self.bodyTopMargin = bodyTopMargin
            self.bodyBottomMargin = bodyBottomMargin
            self.bodyLeftMargin = bodyLeftMargin
            self.bodyRightMargin = bodyRightMargin
            self.bodyFontWeightValue = bodyFontWeightValue
            self.firstLineIndentEms = firstLineIndentEms
            self.titleKern = titleKern
            self.titleLineSpacing = titleLineSpacing
            self.titleParagraphSpacing = titleParagraphSpacing
            self.titleFontWeightValue = titleFontWeightValue
            self.titleFontSizeDelta = titleFontSizeDelta
            self.widgetHorizontalMargin = widgetHorizontalMargin
            self.widgetBottomMargin = widgetBottomMargin
            self.widgetTitleTopMargin = widgetTitleTopMargin
            self.widgetTitleLeftMargin = widgetTitleLeftMargin
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let defaults = Self.standard
            bodyKern = (try? container.decodeIfPresent(Double.self, forKey: .bodyKern)) ?? defaults.bodyKern
            bodyLineSpacing = (try? container.decodeIfPresent(Double.self, forKey: .bodyLineSpacing)) ?? defaults.bodyLineSpacing
            bodyParagraphSpacing = (try? container.decodeIfPresent(Double.self, forKey: .bodyParagraphSpacing)) ?? defaults.bodyParagraphSpacing
            bodyTopMargin = (try? container.decodeIfPresent(Double.self, forKey: .bodyTopMargin)) ?? defaults.bodyTopMargin
            bodyBottomMargin = (try? container.decodeIfPresent(Double.self, forKey: .bodyBottomMargin)) ?? defaults.bodyBottomMargin
            bodyLeftMargin = (try? container.decodeIfPresent(Double.self, forKey: .bodyLeftMargin)) ?? defaults.bodyLeftMargin
            bodyRightMargin = (try? container.decodeIfPresent(Double.self, forKey: .bodyRightMargin)) ?? defaults.bodyRightMargin
            bodyFontWeightValue = (try? container.decodeIfPresent(Double.self, forKey: .bodyFontWeightValue)) ?? defaults.bodyFontWeightValue
            firstLineIndentEms = (try? container.decodeIfPresent(Double.self, forKey: .firstLineIndentEms)) ?? defaults.firstLineIndentEms
            titleKern = (try? container.decodeIfPresent(Double.self, forKey: .titleKern)) ?? defaults.titleKern
            titleLineSpacing = (try? container.decodeIfPresent(Double.self, forKey: .titleLineSpacing)) ?? defaults.titleLineSpacing
            titleParagraphSpacing = (try? container.decodeIfPresent(Double.self, forKey: .titleParagraphSpacing)) ?? defaults.titleParagraphSpacing
            titleFontWeightValue = (try? container.decodeIfPresent(Double.self, forKey: .titleFontWeightValue)) ?? defaults.titleFontWeightValue
            titleFontSizeDelta = (try? container.decodeIfPresent(Double.self, forKey: .titleFontSizeDelta)) ?? defaults.titleFontSizeDelta
            widgetHorizontalMargin = (try? container.decodeIfPresent(Double.self, forKey: .widgetHorizontalMargin)) ?? defaults.widgetHorizontalMargin
            widgetBottomMargin = (try? container.decodeIfPresent(Double.self, forKey: .widgetBottomMargin)) ?? defaults.widgetBottomMargin
            widgetTitleTopMargin = (try? container.decodeIfPresent(Double.self, forKey: .widgetTitleTopMargin)) ?? defaults.widgetTitleTopMargin
            widgetTitleLeftMargin = (try? container.decodeIfPresent(Double.self, forKey: .widgetTitleLeftMargin)) ?? defaults.widgetTitleLeftMargin
        }

        static let compact = LayoutValues(
            bodyKern: 0,
            bodyLineSpacing: 6,
            bodyParagraphSpacing: 8,
            bodyTopMargin: 56,
            bodyBottomMargin: 36,
            bodyLeftMargin: 16,
            bodyRightMargin: 16,
            bodyFontWeightValue: 0,
            firstLineIndentEms: 2,
            titleKern: 0,
            titleLineSpacing: 6,
            titleParagraphSpacing: 10,
            titleFontWeightValue: 3,
            titleFontSizeDelta: 1,
            widgetHorizontalMargin: 16,
            widgetBottomMargin: 24,
            widgetTitleTopMargin: 39,
            widgetTitleLeftMargin: 16
        )

        static let standard = LayoutValues(
            bodyKern: 0,
            bodyLineSpacing: 10,
            bodyParagraphSpacing: 14,
            bodyTopMargin: 72,
            bodyBottomMargin: 46,
            bodyLeftMargin: 20,
            bodyRightMargin: 20,
            bodyFontWeightValue: 0,
            firstLineIndentEms: 2,
            titleKern: 0,
            titleLineSpacing: 10,
            titleParagraphSpacing: 14,
            titleFontWeightValue: 3,
            titleFontSizeDelta: 1,
            widgetHorizontalMargin: 20,
            widgetBottomMargin: 27,
            widgetTitleTopMargin: 43,
            widgetTitleLeftMargin: 20
        )

        static let relaxed = LayoutValues(
            bodyKern: 0,
            bodyLineSpacing: 14,
            bodyParagraphSpacing: 20,
            bodyTopMargin: 88,
            bodyBottomMargin: 58,
            bodyLeftMargin: 24,
            bodyRightMargin: 24,
            bodyFontWeightValue: 0,
            firstLineIndentEms: 2,
            titleKern: 0,
            titleLineSpacing: 14,
            titleParagraphSpacing: 20,
            titleFontWeightValue: 3,
            titleFontSizeDelta: 1,
            widgetHorizontalMargin: 24,
            widgetBottomMargin: 31,
            widgetTitleTopMargin: 47,
            widgetTitleLeftMargin: 24
        )

        var normalized: LayoutValues {
            var values = self
            for adjustment in LayoutAdjustment.allCases { adjustment.apply(delta: 0, to: &values) }
            return values
        }
    }

    struct WidgetVisibility: Codable, Equatable, Sendable {
        var chapterTitle: Bool
        var batteryPercentage: Bool
        var batteryIcon: Bool
        var time: Bool
        var chapterPageProgress: Bool
        var globalProgress: Bool

        static var `default`: WidgetVisibility {
            WidgetVisibility(
                chapterTitle: true,
                batteryPercentage: true,
                batteryIcon: true,
                time: true,
                chapterPageProgress: true,
                globalProgress: false
            )
        }

        static var hidden: WidgetVisibility {
            WidgetVisibility(
                chapterTitle: false,
                batteryPercentage: false,
                batteryIcon: false,
                time: false,
                chapterPageProgress: false,
                globalProgress: false
            )
        }
    }

    enum TouchAreaAction: String, Codable, CaseIterable, Sendable {
        case previousPage
        case menu
        case nextPage
        case none
    }

    var pageMode: PageMode
    var theme: Theme
    var layoutPreset: LayoutPreset
    var customLayoutValues: LayoutValues?
    var fontSize: Double
    var autoReadSpeed: Double
    var touchAreaMap: [TouchAreaAction]
    var keepScreenAwake: Bool
    var autoHideHomeIndicator: Bool
    var autoHideStatusBar: Bool
    var edgeSwipeBackEnabled: Bool
    var widgetVisibility: WidgetVisibility

    static let storageKey = "reader.settings"
    static let minimumFontSize = 14.0
    static let maximumFontSize = 28.0
    // 自动阅读直接使用点/秒，不随屏幕像素密度改变速度。
    static let minimumAutoReadSpeed = 20.0
    static let defaultAutoReadSpeed = 50.0
    static let maximumAutoReadSpeed = 250.0
    static let touchAreaCount = 9
    static let defaultTouchAreaMap: [TouchAreaAction] = [
        .previousPage, .menu, .nextPage,
        .previousPage, .menu, .nextPage,
        .previousPage, .menu, .nextPage
    ]

    private enum CodingKeys: String, CodingKey {
        case pageMode
        case theme
        case layoutPreset
        case customLayoutValues
        case fontSize
        case autoReadSpeed
        case touchAreaMap
        case keepScreenAwake
        case autoHideHomeIndicator
        case autoHideStatusBar
        case edgeSwipeBackEnabled
        case widgetVisibility
    }

    static var `default`: ReaderSettings {
        ReaderSettings(
            pageMode: .paged,
            theme: .white,
            layoutPreset: .standard,
            customLayoutValues: nil,
            fontSize: 18,
            autoReadSpeed: Self.defaultAutoReadSpeed,
            touchAreaMap: Self.defaultTouchAreaMap,
            keepScreenAwake: false,
            autoHideHomeIndicator: true,
            autoHideStatusBar: true,
            edgeSwipeBackEnabled: true,
            widgetVisibility: .default
        )
    }

    init(
        pageMode: PageMode = .paged,
        theme: Theme = .white,
        layoutPreset: LayoutPreset = .standard,
        customLayoutValues: LayoutValues? = nil,
        fontSize: Double = 18,
        autoReadSpeed: Double = Self.defaultAutoReadSpeed,
        touchAreaMap: [TouchAreaAction] = Self.defaultTouchAreaMap,
        keepScreenAwake: Bool = false,
        autoHideHomeIndicator: Bool = true,
        autoHideStatusBar: Bool = true,
        edgeSwipeBackEnabled: Bool = true,
        widgetVisibility: WidgetVisibility = .default
    ) {
        self.pageMode = pageMode
        self.theme = theme
        self.layoutPreset = layoutPreset
        self.customLayoutValues = customLayoutValues
        self.fontSize = fontSize
        self.autoReadSpeed = autoReadSpeed
        self.touchAreaMap = touchAreaMap
        self.keepScreenAwake = keepScreenAwake
        self.autoHideHomeIndicator = autoHideHomeIndicator
        self.autoHideStatusBar = autoHideStatusBar
        self.edgeSwipeBackEnabled = edgeSwipeBackEnabled
        self.widgetVisibility = widgetVisibility
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pageMode = (try? container.decodeIfPresent(PageMode.self, forKey: .pageMode)) ?? .paged
        theme = (try? container.decodeIfPresent(Theme.self, forKey: .theme)) ?? .white
        layoutPreset = (try? container.decodeIfPresent(LayoutPreset.self, forKey: .layoutPreset)) ?? .standard
        customLayoutValues = (try? container.decodeIfPresent(LayoutValues.self, forKey: .customLayoutValues))?
            .normalized
        fontSize = (try? container.decodeIfPresent(Double.self, forKey: .fontSize)) ?? 18
        autoReadSpeed = (try? container.decodeIfPresent(Double.self, forKey: .autoReadSpeed))
            ?? Self.defaultAutoReadSpeed
        touchAreaMap = (try? container.decodeIfPresent([TouchAreaAction].self, forKey: .touchAreaMap))
            ?? Self.defaultTouchAreaMap
        keepScreenAwake = (try? container.decodeIfPresent(Bool.self, forKey: .keepScreenAwake)) ?? false
        autoHideHomeIndicator = (try? container.decodeIfPresent(Bool.self, forKey: .autoHideHomeIndicator)) ?? true
        autoHideStatusBar = (try? container.decodeIfPresent(Bool.self, forKey: .autoHideStatusBar)) ?? true
        edgeSwipeBackEnabled = (try? container.decodeIfPresent(Bool.self, forKey: .edgeSwipeBackEnabled)) ?? true
        widgetVisibility = (try? container.decodeIfPresent(WidgetVisibility.self, forKey: .widgetVisibility)) ?? .default
    }

    var effectiveLayout: LayoutValues {
        switch layoutPreset {
        case .compact: return .compact
        case .standard: return .standard
        case .relaxed: return .relaxed
        case .custom: return customLayoutValues ?? .standard
        }
    }

    var normalized: ReaderSettings {
        var settings = self
        settings.fontSize = min(
            max(settings.fontSize.isFinite ? settings.fontSize : Self.default.fontSize, Self.minimumFontSize),
            Self.maximumFontSize
        )
        settings.autoReadSpeed = Self.normalizedAutoReadSpeed(settings.autoReadSpeed)
        settings.customLayoutValues = settings.customLayoutValues?.normalized
        if settings.layoutPreset == .custom,
           settings.customLayoutValues == nil {
            settings.customLayoutValues = LayoutValues.standard
        }
        if settings.touchAreaMap.count != Self.touchAreaCount {
            settings.touchAreaMap = Self.defaultTouchAreaMap
        }
        if settings.touchAreaMap.contains(.menu) == false {
            settings.touchAreaMap[Self.touchAreaCount / 2] = .menu
        }
        return settings
    }

    static func normalizedAutoReadSpeed(_ speed: Double) -> Double {
        guard speed.isFinite,
              speed >= minimumAutoReadSpeed,
              speed <= maximumAutoReadSpeed else {
            return defaultAutoReadSpeed
        }
        return speed.rounded()
    }
}
