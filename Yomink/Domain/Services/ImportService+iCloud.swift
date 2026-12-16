import CryptoKit
import Foundation

extension ImportService {

    struct UbiquitousDownloadState: Sendable {
        var isAvailable: Bool
        var percentDownloaded: Double? = nil
        var downloadingError: NSError? = nil
    }

    func ubiquitousDownloadState(_ sourceURL: URL, waitsForCloudFile: Bool = false) async throws -> UbiquitousDownloadState {
        try await Self.runInBackground(priority: .utility) {
            let accessGranted = sourceURL.startAccessingSecurityScopedResource()
            defer { if accessGranted { sourceURL.stopAccessingSecurityScopedResource() } }
            var freshURL = sourceURL
            freshURL.removeAllCachedResourceValues()
            let identity: URLResourceValues
            do { identity = try freshURL.resourceValues(forKeys: [.isUbiquitousItemKey]) }
            catch {
                let fileError = error as NSError
                // 已识别的云端占位文件尚未物化时继续等待，其他读取错误仍及时报告。
                if waitsForCloudFile, fileError.domain == NSCocoaErrorDomain,
                   fileError.code == NSFileReadNoSuchFileError || fileError.code == NSFileNoSuchFileError {
                    return UbiquitousDownloadState(isAvailable: false)
                }
                throw error
            }
            guard identity.isUbiquitousItem == true else { return UbiquitousDownloadState(isAvailable: true) }
            let values = try freshURL.resourceValues(forKeys: [
                .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadingErrorKey
            ])
            if Self.isUbiquitousItemAvailable(values.ubiquitousItemDownloadingStatus) {
                return UbiquitousDownloadState(isAvailable: true)
            }
            let error = values.allValues[.ubiquitousItemDownloadingErrorKey] as? NSError
            return UbiquitousDownloadState(isAvailable: false, downloadingError: error)
        }
    }

    // 无进展超过上限才结束；有真实下载进度时继续等待，取消仍立即向整批上传播。
    static func waitForDownloadProgress(
        timeout: TimeInterval = 30, pollInterval: TimeInterval = 0.25,
        previousDownloadError: NSError? = nil,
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
            try await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }

    func waitForUbiquitousDownload(_ sourceURL: URL, wasPlaceholder: Bool = false) async throws {
        let accessGranted = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessGranted { sourceURL.stopAccessingSecurityScopedResource() } }
        let previousError = try await ubiquitousDownloadState(sourceURL, waitsForCloudFile: wasPlaceholder).downloadingError
        try await Self.runInBackground {
            try Self.requestUbiquitousDownloadIfNeeded(sourceURL, waitsForCloudFile: wasPlaceholder)
        }
        let monitor = await UbiquitousDownloadProgressMonitor(sourceURL: sourceURL)
        do {
            try await Self.waitForDownloadProgress(previousDownloadError: previousError) {
                var state = try await self.ubiquitousDownloadState(sourceURL, waitsForCloudFile: wasPlaceholder)
                if !state.isAvailable { state.percentDownloaded = await monitor.percentDownloaded() }
                return state
            }
            await monitor.stop()
        } catch {
            await monitor.stop()
            throw error
        }
    }

    static func requestUbiquitousDownloadIfNeeded(_ sourceURL: URL, waitsForCloudFile: Bool = false) throws {
        var freshURL = sourceURL
        freshURL.removeAllCachedResourceValues()
        let identity: URLResourceValues
        do { identity = try freshURL.resourceValues(forKeys: [.isUbiquitousItemKey]) }
        catch {
            let fileError = error as NSError
            guard waitsForCloudFile, fileError.domain == NSCocoaErrorDomain,
                  fileError.code == NSFileReadNoSuchFileError || fileError.code == NSFileNoSuchFileError else { throw error }
            try FileManager.default.startDownloadingUbiquitousItem(at: sourceURL)
            return
        }
        guard identity.isUbiquitousItem == true else { return }
        let initialValues = try freshURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        if isUbiquitousItemAvailable(initialValues.ubiquitousItemDownloadingStatus) {
            return
        }

        try FileManager.default.startDownloadingUbiquitousItem(at: sourceURL)
    }

    private static func isUbiquitousItemAvailable(
        _ status: URLUbiquitousItemDownloadingStatus?
    ) -> Bool {
        status == .current || status == .downloaded
    }
}

@MainActor
private final class UbiquitousDownloadProgressMonitor {
    private let query = NSMetadataQuery()
    private let sourcePath: String

    init(sourceURL: URL) {
        sourcePath = sourceURL.resolvingSymlinksInPath().standardizedFileURL.path
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope, NSMetadataQueryUbiquitousDataScope,
            NSMetadataQueryAccessibleUbiquitousExternalDocumentsScope]
        query.predicate = NSPredicate(format: "%K == %@", NSMetadataItemFSNameKey, sourceURL.lastPathComponent)
        query.start()
    }

    func percentDownloaded() -> Double? {
        query.disableUpdates()
        defer { query.enableUpdates() }
        for case let item as NSMetadataItem in query.results {
            guard let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL,
                  url.resolvingSymlinksInPath().standardizedFileURL.path == sourcePath else { continue }
            return (item.value(forAttribute: NSMetadataUbiquitousItemPercentDownloadedKey) as? NSNumber)?.doubleValue
        }
        return nil
    }

    func stop() { query.stop() }
}
