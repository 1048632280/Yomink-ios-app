import Foundation
import SwiftUI
import UIKit

@MainActor
struct RandomBookPickerPage: View {
    @Environment(\.dismiss) private var dismiss

    let onOpenBook: (Book) -> Void
    @StateObject private var model: RandomBookPickerModel
    @State private var showsScopePanel = false
    @State private var showsStatsPage = false

    init(repository: any LibraryRepository, onOpenBook: @escaping (Book) -> Void) {
        self.onOpenBook = onOpenBook
        _model = StateObject(wrappedValue: RandomBookPickerModel(repository: repository))
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .bottom) {
                Color(.systemGray6)
                    .ignoresSafeArea()

                ScrollView(.vertical) {
                    VStack(spacing: 0) {
                        scopeSection
                        Spacer(minLength: 8)
                        carouselSection
                        Spacer(minLength: 8)
                        actionSection
                        Spacer(minLength: 8)
                        historySection
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, max(proxy.safeAreaInsets.bottom, 8))
                    .frame(minHeight: max(proxy.size.height, 0), alignment: .top)
                }

                NavigationLink(
                    destination: RandomPickerStatsPage(
                        books: model.books,
                        pickerState: model.pickerState,
                        onOpenBook: onOpenBook
                    ),
                    isActive: $showsStatsPage
                ) {
                    EmptyView()
                }
                .hidden()
                .frame(width: 0, height: 0)

                if showsScopePanel {
                    scopePanelOverlay(maxHeight: proxy.size.height)
                }
            }
        }
        .navigationBarBackButtonHidden(true)
        .background(InteractivePopGestureRestorer())
        .navigationBarTitleDisplayMode(.inline)
        .navigationTitle("randomPicker.title")
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                BackTextButton {
                    dismiss()
                }
            }

            ToolbarItem(placement: .navigationBarTrailing) {
                Button("randomPicker.stats.title") {
                    showsStatsPage = true
                }
            }
        }
        .task {
            await model.loadPickerData()
        }
        .onDisappear {
            model.cancelDraw()
        }
        .alert(
            "randomPicker.error.title",
            isPresented: Binding(
                get: { model.errorMessage != nil },
                set: { isPresented in
                    if !isPresented {
                        model.errorMessage = nil
                    }
                }
            )
        ) {
            Button("common.ok", role: .cancel) {
                model.errorMessage = nil
            }
        } message: {
            Text(model.errorMessage ?? "")
        }
    }

    private var scopeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("randomPicker.scope.title")
                        .font(.headline)
                        .foregroundColor(.primary)

                    Text(scopeSummaryText)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 8)

                Button {
                    openScopePanel()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "slider.horizontal.3")
                        Text("randomPicker.scope.choose")
                    }
                    .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.bordered)
                .disabled(model.isDrawing)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func scopePanelOverlay(maxHeight: CGFloat) -> some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.22)
                .ignoresSafeArea()
                .onTapGesture {
                    closeScopePanel()
                }

            VStack(alignment: .leading, spacing: 14) {
                Capsule()
                    .fill(Color(.systemGray3))
                    .frame(width: 38, height: 5)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 10)

                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("randomPicker.scope.title")
                            .font(.headline)
                            .foregroundColor(.primary)

                        Text(scopeSummaryText)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Button("common.done") {
                        closeScopePanel()
                    }
                    .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 16)

                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 138), spacing: 10)],
                        alignment: .leading,
                        spacing: 10
                    ) {
                        ForEach(model.scopeOptions, id: \.storageKey) { scope in
                            Button {
                                model.toggleScope(scope)
                            } label: {
                                RandomPickerScopeChip(
                                    title: model.title(for: scope),
                                    count: model.bookCount(for: scope),
                                    isSelected: model.selectedScopes.contains(scope)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(model.isDrawing)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 18)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(maxHeight: min(maxHeight * 0.58, 480), alignment: .top)
            .background(Color(.secondarySystemGroupedBackground))
            .clipShape(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
            .shadow(color: Color.black.opacity(0.18), radius: 18, x: 0, y: -6)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
        .transition(.opacity)
        .zIndex(10)
    }

    private var scopeSummaryText: String {
        guard !model.selectedScopes.isEmpty else {
            return NSLocalizedString("randomPicker.scope.emptySummary", comment: "")
        }

        return String(
            format: NSLocalizedString("randomPicker.scope.selectedSummary", comment: ""),
            model.selectedScopes.count,
            model.candidateBooks.count
        )
    }

    private func openScopePanel() {
        withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
            showsScopePanel = true
        }
    }

    private func closeScopePanel() {
        withAnimation(.easeInOut(duration: 0.18)) {
            showsScopePanel = false
        }
    }

    private var carouselSection: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { proxy in
                ZStack {
                    if model.carouselBooks.isEmpty {
                        RandomPickerPlaceholderCard(
                            textKey: model.candidateBooks.isEmpty
                                ? "randomPicker.empty.message"
                                : "randomPicker.result.placeholder"
                        )
                        .frame(width: model.cardWidth, height: model.cardHeight)
                    } else {
                        HStack(spacing: model.cardSpacing) {
                            ForEach(Array(model.carouselBooks.enumerated()), id: \.offset) { index, book in
                                RandomPickerBookCard(
                                    book: book,
                                    isHighlighted: model.highlightedIndex == index
                                )
                                .frame(width: model.cardWidth, height: model.cardHeight)
                                .scaleEffect(model.highlightedIndex == index ? 1.08 : 1)
                                .shadow(
                                    color: model.highlightedIndex == index
                                        ? Color.accentColor.opacity(0.32)
                                        : Color.black.opacity(0.08),
                                    radius: model.highlightedIndex == index ? 18 : 8,
                                    x: 0,
                                    y: model.highlightedIndex == index ? 10 : 5
                                )
                            }
                        }
                        .offset(x: model.carouselOffset + (proxy.size.width - model.cardWidth) / 2)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
            }

            Text("randomPicker.cooldownReset")
                .font(.caption.weight(.medium))
                .foregroundColor(.orange)
                .opacity(model.showsCooldownResetMessage ? 1 : 0)
                .padding(.bottom, 2)
        }
        .frame(height: model.cardHeight + 34)
        .padding(.vertical, 18)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    @ViewBuilder
    private var actionSection: some View {
        if model.isDrawing {
            Button {
                model.skipAnimation()
            } label: {
                Text("randomPicker.action.skip")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.bordered)
        } else if let resultBook = model.resultBook {
            HStack(spacing: 12) {
                Button {
                    onOpenBook(resultBook)
                } label: {
                    Text("randomPicker.action.read")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.borderedProminent)

                Button {
                    model.startDraw()
                } label: {
                    Text("randomPicker.action.redraw")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 46)
                }
                .buttonStyle(.bordered)
                .disabled(model.candidateBooks.isEmpty)
            }
        } else {
            Button {
                model.startDraw()
            } label: {
                Text("randomPicker.action.draw")
                    .font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 46)
            }
            .buttonStyle(.borderedProminent)
            .disabled(model.candidateBooks.isEmpty || model.selectedScopes.isEmpty)
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("randomPicker.history.title")
                .font(.headline)
                .foregroundColor(.primary)

            if model.recentBooks.isEmpty {
                Text("randomPicker.history.empty")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 90, alignment: .center)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(model.recentBooks) { book in
                            Button {
                                onOpenBook(book)
                            } label: {
                                RandomPickerHistoryCard(book: book)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .padding(12)
        .background(Color(.secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

}
