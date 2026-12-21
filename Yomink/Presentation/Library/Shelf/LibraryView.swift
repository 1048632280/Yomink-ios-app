import Combine
import SwiftUI
import UIKit

extension ReaderWriteQueue.SaveFailure {
    var message: String {
        var lines = [progress.map {
            String(format: NSLocalizedString("reader.progress.saveFailed.message", comment: ""), bookTitle, $0.message)
        } ?? "《\(bookTitle)》"]
        if let favoriteError {
            lines.append(NSLocalizedString("library.favorite.error.title", comment: "") + " · " + favoriteError)
        }
        if let bookmarkError {
            lines.append(NSLocalizedString("reader.bookmark.saveFailed", comment: "") + " · " + bookmarkError)
        }
        if let filterError {
            lines.append(NSLocalizedString("reader.filter.title", comment: "") + " · " + filterError)
        }
        return lines.joined(separator: "\n\n")
    }
}

struct LibraryView: View {
    @EnvironmentObject var environment: AppEnvironment
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @ScaledMetric(relativeTo: .caption) var batchStatusBarHeight: CGFloat = 44
    @StateObject var viewModel = LibraryViewModel()
    @State var activeDrawer: LibraryDrawerSide?
    @State var activeReaderBook: Book?
    @State var readingSaveAlert: ReaderWriteQueue.SaveFailure?
    @State var isImportPickerPresented = false
    @State var isBatchImportPickerPresented = false
    @State var isDrawerOpen = false
    var selectedScope: LibraryScope { viewModel.currentScope }
    @State var activeRoute: LibraryRoute?
    @State var localTextImportRoute: LocalTextImportRoute?
    @State var isLocalTextImportActive = false
    @State var activeSheet: LibrarySheet?
    @State var pendingExport: ExportPayload?
    @State var exportGeneration = UUID()
    @State var drawerGeneration = 0
    @State var pendingBookDeletion: PendingBookDeletion?
    @State var isReaderStatusBarHidden = false
    @State private var isTouchAreasStatusBarHidden = false
    @State var pendingNavigation: LibraryDestination?
    @State var readerDidOpen: (() -> Void)?
    @State var navigationAnchor = LibraryNavigationAnchor()
    @State var readerNavigationSessionID = UUID()
    @State var navigationBarHeight: CGFloat = 44
    @State private var measuredDrawerWidth: CGFloat = 0
    @State private var shelfBottomSafeInset: CGFloat = 0
    @State var batchShelfReloadTask: Task<Void, Never>?

    init() {
        Self.configureNavigationBarAppearance()
    }

    init(viewModel: LibraryViewModel) {
        _viewModel = StateObject(wrappedValue: viewModel)
        Self.configureNavigationBarAppearance()
    }

