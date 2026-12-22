import Combine
import UIKit

extension ReaderV2SettingsPanelView {
    enum SettingsQuickMode: Int {
        case page
        case layout
        case more
    }

    typealias LayoutAdjustment = ReaderSettings.LayoutAdjustment

    final class LayoutAdjustmentButton: UIButton {
        var adjustment: LayoutAdjustment = .bodyLineSpacing
        var delta: Double = 0
    }

    enum Layout {
        static let settingsPanelHorizontalInset: CGFloat = 20
        static let settingsPanelTopInset: CGFloat = 22
        static let settingsControlHeight: CGFloat = 34
        static let settingsFontButtonHeight: CGFloat = 32
    }

    enum MenuStyle {
        static let barBackgroundColor = UIColor(red: 0.165, green: 0.165, blue: 0.165, alpha: 1)
        static let primaryTextColor = UIColor(white: 0.82, alpha: 1)
        static let secondaryTextColor = UIColor(white: 0.58, alpha: 1)
        static let settingsControlBackgroundColor = UIColor(red: 0.216, green: 0.216, blue: 0.216, alpha: 1)
        static let settingsControlSelectedColor = UIColor(red: 0.314, green: 0.314, blue: 0.314, alpha: 1)
    }
}

extension ReaderSettings.PageMode {
    var readerV2Title: String {
        switch self {
        case .paged:
            return NSLocalizedString("reader.settings.pageTurn.slide", comment: "")
        case .curl:
            return NSLocalizedString("reader.settings.pageTurn.curl", comment: "")
        case .scroll:
            return NSLocalizedString("reader.settings.pageTurn.scroll", comment: "")
        }
    }
}

extension ReaderSettings.Theme {
    var readerV2Title: String {
        switch self {
        case .white:
            return NSLocalizedString("reader.settings.theme.white", comment: "")
        case .eyeCare:
            return NSLocalizedString("reader.settings.theme.eyeCare", comment: "")
        case .paper:
            return NSLocalizedString("reader.settings.theme.paper", comment: "")
        case .dark:
            return NSLocalizedString("reader.settings.theme.dark", comment: "")
        }
    }
}

extension ReaderSettings.LayoutPreset {
    var readerV2Title: String {
        switch self {
        case .compact:
            return NSLocalizedString("reader.settings.layoutPreset.compact", comment: "")
        case .standard:
            return NSLocalizedString("reader.settings.layoutPreset.standard", comment: "")
        case .relaxed:
            return NSLocalizedString("reader.settings.layoutPreset.relaxed", comment: "")
        case .custom:
            return NSLocalizedString("reader.settings.layoutPreset.custom", comment: "")
        }
    }
}

@MainActor
final class GlobalReaderSettingsModel: ObservableObject {
    @Published private(set) var settings = ReaderSettings.default
    @Published private(set) var isLoaded = false
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    @Published var saveError: String?
    private let repository: any ReadingRepository
    var onSaveFailure: ((ReaderSettings?, String) -> Void)?

    init(repository: any ReadingRepository, initialSettings: ReaderSettings? = nil) {
        self.repository = repository
        if let initialSettings {
            settings = initialSettings
            isLoaded = true
        }
    }

    func load() async {
        guard !isLoaded, !isLoading else { return }
        isLoading = true
        loadError = nil
        defer { isLoading = false }
        do {
            await waitForPendingSaves()
            let value = try await repository.fetchReaderSettings()
            try Task.checkCancellation()
            settings = value
            isLoaded = true
        } catch is CancellationError {
        } catch { loadError = error.localizedDescription }
    }

    func change(_ value: ReaderSettings) {
        changeNormalized(value.normalized)
    }

    func changeNormalized(_ snapshot: ReaderSettings) {
        guard isLoaded, snapshot != settings else { return }
        let baseline = settings
        settings = snapshot
        repository.readerWrites.saveSettings(snapshot, baseline: baseline, repository: repository) { [self] restored, message in
            if let restored { settings = restored }
            saveError = message
            onSaveFailure?(restored, message)
        }
    }

    static func waitForPendingSaves(repository: any ReadingRepository) async {
        await repository.readerWrites.waitForSettings()
    }

    func waitForPendingSaves() async { await Self.waitForPendingSaves(repository: repository) }
}
