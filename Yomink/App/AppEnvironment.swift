import Combine
import Dispatch
import Foundation
import OSLog

final class AppEnvironment: ObservableObject {
    enum BootstrapState {
        case bootstrapping
        case ready(AppServices)
        case failed(String)
    }

    private static let logger = Logger(
        subsystem: "com.yomink.reader",
        category: "bootstrap"
    )

    @Published private(set) var bootstrapState: BootstrapState
    @Published private(set) var appearance: LibrarySettings.Appearance = .system
    @Published var preparingLocalTextImport: UUID?
    @Published var localTextImport: LocalTextImportRoute?
    var hasLocalTextImport: Bool { preparingLocalTextImport != nil || localTextImport != nil }
    let localTextBookSelections = PassthroughSubject<LocalTextBookSelection, Never>()
    private(set) var receivedExternalDocument = false
    private(set) var initialLibrarySettings = LibrarySettings.default
    private var consideredStartupReading = false

    func setAppearance(_ value: LibrarySettings.Appearance) { appearance = value }

    func cancelStartupReading() { consideredStartupReading = true }

    func receivedDocument() {
        receivedExternalDocument = true
        cancelStartupReading()
    }

    /// 启动自动阅读只考虑一次，书籍与文件有效性由调用方按当前数据库快照判断。
    func consumeStartupReading(settings: LibrarySettings, latestBook: Book?) -> Book? {
        guard !consideredStartupReading else { return nil }
        consideredStartupReading = true
        guard settings.resumesLastBookOnLaunch, !receivedExternalDocument else { return nil }
        return latestBook
    }

    private let makeServices: () throws -> AppServices
    private var bootstrapGeneration = 0

    init(
        bootstrapState: BootstrapState,
        makeServices: @escaping () throws -> AppServices = AppEnvironment.makeLiveServices
    ) {
        self.bootstrapState = bootstrapState
        self.makeServices = makeServices
    }

    static func live() -> AppEnvironment {
        let environment = AppEnvironment(bootstrapState: .bootstrapping)
        environment.bootstrap()
        return environment
    }

    func retryBootstrap() {
        bootstrap()
    }

    static func preview() -> AppEnvironment {
        do {
            let fileStore = try AppFileStore.preview()
            try FileManager.default.createDirectory(
                at: fileStore.bookDirectoryURL(for: PreviewLibraryRepository.sampleBookID),
                withIntermediateDirectories: true
            )
            try PreviewLibraryRepository.sampleText.write(
                to: fileStore.contentURL(for: PreviewLibraryRepository.sampleBookID),
                atomically: true,
                encoding: .utf8
            )
            let repository = PreviewLibraryRepository()
            let services = AppServices(
                fileStore: fileStore,
                libraryRepository: repository,
                importService: ImportService(
                    fileStore: fileStore,
                    libraryRepository: repository
                )
            )
            return AppEnvironment(
                bootstrapState: .ready(services),
                makeServices: {
                    services
                }
            )
        } catch {
            return AppEnvironment(
                bootstrapState: .failed(error.localizedDescription)
            )
        }
    }

    private func bootstrap() {
        bootstrapGeneration += 1
        let generation = bootstrapGeneration
        let makeServices = makeServices
        bootstrapState = .bootstrapping

        DispatchQueue.global(qos: .userInitiated).async {
            let startedAt = Date()
            let result = Result {
                try makeServices()
            }
            let elapsed = Date().timeIntervalSince(startedAt)

            DispatchQueue.main.async { [weak self] in
                guard let self,
                      self.bootstrapGeneration == generation
                else {
                    return
                }

                switch result {
                case let .success(services):
                    Self.logger.info("Bootstrap completed in \(elapsed, privacy: .public) seconds")
                    Task { @MainActor in
                        do {
                            let preferences = try await services.libraryRepository.fetchLibrarySettings()
                            guard self.bootstrapGeneration == generation else { return }
                            self.initialLibrarySettings = preferences
                            self.appearance = preferences.appearance
                            self.bootstrapState = .ready(services)
                            BookExportService.scheduleStartupCleanup()
                        } catch {
                            guard self.bootstrapGeneration == generation else { return }
                            self.bootstrapState = .failed(error.localizedDescription)
                        }
                    }
                case let .failure(error):
                    Self.logger.error(
                        "Bootstrap failed in \(elapsed, privacy: .public) seconds: \(error.localizedDescription, privacy: .public)"
                    )
                    self.bootstrapState = .failed(error.localizedDescription)
                }
            }
        }
    }

    private static func makeLiveServices() throws -> AppServices {
        let fileStore = try AppFileStore()
        let database = try AppDatabase(fileStore: fileStore)
        let repository = GRDBLibraryRepository(database: database)
        return AppServices(
            fileStore: fileStore,
            libraryRepository: repository,
            importService: ImportService(
                fileStore: fileStore,
                libraryRepository: repository
            )
        )
    }
}
