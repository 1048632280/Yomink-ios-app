import SwiftUI

extension LibraryView {

    @ViewBuilder
    var routeLinks: some View {
        NavigationLink(isActive: $isLocalTextImportActive) {
            if let route = localTextImportRoute, case let .ready(services) = environment.bootstrapState {
                ImportBookEditPage(
                    preview: route.preview,
                    importService: services.importService,
                    repository: services.libraryRepository,
                    onCommitted: {
                        guard environment.localTextImport?.id == route.id, isLocalTextImportActive else {
                            reloadBooksIfReady()
                            return
                        }
                        viewModel.exitSelection()
                        viewModel.selectScope(.ungrouped, repository: services.libraryRepository)
                    },
                    onImported: route.onImported,
                    onOpenExistingBook: route.onOpenExistingBook
                )
                    .navigationBarHidden(false)
                    .background(ImportNavigationLifetimeObserver(onRemoved: {
                        if localTextImportRoute?.id == route.id {
                            localTextImportRoute = nil
                            isLocalTextImportActive = false
                        }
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
                    initialSnapshot: viewModel.hasLoadedInitialData ? (viewModel.groups, viewModel.counts) : nil,
                    onGroupsChanged: { deletedGroupID in
                        if let deletedGroupID {
                            viewModel.didDeleteGroup(deletedGroupID, repository: services.libraryRepository)
                        } else {
                            reloadBooksIfReady()
                        }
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

            NavigationLink(tag: LibraryRoute.statistics, selection: $activeRoute) {
                ReadingStatisticsPage(
                    store: services.readingStatistics,
                    isEnabled: Binding(get: { viewModel.settings.recordsReadingTime }, set: { enabled in
                        var settings = viewModel.settings
                        settings.recordsReadingTime = enabled
                        viewModel.updateLibrarySettings(settings, repository: services.libraryRepository)
                    })
                )
                .navigationBarHidden(false)
            } label: { EmptyView() }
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
                    storageLoader: viewModel.storageUsage(repository: services.libraryRepository, fileStore: services.fileStore),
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
                        onCommitted: { reloadBooksIfReady() },
                        onImported: closeImportRoute,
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
                        statistics: viewModel.settings.recordsReadingTime ? services.readingStatistics : nil,
                        onClose: {
                            guard readerNavigationSessionID == sessionID, activeReaderBook?.id == book.id else { return }
                            closeReaderToShelf()
                        },
                        onStatusBarHiddenChange: { isHidden in
                            guard readerNavigationSessionID == sessionID, activeReaderBook?.id == book.id else { return }
                            isReaderStatusBarHidden = isHidden
                        }
                    )
                    .id(sessionID)
                    .ignoresSafeArea()
                    .navigationBarHidden(true)
                    .onAppear {
                        guard readerNavigationSessionID == sessionID else { return }
                        finishReaderDelivery()
                    }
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
        let sessionID = readerNavigationSessionID
        return Binding(
            get: { activeReaderBook != nil },
            set: { isActive in
                guard !isActive, sessionID == readerNavigationSessionID, activeReaderBook != nil else { return }
                closeReaderToShelf()
            }
        )
    }

    private func finishReaderDelivery() {
        let completion = readerDidOpen
        readerDidOpen = nil
        completion?()
    }

    func closeReaderToShelf() {
        guard let book = activeReaderBook else { return }
        let id = book.id
        finishReaderDelivery()
        isReaderStatusBarHidden = false
        activeReaderBook = nil
        guard case let .ready(services) = environment.bootstrapState else { return }
        let session = readerNavigationSessionID
        Task {
            let repository = services.libraryRepository
            await repository.readerWrites.collectFailures(bookID: id, title: book.title)
            presentReadingFailureIfNeeded()
            guard readerNavigationSessionID == session, activeReaderBook == nil else { return }
            await viewModel.reloadCurrentBooks(repository: repository)
        }
    }

    var canReportReadingFailure: Bool {
        isShelfAtFront && activeDrawer == nil && pendingBookDeletion == nil
            && readingSaveAlert == nil && viewModel.importErrorMessage == nil
    }

    func presentReadingFailureIfNeeded() {
        guard canReportReadingFailure, UIApplication.shared.applicationState == .active,
              let queue = currentRepository?.readerWrites, queue.hasPendingReports,
              let navigation = navigationAnchor.navigation,
              navigation.topViewController === navigation.viewControllers.first,
              navigationAnchor.readiness.canPresent(from: navigation, retry: presentReadingFailureIfNeeded),
              let failure = queue.takeNextFailure() else { return }
        readingSaveAlert = failure
    }

    func retryReadingProgress(_ failure: ReaderWriteQueue.FailedProgress, title: String) {
        guard let repository = currentRepository, activeReaderBook == nil else { return }
        let session = readerNavigationSessionID
        Task {
            await repository.readerWrites.retry(failure, repository: repository)
            await repository.readerWrites.collectFailures(bookID: failure.progress.bookID, title: title)
            presentReadingFailureIfNeeded()
            guard readerNavigationSessionID == session, activeReaderBook == nil else { return }
            await viewModel.reloadCurrentBooks(repository: repository)
        }
    }

    func handleActiveRouteChange(_ route: LibraryRoute?) {
        if route != .settings { viewModel.storageLoader?.endSettingsAccess() }
        guard route != .importBook,
              viewModel.importPreview != nil
        else {
            return
        }

        closeImportRoute()
    }

    func normalizeFavoriteScopeIfNeeded() {
        guard selectedScope == .favorites,
              !viewModel.hasFavoriteBooks else {
            return
        }
        viewModel.exitSelection()
        if let repository = currentRepository { viewModel.selectScope(.ungrouped, repository: repository) }
    }

    func beginBookSelection(with id: UUID) {
        environment.cancelStartupReading()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            viewModel.beginSelection(with: id)
        }
    }

    func handleBookTap(_ book: Book) {
        guard !viewModel.isBusy, viewModel.books.contains(where: { $0.id == book.id }) else { return }
        environment.cancelStartupReading()
        if viewModel.isSelecting && !isFavoritesScope {
            viewModel.toggleSelection(for: book.id)
        } else {
            openBookAfterRouteDismissal(book)
        }
    }

    func moveSelectedBooks(to groupID: UUID?) {
        guard let repository = currentRepository else {
            return
        }

        viewModel.moveSelectedBooks(
            to: groupID,
            repository: repository
        )
    }

    @ViewBuilder
    func favoriteBookContextMenu(for book: Book) -> some View {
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
                Image(systemName: "heart.slash")
            }
        }
    }

    func cancelFavorite(_ book: Book) {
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

    func requestDeleteBooks(_ ids: Set<UUID>) {
        guard !viewModel.isBusy, !isFavoritesScope, !ids.isEmpty, ids.isSubset(of: viewModel.books.lazy.map(\.id)) else { return }
        environment.cancelStartupReading()
        pendingBookDeletion = PendingBookDeletion(ids: ids, revision: viewModel.scopeRevision)
    }

    func performDeleteBooks(_ deletion: PendingBookDeletion) {
        guard let repository = currentRepository,
              let fileStore = currentFileStore
        else {
            return
        }

        viewModel.deleteBooks(
            deletion,
            repository: repository,
            fileStore: fileStore
        )
    }

    func cleanupExport() {
        if let payload = pendingExport { cleanupExport(payload) }
    }

    func cleanupExport(_ payload: ExportPayload) {
        payload.cleanup()
        if pendingExport?.id == payload.id { pendingExport = nil }
    }

    func exportSelectedBooks() {
        guard let fileStore = currentFileStore, !viewModel.isBusy else { return }
        let generation = UUID()
        exportGeneration = generation
        Task {
            do {
                let export = try await viewModel.exportURLs(fileStore: fileStore)
                guard exportGeneration == generation, !environment.hasLocalTextImport, !export.urls.isEmpty else {
                    BookExportService.scheduleCleanup(of: export.directoryURL)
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

    func openRouteFromDrawer(_ route: LibraryRoute) {
        guard isDrawerInputEnabled else { return }
        environment.cancelStartupReading()
        requestNavigation(.route(route))
    }

    func openBookAfterRouteDismissal(_ book: Book, onOpened: (() -> Void)? = nil) {
        environment.cancelStartupReading()
        guard !isLocalTextImportActive else { onOpened?(); return }
        requestNavigation(.reader(book, onOpened))
    }

    func cancelPendingNavigation() {
        let previous = pendingNavigation
        pendingNavigation = nil
        navigationAnchor.readiness.cancel()
        if case let .reader(_, completion) = previous { completion?() }
    }

    func requestNavigation(_ destination: LibraryDestination) {
        if environment.hasLocalTextImport {
            switch destination {
            case .external: break
            case let .reader(_, completion): completion?(); return
            case .route: return
            }
        }
        cancelPendingNavigation()
        pendingNavigation = destination
        if activeReaderBook != nil { closeReaderToShelf() }
        activeRoute = nil
        // 同一轮事件里只接纳最后一个意图。真实转场未结束时由导航代理或呈现容器唤醒。
        DispatchQueue.main.async { openPendingDestination() }
    }

    func openPendingDestination() {
        guard let destination = pendingNavigation,
              UIApplication.shared.applicationState == .active,
              let navigation = navigationAnchor.navigation,
              navigation.topViewController === navigation.viewControllers.first,
              activeRoute == nil, activeReaderBook == nil, !isLocalTextImportActive else { return }
        guard navigationAnchor.readiness.canPresent(from: navigation, retry: openPendingDestination) else { return }
        pendingNavigation = nil
        switch destination {
        case let .reader(book, completion):
            guard !environment.hasLocalTextImport else { completion?(); return }
            readerDidOpen = completion
            readerNavigationSessionID = UUID()
            activeReaderBook = book
        case let .route(route):
            guard !environment.hasLocalTextImport else { return }
            activeRoute = route
        case let .external(route):
            guard environment.localTextImport?.id == route.id else { return }
            localTextImportRoute = route
            isLocalTextImportActive = true
        }
    }
}

enum LibraryDestination {
    case reader(Book, (() -> Void)?)
    case route(LibraryRoute)
    case external(LocalTextImportRoute)
}

@MainActor
final class LibraryNavigationAnchor {
    weak var navigation: UINavigationController?
    let readiness = LibraryPresentationReadiness()
}
