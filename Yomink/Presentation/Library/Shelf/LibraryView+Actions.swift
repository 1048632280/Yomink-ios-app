import SwiftUI

extension LibraryView {

    private func routeLink<Destination: View>(
        _ route: LibraryRoute, @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink(tag: route, selection: $activeRoute) {
            destination().navigationBarHidden(false)
        } label: { EmptyView() }
        .hidden()
        .frame(width: 0, height: 0)
    }

    @ViewBuilder
    var routeLinks: some View {
        NavigationLink(isActive: $isLocalTextImportActive) {
            if let route = localTextImportRoute, case let .ready(services) = environment.bootstrapState {
                ImportBookEditPage(
                    preview: route.preview,
                    importService: services.importService,
                    repository: services.libraryRepository,
                    onCommitted: {
                        guard environment.localTextImport?.id == route.id, isLocalTextImportActive else { return }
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
            routeLink(.groups) {
                LibraryGroupsPage(
                    repository: services.libraryRepository,
                    initialSnapshot: viewModel.hasLoadedInitialData ? (viewModel.groups, viewModel.counts) : nil,
                    onGroupsChanged: { deletedGroupID in
                        if let deletedGroupID {
                            viewModel.didDeleteGroup(deletedGroupID, repository: services.libraryRepository)
                        } else {
                            viewModel.requestShelfRefresh()
                        }
                    }
                )
            }

            routeLink(.history) {
                ReadingHistoryPage(
                    repository: services.libraryRepository,
                    onOpenBook: { book in
                        openBookAfterRouteDismissal(book)
                    }
                )
            }

            routeLink(.statistics) {
                ReadingStatisticsPage(store: services.readingStatistics)
            }

            routeLink(.randomPicker) {
                RandomBookPickerPage(
                    repository: services.libraryRepository,
                    onOpenBook: { book in
                        openBookAfterRouteDismissal(book)
                    }
                )
            }

            routeLink(.tags) {
                LibraryTagsPage(
                    repository: services.libraryRepository,
                    sortOrder: viewModel.settings.sortOrder,
                    onOpenBook: { book in
                        openBookAfterRouteDismissal(book)
                    }
                )
            }

            routeLink(.search) {
                GlobalBookSearchView(
                    repository: services.libraryRepository,
                    sortOrder: viewModel.settings.sortOrder,
                    onOpenBook: { book in
                        openBookAfterRouteDismissal(book)
                    }
                )
            }

            routeLink(.settings) {
                LibrarySettingsPage(
                    repository: services.libraryRepository,
                    statisticsStore: services.readingStatistics,
                    fileStore: services.fileStore,
                    storageLoader: viewModel.storageUsage(repository: services.libraryRepository, fileStore: services.fileStore),
                    settings: Binding(
                        get: { viewModel.settings },
                        set: { viewModel.updateLibrarySettings($0, repository: services.libraryRepository) }
                    ),
                    onOpenBook: { book in
                        openBookAfterRouteDismissal(book)
                    },
                    onLibraryChanged: {
                        viewModel.didDeleteBookInStorage(repository: services.libraryRepository)
                    }
                )
            }

            routeLink(.importBook) {
                if let preview = viewModel.importPreview {
                    ImportBookEditPage(
                        preview: preview,
                        importService: services.importService,
                        repository: services.libraryRepository,
                        targetGroupID: viewModel.importTargetGroupID,
                        onImported: closeImportRoute,
                        onOpenExistingBook: { book in
                            closeImportRoute()
                            openBookAfterRouteDismissal(book)
                        }
                    )
                }
            }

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

    func exportSelectedBooks() {
        guard let fileStore = currentFileStore, !environment.hasLocalTextImport else { return }
        viewModel.exportSelection(fileStore: fileStore) { payload in
            guard !environment.hasLocalTextImport else { return }
            activeSheet = .export(payload)
            viewModel.exitSelection()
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
