import Foundation
import OSLog

private let downloadLog = Logger(subsystem: "com.yomink.reader", category: "CloudImport")

extension ImportService {

    struct UbiquitousDownloadState: Sendable {
        var isAvailable: Bool
        var percentDownloaded: Double? = nil
        var downloadingError: NSError? = nil
    }

    // 目录扫描已按逻辑 URL 去重。跨准备任务只保留需要识别的旧错误，不缓存正文。
    actor BatchDownloads {
        private var previousErrors: [URL: NSError] = [:]

        func isAvailable(_ selected: URL) async throws -> Bool {
            let url = ImportService.readableSourceURL(selected)
            let state = try await ImportService.runInBackground(priority: .utility) {
                try ImportService.downloadState(url, wasPlaceholder: url != selected)
            }
            if !state.isAvailable { previousErrors[url] = state.downloadingError }
            return state.isAvailable
        }

        func download(_ selected: URL) async throws {
            let url = ImportService.readableSourceURL(selected)
            let previous = previousErrors.removeValue(forKey: url)
            try await ImportService.waitForUbiquitousDownload(url, wasPlaceholder: url != selected, previousError: previous)
        }
    }

    private static func downloadState(_ url: URL, wasPlaceholder: Bool) throws -> UbiquitousDownloadState {
        downloadLog.debug("查询文件状态 \(url.path, privacy: .private(mask: .hash))")
        var fresh = url
        fresh.removeAllCachedResourceValues()
        let values: URLResourceValues
        do {
            values = try fresh.resourceValues(forKeys: [.isUbiquitousItemKey,
                .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey])
        } catch {
            let fileError = error as NSError
            // 已识别的云端占位文件尚未物化时继续等待，其他读取错误仍及时报告。
            if wasPlaceholder, fileError.domain == NSCocoaErrorDomain,
               fileError.code == NSFileReadNoSuchFileError || fileError.code == NSFileNoSuchFileError {
                return UbiquitousDownloadState(isAvailable: false)
            }
            throw error
        }
        let status = values.ubiquitousItemDownloadingStatus
        let available = values.isUbiquitousItem != true || status == .current || status == .downloaded
        return UbiquitousDownloadState(isAvailable: available,
            downloadingError: values.allValues[.ubiquitousItemDownloadingErrorKey] as? NSError)
    }

    // 无进展超过上限才结束；有真实下载进度时继续等待，取消仍立即向整批上传播。
    static func waitForDownloadProgress(
        timeout: TimeInterval = 30, pollInterval: TimeInterval = 2,
        previousDownloadError: NSError? = nil,
        wait: (TimeInterval) async throws -> Void = { interval in
            try await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        },
        state: () async throws -> UbiquitousDownloadState
    ) async throws {
        var ignoredDownloadError = previousDownloadError
        var lastProgress = 0.0
        var lastProgressAt = ProcessInfo.processInfo.systemUptime
        while true {
            try Task.checkCancellation()
            let current = try await state()
            try Task.checkCancellation()
            if current.isAvailable { return }
            // 上次下载的错误只在它仍被元数据缓存时忽略；清除后同样的错误再次出现也属于本次失败。
            if let error = current.downloadingError {
                if !error.isEqual(ignoredDownloadError) { throw error }
            } else { ignoredDownloadError = nil }
            let now = ProcessInfo.processInfo.systemUptime
            if let progress = current.percentDownloaded, progress.isFinite, progress > lastProgress {
                lastProgress = progress
                lastProgressAt = now
            }
            if now - lastProgressAt >= timeout { throw ImportError.downloadTimedOut }
            try await wait(min(pollInterval, timeout - (now - lastProgressAt)))
        }
    }

    private static func waitForUbiquitousDownload(
        _ sourceURL: URL, wasPlaceholder: Bool, previousError: NSError?
    ) async throws {
        // 文件夹的安全访问范围覆盖整批，准备阶段已读过初始状态。
        let sourcePath = try await runInBackground(priority: .utility) {
            try startDownload(sourceURL)
            return sourceURL.resolvingSymlinksInPath().standardizedFileURL.path
        }
        let monitor = await UbiquitousDownloadProgressMonitor(sourcePath: sourcePath)
        await monitor.start(sourceURL: sourceURL)
        do {
            try await waitForDownloadProgress(previousDownloadError: previousError, wait: { interval in
                await monitor.waitForUpdate(interval)
            }) {
                var state = try await runInBackground(priority: .utility) {
                    try downloadState(sourceURL, wasPlaceholder: wasPlaceholder)
                }
                if !state.isAvailable { state.percentDownloaded = await monitor.percentDownloaded }
                return state
            }
            await monitor.stop()
        } catch {
            await monitor.stop()
            throw error
        }
    }

