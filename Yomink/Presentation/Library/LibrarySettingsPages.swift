import Foundation
import SwiftUI
import UIKit

struct LibrarySettingsPage: View {
    let repository: any LibraryRepository
    let fileStore: AppFileStore
    let onOpenBook: (Book) -> Void
    let onLibraryChanged: () -> Void
    let onChange: (LibrarySettings) -> Void
    let currentSettings: LibrarySettings

    @State private var settings: LibrarySettings
    @State private var storageBytes: Int64?

    init(
        repository: any LibraryRepository,
        fileStore: AppFileStore,
        settings: LibrarySettings,
        onOpenBook: @escaping (Book) -> Void,
        onLibraryChanged: @escaping () -> Void,
        onChange: @escaping (LibrarySettings) -> Void
    ) {
        self.repository = repository
        self.fileStore = fileStore
        self.onOpenBook = onOpenBook
        self.onLibraryChanged = onLibraryChanged
        self.onChange = onChange
        self.currentSettings = settings
        _settings = State(initialValue: settings)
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
                            .background(SettingsNavigationStateProbe(name: "reading-link"))
                    }
                    .libraryGroupedRow()
                    Toggle("settings.resumeReading", isOn: $settings.resumesLastBookOnLaunch)
                        .background(SettingsNavigationStateProbe(name: "startup-toggle"))
                        .libraryGroupedRow()
                }
                Section("settings.section.storage") { storageSection }
                Section("settings.section.about") {
                    SettingsNavigationRow {
                        SettingsAboutPage()
                    } label: {
                        Text("settings.section.about")
                            .background(SettingsNavigationStateProbe(name: "about-link"))
                    }
                    .libraryGroupedRow()
                }
            }

        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("settings.title")
        .background(SettingsNavigationControllerProbe().frame(width: 0, height: 0))
        .task {
            do {
                async let books = repository.fetchBooks(scope: .all, sortOrder: .lastReadAt)
                async let groups = repository.fetchGroups()
                let snapshot = await StorageUsageScanner.snapshot(fileStore: fileStore, books: try await books, groups: try await groups)
                guard !Task.isCancelled else { return }
                storageBytes = snapshot.totalBytes
            } catch { storageBytes = nil }
        }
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
                .background(SettingsNavigationStateProbe(name: "sort-link"))
            }
            .libraryGroupedRow()

            SettingsNavigationRow {
                SettingsViewModePage(selection: $settings.viewMode)
            } label: {
                SettingsListRow(
                    title: "settings.viewMode",
                    value: settings.viewMode.localizedTitle
                )
                .background(SettingsNavigationStateProbe(name: "view-mode-link"))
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
            .background(SettingsNavigationStateProbe(name: "appearance-picker"))
            .libraryGroupedRow()
        }
    }

    private var storageSection: some View {
        SettingsNavigationRow {
            StorageManagementPage(repository: repository, fileStore: fileStore,
                                  onOpenBook: onOpenBook, onLibraryChanged: onLibraryChanged)
        } label: {
            HStack {
                Text("storage.title")
                Spacer()
                Text(storageBytes.map { StorageByteCountFormatter.string(from: $0) } ?? "—")
                    .foregroundColor(.secondary)
            }
        }
        .background(SettingsNavigationStateProbe(name: "storage-link"))
        .libraryGroupedRow()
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
    @State private var showsNavigationDiagnostics = false

    var body: some View {
        VStack(spacing: 18) {
            Image("AboutAppIcon")
                .resizable()
                .frame(width: 88, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .accessibilityLabel(Text("app.title"))
            Text("v" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"))
                .font(.body.monospacedDigit())
                .onLongPressGesture { showsNavigationDiagnostics = true }
        }
        .sheet(isPresented: $showsNavigationDiagnostics) {
            ActivityPresenter(activityItems: [SettingsNavigationDiagnostics.report()])
        }
        .padding(.top, 48)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(LibraryPageStyle.background.ignoresSafeArea())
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
    let title: LocalizedStringKey
    let value: LocalizedStringKey

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.body)
                .foregroundColor(.primary)

            Spacer(minLength: 16)

            Text(value)
                .font(.body)
                .foregroundColor(.secondary)
                .lineLimit(1)

        }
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

/// 排队保存每一次编辑，页面关闭也不会取消已提交的写入，避免后写入被旧快照覆盖。
@MainActor
final class GlobalReaderSettingsModel: ObservableObject {
    @Published private(set) var settings = ReaderSettings.default
    @Published private(set) var isLoaded = false
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?
    private let repository: any LibraryRepository
    private var persisted = ReaderSettings.default
    private var saveTask: Task<Void, Never>?
    private var changeGeneration = 0
    var onSaveFailure: ((ReaderSettings?, String) -> Void)?

    init(repository: any LibraryRepository, initialSettings: ReaderSettings? = nil) {
        self.repository = repository
        if let initialSettings {
            settings = initialSettings.normalized
            persisted = settings
            isLoaded = true
        }
    }

    func load() async {
        guard !isLoaded, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let value = try await repository.fetchReaderSettings().normalized
            try Task.checkCancellation()
            settings = value
            persisted = value
            isLoaded = true
        } catch is CancellationError {
        } catch { errorMessage = error.localizedDescription }
    }

    func change(_ value: ReaderSettings) {
        guard isLoaded else { return }
        let snapshot = value.normalized
        guard snapshot != settings else { return }
        settings = snapshot
        changeGeneration += 1
        let generation = changeGeneration
        let previous = saveTask
        saveTask = Task {
            await previous?.value
            do {
                try await repository.saveReaderSettings(snapshot)
                persisted = snapshot
            } catch {
                let restored = changeGeneration == generation ? persisted : nil
                if let restored { settings = restored }
                errorMessage = error.localizedDescription
                onSaveFailure?(restored, error.localizedDescription)
            }
        }
    }

    func waitForPendingSaves() async { await saveTask?.value }
}

struct GlobalReaderSettingsPage: View {
    @StateObject private var model: GlobalReaderSettingsModel
    @State private var confirmsReset = false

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
                    Stepper(value: binding(\.autoReadSpeed), in: ReaderSettings.minimumAutoReadSpeed...ReaderSettings.maximumAutoReadSpeed, step: 1) {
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
                    if model.isLoading { ProgressView("settings.reader.loading") }
                    else { Button("bootstrap.retry") { Task { await model.load() } } }
                }
            }
        }
        .navigationTitle("settings.reader.title")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarHidden(false)
        .task { await model.load() }
        .alert("settings.reader.reset", isPresented: $confirmsReset) {
            Button("common.cancel", role: .cancel) {}
            Button("common.confirm", role: .destructive) { model.change(.default) }
        } message: { Text("settings.reader.reset.message") }
        .alert("settings.save.error", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("common.ok", role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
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
    @ObservedObject var model: GlobalReaderSettingsModel

    var body: some View {
        ReaderTouchAreasEditor(settings: model.settings, onSave: { edited in
            // 复用编辑页仅交付触区，避免退出时覆盖其他阅读偏好。
            var next = model.settings
            next.touchAreaMap = edited.touchAreaMap
            model.change(next)
        }, onClose: { dismiss() })
        .ignoresSafeArea()
        .navigationBarHidden(true)
    }
}

struct ReaderTouchAreasEditor: UIViewControllerRepresentable {
    let settings: ReaderSettings
    let onSave: (ReaderSettings) -> Void
    let onClose: () -> Void

    func makeUIViewController(context: Context) -> ReaderPageTouchAreasViewController {
        ReaderPageTouchAreasViewController(settings: settings, onClose: onClose, onSave: onSave)
    }

    func updateUIViewController(_ controller: ReaderPageTouchAreasViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: ReaderPageTouchAreasViewController, coordinator: ()) {
        // SwiftUI 的宿主完成退出才拆卸子控制器，取消侧滑不会提前保存。
        DispatchQueue.main.async { controller.saveSettingsIfNeeded() }
    }
}

struct GlobalReaderLayoutPage: View {
    @ObservedObject var model: GlobalReaderSettingsModel
    private typealias Adjustment = ReaderV2SettingsPanelView.LayoutAdjustment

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
                Section("reader.settings.layout.bodyGroup") { adjustments(Array(Adjustment.allCases.prefix(9))) }
                Section("reader.settings.layout.titleGroup") { adjustments(Array(Adjustment.allCases.dropFirst(9).prefix(5))) }
                Section("reader.settings.layout.widgetGroup") { adjustments(Array(Adjustment.allCases.suffix(4))) }
            }
        }
        .navigationTitle("reader.settings.layoutPreset")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func adjustments(_ items: [Adjustment]) -> some View {
        ForEach(items, id: \.self) { adjustment in
            let value = adjustment.value(in: ReaderThemeManager.layoutValues(from: model.settings))
            Stepper(onIncrement: { change(adjustment, delta: adjustment.step) },
                    onDecrement: { change(adjustment, delta: -adjustment.step) }) {
                HStack {
                    Text(LocalizedStringKey(adjustment.titleKey))
                    Spacer()
                    Text(adjustment.formattedValue(value)).foregroundColor(.secondary).monospacedDigit()
                }
            }.libraryGroupedRow()
        }
    }

    private func change(_ adjustment: Adjustment, delta: Double) {
        var next = model.settings
        var values = ReaderThemeManager.layoutValues(from: next)
        adjustment.apply(delta: delta, to: &values)
        next.layoutPreset = .custom
        next.customLayoutValues = values
        model.change(next)
    }
}


