import Foundation
import SwiftUI
import UIKit

struct LibrarySettingsPage: View {
    let repository: any LibraryRepository
    let statisticsStore: ReadingStatisticsStore
    let fileStore: AppFileStore
    let onOpenBook: (Book) -> Void
    let onLibraryChanged: () -> Void
    let onChange: (LibrarySettings) -> Void
    let currentSettings: LibrarySettings

    @State private var settings: LibrarySettings
    private let storageLoader: StorageUsageLoader

    init(
        repository: any LibraryRepository,
        statisticsStore: ReadingStatisticsStore,
        fileStore: AppFileStore,
        storageLoader: StorageUsageLoader,
        settings: LibrarySettings,
        onOpenBook: @escaping (Book) -> Void,
        onLibraryChanged: @escaping () -> Void,
        onChange: @escaping (LibrarySettings) -> Void
    ) {
        self.repository = repository
        self.statisticsStore = statisticsStore
        self.fileStore = fileStore
        self.onOpenBook = onOpenBook
        self.onLibraryChanged = onLibraryChanged
        self.onChange = onChange
        self.currentSettings = settings
        _settings = State(initialValue: settings)
        self.storageLoader = storageLoader
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            LibraryGroupedList {
                Section("settings.section.library") { librarySection }
                Section("settings.section.reading") {
                    SettingsNavigationRow {
                        GlobalReaderSettingsPage(repository: repository)
                    } label: {
                        Text("settings.reader.title")
                    }
                    .libraryGroupedRow()
                    Toggle("settings.resumeReading", isOn: $settings.resumesLastBookOnLaunch)
                        .libraryGroupedRow()
                }
                Section("settings.section.storage") { storageSection }
                Section("settings.section.about") {
                    SettingsNavigationRow {
                        SettingsAboutPage()
                    } label: {
                        Text("settings.section.about")
                    }
                    .libraryGroupedRow()
                }
            }
            .refreshable {
                await storageLoader.refresh()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("settings.title")
        .onAppear { storageLoader.beginSettingsAccess() }
        .onChange(of: settings) { nextSettings in
            onChange(nextSettings)
        }
        .onChange(of: currentSettings) { nextSettings in
            settings = nextSettings
        }
    }

    private var librarySection: some View {
        Group {
            SettingsNavigationRow {
                SettingsSortOrderPage(selection: $settings.sortOrder)
            } label: {
                SettingsListRow(
                    title: "settings.sortOrder",
                    value: settings.sortOrder.localizedTitle
                )
            }
            .libraryGroupedRow()

            SettingsNavigationRow {
                SettingsViewModePage(selection: $settings.viewMode)
            } label: {
                SettingsListRow(
                    title: "settings.viewMode",
                    value: settings.viewMode.localizedTitle
                )
            }
            .libraryGroupedRow()

            SettingsNavigationRow {
                BookCoverSettingsPage(selection: $settings.coverMode)
            } label: {
                SettingsListRow(title: "settings.cover", value: settings.coverMode.title)
            }
            .libraryGroupedRow()

            HStack(spacing: 16) {
                Text("settings.appearance")
                Spacer(minLength: 0)
                Picker("settings.appearance", selection: $settings.appearance) {
                    ForEach(LibrarySettings.Appearance.allCases, id: \.self) { appearance in
                        Image(systemName: appearance.symbolName)
                            .accessibilityLabel(Text(appearance.title))
                            .tag(appearance)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 156)
                .accessibilityIdentifier("settings.appearance")
            }
            .libraryGroupedRow()
        }
    }

    @ViewBuilder private var storageSection: some View {
        SettingsNavigationRow {
            StorageManagementPage(repository: repository, fileStore: fileStore,
                                  onOpenBook: onOpenBook, onLibraryChanged: onLibraryChanged, loader: storageLoader)
        } label: {
            HStack {
                Text("storage.title")
                Spacer()
                StorageUsageValue(loader: storageLoader)
            }
        }
        .libraryGroupedRow()

        SettingsNavigationRow {
            ReadingStatisticsSettingsPage(store: statisticsStore, isEnabled: $settings.recordsReadingTime)
        } label: {
            SettingsListRow(title: "statistics.title", value: settings.recordsReadingTime ? "statistics.on" : "statistics.off")
        }
        .libraryGroupedRow()
    }
}

struct ReadingStatisticsSettingsPage: View {
    let store: ReadingStatisticsStore
    @Binding var isEnabled: Bool
    @State private var confirmsClear = false
    @State private var isClearing = false
    @State private var didClear = false
    @State private var clearError: String?

    var body: some View {
        LibraryGroupedList {
            Section {
                Toggle("statistics.enabled", isOn: $isEnabled)
                    .libraryGroupedRow()
            } footer: {
                Text("statistics.notes")
            }
            Section {
                Button("statistics.clear", role: .destructive) { confirmsClear = true }
                    .disabled(isClearing || didClear)
                    .libraryGroupedRow()
            } footer: {
                if didClear { Text("statistics.cleared") }
            }
        }
        .navigationTitle("statistics.title")
        .navigationBarTitleDisplayMode(.inline)
        .alert("statistics.clear.confirm", isPresented: $confirmsClear) {
            Button("statistics.clear", role: .destructive) { Task { await clear() } }
            Button("common.cancel", role: .cancel) {}
        } message: { Text("statistics.clear.message") }
        .alert("statistics.clearError", isPresented: Binding(get: { clearError != nil }, set: { if !$0 { clearError = nil } })) {
            Button("common.ok") {}
        } message: { Text(verbatim: clearError ?? "") }
    }

    @MainActor private func clear() async {
        guard !isClearing else { return }
        isClearing = true
        defer { isClearing = false }
        do {
            try await store.clear()
            didClear = true
        } catch {
            clearError = error.localizedDescription
        }
    }
}

struct BookCoverSettingsPage: View {
    @Binding var selection: BookCoverMode

    private static let samples: [(UUID, String)] = [
        (UUID(uuid: (0, 24, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)), "北岸来信"),
        (UUID(uuid: (1, 28, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)), "山中小记"),
        (UUID(uuid: (2, 26, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)), "长街灯火")
    ]

    var body: some View {
        LibraryGroupedList {
            ForEach(BookCoverMode.allCases, id: \.self) { mode in
                Button { selection = mode } label: {
                    VStack(spacing: 12) {
                        SettingsOptionRow(title: mode.title, isSelected: selection == mode)
                        HStack(spacing: 12) {
                            ForEach(Self.samples, id: \.0) { id, title in
                                BookCoverPlaceholder(bookID: id, title: title, initialFontSize: 28)
                                    .aspectRatio(BookCoverStyle.aspectRatio, contentMode: .fit)
                                    .frame(maxWidth: 76)
                            }
                        }
                        .environment(\.bookCoverMode, mode)
                        .accessibilityHidden(true)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(mode.title))
                .accessibilityAddTraits(selection == mode ? .isSelected : [])
                .libraryGroupedRow()
            }
        }
        .navigationTitle("settings.cover")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct StorageUsageValue: View {
    @ObservedObject var loader: StorageUsageLoader

    var body: some View {
        if let text = loader.totalText {
            Text(text).foregroundColor(.secondary).monospacedDigit()
        }
    }
}

/// 可见内容与导航链接并列，避免旧系统离场时将链接标签整体灰显。
struct SettingsNavigationRow<Destination: View, Label: View>: View {
    private let destination: () -> Destination
    private let label: () -> Label

    init(@ViewBuilder destination: @escaping () -> Destination, @ViewBuilder label: @escaping () -> Label) {
        self.destination = destination
        self.label = label
    }

    var body: some View {
        ZStack {
            NavigationLink(destination: destination) { EmptyView() }
                .opacity(0)

            HStack(spacing: 8) {
                // 标签占满剩余宽度；弹性留白只由标签内部管理，数值与箭头固定相邻。
                label()
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(Color(uiColor: .tertiaryLabel))
            }
            .foregroundColor(.primary)
            .allowsHitTesting(false)
        }
        .contentShape(Rectangle())
        // 透明链接和可见标签对辅助功能合为一个有名称的原生导航入口。
        .accessibilityRepresentation {
            NavigationLink(destination: destination, label: label)
        }
    }
}

struct SettingsAboutPage: View {
    var body: some View {
        LibraryGroupedList {
            Section {
                VStack(spacing: 18) {
                    Image("AboutAppIcon")
                        .resizable()
                        .frame(width: 88, height: 88)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .accessibilityLabel(Text("app.title"))
                    Text("v" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"))
                        .font(.body.monospacedDigit())
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
                .libraryGroupedRow()
            }
        }
        .navigationTitle("settings.section.about")
        .navigationBarTitleDisplayMode(.inline)
    }
}


private struct SettingsSortOrderPage: View {
    @Binding var selection: LibrarySettings.SortOrder

    var body: some View {
        SettingsOptionListPage(title: "settings.sortOrder") {
            ForEach(LibrarySettings.SortOrder.allCases, id: \.self) { sortOrder in
                Button {
                    selection = sortOrder
                } label: {
                    SettingsOptionRow(
                        title: sortOrder.localizedTitle,
                        isSelected: selection == sortOrder
                    )
                }
                .buttonStyle(.plain)
                .libraryGroupedRow()
                .accessibilityAddTraits(selection == sortOrder ? .isSelected : [])
            }
        }
    }
}

struct SettingsViewModePage: View {
    @Binding var selection: LibrarySettings.ViewMode

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            LibraryGroupedList {
                Section {
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(LibrarySettings.ViewMode.allCases, id: \.self) { mode in
                            let isSelected = selection == mode
                            Button {
                                selection = mode
                            } label: {
                                VStack(spacing: 0) {
                                    SettingsViewModeThumbnail(mode: mode)
                                        .padding(.bottom, 13)

                                    Text(mode.localizedTitle)
                                        .font(.body)
                                        .foregroundColor(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(.bottom, 9)

                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 22, weight: isSelected ? .regular : .light))
                                        .foregroundColor(isSelected ? .accentColor : Color(uiColor: .tertiaryLabel))
                                        .accessibilityHidden(true)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(mode.localizedTitle))
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .accessibilityIdentifier("settings.viewMode.\(mode.rawValue)")
                        }
                    }
                    .padding(.top, 16)
                    .padding(.bottom, 12)
                    .libraryGroupedRow()
                }
            }
        }
        .navigationTitle("settings.viewMode")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 仅用纯几何封面矩形与横线示意布局，不读取真实书籍或进度。
/// 缩略图背景沿用书架页底色（.systemGray6），封面块使用加深一档的 .systemGray4 保证小尺寸清晰度。
private struct SettingsViewModeThumbnail: View {
    let mode: LibrarySettings.ViewMode

    private static let listLineRatios: [(CGFloat, CGFloat)] = [
        (1.00, 0.64),
        (0.76, 0.50),
        (0.88, 0.62),
        (0.70, 0.44)
    ]

    var body: some View {
        RoundedRectangle(cornerRadius: 15, style: .continuous)
            .fill(LibraryPageStyle.background)
            .frame(width: 72, height: 132)
            .overlay {
                if mode == .list {
                    listSchematic
                } else {
                    gridSchematic
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .strokeBorder(Color(uiColor: .separator).opacity(0.6), lineWidth: 0.75)
            }
            .accessibilityHidden(true)
    }

    private var listSchematic: some View {
        VStack(spacing: 0) {
            ForEach(Array(Self.listLineRatios.enumerated()), id: \.offset) { index, ratios in
                HStack(spacing: 6) {
                    coverBlock
                        .frame(width: 13, height: 18)

                    VStack(alignment: .leading, spacing: 3.5) {
                        Capsule()
                            .fill(Color(uiColor: .systemGray2))
                            .frame(width: 35 * ratios.0, height: 2.5)
                        Capsule()
                            .fill(Color(uiColor: .systemGray4))
                            .frame(width: 35 * ratios.1, height: 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if index < Self.listLineRatios.count - 1 {
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 9)
    }

    private var gridSchematic: some View {
        VStack(spacing: 4.5) {
            ForEach(0..<4, id: \.self) { _ in
                HStack(spacing: 4.5) {
                    ForEach(0..<3, id: \.self) { _ in
                        coverBlock
                            .aspectRatio(3.0 / 4.0, contentMode: .fit)
                    }
                }
            }
        }
        .padding(.vertical, 12)
        .padding(.horizontal, 9)
    }

    private var coverBlock: some View {
        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
            .fill(Color(uiColor: .systemGray4))
            .overlay {
                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                    .strokeBorder(Color(uiColor: .separator).opacity(0.25), lineWidth: 0.5)
            }
    }
}

private struct SettingsOptionListPage<Content: View>: View {
    let title: LocalizedStringKey
    private let content: () -> Content

    init(
        title: LocalizedStringKey,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.content = content
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            LibraryGroupedList {
                Section { content() }
            }

        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}


struct SettingsListRow: View {
    @Environment(\.sizeCategory) private var sizeCategory
    let title: LocalizedStringKey
    let value: LocalizedStringKey

    var body: some View {
        Group {
            if sizeCategory.isAccessibilityCategory {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).foregroundColor(.primary)
                    Text(value).foregroundColor(.secondary)
                }
            } else {
                HStack(spacing: 12) {
                    Text(title).foregroundColor(.primary)
                    Spacer(minLength: 16)
                    Text(value).foregroundColor(.secondary)
                }
            }
        }
        .font(.body)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct SettingsOptionRow: View {
    let title: LocalizedStringKey
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body)
                .foregroundColor(.primary)

            Spacer(minLength: 16)

            if isSelected {
                Image(systemName: "checkmark")
                    .font(.body.weight(.semibold))
                    .foregroundColor(.accentColor)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}


extension LibrarySettings.Appearance {
    var title: LocalizedStringKey { LocalizedStringKey("settings.appearance." + rawValue) }
    var symbolName: String {
        switch self {
        case .system: return "desktopcomputer"
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        }
    }
}

struct GlobalReaderSettingsPage: View {
    @StateObject private var model: GlobalReaderSettingsModel
    @State private var confirmsReset = false

    private enum AlertKind: Identifiable {
        case reset
        case saveError(String)
        var id: String {
            switch self { case .reset: return "reset"; case .saveError(let message): return "save-" + message }
        }
    }

    init(repository: any LibraryRepository) {
        _model = StateObject(wrappedValue: GlobalReaderSettingsModel(repository: repository))
    }

    private func binding<Value>(_ keyPath: WritableKeyPath<ReaderSettings, Value>) -> Binding<Value> {
        Binding(get: { model.settings[keyPath: keyPath] }, set: {
            var next = model.settings
            next[keyPath: keyPath] = $0
            model.change(next)
        })
    }

    var body: some View {
        LibraryGroupedList {
            if model.isLoaded {
                Section("settings.reader.page") {
                    SettingsNavigationRow {
                        ReaderSettingsChoicePage(title: "reader.settings.pageTurn", selection: binding(\.pageMode), titleForValue: { $0.readerV2Title })
                    } label: {
                        SettingsListRow(title: "reader.settings.pageTurn", value: LocalizedStringKey(model.settings.pageMode.readerV2Title))
                    }.libraryGroupedRow()
                    SettingsNavigationRow {
                        ReaderSettingsChoicePage(title: "reader.settings.theme", selection: binding(\.theme), titleForValue: { $0.readerV2Title })
                    } label: {
                        SettingsListRow(title: "reader.settings.theme", value: LocalizedStringKey(model.settings.theme.readerV2Title))
                    }.libraryGroupedRow()
                    Stepper(value: binding(\.fontSize), in: ReaderSettings.minimumFontSize...ReaderSettings.maximumFontSize, step: 1) {
                        Text(String(format: NSLocalizedString("settings.reader.fontSize", comment: ""), Int(model.settings.fontSize)))
                    }.libraryGroupedRow()
                    Stepper(value: binding(\.autoReadSpeed), in: ReaderSettings.minimumAutoReadSpeed...ReaderSettings.maximumAutoReadSpeed, step: 5) {
                        Text(String(format: NSLocalizedString("settings.reader.autoReadSpeed", comment: ""), model.settings.autoReadSpeed))
                    }.libraryGroupedRow()
                    SettingsNavigationRow {
                        GlobalReaderLayoutPage(model: model)
                    } label: {
                        SettingsListRow(title: "reader.settings.layoutPreset", value: LocalizedStringKey(model.settings.layoutPreset.readerV2Title))
                    }.libraryGroupedRow()
                }
                Section("settings.reader.screen") {
                    Toggle("reader.settings.keepScreenAwake", isOn: binding(\.keepScreenAwake)).libraryGroupedRow()
                    Toggle("reader.settings.autoHideStatusBar", isOn: binding(\.autoHideStatusBar)).libraryGroupedRow()
                    Toggle("reader.settings.autoHideHomeIndicator", isOn: binding(\.autoHideHomeIndicator)).libraryGroupedRow()
                    Toggle("reader.settings.edgeSwipeBack", isOn: binding(\.edgeSwipeBackEnabled)).libraryGroupedRow()
                }
                Section("reader.settings.widgets.group") {
                    widgetToggle("reader.settings.widgets.chapterTitle", \.chapterTitle)
                    widgetToggle("reader.settings.widgets.batteryPercentage", \.batteryPercentage)
                    widgetToggle("reader.settings.widgets.batteryIcon", \.batteryIcon)
                    widgetToggle("reader.settings.widgets.time", \.time)
                    widgetToggle("reader.settings.widgets.chapterPageProgress", \.chapterPageProgress)
                    widgetToggle("reader.settings.widgets.globalProgress", \.globalProgress)
                }
                Section("reader.more.pageTouchAreas") {
                    SettingsNavigationRow {
                        GlobalReaderTouchAreasPage(model: model)
                    } label: {
                        Text("settings.reader.touchAreas")
                    }.libraryGroupedRow()
                }
                Section {
                    Button("settings.reader.reset", role: .destructive) { confirmsReset = true }.libraryGroupedRow()
                }
            } else {
                Section {
                    if model.isLoading || model.loadError == nil {
                        ProgressView("settings.reader.loading").libraryGroupedRow()
                    } else {
                        VStack(alignment: .leading, spacing: 12) {
                            Text(model.loadError ?? "").foregroundColor(.secondary)
                            Button("common.retry") { Task { await model.load() } }
                        }.libraryGroupedRow()
                    }
                }
            }
        }
        .navigationTitle("settings.reader.title")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarHidden(false)
        .task { await model.load() }
        .alert(item: Binding<AlertKind?>(get: {
            if let message = model.saveError { return .saveError(message) }
            return confirmsReset ? .reset : nil
        }, set: { if $0 == nil { confirmsReset = false; model.saveError = nil } })) { alert in
            switch alert {
            case .reset:
                return Alert(title: Text("settings.reader.reset"), message: Text("settings.reader.reset.message"),
                    primaryButton: .destructive(Text("common.confirm")) { model.change(.default) }, secondaryButton: .cancel())
            case .saveError(let message):
                return Alert(title: Text("settings.save.error"), message: Text(message), dismissButton: .default(Text("common.ok")))
            }
        }
    }

    private func widgetToggle(_ title: LocalizedStringKey, _ keyPath: WritableKeyPath<ReaderSettings.WidgetVisibility, Bool>) -> some View {
        Toggle(title, isOn: Binding(get: { model.settings.widgetVisibility[keyPath: keyPath] }, set: {
            var next = model.settings
            next.widgetVisibility[keyPath: keyPath] = $0
            model.change(next)
        })).libraryGroupedRow()
    }
}

struct ReaderSettingsChoicePage<Value: CaseIterable & Hashable>: View where Value.AllCases: RandomAccessCollection {
    let title: LocalizedStringKey
    @Binding var selection: Value
    let titleForValue: (Value) -> String

    var body: some View {
        SettingsOptionListPage(title: title) {
            ForEach(Value.allCases, id: \.self) { value in
                Button { selection = value } label: {
                    SettingsOptionRow(title: LocalizedStringKey(titleForValue(value)), isSelected: selection == value)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selection == value ? .isSelected : [])
                .libraryGroupedRow()
            }
        }
    }
}

struct GlobalReaderTouchAreasPage: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.setTouchAreasStatusBarHidden) private var setStatusBarHidden
    @ObservedObject var model: GlobalReaderSettingsModel

    var body: some View {
        ReaderTouchAreasEditor(settings: model.settings, onStatusBarHiddenChange: setStatusBarHidden, onSave: { edited in
            // 复用编辑页仅交付触区，避免退出时覆盖其他阅读偏好。
            var next = model.settings
            next.touchAreaMap = edited.touchAreaMap
            model.change(next)
        }, onClose: { dismiss() })
        .ignoresSafeArea()
        .navigationBarHidden(true)
    }
}

private struct TouchAreasStatusBarHiddenKey: EnvironmentKey {
    static let defaultValue: (Bool) -> Void = { _ in }
}

extension EnvironmentValues {
    var setTouchAreasStatusBarHidden: (Bool) -> Void {
        get { self[TouchAreasStatusBarHiddenKey.self] }
        set { self[TouchAreasStatusBarHiddenKey.self] = newValue }
    }
}

struct ReaderTouchAreasEditor: UIViewControllerRepresentable {
    let settings: ReaderSettings
    var onStatusBarHiddenChange: ((Bool) -> Void)? = nil
    let onSave: (ReaderSettings) -> Void
    let onClose: () -> Void

    func makeUIViewController(context: Context) -> ReaderPageTouchAreasViewController {
        ReaderPageTouchAreasViewController(settings: settings, onClose: onClose,
            onStatusBarHiddenChange: onStatusBarHiddenChange, onSave: onSave)
    }

    func updateUIViewController(_ controller: ReaderPageTouchAreasViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: ReaderPageTouchAreasViewController, coordinator: ()) {
        // SwiftUI 的宿主完成退出才拆卸子控制器，取消侧滑不会提前保存。
        DispatchQueue.main.async { controller.saveSettingsIfNeeded() }
    }
}

struct GlobalReaderLayoutPage: View {
    @ObservedObject var model: GlobalReaderSettingsModel
    private typealias Adjustment = ReaderSettings.LayoutAdjustment

    var body: some View {
        LibraryGroupedList {
            Section {
                ForEach(ReaderSettings.LayoutPreset.allCases, id: \.self) { preset in
                    Button {
                        var next = model.settings
                        next.layoutPreset = preset
                        model.change(next)
                    } label: {
                        SettingsOptionRow(title: LocalizedStringKey(preset.readerV2Title), isSelected: model.settings.layoutPreset == preset)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(model.settings.layoutPreset == preset ? .isSelected : [])
                    .libraryGroupedRow()
                }
            }
            if model.settings.layoutPreset == .custom {
                ForEach(Adjustment.Group.allCases, id: \.self) { group in
                    Section(LocalizedStringKey(group.titleKey)) { adjustments(Adjustment.allCases.filter { $0.group == group }) }
                }
            }
        }
        .navigationTitle("reader.settings.layoutPreset")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func adjustments(_ items: [Adjustment]) -> some View {
        ForEach(items, id: \.self) { adjustment in
            let value = adjustment.value(in: model.settings.effectiveLayout)
            Stepper(value: Binding(get: {
                adjustment.value(in: model.settings.effectiveLayout)
            }, set: { change(adjustment, value: $0) }), in: adjustment.range, step: adjustment.step) {
                HStack {
                    Text(LocalizedStringKey(adjustment.titleKey))
                    Spacer()
                    Text(adjustment.formattedValue(value)).foregroundColor(.secondary).monospacedDigit()
                }
            }.libraryGroupedRow()
        }
    }

    private func change(_ adjustment: Adjustment, value: Double) {
        var next = model.settings
        var values = next.effectiveLayout
        adjustment.apply(delta: value - adjustment.value(in: values), to: &values)
        next.layoutPreset = .custom
        next.customLayoutValues = values
        model.change(next)
    }
}
