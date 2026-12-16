import SwiftUI
import UIKit
import UniformTypeIdentifiers

extension LibraryView {

    var currentImportGroupID: UUID? {
        if case let .group(groupID) = selectedScope {
            return groupID
        }
        return nil
    }

    var isShelfAtFront: Bool {
        activeRoute == nil && activeReaderBook == nil && pendingReaderBook == nil
            && environment.localTextImport == nil && !isLocalTextImportActive
            && activeSheet == nil && !isImportPickerPresented && !isBatchImportPickerPresented
    }

    var isBatchCardVisible: Bool { isShelfAtFront && viewModel.showsBatchImportCard }

    var hasBatchImportStatus: Bool { viewModel.batchImportProgress != nil || viewModel.batchImportOutcome != nil }

    var batchImportStatusText: String {
        if viewModel.isCancellingImport { return NSLocalizedString("import.batch.cancelling", comment: "") }
        if viewModel.isBatchImportPaused { return NSLocalizedString("import.batch.paused", comment: "") }
        return viewModel.importProgressStatusText
    }

    // 各阶段使用相同高度，进度线只占左侧区域，右侧操作始终垂直居中。
    var batchImportStatusBar: some View {
        HStack(spacing: 12) {
            if let progress = viewModel.batchImportProgress {
                let text = viewModel.isCancellingImport || viewModel.isBatchImportPaused || progress.phase == .scanning
                    ? batchImportStatusText : (viewModel.batchImportFileName ?? "")
                Button(action: expandBatchImportCard) {
                    HStack(spacing: 12) {
                        Group {
                            if viewModel.isBatchImportPaused {
                                Image(systemName: "pause.circle").foregroundColor(.secondary)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }.frame(width: 20).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 6) {
                                if let count = viewModel.importProgressCountText {
                                    Text(count).monospacedDigit().fixedSize()
                                    if !text.isEmpty { Text("·").accessibilityHidden(true) }
                                }
                                if !text.isEmpty { Text(text).lineLimit(1).truncationMode(.tail) }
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
                if outcome.hasDetails {
                    Button(action: expandBatchImportCard) {
                        Text("import.batch.details").fixedSize(horizontal: true, vertical: false).padding(.horizontal, 4)
                            .frame(maxHeight: .infinity).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("batch-import-details")
                }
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

    func reloadBooksIfReady(coalescingBatchUpdates: Bool = false) {
        guard case let .ready(services) = environment.bootstrapState else { return }
        if coalescingBatchUpdates {
            guard batchShelfReloadTask == nil else { return }
            batchShelfReloadTask = Task {
                var observedRevision: Int
                repeat {
                    observedRevision = viewModel.batchRefreshRevision
                    guard !Task.isCancelled else { return }
                    await viewModel.loadBooks(repository: services.libraryRepository, scope: selectedScope)
                    guard !Task.isCancelled else { return }
                    // 查询完成后的变更交给列表/网格各自的系统快照队列，不再在此改动滚动偏移。
                    if observedRevision != viewModel.batchRefreshRevision {
                        do { try await Task.sleep(nanoseconds: 400_000_000) } catch { return }
                    }
                } while !Task.isCancelled && observedRevision != viewModel.batchRefreshRevision
                batchShelfReloadTask = nil
            }
        } else {
            Task { await viewModel.loadBooks(repository: services.libraryRepository, scope: selectedScope) }
        }
    }

    func requestImportFromDrawer() {
        guard isDrawerInputEnabled else { return }
        environment.cancelStartupReading()
        isImportPickerPresented = true
    }

    func requestBatchImportFromDrawer() {
        guard isDrawerInputEnabled, !viewModel.isBatchImporting else { return }
        environment.cancelStartupReading()
        isBatchImportPickerPresented = true
    }

    func closeImportRoute() {
        viewModel.clearImportPreview()
        activeRoute = nil
    }

    // Use the system type directly. A dynamic "txt" UTType can make Files keep
    // .txt documents disabled on some iOS versions.
    static let txtContentType = UTType.plainText
}
