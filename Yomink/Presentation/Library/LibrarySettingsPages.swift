import Foundation
import SwiftUI
import UIKit

struct LibrarySettingsPage: View {
    @Environment(\.dismiss) private var dismiss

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
                    NavigationLink {
                        GlobalReaderSettingsPage(repository: repository)
                    } label: { Text("settings.reader.title") }
                    .libraryGroupedRow()
                }
                Section("settings.section.storage") { storageSection }
                Section("settings.section.about") {
                    HStack(spacing: 16) {
                        Image("AboutAppIcon")
                            .resizable().frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .accessibilityHidden(true)
                        Text("v" + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"))
                            .font(.body.monospacedDigit())
                    }
                    .padding(.vertical, 6)
                    .libraryGroupedRow()
                }
            }

        }
        .navigationBarBackButtonHidden(true)
        .background(InteractivePopGestureRestorer())
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("settings.title")
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                BackTextButton {
                    dismiss()
                }
            }
        }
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
            NavigationLink {
                SettingsSortOrderPage(selection: $settings.sortOrder)
            } label: {
                SettingsListRow(
                    title: "settings.sortOrder",
                    value: settings.sortOrder.localizedTitle
                )
            }
            .buttonStyle(.plain)
            .libraryGroupedRow()

            NavigationLink {
                SettingsViewModePage(selection: $settings.viewMode)
            } label: {
                SettingsListRow(
                    title: "settings.viewMode",
                    value: settings.viewMode.localizedTitle
                )
            }
            .buttonStyle(.plain)
            .libraryGroupedRow()

            VStack(alignment: .leading, spacing: 10) {
                Text("settings.appearance")
                Picker("settings.appearance", selection: $settings.appearance) {
                    ForEach(LibrarySettings.Appearance.allCases, id: \.self) { appearance in
                        Image(systemName: appearance.symbolName)
                            .accessibilityLabel(Text(appearance.title))
                            .tag(appearance)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("settings.appearance")
            }
            .padding(.vertical, 5)
            .libraryGroupedRow()
            Toggle("settings.resumeReading", isOn: $settings.resumesLastBookOnLaunch)
                .libraryGroupedRow()
        }
    }

    private var storageSection: some View {
        NavigationLink {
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
        .libraryGroupedRow()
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
        ScrollView {
            HStack(alignment: .top, spacing: 16) {
                ForEach(LibrarySettings.ViewMode.allCases, id: \.self) { mode in
                    Button {
                        selection = mode
                    } label: {
                        VStack(spacing: 12) {
                            SettingsViewModeThumbnail(mode: mode, isSelected: selection == mode)
                                .frame(width: 112)
                            Image(systemName: selection == mode ? "largecircle.fill.circle" : "circle")
                                .font(.system(size: 22))
                                .foregroundColor(selection == mode ? .accentColor : Color(uiColor: .tertiaryLabel))
                                .accessibilityHidden(true)
                            Text(mode.localizedTitle)
                                .font(.body)
                                .foregroundColor(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(mode.localizedTitle))
                    .accessibilityAddTraits(selection == mode ? .isSelected : [])
                    .accessibilityIdentifier("settings.viewMode.\(mode.rawValue)")
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 24)
        }
        .background(LibraryPageStyle.background.ignoresSafeArea())
        .navigationTitle("settings.viewMode")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 只用封面矩形和横线示意布局，不加载真实书籍或进度。
private struct SettingsViewModeThumbnail: View {
    let mode: LibrarySettings.ViewMode
    let isSelected: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 13, style: .continuous)
            .fill(LibraryPageStyle.surface)
            .aspectRatio(3.0 / 4.0, contentMode: .fit)
            .overlay {
                if isSelected {
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .fill(Color.accentColor.opacity(0.05))
                }
            }
            .overlay {
                if mode == .list {
                    VStack(spacing: 10) {
                        ForEach(0..<3, id: \.self) { _ in
                            HStack(spacing: 6) {
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(Color(uiColor: .systemGray3))
                                    .frame(width: 18, height: 24)
                                VStack(alignment: .leading, spacing: 5) {
                                    Capsule().fill(Color(uiColor: .systemGray3)).frame(height: 3)
                                    Capsule().fill(Color(uiColor: .systemGray4)).frame(height: 3)
                                        .padding(.trailing, 9)
                                }
                            }
                        }
                    }
                    .padding(12)
                } else {
                    VStack(spacing: 6) {
                        ForEach(0..<3, id: \.self) { _ in
                            HStack(spacing: 6) {
                                ForEach(0..<3, id: \.self) { _ in
                                    RoundedRectangle(cornerRadius: 3)
                                        .fill(Color(uiColor: .systemGray3))
                                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
                                }
                            }
                        }
                    }
                    .padding(12)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor : Color(uiColor: .systemGray4), lineWidth: 2)
            }
            .accessibilityHidden(true)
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


private struct SettingsListRow: View {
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

    init(repository: any LibraryRepository) { self.repository = repository }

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
        let previous = saveTask
        saveTask = Task {
            await previous?.value
            do {
                try await repository.saveReaderSettings(snapshot)
                persisted = snapshot
            } catch {
                if settings == snapshot { settings = persisted }
                errorMessage = error.localizedDescription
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
                    Picker("reader.settings.pageTurn", selection: binding(\.pageMode)) {
                        ForEach(ReaderSettings.PageMode.allCases, id: \.self) { Text($0.readerV2Title).tag($0) }
                    }.libraryGroupedRow()
                    Picker("reader.settings.theme", selection: binding(\.theme)) {
                        ForEach(ReaderSettings.Theme.allCases, id: \.self) { Text($0.readerV2Title).tag($0) }
                    }.libraryGroupedRow()
                    Stepper(value: binding(\.fontSize), in: ReaderSettings.minimumFontSize...ReaderSettings.maximumFontSize, step: 1) {
                        Text(String(format: NSLocalizedString("settings.reader.fontSize", comment: ""), Int(model.settings.fontSize)))
                    }.libraryGroupedRow()
                    Stepper(value: binding(\.autoReadSpeed), in: ReaderSettings.minimumAutoReadSpeed...ReaderSettings.maximumAutoReadSpeed, step: 0.5) {
                        Text(String(format: NSLocalizedString("settings.reader.autoReadSpeed", comment: ""), model.settings.autoReadSpeed))
                    }.libraryGroupedRow()
                    Picker("reader.settings.layoutPreset", selection: binding(\.layoutPreset)) {
                        ForEach(ReaderSettings.LayoutPreset.allCases, id: \.self) { Text($0.readerV2Title).tag($0) }
                    }.libraryGroupedRow()
                    NavigationLink("settings.reader.layout") { GlobalReaderLayoutPage(model: model) }.libraryGroupedRow()
                }
                Section("settings.reader.screen") {
                    Toggle("reader.settings.keepScreenAwake", isOn: binding(\.keepScreenAwake)).libraryGroupedRow()
                    Toggle("reader.settings.autoHideStatusBar", isOn: binding(\.autoHideStatusBar)).libraryGroupedRow()
                    Toggle("reader.settings.autoHideHomeIndicator", isOn: binding(\.autoHideHomeIndicator)).libraryGroupedRow()
                    Toggle("reader.settings.edgeSwipeBack", isOn: binding(\.edgeSwipeBackEnabled)).libraryGroupedRow()
                }
                Section("settings.reader.touchAreas") {
                    ForEach(0..<ReaderSettings.touchAreaCount, id: \.self) { index in
                        Picker(touchAreaTitle(index), selection: touchBinding(index)) {
                            ForEach(ReaderSettings.TouchAreaAction.allCases, id: \.self) { action in
                                Text(LocalizedStringKey("reader.touchAreas." + action.rawValue)).tag(action)
                            }
                        }.libraryGroupedRow()
                    }
                }
                Section("reader.settings.widgets.group") {
                    widgetToggle("reader.settings.widgets.chapterTitle", \.chapterTitle)
                    widgetToggle("reader.settings.widgets.batteryPercentage", \.batteryPercentage)
                    widgetToggle("reader.settings.widgets.batteryIcon", \.batteryIcon)
                    widgetToggle("reader.settings.widgets.time", \.time)
                    widgetToggle("reader.settings.widgets.chapterPageProgress", \.chapterPageProgress)
                    widgetToggle("reader.settings.widgets.globalProgress", \.globalProgress)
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
        .task { await model.load() }
        .alert("settings.reader.reset", isPresented: $confirmsReset) {
            Button("common.cancel", role: .cancel) {}
            Button("common.confirm", role: .destructive) { model.change(.default) }
        } message: { Text("settings.reader.reset.message") }
        .alert("settings.save.error", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
            Button("common.ok", role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }

    private func touchAreaTitle(_ index: Int) -> String {
        NSLocalizedString("settings.reader.touch.\(index)", comment: "")
    }

    private func touchBinding(_ index: Int) -> Binding<ReaderSettings.TouchAreaAction> {
        Binding(get: { model.settings.touchAreaMap[index] }, set: { action in
            var next = model.settings
            // 与阅读页的触区编辑器一致，不允许移除唯一一个菜单入口。
            if next.touchAreaMap[index] == .menu && action != .menu && next.touchAreaMap.filter({ $0 == .menu }).count == 1 { return }
            next.touchAreaMap[index] = action
            model.change(next)
        })
    }

    private func widgetToggle(_ title: LocalizedStringKey, _ keyPath: WritableKeyPath<ReaderSettings.WidgetVisibility, Bool>) -> some View {
        Toggle(title, isOn: Binding(get: { model.settings.widgetVisibility[keyPath: keyPath] }, set: {
            var next = model.settings
            next.widgetVisibility[keyPath: keyPath] = $0
            model.change(next)
        })).libraryGroupedRow()
    }
}

private struct GlobalReaderLayoutPage: View {
    @ObservedObject var model: GlobalReaderSettingsModel
    private typealias Adjustment = ReaderV2SettingsPanelView.LayoutAdjustment

    var body: some View {
        LibraryGroupedList {
            Section("reader.settings.layout.bodyGroup") { adjustments(Array(Adjustment.allCases.prefix(9))) }
            Section("reader.settings.layout.titleGroup") { adjustments(Array(Adjustment.allCases.dropFirst(9).prefix(5))) }
            Section("reader.settings.layout.widgetGroup") { adjustments(Array(Adjustment.allCases.suffix(4))) }
        }
        .navigationTitle("settings.reader.layout")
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
