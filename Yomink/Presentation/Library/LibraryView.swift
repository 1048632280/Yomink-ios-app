import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct LibraryView: View {
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isApplicationActive = UIApplication.shared.applicationState == .active
    @ScaledMetric(relativeTo: .caption) private var batchStatusBarHeight: CGFloat = 44
    @StateObject private var viewModel = LibraryViewModel()
    @State private var activeDrawer: LibraryDrawerSide?
    @State private var activeReaderBook: Book?
    @State private var isImportPickerPresented = false
    @State private var isBatchImportPickerPresented = false
    @State private var isDrawerOpen = false
    @State private var selectedScope: LibraryScope = .ungrouped
    @State private var activeRoute: LibraryRoute?
    @State private var localTextImportRoute: LocalTextImportRoute?
    @State private var isLocalTextImportActive = false
    @State private var activeSheet: LibrarySheet?
    @State private var pendingExport: ExportPayload?
    @State private var exportGeneration = UUID()
    @State private var drawerGeneration = 0
    @State private var pendingBookDeletion: PendingBookDeletion?
    @State private var isReaderStatusBarHidden = false
    @State private var isTouchAreasStatusBarHidden = false
    @State private var pendingReaderBook: Book?
    @State private var pendingReaderOpenID = UUID()
    private let navigationDate: () -> Date
    @State private var readerNavigationGuardUntil: Date?
    @State private var readerNavigationSessionID = UUID()
    @State private var navigationBarHeight: CGFloat = 44
    @State private var measuredDrawerWidth: CGFloat = 0

    init() {
        navigationDate = Date.init
        Self.configureNavigationBarAppearance()
    }

    init(viewModel: LibraryViewModel, navigationDate: @escaping () -> Date = Date.init) {
        _viewModel = StateObject(wrappedValue: viewModel)
        self.navigationDate = navigationDate
        Self.configureNavigationBarAppearance()
    }

    var body: some View {
        LibraryNavigationContainer(
            drawerOffset: mainOffset(width: measuredDrawerWidth),
            opensFromLeft: activeDrawer == .right && isDrawerOpen,
            onRootCovered: resetDrawerAfterPresentation,
            onNavigationBarHeightChange: { navigationBarHeight = $0 }
        ) { frameOffset in
            // 书架正文使用系统安全区，只有抽屉背景延伸到屏幕边缘。
            GeometryReader { proxy in
                let drawerWidth = drawerWidth(for: proxy.size)
                let safeAreaInsets = proxy.safeAreaInsets

                ZStack {
                    drawerRevealLayer(
                        width: drawerWidth,
                        safeAreaInsets: safeAreaInsets
                    )

                    mainSurface(width: drawerWidth)
                        .offset(x: frameOffset)
                        .animation(nil, value: frameOffset)
                }
                .background(LibraryPageStyle.background)
                .onAppear { measuredDrawerWidth = drawerWidth }
                .onChange(of: drawerWidth) { measuredDrawerWidth = $0 }
            }
            .navigationTitle("app.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text("app.title")
                        .font(.headline)
                        .foregroundColor(.primary)
                }

                ToolbarItem(placement: .navigationBarLeading) {
                    libraryLeadingToolbarContent
                        .disabled(!isLibraryInteractive || viewModel.isBusy || isDrawerOpen || isBatchCardVisible)
                }

                ToolbarItem(placement: .navigationBarTrailing) {
                    libraryTrailingToolbarContent
                        .disabled(!isLibraryInteractive || viewModel.isBusy || isDrawerOpen || isBatchCardVisible)
                }
            }
        } destinations: {
            routeLinks
        }
        .environment(\.setTouchAreasStatusBarHidden, { hidden in isTouchAreasStatusBarHidden = hidden })
        .statusBar(hidden: isTouchAreasStatusBarHidden || (activeReaderBook != nil && isReaderStatusBarHidden))
        .task(id: environment.localTextImport?.id) {
            guard let route = environment.localTextImport else {
                isLocalTextImportActive = false
                return
            }
            // 如正停留在其他页面，先由现有路由退出，再从书架推入同一套导入表单。
            let needsReturn = activeRoute != nil || activeReaderBook != nil || pendingReaderBook != nil || isDrawerOpen
                || activeSheet != nil || isImportPickerPresented || isBatchImportPickerPresented
            pendingReaderOpenID = UUID()
            pendingReaderBook = nil
            exportGeneration = UUID()
            activeSheet = nil
            pendingExport = nil
            isImportPickerPresented = false
            isBatchImportPickerPresented = false
            activeRoute = nil
            if activeReaderBook != nil { closeReaderToShelf() }
            closeDrawer()
            if needsReturn {
                do { try await Task.sleep(nanoseconds: UInt64(Self.routeReaderOpenDelay * 1_000_000_000)) }
                catch { return }
            }
            guard environment.localTextImport?.id == route.id else { return }
            localTextImportRoute = route
            isLocalTextImportActive = true
        }
        .alert(
            viewModel.importErrorTitle,
            isPresented: Binding(
                get: { viewModel.importErrorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        viewModel.clearError()
                    }
                }
            )
        ) {
            Button("common.ok", role: .cancel) {
                viewModel.clearError()
            }
        } message: {
            Text(viewModel.importErrorMessage ?? "")
        }
        .onAppear {
            isApplicationActive = UIApplication.shared.applicationState == .active
            viewModel.setShelfVisible(isShelfAtFront)
            if isApplicationActive { viewModel.resumeBatchImportIfNeeded() }
            else if UIApplication.shared.applicationState == .background { viewModel.batchImportDidEnterBackground() }
        }
        .onDisappear { viewModel.setShelfVisible(false) }
        .onChange(of: isShelfAtFront) { viewModel.setShelfVisible($0) }
        .onChange(of: viewModel.batchRefreshRevision) { _ in reloadBooksIfReady() }
        // AppDelegate 窗口使用 UIKit 生命周期；不能依赖 SwiftUI Scene 的默认环境值。
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            isApplicationActive = true
            viewModel.resumeBatchImportIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            isApplicationActive = false
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            isApplicationActive = false
            viewModel.batchImportDidEnterBackground()
        }
        .onChange(of: viewModel.settings.appearance) { environment.setAppearance($0) }
        .onReceive(NotificationCenter.default.publisher(for: .localTextBookImported)) { _ in
            viewModel.exitSelection()
            if selectedScope == .ungrouped {
                reloadBooksIfReady()
            } else {
                // 分组变化会触发已有加载任务，新导入书籍固定存放于未分组。
                selectedScope = .ungrouped
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .localTextBookSelected)) { notification in
            if let selection = notification.object as? LocalTextBookSelection {
                openBookAfterRouteDismissal(selection.book, onOpened: selection.onOpened)
            }
        }
    }

    @ViewBuilder
    private func drawerRevealLayer(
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

    private func mainSurface(width: CGFloat) -> some View {
        ZStack {
            librarySurface
                .allowsHitTesting(!isDrawerOpen)

            if isDrawerOpen {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture {
                        closeDrawer()
                    }
                    .gesture(closeDragGesture(width: width))
                    .accessibilityLabel(Text("library.drawer.close"))
                    .allowsHitTesting(isDrawerInputEnabled)
            }
        }
    }

    private var librarySurface: some View {
        ZStack {
            LibraryPageStyle.background
                .ignoresSafeArea()

            VStack(spacing: 0) {
                if viewModel.isBatchImporting || viewModel.batchImportOutcome != nil {
                    batchImportStatusBar
                }
                contentView
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                if viewModel.isSelecting && !isFavoritesScope {
                    selectionActionBar
                }
            }
            .disabled(viewModel.isImporting || isBatchCardVisible)
            .allowsHitTesting(!viewModel.isImporting && !isBatchCardVisible)
            .accessibilityHidden(viewModel.isImporting || isBatchCardVisible)

            if viewModel.isImporting || isBatchCardVisible {
                importingOverlay
            }
        }
        .background {
            DocumentPickerPresenter(
                isPresented: $isImportPickerPresented,
                allowedContentTypes: [Self.txtContentType],
                asCopy: true,
                allowsMultipleSelection: false,
                onPresented: resetDrawerAfterPresentation
            ) { result in
                guard case let .ready(services) = environment.bootstrapState else {
                    return
                }
                viewModel.handleImportResult(
                    result,
                    importService: services.importService,
                    targetGroupID: currentImportGroupID
                )
            }
            .frame(width: 0, height: 0)

            DocumentPickerPresenter(
                isPresented: $isBatchImportPickerPresented,
                allowedContentTypes: [.folder],
                asCopy: false,
                allowsMultipleSelection: false,
                onPresented: resetDrawerAfterPresentation
            ) { result in
                guard case let .ready(services) = environment.bootstrapState else {
                    return
                }
                viewModel.handleBatchImportResult(
                    result,
                    importService: services.importService,
                    targetGroupID: currentImportGroupID,
                    onCompleted: {}
                )
            }
            .frame(width: 0, height: 0)
        }
        .sheet(item: $activeSheet, onDismiss: cleanupExport) { sheet in
            switch sheet {
            case let .export(payload):
                ActivityPresenter(activityItems: payload.urls.map { $0 as Any }, onComplete: {
                    cleanupExport(payload)
                })
            case let .favoriteDetail(book):
                FavoriteBookDetailSheet(book: book, groups: viewModel.groups)
            }
        }
        .onChange(of: isImportPickerPresented) { isPresented in
            guard case let .ready(services) = environment.bootstrapState else {
                return
            }
            if !isPresented {
                viewModel.loadIfNeededAfterPickerDismissal(
                    repository: services.libraryRepository,
                    scope: selectedScope
                )
            }
        }
        .onChange(of: isBatchImportPickerPresented) { isPresented in
            guard case let .ready(services) = environment.bootstrapState else {
                return
            }
            if !isPresented {
                viewModel.loadIfNeededAfterPickerDismissal(
                    repository: services.libraryRepository,
                    scope: selectedScope
                )
            }
        }
        .alert(item: $pendingBookDeletion) { deletion in
            Alert(
                title: Text("library.delete.confirm.title"),
                message: Text(verbatim: deletion.message),
                primaryButton: .destructive(Text("library.delete.confirm.action")) {
                    performDeleteBooks(deletion.ids)
                },
                secondaryButton: .cancel(Text("common.cancel"))
            )
        }
        .task(id: bootstrapTaskID) {
            if case let .ready(services) = environment.bootstrapState {
                await viewModel.loadBooks(repository: services.libraryRepository, scope: selectedScope)
                guard viewModel.hasLoadedInitialData else { return }
                // 留出正式 openURL 回调的交付窗口；不能在分享启动时抢先打开阅读页。
                do { try await Task.sleep(nanoseconds: 350_000_000) } catch { return }
                guard let book = environment.consumeStartupReading(settings: viewModel.settings, books: viewModel.allBooks),
                      activeRoute == nil, activeReaderBook == nil, activeDrawer == nil, environment.localTextImport == nil,
                      !isImportPickerPresented, !isBatchImportPickerPresented,
                      !environment.receivedExternalDocument,
                      let file = try? services.fileStore.url(forRelativePath: book.sourcePath),
                      (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                else { return }
                readerNavigationSessionID = UUID()
                activeReaderBook = book
            }
        }
        .onChange(of: viewModel.importPreview?.sourceURL.absoluteString) { previewID in
            if previewID != nil {
                activeRoute = .importBook
            }
        }
        .onChange(of: activeRoute) { route in
            handleActiveRouteChange(route)
        }
        .onChange(of: viewModel.allBooks) { _ in
            normalizeFavoriteScopeIfNeeded()
        }
    }

    @ViewBuilder
    private var libraryLeadingToolbarContent: some View {
        if viewModel.isSelecting {
            Text(viewModel.selectionCountText)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .foregroundColor(.secondary)
        } else {
            Button {
                openDrawer(.left)
            } label: {
                Image(systemName: "folder")
            }
            .accessibilityLabel(Text("library.sidebar.open"))
        }
    }

    @ViewBuilder
    private var libraryTrailingToolbarContent: some View {
        if viewModel.isSelecting {
            Button { viewModel.exitSelection() } label: { Image(systemName: "xmark") }
                .accessibilityLabel(Text("library.selection.exit"))
        } else {
            HStack(spacing: 16) {
                Button {
                    environment.cancelStartupReading()
                    activeRoute = .search
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityLabel(Text("library.search.open"))

                Button {
                    openDrawer(.right)
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel(Text("library.add.open"))
            }
        }
    }

    private var isLibraryInteractive: Bool {
        if case .ready = environment.bootstrapState { return viewModel.hasLoadedInitialData }
        return false
    }

    private var currentRepository: (any LibraryRepository)? {
        switch environment.bootstrapState {
        case let .ready(services):
            return services.libraryRepository
        case .bootstrapping, .failed:
            return nil
        }
    }

    private var currentFileStore: AppFileStore? {
        switch environment.bootstrapState {
        case let .ready(services):
            return services.fileStore
        case .bootstrapping, .failed:
            return nil
        }
    }

    private var currentImportGroupID: UUID? {
        if case let .group(groupID) = selectedScope {
            return groupID
        }
        return nil
    }

    private var isFavoritesScope: Bool {
        selectedScope == .favorites
    }

    @ViewBuilder
    private func drawerView(for side: LibraryDrawerSide) -> some View {
        switch side {
        case .left:
            if case let .ready(services) = environment.bootstrapState {
                LibrarySidebarView(
                    groups: viewModel.groups,
                    books: viewModel.allBooks,
                    selectedScope: selectedScope,
                    settings: viewModel.settings
                ) { scope in
                    environment.cancelStartupReading()
                    selectedScope = scope
                    viewModel.exitSelection()
                    closeDrawer()
                } onSettingsChanged: { settings in
                    viewModel.updateLibrarySettings(
                        settings,
                        repository: services.libraryRepository
                    )
                } onDisplayOptionChanged: {
                    closeDrawer()
                } onOpenGroupsPage: {
                    openRouteFromDrawer(.groups)
                } onOpenSettingsPage: {
                    openRouteFromDrawer(.settings)
                }
            } else {
                LibrarySidebarView(
                    groups: viewModel.groups,
                    books: viewModel.allBooks,
                    selectedScope: selectedScope,
                    settings: viewModel.settings
                )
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
                onOpenRandomPickerPage: {
                    openRouteFromDrawer(.randomPicker)
                }
            )
        }
    }

    @ViewBuilder
    private var routeLinks: some View {
        NavigationLink(isActive: $isLocalTextImportActive) {
            if let route = localTextImportRoute, case let .ready(services) = environment.bootstrapState {
                ImportBookEditPage(preview: route.preview, importService: services.importService,
                                   repository: services.libraryRepository,
                                   onImported: route.onImported, onOpenExistingBook: route.onOpenExistingBook)
                    .navigationBarHidden(false)
                    .background(ImportNavigationLifetimeObserver(onRemoved: {
                        localTextImportRoute = nil
                        route.onRemoved()
                    }).frame(width: 0, height: 0))
                    .id(route.id)
            }
        } label: { EmptyView() }
        .hidden()
        .frame(width: 0, height: 0)

        if case let .ready(services) = environment.bootstrapState {
            NavigationLink(
                tag: LibraryRoute.groups,
                selection: $activeRoute
            ) {
                LibraryGroupsPage(
                    repository: services.libraryRepository,
                    initialSnapshot: viewModel.hasLoadedInitialData ? (viewModel.groups, viewModel.allBooks) : nil,
                    onGroupsChanged: { deletedGroupID in
                        if let deletedGroupID,
                           selectedScope == .group(deletedGroupID) {
                            viewModel.exitSelection()
                            selectedScope = .ungrouped
                        }
                        reloadBooksIfReady()
                    }
                )
                .navigationBarHidden(false)
            } label: {
                EmptyView()
            }
            .hidden()
            .frame(width: 0, height: 0)

            NavigationLink(
                tag: LibraryRoute.history,
                selection: $activeRoute
            ) {
                ReadingHistoryPage(
                    repository: services.libraryRepository,
                    onOpenBook: { book in
                        openBookAfterRouteDismissal(book)
                    }
                )
                .navigationBarHidden(false)
            } label: {
                EmptyView()
            }
            .hidden()
            .frame(width: 0, height: 0)

            NavigationLink(
                tag: LibraryRoute.randomPicker,
                selection: $activeRoute
            ) {
                RandomBookPickerPage(
                    repository: services.libraryRepository,
                    onOpenBook: { book in
                        openBookAfterRouteDismissal(book)
                    }
                )
                .navigationBarHidden(false)
            } label: {
                EmptyView()
            }
            .hidden()
            .frame(width: 0, height: 0)

            NavigationLink(
                tag: LibraryRoute.tags,
                selection: $activeRoute
            ) {
                LibraryTagsPage(
                    repository: services.libraryRepository,
                    sortOrder: viewModel.settings.sortOrder,
                    onOpenBook: { book in
                        openBookAfterRouteDismissal(book)
                    }
                )
                .navigationBarHidden(false)
            } label: {
                EmptyView()
            }
            .hidden()
            .frame(width: 0, height: 0)

            NavigationLink(
                tag: LibraryRoute.search,
                selection: $activeRoute
            ) {
                GlobalBookSearchView(
                    repository: services.libraryRepository,
                    sortOrder: viewModel.settings.sortOrder,
                    onOpenBook: { book in
                        openBookAfterRouteDismissal(book)
                    }
                )
                .navigationBarHidden(false)
            } label: {
                EmptyView()
            }
            .hidden()
            .frame(width: 0, height: 0)

            NavigationLink(
                tag: LibraryRoute.settings,
                selection: $activeRoute
            ) {
                LibrarySettingsPage(
                    repository: services.libraryRepository,
                    fileStore: services.fileStore,
                    settings: viewModel.settings,
                    onOpenBook: { book in
                        openBookAfterRouteDismissal(book)
                    },
                    onLibraryChanged: {
                        reloadBooksIfReady()
                    },
                    onChange: { settings in
                        environment.setAppearance(settings.appearance)
                        viewModel.updateLibrarySettings(
                            settings,
                            repository: services.libraryRepository
                        )
                    }
                )
                .navigationBarHidden(false)
            } label: {
                EmptyView()
            }
            .hidden()
            .frame(width: 0, height: 0)

            NavigationLink(
                tag: LibraryRoute.importBook,
                selection: $activeRoute
            ) {
                if let preview = viewModel.importPreview {
                    ImportBookEditPage(
                        preview: preview,
                        importService: services.importService,
                        repository: services.libraryRepository,
                        targetGroupID: viewModel.importTargetGroupID,
                        onImported: {
                            closeImportRoute()
                            reloadBooksIfReady()
                        },
                        onOpenExistingBook: { book in
                            closeImportRoute()
                            openBookAfterRouteDismissal(book)
                        }
                    )
                    .navigationBarHidden(false)
                } else {
                    EmptyView()
                }
            } label: {
                EmptyView()
            }
            .hidden()
            .frame(width: 0, height: 0)

            NavigationLink(
                isActive: readerNavigationBinding
            ) {
                if let book = activeReaderBook {
                    let sessionID = readerNavigationSessionID
                    ReaderV2HostView(
                        book: book,
                        fileStore: services.fileStore,
                        repository: services.libraryRepository,
                        onClose: {
                            guard readerNavigationSessionID == sessionID, activeReaderBook?.id == book.id else { return }
                            closeReaderToShelf()
                        },
                        onStatusBarHiddenChange: { isHidden in
                            guard readerNavigationSessionID == sessionID, activeReaderBook?.id == book.id else { return }
                            isReaderStatusBarHidden = isHidden
                        }
                    )
                    .ignoresSafeArea()
                    .navigationBarHidden(true)
                } else {
                    EmptyView()
                }
            } label: {
                EmptyView()
            }
            .hidden()
            .frame(width: 0, height: 0)
        }
    }

    private var readerNavigationBinding: Binding<Bool> {
        Binding(
            get: {
                activeReaderBook != nil
            },
            set: { isActive in
                guard !isActive, activeReaderBook != nil else {
                    return
                }
                if let guardUntil = readerNavigationGuardUntil,
                   navigationDate() < guardUntil {
                    return
                }
                closeReaderToShelf()
            }
        )
    }

    private func closeReaderToShelf() {
        // 按钮明确结束阅读，直接复位路由；不依赖外层 SwiftUI dismiss，也不受短时侧滑保护阻挡。
        readerNavigationGuardUntil = nil
        pendingReaderOpenID = UUID()
        pendingReaderBook = nil
        isReaderStatusBarHidden = false
        activeReaderBook = nil
        reloadBooksIfReady()
    }

    @ViewBuilder
    private var contentView: some View {
        switch environment.bootstrapState {
        case .bootstrapping:
            EmptyView()
        case let .failed(bootstrapError):
            VStack(spacing: 16) {
                bootstrapErrorView(bootstrapError)
                Button {
                    environment.retryBootstrap()
                } label: {
                    Label {
                        Text("bootstrap.retry")
                    } icon: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.borderedProminent)
                Spacer(minLength: 0)
            }
        case let .ready(services):
            if let error = viewModel.initialLoadError, !viewModel.hasLoadedInitialData {
                VStack(spacing: 16) {
                    bootstrapErrorView(error)
                    Button("bootstrap.retry") {
                        Task {
                            await viewModel.loadBooks(repository: services.libraryRepository, scope: selectedScope)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    Spacer(minLength: 0)
                }
            } else if viewModel.hasLoadedInitialData {
                if viewModel.books.isEmpty {
                    emptyShelfView
                } else {
                    shelfContentView
                }
            }
        }
    }

    @ViewBuilder
    private var shelfContentView: some View {
        switch viewModel.settings.viewMode {
        case .list:
            bookListView
        case .grid:
            bookGridView
        }
    }

    private var bookListView: some View {
        BookShelfList(
            books: viewModel.books,
            isSelecting: viewModel.isSelecting && !isFavoritesScope,
            selectedIDs: viewModel.selectedBookIDs,
            isBusy: viewModel.isBusy,
            allowsSelection: !isFavoritesScope,
            isFavorites: isFavoritesScope,
            rowContent: { book in
                let row = BookRowView(
                    book: book,
                    isSelecting: viewModel.isSelecting && !isFavoritesScope,
                    isSelected: viewModel.selectedBookIDs.contains(book.id),
                    hasSelection: !viewModel.selectedBookIDs.isEmpty
                )
                .fixedSize(horizontal: false, vertical: true)
                if isFavoritesScope {
                    return AnyView(row.contextMenu { favoriteBookContextMenu(for: book) })
                }
                return AnyView(row)
            },
            onOpen: handleBookTap,
            onToggleSelection: { viewModel.toggleSelection(for: $0) },
            onBeginSelection: { beginBookSelection(with: $0) },
            onDelete: { bookID in
                if isFavoritesScope, let book = viewModel.books.first(where: { $0.id == bookID }) {
                    cancelFavorite(book)
                } else {
                    requestDeleteBooks([bookID])
                }
            },
            onPin: { book in
                environment.cancelStartupReading()
                if let repository = currentRepository { viewModel.toggleBookPin(book, repository: repository) }
            }
        )
    }

    private var bookGridView: some View {
        ScrollView {
            LazyVGrid(
                columns: Self.bookGridColumns,
                spacing: BookGridStyle.rowSpacing
            ) {
                ForEach(viewModel.books) { book in
                    if isFavoritesScope {
                        BookShelfItemButton(
                            isSelected: false,
                            content: {
                                BookGridItemView(
                                    book: book,
                                    isSelecting: false,
                                    isSelected: false
                                )
                            },
                            action: {
                                handleBookTap(book)
                            }
                        )
                        .contextMenu {
                            favoriteBookContextMenu(for: book)
                        }
                        .buttonStyle(.plain)
                    } else {
                        BookShelfItemButton(
                            isSelected: viewModel.selectedBookIDs.contains(book.id),
                            content: {
                                BookGridItemView(
                                    book: book,
                                    isSelecting: viewModel.isSelecting,
                                    isSelected: viewModel.selectedBookIDs.contains(book.id),
                                    hasSelection: !viewModel.selectedBookIDs.isEmpty
                                )
                            },
                            action: {
                                handleBookTap(book)
                            },
                            longPressAction: viewModel.isSelecting || viewModel.isBusy ? nil : {
                                beginBookSelection(with: book.id)
                            }
                        )
                        .buttonStyle(.plain)
                    }
                }
            }
            .animation(reduceMotion ? nil : BookShelfInteraction.reorderAnimation, value: viewModel.books)
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
        }
        .background(LibraryPageStyle.background)
    }

    private var hasMoveTarget: Bool {
        viewModel.canMoveSelection(to: nil) || viewModel.groups.contains { viewModel.canMoveSelection(to: $0.id) }
    }

    private var selectionActionBar: some View {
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
        .frame(maxWidth: .infinity)
        .background(Color(.systemBackground).ignoresSafeArea(.container, edges: .bottom))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(.separator))
                .frame(height: 0.5)
        }
    }

    private var isEmptyGroup: Bool {
        if case .group = selectedScope { return true }
        return false
    }

    private var emptyShelfView: some View {
        VStack(spacing: 12) {
            Image(systemName: "book")
                .font(.system(size: 48, weight: .regular))
                .foregroundColor(.secondary)

            Text(LocalizedStringKey(isEmptyGroup ? "library.group.empty.title" : "library.empty.title"))
                .font(.headline)

            Text(LocalizedStringKey(isEmptyGroup ? "library.group.empty.message" : "library.empty.message"))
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
            .buttonStyle(.borderedProminent)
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

    private var isShelfAtFront: Bool {
        activeRoute == nil && activeReaderBook == nil && pendingReaderBook == nil
            && environment.localTextImport == nil && !isLocalTextImportActive
            && activeSheet == nil && !isImportPickerPresented && !isBatchImportPickerPresented
            && isApplicationActive
    }

    private var isBatchCardVisible: Bool { isShelfAtFront && viewModel.showsBatchImportCard }

    private var batchImportStatusText: String {
        if viewModel.isCancellingImport { return NSLocalizedString("import.batch.cancelling", comment: "") }
        if viewModel.isBatchImportPaused { return NSLocalizedString("import.batch.paused", comment: "") }
        return viewModel.importProgressStatusText
    }

    // 各阶段使用相同高度，进度线只占左侧区域，右侧操作始终垂直居中。
    private var batchImportStatusBar: some View {
        HStack(spacing: 12) {
            if let progress = viewModel.batchImportProgress {
                Button(action: expandBatchImportCard) {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                if !viewModel.isBatchImportPaused {
                                    ProgressView().controlSize(.small).accessibilityHidden(true)
                                }
                                if let count = viewModel.importProgressCountText {
                                    Text(count).monospacedDigit().fixedSize()
                                    Text("·").accessibilityHidden(true)
                                }
                                Text(viewModel.isCancellingImport || viewModel.isBatchImportPaused
                                    ? batchImportStatusText : (progress.currentFileName ?? batchImportStatusText))
                                    .lineLimit(1).truncationMode(.tail)
                            }
                            if progress.phase != .scanning, progress.totalCount > 0 {
                                ProgressView(value: Double(progress.processedCount), total: Double(progress.totalCount))
                                    .progressViewStyle(.linear).frame(height: 2)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right").font(.caption2).foregroundColor(.secondary)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(Text("import.batch.openProgress"))
                .accessibilityIdentifier("batch-import-expand")
            } else if let outcome = viewModel.batchImportOutcome {
                HStack(spacing: 6) {
                    Image(systemName: outcome.hasWarning ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .foregroundColor(outcome.hasWarning ? .orange : .green)
                        .accessibilityHidden(true)
                    Text(outcome.title).lineLimit(1)
                    Text(String(format: NSLocalizedString("import.batch.result.compact", comment: ""),
                        outcome.summary.importedCount, outcome.summary.duplicateCount, outcome.summary.failedCount))
                        .foregroundColor(.secondary).lineLimit(1).truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                Button(action: expandBatchImportCard) {
                    Text("import.batch.details").fixedSize(horizontal: true, vertical: false).padding(.horizontal, 4)
                        .frame(maxHeight: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("batch-import-details")
                Button { viewModel.dismissBatchImportOutcome() } label: {
                    Image(systemName: "xmark").font(.caption).padding(.horizontal, 8)
                        .frame(maxHeight: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityLabel(Text("common.close"))
                .accessibilityIdentifier("batch-import-dismiss")
            }
        }
        .font(.caption)
        .padding(.horizontal, 16)
        .frame(height: batchStatusBarHeight)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("batch-import-status")
    }

    private func expandBatchImportCard() {
        closeDrawer()
        viewModel.presentBatchImportCard()
    }

    private var importingOverlay: some View {
        ZStack {
            Color.black.opacity(0.2).ignoresSafeArea().contentShape(Rectangle())
                // 遮罩只接收触摸，收起操作统一通过卡片按钮完成。
                .onTapGesture {}
            VStack(spacing: 0) {
                if viewModel.isImporting {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("import.progress.message").font(.subheadline).foregroundColor(.secondary)
                    }.padding(20)
                } else if viewModel.isBatchImporting {
                    VStack(spacing: 10) {
                        Text(verbatim: viewModel.batchImportProgress?.currentFileName ?? " ")
                            .font(.footnote).foregroundColor(.secondary)
                            .lineLimit(1).truncationMode(.tail).frame(height: 18)
                        if let progress = viewModel.batchImportProgress, progress.totalCount > 0 {
                            ProgressView(value: Double(progress.processedCount), total: Double(progress.totalCount))
                        } else { ProgressView() }
                        if viewModel.isCancellingImport || viewModel.isBatchImportPaused {
                            Text(batchImportStatusText).font(.subheadline).foregroundColor(.secondary)
                        } else { importProgressStatusRow }
                    }.padding(20)
                    Divider()
                    HStack(spacing: 0) {
                        Button {
                            viewModel.cancelBatchImport()
                        } label: {
                            Text(LocalizedStringKey(viewModel.isCancellingImport ? "import.batch.cancelling" : "common.cancel"))
                                .frame(maxWidth: .infinity, minHeight: 46)
                                .contentShape(Rectangle())
                        }
                        .foregroundColor(.red).disabled(viewModel.isCancellingImport)
                        Divider().frame(height: 46)
                        Button { viewModel.minimizeBatchImport() } label: {
                            Text("import.batch.background")
                                .font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 46)
                                .contentShape(Rectangle())
                        }
                    }.buttonStyle(.plain)
                } else if let outcome = viewModel.batchImportOutcome {
                    VStack(spacing: 12) {
                        Label(outcome.title, systemImage: outcome.hasWarning ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                            .font(.headline)
                        ScrollView {
                            Text(outcome.message).font(.subheadline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxHeight: 260)
                    }.padding(20)
                    Divider()
                    Button { viewModel.dismissBatchImportOutcome() } label: {
                        Text("common.done").font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 46).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            .frame(width: 280)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .accessibilityIdentifier("batch-import-card")
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder
    private var importProgressStatusRow: some View {
        if let countText = viewModel.importProgressCountText {
            HStack(spacing: 4) {
                Text(verbatim: viewModel.importProgressStatusText)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.86)
                FixedWidthImportBatchCountText(text: countText)

                Text("import.batch.count.unit")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 240, height: 22, alignment: .center)
        } else {
            Text(verbatim: viewModel.importProgressStatusText)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(1)
                .frame(width: 240, height: 22)
        }
    }

    private var bootstrapTaskID: String {
        switch environment.bootstrapState {
        case .bootstrapping:
            return "bootstrapping"
        case .ready:
            return "ready-\(selectedScope.settingsKey)"
        case let .failed(message):
            return "failed-\(message)"
        }
    }

    private func bootstrapErrorView(_ message: String) -> some View {
        Text(String(format: NSLocalizedString("bootstrap.error.message", comment: ""), message))
            .font(.footnote)
            .foregroundColor(.red)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08))
            .cornerRadius(8)
    }

    private func handleActiveRouteChange(_ route: LibraryRoute?) {
        guard route != .importBook,
              viewModel.importPreview != nil
        else {
            return
        }

        closeImportRoute()
    }

    private func reloadBooksIfReady() {
        if case let .ready(services) = environment.bootstrapState {
            Task {
                await viewModel.loadBooks(
                    repository: services.libraryRepository,
                    scope: selectedScope
                )
            }
        }
    }

    private func normalizeFavoriteScopeIfNeeded() {
        guard selectedScope == .favorites,
              !viewModel.hasFavoriteBooks else {
            return
        }
        viewModel.exitSelection()
        selectedScope = .ungrouped
    }

    private func beginBookSelection(with id: UUID) {
        environment.cancelStartupReading()
        viewModel.beginSelection(with: id)
    }

    private func handleBookTap(_ book: Book) {
        guard !viewModel.isBusy else { return }
        environment.cancelStartupReading()
        if viewModel.isSelecting && !isFavoritesScope {
            viewModel.toggleSelection(for: book.id)
        } else {
            readerNavigationSessionID = UUID()
            activeReaderBook = book
        }
    }

    private func moveSelectedBooks(to groupID: UUID?) {
        guard let repository = currentRepository else {
            return
        }

        viewModel.moveSelectedBooks(
            to: groupID,
            repository: repository
        )
    }

    @ViewBuilder
    private func favoriteBookContextMenu(for book: Book) -> some View {
        Button {
            environment.cancelStartupReading()
            activeSheet = .favoriteDetail(book)
        } label: {
            Label {
                Text("library.bookDetail.view")
            } icon: {
                Image(systemName: "info.circle")
            }
        }

        Button(role: .destructive) {
            cancelFavorite(book)
        } label: {
            Label {
                Text("library.favorite.cancel")
            } icon: {
                Image(systemName: "star.slash")
            }
        }
    }

    private func cancelFavorite(_ book: Book) {
        environment.cancelStartupReading()
        guard let repository = currentRepository else {
            return
        }

        viewModel.setBookFavorite(
            id: book.id,
            isFavorite: false,
            repository: repository
        )
    }

    private func requestDeleteBooks(_ ids: Set<UUID>) {
        let visibleIDs = Set(viewModel.books.map(\.id))
        let deletableIDs = ids.intersection(visibleIDs)
        guard !viewModel.isBusy, !deletableIDs.isEmpty else {
            return
        }
        environment.cancelStartupReading()
        pendingBookDeletion = PendingBookDeletion(ids: deletableIDs)
    }

    private func performDeleteBooks(_ ids: Set<UUID>) {
        guard let repository = currentRepository,
              let fileStore = currentFileStore
        else {
            return
        }

        viewModel.deleteBooks(
            ids: ids,
            repository: repository,
            fileStore: fileStore
        )
    }

    private func cleanupExport() {
        if let payload = pendingExport { cleanupExport(payload) }
    }

    private func cleanupExport(_ payload: ExportPayload) {
        payload.cleanup()
        if pendingExport?.id == payload.id { pendingExport = nil }
    }

    private func exportSelectedBooks() {
        guard let fileStore = currentFileStore, !viewModel.isBusy else { return }
        let generation = UUID()
        exportGeneration = generation
        Task {
            do {
                let export = try await viewModel.exportURLs(fileStore: fileStore)
                guard exportGeneration == generation, environment.localTextImport == nil, !export.urls.isEmpty else {
                    BookExportService.cleanupExportDirectory(export.directoryURL)
                    return
                }
                let payload = ExportPayload(urls: export.urls, directoryURL: export.directoryURL)
                pendingExport = payload
                activeSheet = .export(payload)
                viewModel.exitSelection()
            } catch is CancellationError {
            } catch {
                viewModel.showError(error, title: "library.export.error.title")
            }
        }
    }

    private func openDrawer(_ drawer: LibraryDrawerSide) {
        environment.cancelStartupReading()
        drawerGeneration += 1
        activeDrawer = drawer
        withAnimation(Self.drawerAnimation) {
            isDrawerOpen = true
        }
    }

    private func closeDrawer() {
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

    private var isDrawerInputEnabled: Bool {
        activeRoute == nil && activeReaderBook == nil && environment.localTextImport == nil
            && !isImportPickerPresented && !isBatchImportPickerPresented && activeSheet == nil
    }

    private func resetDrawerAfterPresentation() {
        drawerGeneration += 1
        // 新页面完成推入或选择器完成呈现后，才在被遮住的底层复位，返回时直接显示书架。
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            isDrawerOpen = false
            activeDrawer = nil
        }
    }

    private func requestImportFromDrawer() {
        guard isDrawerInputEnabled else { return }
        environment.cancelStartupReading()
        isImportPickerPresented = true
    }

    private func requestBatchImportFromDrawer() {
        guard isDrawerInputEnabled, !viewModel.isBatchImporting else { return }
        environment.cancelStartupReading()
        isBatchImportPickerPresented = true
    }

    private func openRouteFromDrawer(_ route: LibraryRoute) {
        guard isDrawerInputEnabled else { return }
        environment.cancelStartupReading()
        activeRoute = route
    }

    private func openBookAfterRouteDismissal(_ book: Book, onOpened: (() -> Void)? = nil) {
        environment.cancelStartupReading()
        guard environment.localTextImport == nil, !isLocalTextImportActive else { onOpened?(); return }
        pendingReaderBook = book
        let openID = UUID()
        pendingReaderOpenID = openID
        activeRoute = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.routeReaderOpenDelay) {
            // 即使被更新的阅读请求取代，也要释放这次外部交付的占用。
            defer { onOpened?() }
            guard pendingReaderOpenID == openID,
                  let bookToOpen = pendingReaderBook,
                  bookToOpen.id == book.id,
                  environment.localTextImport == nil, !isLocalTextImportActive
            else {
                return
            }

            readerNavigationGuardUntil = navigationDate().addingTimeInterval(Self.readerNavigationGuardDuration)
            readerNavigationSessionID = UUID()
            activeReaderBook = bookToOpen
            self.pendingReaderBook = nil

            DispatchQueue.main.asyncAfter(deadline: .now() + Self.readerNavigationGuardDuration) {
                if let guardUntil = readerNavigationGuardUntil,
                   navigationDate() >= guardUntil {
                    readerNavigationGuardUntil = nil
                }
            }
        }
    }

    private func closeImportRoute() {
        viewModel.clearImportPreview()
        activeRoute = nil
    }

    private func drawerWidth(for size: CGSize) -> CGFloat {
        let visibleMainWidth: CGFloat = size.width >= 700 ? 96 : 64
        let maximumWidth = max(size.width - visibleMainWidth, 0)
        let preferredWidth: CGFloat = size.width >= 700 ? 380 : 320
        return min(preferredWidth, maximumWidth)
    }

    private func closeDragGesture(width: CGFloat) -> some Gesture {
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

    private func mainOffset(width: CGFloat) -> CGFloat {
        guard let activeDrawer,
              isDrawerOpen
        else {
            return 0
        }

        return activeDrawer.openOffset(width: width)
    }

    private static let drawerAnimationDuration = 0.28
    private static let routeReaderOpenDelay = 0.56
    private static let readerNavigationGuardDuration = 0.72

    private static let drawerAnimation = Animation.spring(
        response: 0.28,
        dampingFraction: 0.9,
        blendDuration: 0.02
    )

    private static let bookGridColumns = Array(
        repeating: GridItem(
            .flexible(),
            spacing: BookGridStyle.columnSpacing,
            alignment: .top
        ),
        count: 3
    )

    // Use the system type directly. A dynamic "txt" UTType can make Files keep
    // .txt documents disabled on some iOS versions.
    private static let txtContentType = UTType.plainText

    private static func configureNavigationBarAppearance() {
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

private enum LibraryDrawerSide: Equatable {
    case left
    case right

    func openOffset(width: CGFloat) -> CGFloat {
        switch self {
        case .left:
            return width
        case .right:
            return -width
        }
    }

    func closeOffset(for translation: CGFloat, width: CGFloat) -> CGFloat {
        switch self {
        case .left:
            return min(max(translation, -width), 0)
        case .right:
            return max(min(translation, width), 0)
        }
    }
}

#if DEBUG
struct LibraryView_Previews: PreviewProvider {
    static var previews: some View {
        LibraryView()
            .environmentObject(AppEnvironment.preview())
    }
}
#endif

private struct FavoriteBookDetailSheet: View {
    let book: Book
    let groups: [BookGroup]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                Section {
                    detailRow(titleKey: "reader.bookDetail.name", value: book.title)
                    detailRow(titleKey: "reader.bookDetail.author", value: authorText)
                    detailRow(titleKey: "storage.book.group", value: groupName)
                }

                Section {
                    detailRow(titleKey: "library.bookDetail.wordCount", value: wordCountText)
                    detailRow(titleKey: "storage.book.progress", value: progressText)
                    detailRow(titleKey: "storage.book.importedAt", value: Self.dateFormatter.string(from: book.importedAt))
                    if let favoriteAt = book.favoriteAt {
                        detailRow(
                            titleKey: "library.favorite.addedAt",
                            value: Self.dateFormatter.string(from: favoriteAt)
                        )
                    }
                    detailRow(titleKey: "storage.book.lastReadAt", value: lastReadText)
                }

                if let intro = normalizedIntro {
                    Section {
                        Text(verbatim: intro)
                            .font(.body)
                            .foregroundColor(.primary)
                    } header: {
                        Text("reader.bookDetail.intro")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("reader.bookDetail.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("common.done") {
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func detailRow(titleKey: LocalizedStringKey, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(titleKey)
                .foregroundColor(.secondary)
            Spacer(minLength: 12)
            Text(verbatim: value)
                .multilineTextAlignment(.trailing)
                .foregroundColor(.primary)
        }
        .font(.body)
    }

    private var authorText: String {
        let author = book.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return author.isEmpty ? NSLocalizedString("reader.bookDetail.unknownAuthor", comment: "") : author
    }

    private var groupName: String {
        guard let groupID = book.groupID else {
            return NSLocalizedString("sidebar.ungrouped", comment: "")
        }
        return groups.first { $0.id == groupID }?.name
            ?? NSLocalizedString("sidebar.untitledGroup", comment: "")
    }

    private var wordCountText: String {
        String(
            format: NSLocalizedString("reader.bookDetail.wordCount", comment: ""),
            book.wordCount
        )
    }

    private var progressText: String {
        ReadingProgressFormatter.percentString(from: book.progressPercentage)
    }

    private var lastReadText: String {
        guard let lastReadAt = book.lastReadAt else {
            return NSLocalizedString("storage.book.neverRead", comment: "")
        }
        return Self.dateFormatter.string(from: lastReadAt)
    }

    private var normalizedIntro: String? {
        let intro = book.intro?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return intro.isEmpty ? nil : intro
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}
