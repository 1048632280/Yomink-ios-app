import SwiftUI
import UIKit

extension LibraryView {

    @ViewBuilder
    func drawerRevealLayer(
        width: CGFloat,
        safeAreaInsets: EdgeInsets
    ) -> some View {
        ZStack {
            if activeDrawer == .left {
                HStack(spacing: 0) {
                    drawerPanel(for: .left, width: width, safeAreaInsets: safeAreaInsets)
                        .offset(x: isDrawerOpen ? 0 : -width * 0.18)
                        .allowsHitTesting(isDrawerOpen && isDrawerInputEnabled)

                    Spacer(minLength: 0)
                }
            }

            if activeDrawer == .right {
                HStack(spacing: 0) {
                    Spacer(minLength: 0)

                    drawerPanel(for: .right, width: width, safeAreaInsets: safeAreaInsets)
                        .offset(x: isDrawerOpen ? 0 : width * 0.18)
                        .allowsHitTesting(isDrawerOpen && isDrawerInputEnabled)
                }
            }
        }
        .background(SidebarStyle.background)
        .ignoresSafeArea()
        .animation(Self.drawerAnimation, value: isDrawerOpen)
    }

    private func drawerPanel(for side: LibraryDrawerSide, width: CGFloat, safeAreaInsets: EdgeInsets) -> some View {
        VStack(spacing: 0) {
            // 独立的深色留白不参与按钮、滚动列表或选中背景的绘制。
            SidebarStyle.edgeBackground
                .frame(height: max(safeAreaInsets.top, navigationBarHeight))
            drawerView(for: side)
                .frame(maxHeight: .infinity)
            SidebarStyle.edgeBackground
                .frame(height: safeAreaInsets.bottom + SidebarStyle.verticalContentInset)
        }
        .frame(width: width)
        .background(SidebarStyle.background)
    }

