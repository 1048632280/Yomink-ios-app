import Foundation

struct BookGroup: Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var sortOrder: Int

    static func validatedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LibraryRepositoryError.emptyGroupName }
        guard trimmed.caseInsensitiveCompare(NSLocalizedString("sidebar.ungrouped", comment: "")) != .orderedSame else {
            throw LibraryRepositoryError.reservedGroupName
        }
        return trimmed
    }
}
