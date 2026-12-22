import Foundation
import GRDB
import OSLog

struct GRDBLibraryRepository: LibraryRepository {
    let database: AppDatabase
    var databaseMaintenance: DatabaseMaintenance? { database.maintenance }
    var bookInsertions: BookInsertions { database.activity.bookInsertions }
    var readerWrites: ReaderWriteQueue { database.activity.readerWrites }
    var pickerWrites: RandomPickerWrites { database.activity.pickerWrites }
    var searchState: LibrarySearchState { database.activity.searchState }
    private static let settingsLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Yomink",
        category: "AppSettings"
    )

    init(database: AppDatabase) {
        self.database = database
    }

    func fetchLibrarySettings() async throws -> LibrarySettings {
        try await fetchSetting(key: LibrarySettings.storageKey, defaultValue: LibrarySettings.default)
    }

    func saveLibrarySettings(_ settings: LibrarySettings) async throws {
        try await saveSetting(settings, key: LibrarySettings.storageKey)
    }

    func fetchRandomPickerState() async throws -> RandomPickerState {
        try await fetchSetting(key: RandomPickerState.storageKey, defaultValue: RandomPickerState.default).normalized
    }

    func saveRandomPickerState(_ state: RandomPickerState) async throws {
        try await saveSetting(state, key: RandomPickerState.storageKey)
    }

    func fetchReaderSettings() async throws -> ReaderSettings {
        try await fetchSetting(key: ReaderSettings.storageKey, defaultValue: ReaderSettings.default).normalized
    }

    func saveReaderSettings(_ settings: ReaderSettings) async throws {
        try await saveSetting(settings, key: ReaderSettings.storageKey)
    }

    private struct AppSettingRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
        static let databaseTableName = "app_settings"
        let key: String
        let value: String
    }

    private func fetchSetting<Value: Decodable & Sendable>(key: String, defaultValue: Value) async throws -> Value {
        try await database.writer.read { db in
            guard let record = try AppSettingRecord.fetchOne(db, key: key) else { return defaultValue }
            do {
                return try JSONDecoder().decode(Value.self, from: Data(record.value.utf8))
            } catch {
                Self.settingsLogger.warning(
                    "Failed to decode app setting: key=\(key, privacy: .public), error=\(error.localizedDescription, privacy: .public)"
                )
                return defaultValue
            }
        }
    }

    private func saveSetting<Value: Encodable>(_ value: Value, key: String) async throws {
        let data = try JSONEncoder().encode(value)
        let record = AppSettingRecord(key: key, value: String(decoding: data, as: UTF8.self))
        try await database.writer.write { db in
            try record.save(db)
        }
    }

}
