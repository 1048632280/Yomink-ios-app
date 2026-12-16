import SwiftUI

struct FavoriteBookDetailSheet: View {
    let book: Book
    let groups: [BookGroup]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            List {
                Section {
                    detailRow(titleKey: "reader.bookDetail.name", value: book.title)
                    detailRow(titleKey: "reader.bookDetail.author", value: authorText)
                    detailRow(titleKey: "storage.book.group", value: groupName)
                }

                Section {
                    detailRow(titleKey: "library.bookDetail.wordCount", value: wordCountText)
                    detailRow(titleKey: "storage.book.progress", value: progressText)
                    detailRow(titleKey: "storage.book.importedAt", value: Self.dateFormatter.string(from: book.importedAt))
                    if let favoriteAt = book.favoriteAt {
                        detailRow(
                            titleKey: "library.favorite.addedAt",
                            value: Self.dateFormatter.string(from: favoriteAt)
                        )
                    }
                    detailRow(titleKey: "storage.book.lastReadAt", value: lastReadText)
                }

                if let intro = normalizedIntro {
                    Section {
                        Text(verbatim: intro)
                            .font(.body)
                            .foregroundColor(.primary)
                    } header: {
                        Text("reader.bookDetail.intro")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("reader.bookDetail.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("common.done") {
                        dismiss()
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
    }

    private func detailRow(titleKey: LocalizedStringKey, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(titleKey)
                .foregroundColor(.secondary)
            Spacer(minLength: 12)
            Text(verbatim: value)
                .multilineTextAlignment(.trailing)
                .foregroundColor(.primary)
        }
        .font(.body)
    }

    private var authorText: String {
        let author = book.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return author.isEmpty ? NSLocalizedString("reader.bookDetail.unknownAuthor", comment: "") : author
    }

    private var groupName: String {
        guard let groupID = book.groupID else {
            return NSLocalizedString("sidebar.ungrouped", comment: "")
        }
        return groups.first { $0.id == groupID }?.name
            ?? NSLocalizedString("sidebar.untitledGroup", comment: "")
    }

    private var wordCountText: String {
        String(
            format: NSLocalizedString("reader.bookDetail.wordCount", comment: ""),
            book.wordCount
        )
    }

    private var progressText: String {
        ReadingProgressFormatter.percentString(from: book.progressPercentage)
    }

    private var lastReadText: String {
        guard let lastReadAt = book.lastReadAt else {
            return NSLocalizedString("storage.book.neverRead", comment: "")
        }
        return Self.dateFormatter.string(from: lastReadAt)
    }

    private var normalizedIntro: String? {
        let intro = book.intro?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return intro.isEmpty ? nil : intro
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}