/// 临时定位旧系统导航行灰显，只记录状态，不覆盖系统的启用、透明度或着色行为。
@MainActor
enum SettingsNavigationDiagnostics {
    private static var events: [String] = []

    static func record(_ message: String) {
        let timestamp = String(format: "%.3f", ProcessInfo.processInfo.systemUptime)
        events.append("\(timestamp) \(message)")
        if events.count > 180 { events.removeFirst(events.count - 180) }
    }

    static func capture(_ stage: String, controller: UIViewController) {
        let navigation = controller.navigationController
        record("\(stage) stack=\(navigation?.viewControllers.count ?? 0) top=\(navigation?.topViewController === controller) interactive=\(controller.transitionCoordinator?.isInteractive == true)")
        guard let view = controller.viewIfLoaded else { return }
        var states: [String] = []
        func visit(_ view: UIView, depth: Int, inheritedAlpha: CGFloat) {
            guard depth < 18, states.count < 100, !view.isHidden else { return }
            let alpha = inheritedAlpha * view.alpha
            let control = view as? UIControl
            let name = String(describing: type(of: view))
            if depth == 0 || control != nil || view is UITableViewCell || view.alpha < 0.99 || view.tintAdjustmentMode == .dimmed {
                states.append("\(name):alpha=\(String(format: "%.3f", Double(alpha))),tint=\(view.tintAdjustmentMode.rawValue),enabled=\(control.map { String($0.isEnabled) } ?? "n/a"),interaction=\(view.isUserInteractionEnabled)")
            }
            for child in view.subviews { visit(child, depth: depth + 1, inheritedAlpha: alpha) }
        }
        visit(view, depth: 0, inheritedAlpha: 1)
        record(states.joined(separator: " | "))
    }

