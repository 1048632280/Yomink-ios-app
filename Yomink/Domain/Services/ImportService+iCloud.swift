import Foundation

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
            if let error = state.downloadingError { previousErrors[url] = error }
            return state.isAvailable
        }

        func download(_ selected: URL) async throws {
            let url = ImportService.readableSourceURL(selected)
            let previous = previousErrors.removeValue(forKey: url)
            try await ImportService.waitForUbiquitousDownload(url, wasPlaceholder: url != selected, previousError: previous)
        }
    }

    private static func downloadState(_ url: URL, wasPlaceholder: Bool) throws -> UbiquitousDownloadState {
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
        try await runInBackground(priority: .utility) {
            try FileManager.default.startDownloadingUbiquitousItem(at: sourceURL)
        }
        let monitor = await UbiquitousDownloadProgressMonitor(sourceURL: sourceURL)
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
        if !state.isAvailable { try FileManager.default.startDownloadingUbiquitousItem(at: sourceURL) }
    }
}

@MainActor
private final class UbiquitousDownloadProgressMonitor: NSObject {
    private let query = NSMetadataQuery()
    private let sourcePath: String
    private(set) var percentDownloaded: Double?
    private var wakeup: Task<Void, Never>?
    private var updated = false

    init(sourceURL: URL) {
        sourcePath = sourceURL.resolvingSymlinksInPath().standardizedFileURL.path
        super.init()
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
        for case let item as NSMetadataItem in query.results {
            guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                  url.resolvingSymlinksInPath().standardizedFileURL.path == sourcePath else { continue }
            percentDownloaded = (item.value(forAttribute: NSMetadataUbiquitousItemPercentDownloadedKey) as? NSNumber)?.doubleValue
            updated = true
            wakeup?.cancel()
            break
        }
    }

    func stop() {
        NotificationCenter.default.removeObserver(self)
        query.stop()
        wakeup?.cancel()
    }
}
