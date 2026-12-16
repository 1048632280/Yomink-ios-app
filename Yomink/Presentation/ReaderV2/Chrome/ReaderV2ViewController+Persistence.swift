import OSLog
import UIKit

extension ReaderV2ViewController {

    func saveProgress(
        for pageModel: ReaderPageModel,
        immediately: Bool
    ) {
        guard let progress = progressBridge?.readingProgress(from: pageModel) else {
            return
        }
        saveGeneration += 1
        let generation = saveGeneration
        saveTask?.cancel()
        if immediately {
            persistProgress(progress)
            return
        }
        saveTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: 700_000_000)
                try Task.checkCancellation()
                guard let self, self.saveGeneration == generation else { return }
                self.persistProgress(progress)
            } catch is CancellationError {
            } catch {
                readerV2Logger.error("ReaderV2 progress debounce failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func persistProgress(_ progress: ReadingProgress, backgroundSave: ReaderBackgroundSaveTask? = nil) {
        if progressWriter == nil {
            progressWriter = ReaderProgressWriter(repository: repository, openedAt: openedAt)
        }
        let writing = progressWriter?.save(progress)
        Task {
            defer { backgroundSave?.end() }
            do {
                try await writing?.value
            } catch {
                readerV2Logger.error("ReaderV2 save progress failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func saveProgressImmediately(pageModel: ReaderPageModel? = nil, protectingBackgroundSave: Bool = false) {
        guard !isReflowingAutoRead, pageModel != nil || pendingModeRestoreRecord == nil else { return }
        if pageModel == nil { updateCurrentPageModelFromTopVisibleScrollAnchor() }
        guard let model = pageModel ?? currentPageModel,
              let progress = progressBridge?.readingProgress(from: model) else {
            return
        }
        saveGeneration += 1
        saveTask?.cancel()
        persistProgress(progress, backgroundSave: protectingBackgroundSave ? ReaderBackgroundSaveTask() : nil)
    }

    func toggleBookmark() {
        updateCurrentPageModelFromTopVisibleScrollAnchor()
        updateBookmarkState()
        guard let progress = currentReadingProgress(),
              let currentPageModel,
              chapters.indices.contains(currentPageModel.chapterIndex) else {
            return
        }

        if let currentBookmark {
            removeBookmark(currentBookmark)
        } else {
            createBookmark(progress: progress, chapter: chapters[currentPageModel.chapterIndex])
        }
    }

    func toggleFavorite() {
        favoriteTask?.cancel()

        let previousBook = book
        let shouldFavorite = !book.isFavorite
        if shouldFavorite {
            book.favoriteAt = Date()
        } else {
            book.favoriteAt = nil
        }
        menuView.setFavoriteButtonEnabled(false)
        updateFavoriteState()

        let repository = repository
        let bookID = book.id
        favoriteTask = Task { [weak self] in
            do {
                let updatedBook = try await repository.setBookFavorite(
                    id: bookID,
                    isFavorite: shouldFavorite
                )
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.book = updatedBook
                    self.menuView.setFavoriteButtonEnabled(true)
                    self.updateFavoriteState()
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.menuView.setFavoriteButtonEnabled(true)
                    self?.updateFavoriteState()
                }
            } catch {
                readerV2Logger.error("ReaderV2 favorite update failed: \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.book = previousBook
                    self.menuView.setFavoriteButtonEnabled(true)
                    self.updateFavoriteState()
                    self.showError(error)
                }
            }
        }
    }

    private func removeBookmark(_ bookmark: Bookmark) {
        let removedBookmarkIndex = bookmarks.firstIndex { $0.id == bookmark.id } ?? 0
        bookmarkTask?.cancel()
        currentBookmark = nil
        bookmarks.removeAll { $0.id == bookmark.id }
        menuView.setBookmarkButtonEnabled(false)
        updateBookmarkState()

        let repository = repository
        bookmarkTask = Task { [weak self] in
            do {
                try await repository.deleteBookmark(id: bookmark.id)
                await MainActor.run {
                    self?.menuView.setBookmarkButtonEnabled(true)
                    self?.updateBookmarkState()
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.menuView.setBookmarkButtonEnabled(true)
                    self?.updateBookmarkState()
                }
            } catch {
                readerV2Logger.error("ReaderV2 delete bookmark failed: \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.bookmarks.removeAll { $0.id == bookmark.id }
                    self.bookmarks.insert(
                        bookmark,
                        at: min(removedBookmarkIndex, self.bookmarks.count)
                    )
                    self.menuView.setBookmarkButtonEnabled(true)
                    self.updateBookmarkState()
                    self.showError(error)
                }
            }
        }
    }

    private func createBookmark(
        progress: ReadingProgress,
        chapter: Chapter
    ) {
        bookmarkTask?.cancel()
        menuView.setBookmarkButtonEnabled(false)

        let repository = repository
        let bookID = book.id
        let offset = Int(progress.chapterOffset)
        let preview = bookmarkPreview()
        bookmarkTask = Task { [weak self] in
            do {
                let bookmark = try await repository.createBookmark(
                    bookID: bookID,
                    chapterID: chapter.id,
                    offset: offset,
                    preview: preview
                )
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.menuView.setBookmarkButtonEnabled(true)
                    self.bookmarks.removeAll { $0.id == bookmark.id }
                    self.bookmarks.insert(bookmark, at: 0)
                    self.updateBookmarkState()
                }
            } catch is CancellationError {
                await MainActor.run {
                    self?.menuView.setBookmarkButtonEnabled(true)
                }
            } catch {
                readerV2Logger.error("ReaderV2 create bookmark failed: \(error.localizedDescription, privacy: .public)")
                await MainActor.run {
                    guard let self else {
                        return
                    }
                    self.menuView.setBookmarkButtonEnabled(true)
                    self.updateBookmarkState()
                    self.showError(error)
                }
            }
        }
    }
}

@MainActor
private final class ReaderBackgroundSaveTask {
    private var identifier: UIBackgroundTaskIdentifier = .invalid

    init() {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "SaveReadingProgress") { [weak self] in
            Task { @MainActor in
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else {
            return
        }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
