import OSLog
import UIKit

extension ReaderV2ViewController {

    func saveProgress(
        for pageModel: ReaderPageModel,
        immediately: Bool
    ) {
        guard !sessionEnded, let progress = progressBridge?.readingProgress(from: pageModel) else {
            return
        }
        saveTask?.cancel()
        if immediately {
            persistProgress(progress)
            return
        }
        saveTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 700_000_000)
                try Task.checkCancellation()
                guard let self, !self.sessionEnded else { return }
                self.persistProgress(progress)
            } catch is CancellationError {
            } catch {
                readerV2Logger.error("ReaderV2 progress debounce failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func persistProgress(_ progress: ReadingProgress, backgroundSave: ReaderBackgroundSaveTask? = nil) {
        let writing = progressWriter.save(progress)
        // 后台快照沿用进度保存的保护期，等最后一段时长落库再归还时间。
        let statistics = backgroundSave == nil ? nil : readingTime?.store
        Task {
            defer { backgroundSave?.end() }
            await statistics?.waitForPendingWrites()
            do {
                try await writing.value
            } catch {
                readerV2Logger.error("ReaderV2 save progress failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func saveProgressImmediately(pageModel: ReaderPageModel? = nil, protectingBackgroundSave: Bool = false) {
        guard !sessionEnded, !isReflowingAutoRead, pageModel != nil || pendingModeRestoreRecord == nil else { return }
        if pageModel == nil { updateCurrentPageModelFromTopVisibleScrollAnchor() }
        guard let model = pageModel ?? currentPageModel,
              let progress = progressBridge?.readingProgress(from: model) else {
            return
        }
        saveTask?.cancel()
        persistProgress(progress, backgroundSave: protectingBackgroundSave ? ReaderBackgroundSaveTask() : nil)
    }

    func toggleBookmark() {
        // 自动阅读到达书末时，完成进度和屏幕首行可能分属不同章节。
        guard !sessionEnded, bookmarkTask == nil,
              let model = (activeContainer as? ReaderScrollContainer)?.topVisiblePageModel() ?? currentPageModel,
              let progress = progressBridge?.readingProgress(from: model),
              let chapterID = progress.chapterID else { return }
        updateBookmarkState(model: model, progress: progress)

        let removing = currentBookmark
        let preview = removing == nil ? bookmarkPreview(for: model) : ""
        let repository = repository
        let bookID = book.id
        menuView.setBookmarkButtonEnabled(false)
        bookmarkTask = repository.readerWrites.save(.bookmark, bookID: bookID,
            onFailure: { [weak self] in self?.presentWriteFailureIfNeeded() }) { [weak self] in
            defer {
                self?.bookmarkTask = nil
                if let self, !self.sessionEnded {
                    self.menuView.setBookmarkButtonEnabled(true)
                    self.updateBookmarkState()
                }
            }
            if let removing {
                try await repository.deleteBookmark(id: removing.id)
                if let self, !self.sessionEnded { self.bookmarks.removeAll { $0.id == removing.id } }
            } else {
                let bookmark = try await repository.createBookmark(
                    bookID: bookID, chapterID: chapterID, offset: Int(progress.chapterOffset),
                    replacementOffset: progress.replacementOffset, preview: preview
                )
                guard let self, !self.sessionEnded else { return }
                self.bookmarks.removeAll { $0.id == bookmark.id }
                self.bookmarks.insert(bookmark, at: 0)
            }
        }
    }

    // 书架传入的快照可能早于上次收藏提交，单独刷新按钮，不阻塞首屏排版。
    func refreshFavorite() {
        guard !sessionEnded, favoriteTask == nil else { return }
        let repository = repository
        let bookID = book.id
        menuView.setFavoriteButtonEnabled(false)
        favoriteTask = Task { [weak self] in
            await repository.readerWrites.wait(for: .favorite, bookID: bookID)
            guard let self, !self.sessionEnded else { return }
            defer {
                self.favoriteTask = nil
                self.menuView.setFavoriteButtonEnabled(true)
            }
            do {
                let date = try await repository.fetchFavoriteDate(bookID: bookID)
                guard !self.sessionEnded else { return }
                self.book.favoriteAt = date
                self.updateFavoriteState()
                self.presentWriteFailureIfNeeded()
            } catch {
                if !self.sessionEnded { self.showError(error) }
            }
        }
    }

    private var canReportWriteFailure: Bool {
        !sessionEnded && isViewVisible && isApplicationActive && viewIfLoaded?.window != nil
            && presentedViewController == nil && navigationController?.transitionCoordinator == nil
    }

    func presentWriteFailureIfNeeded() {
        guard canReportWriteFailure,
              let error = repository.readerWrites.takeFailure(.favorite, bookID: book.id)
                ?? repository.readerWrites.takeFailure(.bookmark, bookID: book.id)
                ?? repository.readerWrites.takeFailure(.filter, bookID: book.id) else { return }
        showError(error)
    }

    func toggleFavorite() {
        guard !sessionEnded, favoriteTask == nil else { return }
        let previous = book.favoriteAt
        let shouldFavorite = !book.isFavorite
        book.favoriteAt = shouldFavorite ? Date() : nil
        menuView.setFavoriteButtonEnabled(false)
        updateFavoriteState()

        let repository = repository
        let bookID = book.id
        favoriteTask = repository.readerWrites.save(.favorite, bookID: bookID,
            onFailure: { [weak self] in self?.presentWriteFailureIfNeeded() }) { [weak self] in
            defer {
                self?.favoriteTask = nil
                if let self, !self.sessionEnded {
                    self.menuView.setFavoriteButtonEnabled(true)
                    self.updateFavoriteState()
                }
            }
            do {
                let updated = try await repository.setBookFavorite(id: bookID, isFavorite: shouldFavorite)
                // 收藏写入期间可能从详情页更新书名或简介，仅合并本次操作拥有的字段。
                self?.book.favoriteAt = updated.favoriteAt
            } catch {
                self?.book.favoriteAt = previous
                throw error
            }
        }
    }
}

@MainActor
private final class ReaderBackgroundSaveTask {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "SaveReadingProgress") { [weak self] in
            // UIKit 在主线程调用到期处理，返回前同步归还后台时间。
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else {
            return
        }
        let current = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(current)
    }
}
