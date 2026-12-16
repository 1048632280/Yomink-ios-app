import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension LibraryView {

    @ViewBuilder
    var routeLinks: some View {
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
                            closeReaderToShelf(cancelsPendingOpen: false)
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
                closeReaderToShelf(cancelsPendingOpen: false)
            }
        )
    }

    func closeReaderToShelf(cancelsPendingOpen: Bool = true) {
        readerNavigationGuardUntil = nil
        // 旧阅读器的离栈回调可能晚于下一本开书请求，不能取消已经排队的新请求。
        if cancelsPendingOpen {
            pendingReaderOpenID = UUID()
            pendingReaderBook = nil
        }
        isReaderStatusBarHidden = false
        activeReaderBook = nil
        reloadBooksIfReady()
    }

    func handleActiveRouteChange(_ route: LibraryRoute?) {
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
        selectedScope = .ungrouped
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
            readerNavigationSessionID = UUID()
            activeReaderBook = book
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
        let visibleIDs = Set(viewModel.books.map(\.id))
        let deletableIDs = ids.intersection(visibleIDs)
        guard !viewModel.isBusy, !deletableIDs.isEmpty else {
            return
        }
        environment.cancelStartupReading()
        pendingBookDeletion = PendingBookDeletion(ids: deletableIDs)
    }

    func performDeleteBooks(_ ids: Set<UUID>) {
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

    func openRouteFromDrawer(_ route: LibraryRoute) {
        guard isDrawerInputEnabled else { return }
        environment.cancelStartupReading()
        activeRoute = route
    }

    func openBookAfterRouteDismissal(_ book: Book, onOpened: (() -> Void)? = nil) {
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
    static let routeReaderOpenDelay = 0.56
    private static let readerNavigationGuardDuration = 0.72
}