    static func requestUbiquitousDownloadIfNeeded(_ sourceURL: URL) throws {
        let state = try downloadState(sourceURL, wasPlaceholder: false)
        if !state.isAvailable { try startDownload(sourceURL) }
    }

    private static func startDownload(_ url: URL) throws {
        downloadLog.debug("请求下载 \(url.path, privacy: .private(mask: .hash))")
        try FileManager.default.startDownloadingUbiquitousItem(at: url)
    }
}

@MainActor
final class UbiquitousDownloadProgressMonitor: NSObject {
    private let query = NSMetadataQuery()
    private let sourcePath: String
    private(set) var percentDownloaded: Double?
    private var wakeup: Task<Void, Never>?
    private var updated = false
    private var matchingURL: URL?
    private var pendingAliases: [URL: Double?] = [:]
    private(set) var aliasLookup: Task<Void, Never>?
    private var stopped = false

    init(sourcePath: String) {
        self.sourcePath = sourcePath
        super.init()
    }

    func start(sourceURL: URL) {
        query.operationQueue = .main
        query.notificationBatchingInterval = 1
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            NotificationCenter.default.addObserver(self, selector: #selector(metadataChanged(_:)), name: name, object: query)
        }
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope, NSMetadataQueryUbiquitousDataScope,
            NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope]
        query.predicate = NSPredicate(format: "%K == %@", NSMetadataItemFSNameKey, sourceURL.lastPathComponent)
        query.start()
    }

    // 元数据变化主动唤醒；查询尚无匹配项时仍低频核对文件提供器状态。
    func waitForUpdate(_ seconds: TimeInterval) async {
        if updated { updated = false; return }
        let sleeper = Task<Void, Never> {
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }
            catch { }
        }
        wakeup = sleeper
        await withTaskCancellationHandler(operation: { await sleeper.value }, onCancel: { sleeper.cancel() })
        wakeup = nil
        updated = false
    }

    @objc private func metadataChanged(_ notification: Notification) {
        query.disableUpdates()
        defer { query.enableUpdates() }
        let items: [Any]
        if notification.name == .NSMetadataQueryDidUpdate, let changes = notification.userInfo,
           changes[NSMetadataQueryUpdateAddedItemsKey] != nil || changes[NSMetadataQueryUpdateChangedItemsKey] != nil {
            items = (changes[NSMetadataQueryUpdateAddedItemsKey] as? [Any] ?? [])
                + (changes[NSMetadataQueryUpdateChangedItemsKey] as? [Any] ?? [])
        } else {
            items = query.results
        }
        for case let item as NSMetadataItem in items {
            guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL else { continue }
            let percent = (item.value(forAttribute: NSMetadataUbiquitousItemPercentDownloadedKey) as? NSNumber)?.doubleValue
            record(url, percent: percent)
            if url == matchingURL { return }
        }
    }

    func record(_ url: URL, percent: Double?) {
        guard !stopped else { return }
        if url == matchingURL || url.path == sourcePath {
            aliasLookup?.cancel()
            report(url, percent: percent)
            return
        }
        // 同名候选按 URL 合并，同一下载只运行一个解析任务，元数据对象不跨线程。
        guard matchingURL == nil else { return }
        pendingAliases.updateValue(percent, forKey: url)
        guard aliasLookup == nil else { return }
        aliasLookup = Task {
            defer { aliasLookup = nil }
            while !Task.isCancelled, !pendingAliases.isEmpty {
                let batch = pendingAliases
                pendingAliases.removeAll()
                let match = try? await ImportService.runInBackground(priority: .utility) { [sourcePath] in
                    try batch.first { item in
                        try Task.checkCancellation()
                        return item.key.resolvingSymlinksInPath().standardizedFileURL.path == sourcePath
                    }
                }
                guard !Task.isCancelled else { return }
                guard let match else { continue }
                report(match.key, percent: pendingAliases[match.key] ?? match.value)
            }
        }
    }

    private func report(_ url: URL, percent: Double?) {
        pendingAliases.removeAll()
        matchingURL = url
        if let percent, percent.isFinite { percentDownloaded = max(percentDownloaded ?? 0, percent) }
        downloadLog.debug("云端状态通知 \(self.sourcePath, privacy: .private(mask: .hash))")
        updated = true
        wakeup?.cancel()
    }

    func stop() async {
        stopped = true
        NotificationCenter.default.removeObserver(self)
        if query.isStarted { query.stop() }
        wakeup?.cancel()
        pendingAliases.removeAll()
        aliasLookup?.cancel()
        // 正在进行的单次文件系统调用退出后，批量导入才能释放目录访问权限。
        await aliasLookup?.value
    }
}