    static func report() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "设置导航诊断\niOS \(UIDevice.current.systemVersion) / v\(version)(\(build))\n" + events.joined(separator: "\n")
    }
}

private struct SettingsNavigationStateProbe: View {
    @Environment(\.isEnabled) private var isEnabled
    let name: String

    var body: some View {
        Color.clear
            .onAppear { SettingsNavigationDiagnostics.record("\(name) appear isEnabled=\(isEnabled)") }
            .onChange(of: isEnabled) { SettingsNavigationDiagnostics.record("\(name) isEnabled=\($0)") }
            .onDisappear { SettingsNavigationDiagnostics.record("\(name) disappear isEnabled=\(isEnabled)") }
            .accessibilityHidden(true)
    }
}

private struct SettingsNavigationControllerProbe: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}

    final class Controller: UIViewController {
        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
        }

        private var pageController: UIViewController {
            var page: UIViewController = self
            while let parent = page.parent, !(parent is UINavigationController) { page = parent }
            return page
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            SettingsNavigationDiagnostics.capture("settings appeared", controller: pageController)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let page = pageController
            SettingsNavigationDiagnostics.capture("settings willDisappear", controller: page)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                SettingsNavigationDiagnostics.capture("settings transition frame", controller: page)
            }
            transitionCoordinator?.notifyWhenInteractionChanges { context in
                SettingsNavigationDiagnostics.capture("settings interaction cancelled=\(context.isCancelled)", controller: page)
            }
            transitionCoordinator?.animate(alongsideTransition: nil) { context in
                SettingsNavigationDiagnostics.capture("settings completed cancelled=\(context.isCancelled)", controller: page)
            }
        }
    }
}