    var body: some View {
        LibraryNavigationContainer(
            drawerOffset: mainOffset(width: measuredDrawerWidth),
            opensFromLeft: activeDrawer == .right && isDrawerOpen,
            onRootReady: { navigation in
                navigationAnchor.navigation = navigation
                openPendingDestination()
                presentReadingFailureIfNeeded()
            },
            onRootCovered: resetDrawerAfterPresentation,
            onNavigationBarHeightChange: { navigationBarHeight = $0 }
        ) { frameOffset in
            // 书架正文使用系统安全区，只有抽屉背景延伸到屏幕边缘。
            GeometryReader { proxy in
                let drawerWidth = drawerWidth(for: proxy.size)
                let safeAreaInsets = proxy.safeAreaInsets

                ZStack(alignment: .top) {
                    drawerRevealLayer(
                        width: drawerWidth,
                        safeAreaInsets: safeAreaInsets
                    )

                    mainSurface(width: drawerWidth)
                        .frame(width: proxy.size.width, height: proxy.size.height + safeAreaInsets.bottom, alignment: .top)
                        .offset(x: frameOffset)
                        .animation(nil, value: frameOffset)
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                .background(LibraryPageStyle.background)
                .onAppear {
                    measuredDrawerWidth = drawerWidth
                    shelfBottomSafeInset = safeAreaInsets.bottom
                }
                .onChange(of: safeAreaInsets.bottom) { shelfBottomSafeInset = $0 }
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
        .environment(\.bookCoverMode, viewModel.settings.coverMode)
        .environment(\.setTouchAreasStatusBarHidden, { hidden in isTouchAreasStatusBarHidden = hidden })
        .statusBar(hidden: isTouchAreasStatusBarHidden || (activeReaderBook != nil && isReaderStatusBarHidden))
        .onReceive(environment.$preparingLocalTextImport.compactMap { $0 }) { _ in
            // 只撤销排队请求。外部文件通过校验后，才能替换正在编辑的导入表单。
            cancelPendingNavigation()
            if activeRoute != .importBook { viewModel.clearImportPreview() }
        }
        .task(id: environment.localTextImport?.id) {
            guard let route = environment.localTextImport else {
                isLocalTextImportActive = false
                return
            }
            exportGeneration = UUID()
            activeSheet = nil
            pendingExport = nil
            pendingBookDeletion = nil
            isImportPickerPresented = false
            isBatchImportPickerPresented = false
            viewModel.clearImportPreview()
            closeDrawer()
            requestNavigation(.external(route))
        }
        .alert(item: $readingSaveAlert) { alert in
            if let progress = alert.progress {
                return Alert(title: Text("reader.progress.saveFailed"), message: Text(verbatim: alert.message),
                    primaryButton: .default(Text("reader.progress.retry")) {
                        retryReadingProgress(progress, title: alert.bookTitle)
                    }, secondaryButton: .cancel(Text("common.cancel")))
            }
            return Alert(title: Text("reader.error.title"), message: Text(verbatim: alert.message),
                         dismissButton: .default(Text("common.ok")))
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
            viewModel.setShelfVisible(isShelfAtFront)
            presentReadingFailureIfNeeded()
            if UIApplication.shared.applicationState == .active { viewModel.resumeBatchImportIfNeeded() }
            else if UIApplication.shared.applicationState == .background { viewModel.batchImportDidEnterBackground() }
            else { viewModel.batchImportWillResignActive() }
        }
        .onChange(of: isShelfAtFront) { viewModel.setShelfVisible($0) }
        .onChange(of: canReportReadingFailure) { if $0 { presentReadingFailureIfNeeded() } }
        .onChange(of: viewModel.batchRefreshRevision) { _ in reloadBooksIfReady(coalescingBatchUpdates: true) }
        // AppDelegate 窗口使用 UIKit 生命周期；不能依赖 SwiftUI Scene 的默认环境值。
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            viewModel.resumeBatchImportIfNeeded()
            resumeStartupReadingIfNeeded()
            openPendingDestination()
            presentReadingFailureIfNeeded()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            viewModel.batchImportWillResignActive()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            viewModel.batchImportDidEnterBackground()
        }
        .onChange(of: viewModel.settings.appearance) { environment.setAppearance($0) }
        .onReceive(environment.localTextBookSelections) { selection in
            openBookAfterRouteDismissal(selection.book, onOpened: selection.onOpened)
        }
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
                if hasBatchImportStatus {
                    batchImportStatusBar
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                contentView
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                if viewModel.isSelecting && !isFavoritesScope {
                    selectionActionBar
                        .padding(.bottom, shelfBottomSafeInset)
                        .background(Color(.systemBackground))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            // 外层已按真实底部安全区扩展视口，多选底栏独立为横条留出空间。
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: viewModel.isSelecting)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: hasBatchImportStatus)
            .disabled(viewModel.isBusy || isBatchCardVisible)
            .allowsHitTesting(!viewModel.isBusy && !isBatchCardVisible)
            .accessibilityHidden(viewModel.isImporting || isBatchCardVisible)

            if viewModel.isImporting {
                ZStack {
                    Color.black.opacity(0.2).ignoresSafeArea().contentShape(Rectangle()).onTapGesture {}
                    ProgressView("import.progress.message").padding(20)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
        .background {
            LibraryImportAlertPresenter(
                presentationID: isShelfAtFront ? viewModel.batchCardID : nil,
                progress: viewModel.batchImportProgress,
                countText: viewModel.importProgressCountText,
                statusText: batchImportStatusText,
                isCancelling: viewModel.isCancellingImport,
                isPaused: viewModel.isBatchImportPaused,
                outcome: viewModel.batchImportOutcome,
                onCancel: viewModel.cancelBatchImport,
                onMinimize: viewModel.minimizeBatchImport,
                onDone: viewModel.dismissBatchImportOutcome
            ).frame(width: 0, height: 0)
            DocumentPickerPresenter(
                isPresented: $isImportPickerPresented,
                allowedContentTypes: [Self.txtContentType],
                asCopy: true,
                onPresented: resetDrawerAfterPresentation
            ) { url in
                guard !environment.hasLocalTextImport, case let .ready(services) = environment.bootstrapState else {
                    return
                }
                viewModel.prepareImportPreview(
                    from: url,
                    importService: services.importService,
                    targetGroupID: currentImportGroupID
                )
            }
            .frame(width: 0, height: 0)

            DocumentPickerPresenter(
                isPresented: $isBatchImportPickerPresented,
                allowedContentTypes: [.folder],
                asCopy: false,
                onPresented: resetDrawerAfterPresentation
            ) { url in
                guard !environment.hasLocalTextImport, case let .ready(services) = environment.bootstrapState else {
                    return
                }
                viewModel.startBatchImport(
                    from: url,
                    importService: services.importService,
                    targetGroupID: currentImportGroupID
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
        .onChange(of: viewModel.scopeRevision) { _ in pendingBookDeletion = nil }
        .alert(item: $pendingBookDeletion) { deletion in
            Alert(
                title: Text("library.delete.confirm.title"),
                message: Text(verbatim: deletion.message),
                primaryButton: .destructive(Text("library.delete.confirm.action")) {
                    performDeleteBooks(deletion)
                },
                secondaryButton: .cancel(Text("common.cancel"))
            )
        }
        .task(id: bootstrapTaskID) {
            if !viewModel.hasLoadedInitialData, case let .ready(services) = environment.bootstrapState {
                viewModel.applyInitialSettings(environment.initialLibrarySettings)
                await viewModel.reloadCurrentBooks(repository: services.libraryRepository)
                resumeStartupReadingIfNeeded()
            }
        }
        .onChange(of: viewModel.importPreview?.sourceURL.absoluteString) { previewID in
            if previewID != nil, !environment.hasLocalTextImport {
                requestNavigation(.route(.importBook))
            }
        }
        .onChange(of: activeRoute) { route in
            handleActiveRouteChange(route)
        }
        .onChange(of: viewModel.snapshot?.counts.favorites) { count in
            // 删书后重读期间快照为空，只有确认收藏已清空才切回未分组。
            guard count == 0, selectedScope == .favorites, let repository = currentRepository else { return }
            viewModel.selectScope(.ungrouped, repository: repository)
        }
    }

    private func resumeStartupReadingIfNeeded() {
        guard UIApplication.shared.applicationState == .active,
              let snapshot = viewModel.snapshot,
              let book = environment.consumeStartupReading(settings: viewModel.settings, latestBook: snapshot.latestBook),
              isShelfAtFront, activeDrawer == nil, let fileStore = currentFileStore,
              let file = try? fileStore.url(forRelativePath: book.sourcePath),
              (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return }
        openBookAfterRouteDismissal(book)
    }

    private var isLibraryInteractive: Bool {
        if case .ready = environment.bootstrapState { return viewModel.hasLoadedInitialData }
        return false
    }

    var currentRepository: (any LibraryRepository)? {
        switch environment.bootstrapState {
        case let .ready(services):
            return services.libraryRepository
        case .bootstrapping, .failed:
            return nil
        }
    }

    var currentFileStore: AppFileStore? {
        switch environment.bootstrapState {
        case let .ready(services):
            return services.fileStore
        case .bootstrapping, .failed:
            return nil
        }
    }

    var isFavoritesScope: Bool {
        selectedScope == .favorites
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
                .libraryProminentButton()
                Spacer(minLength: 0)
            }
        case let .ready(services):
            if let error = viewModel.initialLoadError, !viewModel.hasLoadedInitialData {
                VStack(spacing: 16) {
                    bootstrapErrorView(error)
                    Button("bootstrap.retry") {
                        Task {
                            await viewModel.reloadCurrentBooks(repository: services.libraryRepository)
                            resumeStartupReadingIfNeeded()
                        }
                    }
                    .libraryProminentButton()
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
                .environment(\.bookCoverMode, viewModel.settings.coverMode)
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
                if let repository = currentRepository { viewModel.toggleBookPin(id: book.id, repository: repository) }
            },
            positionContext: selectedScope.settingsKey,
            bottomContentInset: viewModel.isSelecting ? 0 : shelfBottomSafeInset,
            coverMode: viewModel.settings.coverMode
        )
    }

    private var bookGridView: some View {
        BookShelfGrid(books: viewModel.books, positionContext: selectedScope.settingsKey,
            isSelecting: viewModel.isSelecting && !isFavoritesScope, selectedIDs: viewModel.selectedBookIDs,
            isBusy: viewModel.isBusy, isFavorites: isFavoritesScope,
            onOpen: handleBookTap, onToggleSelection: { viewModel.toggleSelection(for: $0) },
            onBeginSelection: beginBookSelection,
            onDetails: { book in
                environment.cancelStartupReading()
                activeSheet = .favoriteDetail(book)
            }, onCancelFavorite: cancelFavorite,
            bottomContentInset: viewModel.isSelecting ? 0 : shelfBottomSafeInset,
            coverMode: viewModel.settings.coverMode)
            .background(LibraryPageStyle.background.ignoresSafeArea(.container, edges: .bottom))
    }

    private var bootstrapTaskID: String {
        switch environment.bootstrapState {
        case .bootstrapping:
            return "bootstrapping"
        case .ready:
            return "ready"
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
}

enum LibraryDrawerSide: Equatable {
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