    var libraryLeadingToolbarContent: some View {
        ZStack(alignment: .leading) {
            Button { openDrawer(.left) } label: { Image(systemName: "folder") }
                .accessibilityLabel(Text("library.sidebar.open"))
                .opacity(viewModel.isSelecting ? 0 : 1)
                .allowsHitTesting(!viewModel.isSelecting)
                .accessibilityHidden(viewModel.isSelecting)
            ShelfSelectionCount(text: viewModel.selectionCountText, reduceMotion: reduceMotion)
                .fixedSize()
                .transaction { $0.animation = nil }
                .opacity(viewModel.isSelecting ? 1 : 0)
                .accessibilityHidden(!viewModel.isSelecting)
        }
        .frame(minHeight: 44, alignment: .leading)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: viewModel.isSelecting)
    }

    var libraryTrailingToolbarContent: some View {
        ZStack(alignment: .trailing) {
            HStack(spacing: 16) {
                Button {
                    environment.cancelStartupReading()
                    requestNavigation(.route(.search))
                } label: { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel(Text("library.search.open"))
                Button { openDrawer(.right) } label: { Image(systemName: "plus") }
                    .accessibilityLabel(Text("library.add.open"))
            }
            .opacity(viewModel.isSelecting ? 0 : 1)
            .allowsHitTesting(!viewModel.isSelecting)
            .accessibilityHidden(viewModel.isSelecting)
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { viewModel.exitSelection() }
            } label: { Image(systemName: "xmark") }
                .accessibilityLabel(Text("library.selection.exit"))
                .opacity(viewModel.isSelecting ? 1 : 0)
                .allowsHitTesting(viewModel.isSelecting)
                .accessibilityHidden(!viewModel.isSelecting)
        }
        .frame(minHeight: 44, alignment: .trailing)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: viewModel.isSelecting)
    }

    @ViewBuilder
    private func drawerView(for side: LibraryDrawerSide) -> some View {
        switch side {
        case .left:
            if case let .ready(services) = environment.bootstrapState {
                LibrarySidebarView(
                    groups: viewModel.groups,
                    counts: viewModel.counts,
                    selectedScope: selectedScope,
                    settings: viewModel.settings
                ) { scope in
                    environment.cancelStartupReading()
                    if selectedScope != scope { viewModel.selectScope(scope, repository: services.libraryRepository) }
                    closeDrawer()
                } onSettingsChanged: { settings in
                    viewModel.updateLibrarySettings(
                        settings,
                        repository: services.libraryRepository
                    )
                    closeDrawer()
                } onOpenGroupsPage: {
                    openRouteFromDrawer(.groups)
                } onOpenSettingsPage: {
                    openRouteFromDrawer(.settings)
                }
            }
        case .right:
            AddBookSidebarView(
                isFolderImportEnabled: !viewModel.isBatchImporting,
                onImportFromFile: {
                    requestImportFromDrawer()
                },
                onImportFromFolder: {
                    requestBatchImportFromDrawer()
                },
                onOpenTagsPage: {
                    openRouteFromDrawer(.tags)
                },
                onOpenHistoryPage: {
                    openRouteFromDrawer(.history)
                },
                onOpenStatisticsPage: {
                    openRouteFromDrawer(.statistics)
                },
                onOpenRandomPickerPage: {
                    openRouteFromDrawer(.randomPicker)
                }
            )
        }
    }

    private var hasMoveTarget: Bool {
        viewModel.canMoveSelection(to: nil) || viewModel.groups.contains { viewModel.canMoveSelection(to: $0.id) }
    }

    var selectionActionBar: some View {
        HStack(spacing: 0) {
            Button(role: .destructive) {
                requestDeleteBooks(viewModel.selectedBookIDs)
            } label: {
                Text("library.delete")
                    .frame(maxWidth: .infinity, minHeight: 54)
            }
            .foregroundColor(
                viewModel.selectedBookIDs.isEmpty ? Color(.tertiaryLabel) : .red.opacity(0.82)
            )
            .disabled(viewModel.selectedBookIDs.isEmpty || viewModel.isExporting)

            Menu {
                if selectedScope != .ungrouped && viewModel.canMoveSelection(to: nil) {
                    Button { moveSelectedBooks(to: nil) } label: { Text("sidebar.ungrouped") }
                }

                ForEach(viewModel.groups.filter { selectedScope != .group($0.id) && viewModel.canMoveSelection(to: $0.id) }) { group in
                    Button {
                        moveSelectedBooks(to: group.id)
                    } label: {
                        Text(verbatim: group.name)
                    }
                }
            } label: {
                Text("library.selection.move")
                    .frame(maxWidth: .infinity, minHeight: 54)
            }
            .foregroundColor(
                viewModel.selectedBookIDs.isEmpty ? Color(.tertiaryLabel) : .accentColor
            )
            .disabled(viewModel.selectedBookIDs.isEmpty || !hasMoveTarget)

            Button {
                viewModel.invertSelection()
            } label: {
                Text("library.selection.invert")
                    .frame(maxWidth: .infinity, minHeight: 54)
            }
            .foregroundColor(.accentColor)

            Button {
                exportSelectedBooks()
            } label: {
                HStack {
                    if viewModel.isExporting { ProgressView() }
                    Text("library.selection.export")
                }
                .frame(maxWidth: .infinity, minHeight: 54)
            }
            .foregroundColor(
                viewModel.selectedBookIDs.isEmpty ? Color(.tertiaryLabel) : .accentColor
            )
            .disabled(viewModel.selectedBookIDs.isEmpty || viewModel.isExporting)
        }
        .disabled(viewModel.isBusy)
        .font(.body)
        .buttonStyle(.plain)
        .tint(.accentColor)
        .frame(maxWidth: .infinity, minHeight: 54)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color(.systemBackground).ignoresSafeArea(.container, edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(.separator))
                .frame(height: 0.5)
        }
    }

    static func emptyShelfKeys(scope: LibraryScope, counts: LibraryCounts) -> (title: String, message: String) {
        if case .group = scope {
            return ("library.group.empty.title", "library.group.empty.message")
        }
        if scope == .ungrouped, counts.groups.values.contains(where: { $0 > 0 }) {
            return ("library.default.empty.title", "library.default.empty.message")
        }
        return ("library.empty.title", "library.empty.message")
    }

    var emptyShelfView: some View {
        let keys = Self.emptyShelfKeys(scope: selectedScope, counts: viewModel.counts)
        return VStack(spacing: 12) {
            Image(systemName: "book")
                .font(.system(size: 48, weight: .regular))
                .foregroundColor(.secondary)

            Text(LocalizedStringKey(keys.title))
                .font(.headline)

            Text(LocalizedStringKey(keys.message))
                .font(.subheadline)
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)

            Button {
                environment.cancelStartupReading()
                isImportPickerPresented = true
            } label: {
                Label {
                    Text("add.import.file")
                } icon: {
                    Image(systemName: "square.and.arrow.down")
                }
            }
            .libraryProminentButton()
            .padding(.top, 8)

            Button {
                environment.cancelStartupReading()
                isBatchImportPickerPresented = true
            } label: {
                Label {
                    Text("add.import.folder")
                } icon: {
                    Image(systemName: "folder.badge.plus")
                }
            }
            .buttonStyle(.bordered)
            .disabled(viewModel.isBatchImporting)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openDrawer(_ drawer: LibraryDrawerSide) {
        guard isDrawerInputEnabled else { return }
        environment.cancelStartupReading()
        cancelPendingNavigation()
        drawerGeneration += 1
        activeDrawer = drawer
        withAnimation(Self.drawerAnimation) {
            isDrawerOpen = true
        }
    }

    func closeDrawer() {
        drawerGeneration += 1
        let generation = drawerGeneration
        guard isDrawerOpen else {
            activeDrawer = nil
            return
        }

        withAnimation(Self.drawerAnimation) {
            isDrawerOpen = false
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.drawerAnimationDuration) {
            guard drawerGeneration == generation, !isDrawerOpen else {
                return
            }
            activeDrawer = nil
        }
    }

    var isDrawerInputEnabled: Bool {
        activeRoute == nil && activeReaderBook == nil && !environment.hasLocalTextImport
            && !isImportPickerPresented && !isBatchImportPickerPresented && activeSheet == nil
    }

    func resetDrawerAfterPresentation() {
        drawerGeneration += 1
        // 新页面完成推入或选择器完成呈现后，才在被遮住的底层复位，返回时直接显示书架。
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isDrawerOpen = false
            activeDrawer = nil
        }
    }

    func drawerWidth(for size: CGSize) -> CGFloat {
        let visibleMainWidth: CGFloat = size.width >= 700 ? 96 : 64
        let maximumWidth = max(size.width - visibleMainWidth, 0)
        let preferredWidth: CGFloat = size.width >= 700 ? 380 : 320
        return min(preferredWidth, maximumWidth)
    }

    func closeDragGesture(width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 24)
            .onEnded { value in
                guard let activeDrawer,
                      isDrawerOpen,
                      abs(value.translation.width) > abs(value.translation.height)
                else {
                    return
                }

                let offset = activeDrawer.closeOffset(
                    for: value.translation.width,
                    width: width
                )
                let predictedOffset = activeDrawer.closeOffset(
                    for: value.predictedEndTranslation.width,
                    width: width
                )
                let shouldClose = abs(offset) > width * 0.28
                    || abs(predictedOffset) > width * 0.48

                if shouldClose {
                    DispatchQueue.main.async {
                        closeDrawer()
                    }
                }
            }
    }

    func mainOffset(width: CGFloat) -> CGFloat {
        guard let activeDrawer,
              isDrawerOpen
        else {
            return 0
        }

        return activeDrawer.openOffset(width: width)
    }

    private static let drawerAnimationDuration = 0.28

    private static let drawerAnimation = Animation.spring(
        response: 0.28,
        dampingFraction: 0.9,
        blendDuration: 0.02
    )

    static func configureNavigationBarAppearance() {
        let appearance = UINavigationBarAppearance()
        appearance.configureWithOpaqueBackground()
        appearance.backgroundColor = .systemBackground
        appearance.shadowColor = .separator
        appearance.titleTextAttributes = [
            .foregroundColor: UIColor.label
        ]

        let navigationBar = UINavigationBar.appearance()
        navigationBar.tintColor = UIColor(named: "AccentColor")
        navigationBar.prefersLargeTitles = false
        navigationBar.standardAppearance = appearance
        navigationBar.scrollEdgeAppearance = appearance
        navigationBar.compactAppearance = appearance
        navigationBar.compactScrollEdgeAppearance = appearance
    }
}

/// 保持同一个导航栏标签的自然宽度，位数变化只交叉淡化文字。
private struct ShelfSelectionCount: UIViewRepresentable {
    let text: String
    let reduceMotion: Bool

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.textColor = .secondaryLabel
        label.textAlignment = .natural
        label.font = UIFontMetrics(forTextStyle: .subheadline)
            .scaledFont(for: .monospacedDigitSystemFont(ofSize: 15, weight: .semibold))
        label.adjustsFontForContentSizeCategory = true
        label.setContentHuggingPriority(.required, for: .horizontal)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        guard label.text != text else { return }
        let previous = label.text
        label.layer.removeAnimation(forKey: "selectionFade")
        if !reduceMotion, let previous, previous.count != text.count {
            let transition = CATransition()
            transition.type = .fade
            transition.duration = 0.15
            label.layer.add(transition, forKey: "selectionFade")
        }
        label.text = text
    }
}
