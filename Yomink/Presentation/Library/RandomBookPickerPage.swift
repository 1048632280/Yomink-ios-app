import Foundation
import SwiftUI
import UIKit

@MainActor
struct RandomBookPickerPage: View {
    let onOpenBook: (Book) -> Void
    @StateObject private var model: RandomBookPickerModel
    @State private var showsScopePanel = false
    @State private var showsStatsPage = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var carouselTextHeight: CGFloat = 76

    init(repository: any LibraryRepository, onOpenBook: @escaping (Book) -> Void) {
        self.onOpenBook = onOpenBook
        _model = StateObject(wrappedValue: RandomBookPickerModel(repository: repository))
    }

    var body: some View {
        ZStack {
            LibraryPageStyle.background.ignoresSafeArea()
            if model.hasLoadedData {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if let message = model.loadError { loadFailure(message) }
                        scopeSection
                        carouselSection
                        actionSection
                        historySection
                    }
                    .padding(.horizontal, LibraryPageStyle.horizontalInset)
                    .padding(.top, 16).padding(.bottom, 24)
                }
            } else if let message = model.loadError {
                loadFailure(message).padding()
            } else {
                ProgressView("randomPicker.loading")
            }
            NavigationLink(destination: RandomPickerStatsPage(books: model.books, pickerState: model.pickerState,
                onOpenBook: onOpenBook), isActive: $showsStatsPage) { EmptyView() }
                .hidden().frame(width: 0, height: 0)
        }
        .background {
            LibrarySelectionSheet(isPresented: $showsScopePanel) { scopePanelContent }
                .frame(width: 0, height: 0)
        }
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("randomPicker.title")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button { showsStatsPage = true } label: {
                    Label("randomPicker.stats.title", systemImage: "chart.bar")
                }
                .labelStyle(.iconOnly)
                .disabled(!model.hasLoadedData || model.isDrawing)
            }
        }
        .task { await model.loadPickerData() }
        .onDisappear { model.cancelDraw() }
        .onChange(of: model.resultBook?.id) { id in
            if id != nil { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        }
        .alert("randomPicker.error.title", isPresented: Binding(get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } })) {
            Button("common.ok", role: .cancel) { model.errorMessage = nil }
        } message: { Text(model.errorMessage ?? "") }
    }

    private func loadFailure(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("randomPicker.load.error").font(.headline)
            Text(message).foregroundColor(.secondary)
            if model.isLoading { ProgressView() }
            else { Button("common.retry") { Task { await model.loadPickerData() } } }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var scopeSection: some View {
        Button { showsScopePanel = true } label: {
            HStack(spacing: 12) {
                Text("randomPicker.scope.title").foregroundColor(.primary)
                Text(scopeSummaryText).font(.footnote).foregroundColor(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "line.3.horizontal.decrease.circle").foregroundColor(.accentColor)
            }
            .padding(14).background(LibraryPageStyle.surface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("randomPicker.scope.choose"))
        .accessibilityValue(Text(scopeSummaryText))
        .disabled(model.isDrawing || model.isLoading)
    }

    private var scopePanelContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Button { model.toggleAllScopes() } label: {
                    Image(systemName: model.scopeSelectionSymbol)
                        .foregroundColor(model.selectedScopes.isEmpty ? .secondary : .accentColor)
                }
                .accessibilityLabel(Text("randomPicker.scope.toggleAll"))
                .accessibilityValue(Text(LocalizedStringKey(model.allScopesSelected ? "randomPicker.scope.all" :
                    model.selectedScopes.isEmpty ? "randomPicker.scope.none" : "randomPicker.scope.partial")))
                .disabled(model.isDrawing || model.isLoading)
                Text("randomPicker.scope.title").font(.headline)
                Spacer()
                Button { showsScopePanel = false } label: {
                    Label("common.close", systemImage: "xmark")
                }.labelStyle(.iconOnly)
            }
            .padding(.horizontal, LibraryPageStyle.horizontalInset)
            LibraryPlainList {
                ForEach(model.scopeOptions, id: \.storageKey) { scope in
                    Button { model.toggleScope(scope) } label: {
                        HStack(spacing: 12) {
                            Text(model.title(for: scope)).foregroundColor(.primary)
                            Spacer()
                            Text(verbatim: "\(model.bookCount(for: scope))")
                                .font(.subheadline.monospacedDigit()).foregroundColor(.secondary)
                            Image(systemName: model.selectedScopes.contains(scope) ? "checkmark.circle.fill" : "circle")
                                .foregroundColor(model.selectedScopes.contains(scope) ? .accentColor : Color(uiColor: .tertiaryLabel))
                        }
                        .padding(.horizontal, LibraryPageStyle.horizontalInset)
                        .padding(.vertical, 12).frame(minHeight: LibraryPageStyle.rowHeight)
                    }
                    .buttonStyle(.plain).disabled(model.isDrawing || model.isLoading).libraryListRow()
                }
            }
        }.padding(.top, 28).background(LibraryPageStyle.surface)
    }

    private var scopeSummaryText: String {
        guard !model.selectedScopes.isEmpty else { return NSLocalizedString("randomPicker.scope.emptySummary", comment: "") }
        return String(format: NSLocalizedString("randomPicker.scope.selectedSummary", comment: ""),
            model.selectedScopes.count, model.candidateBooks.count)
    }

    private var carouselSection: some View {
        VStack(spacing: 6) {
            Image(systemName: "arrowtriangle.down.fill").font(.caption2).foregroundColor(.accentColor)
                .accessibilityHidden(true)
            if model.carouselBooks.isEmpty {
                RandomPickerPlaceholderCard(textKey: model.candidateBooks.isEmpty ? "randomPicker.empty.message" : "randomPicker.result.placeholder")
                    .frame(width: model.cardWidth, height: 200)
                    .frame(maxWidth: .infinity)
            } else {
                RandomPickerCarousel(books: model.carouselBooks, offset: model.carouselOffset,
                    cardWidth: model.cardWidth, cardHeight: 150 + carouselTextHeight, spacing: model.cardSpacing,
                    resultID: model.resultBook?.id, highlightedIndex: model.highlightedIndex,
                    onOpenBook: onOpenBook)
                    .id(model.carouselID)
                    .opacity(model.carouselOpacity)
                    .frame(height: 182 + carouselTextHeight)
            }
            if model.showsCooldownResetMessage {
                Text("randomPicker.cooldownReset").font(.caption).foregroundColor(.secondary)
                    .transition(.opacity)
            }
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(LibraryPageStyle.surface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder private var actionSection: some View {
        if model.isDrawing {
            Button { model.skipAnimation() } label: {
                Text("randomPicker.action.skip").frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.bordered)
        } else if let resultBook = model.resultBook {
            HStack(spacing: 12) {
                Button { onOpenBook(resultBook) } label: {
                    Text("randomPicker.action.read").frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent)
                Button { model.startDraw(reduceMotion: reduceMotion) } label: {
                    Text("randomPicker.action.redraw").frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.bordered).disabled(model.isLoading || model.candidateBooks.isEmpty)
            }.frame(maxWidth: .infinity)
        } else {
            Button { model.startDraw(reduceMotion: reduceMotion) } label: {
                Text("randomPicker.action.draw").frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.isLoading || model.candidateBooks.isEmpty || model.selectedScopes.isEmpty)
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("randomPicker.history.title").font(.footnote).foregroundColor(.secondary).padding(.leading, 14)
            Group {
                if model.recentBooks.isEmpty {
                    Text("randomPicker.history.empty").font(.subheadline).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 90)
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 14) {
                            ForEach(model.recentBooks) { book in
                                Button { onOpenBook(book) } label: { RandomPickerHistoryCard(book: book) }
                                    .buttonStyle(.plain)
                            }
                        }.padding(14)
                    }
                }
            }
            .background(LibraryPageStyle.surface)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}
