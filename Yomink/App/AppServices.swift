import Foundation

struct AppServices {
    let fileStore: AppFileStore
    let libraryRepository: any LibraryRepository
    let importService: ImportService
    let readingStatistics: ReadingStatisticsStore

    init(fileStore: AppFileStore, libraryRepository: any LibraryRepository, importService: ImportService) {
        self.fileStore = fileStore
        self.libraryRepository = libraryRepository
        self.importService = importService
        self.readingStatistics = ReadingStatisticsStore(repository: libraryRepository)
    }
}
