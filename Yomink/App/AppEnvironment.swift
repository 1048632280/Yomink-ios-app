import Combine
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
    private(set) var initialLibrarySettings = LibrarySettings.default
    private var consideredStartupReading = false

    func setAppearance(_ value: LibrarySettings.Appearance) {
        if appearance != value { appearance = value }
    }

    func cancelStartupReading() { consideredStartupReading = true }

    /// 启动自动阅读只考虑一次，书籍与文件有效性由调用方按当前数据库快照判断。
    func consumeStartupReading(settings: LibrarySettings, latestBook: Book?) -> Book? {
        guard !consideredStartupReading else { return nil }
        consideredStartupReading = true
        guard settings.resumesLastBookOnLaunch else { return nil }
        return latestBook
    }

    private let makeServices: () async throws -> AppServices
    private var bootstrapGeneration = 0

    init(
        bootstrapState: BootstrapState,
        makeServices: @escaping () async throws -> AppServices = AppEnvironment.makeLiveServices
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

    #if DEBUG
    static func preview() -> AppEnvironment {
        let environment = AppEnvironment(bootstrapState: .bootstrapping) {
            let store = try AppFileStore.preview()
            let repository = GRDBLibraryRepository(database: try AppDatabase.inMemory())
            let service = ImportService(fileStore: store, libraryRepository: repository)
            let sample = store.applicationSupportURL.appendingPathComponent("示例小说.txt")
            try "第一章 初见\n\n这是一段阅读器预览文本。".write(to: sample, atomically: true, encoding: .utf8)
            try await service.importBookCheckingDuplicate(from: sample)
            return AppServices(fileStore: store, libraryRepository: repository, importService: service)
        }
        environment.bootstrap()
        return environment
    }
    #endif

    private func bootstrap() {
        bootstrapGeneration += 1
        let generation = bootstrapGeneration
        let makeServices = makeServices
        bootstrapState = .bootstrapping

        Task { @MainActor [weak self] in
            let startedAt = Date()
            do {
                let services = try await Task.detached(priority: .userInitiated) {
                    try await makeServices()
                }.value
                guard let self, self.bootstrapGeneration == generation else { return }
                let preferences = try await services.libraryRepository.fetchLibrarySettings()
                guard self.bootstrapGeneration == generation else { return }
                self.initialLibrarySettings = preferences
                self.setAppearance(preferences.appearance)
                self.bootstrapState = .ready(services)
                let elapsed = Date().timeIntervalSince(startedAt)
                Self.logger.info("Bootstrap completed in \(elapsed, privacy: .public) seconds")
                BookExportService.scheduleStartupCleanup()
            } catch {
                guard let self, self.bootstrapGeneration == generation else { return }
                Self.logger.error("Bootstrap failed: \(error.localizedDescription, privacy: .public)")
                self.bootstrapState = .failed(error.localizedDescription)
            }
        }
    }

    private static func makeLiveServices() async throws -> AppServices {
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
