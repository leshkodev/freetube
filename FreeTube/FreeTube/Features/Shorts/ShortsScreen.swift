import SwiftUI

/// **Shorts** tab. Structured like the Videos tab — a search field over content that flips
/// between the recommended feed and search results — but rendered as a 9:16 grid, and filtered
/// down to entries the renderer scan flagged as Shorts.
///
/// **Flip between modes** by inspecting `searchModel.query` and `searchModel.results`, the same
/// predicate `HomeScreen` uses. Clearing the field returns to the recommended feed.
///
/// **Mac runtime** gets `MacInlineSearchField` above the content instead of `.searchable`,
/// which collapses to a trailing toolbar button on Designed-for-iPad-on-Mac and Catalyst.
///
/// Search queries here are deliberately not written to `SearchHistoryEntry` — that store backs
/// the Videos tab's "Recent searches" list, and shorts queries would pollute it.
@available(iOS 17.0, *)
struct ShortsScreen: View {
    @State private var model = ShortsViewModel.shared
    @State private var searchModel = SearchViewModel()

    private var isSearchActive: Bool {
        !searchModel.query.trimmingCharacters(in: .whitespaces).isEmpty
            || searchModel.results != nil
            || !searchModel.suggestions.isEmpty
            || searchModel.isLoading
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if MacIntegration.isRunningOnMac {
                    MacInlineSearchField(query: $searchModel.query) {
                        Task { await searchModel.submit() }
                    }
                }

                Group {
                    if isSearchActive {
                        searchGrid
                    } else {
                        recommendedGrid
                    }
                }
            }
            .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.pendingNewCount)
            .navigationTitle("Shorts")
            .modifier(ConditionalSearchable(
                text: $searchModel.query,
                enabled: !MacIntegration.isRunningOnMac,
                prompt: "Search Shorts"
            ))
            .onSubmit(of: .search) {
                Task { await searchModel.submit() }
            }
            .onChange(of: searchModel.query) { _, newValue in
                if newValue.trimmingCharacters(in: .whitespaces).isEmpty {
                    searchModel.clearResults()
                }
            }
            .refreshable {
                if isSearchActive {
                    await searchModel.submit()
                } else {
                    await model.refresh()
                }
            }
            .task {
                if model.shorts.isEmpty { await model.load() }
            }
            .onAppear {
                model.hasBeenViewed = true
                model.isVisible = true
            }
            .onDisappear {
                model.isVisible = false
            }
            // Signed out, `ShortsService` has no home feed to read and serves the anonymous
            // discovery grid instead. Signing in is what turns that into real recommendations,
            // so the feed has to be refetched when the auth status flips.
            .onChange(of: AuthState.shared.status, initial: false) { _, _ in
                Task { await model.refresh() }
            }
            .errorToast($model.errorState)
        }
    }

    private var recommendedGrid: some View {
        ShortsGrid(
            shorts: model.shorts,
            canLoadMore: model.cursor != nil || !model.shorts.isEmpty,
            isLoading: model.isLoading,
            emptyTitle: "Nothing here yet",
            emptyMessage: "Pull to refresh or sign in to see recommended Shorts.",
            onLoadMore: { await model.loadMore() },
            onHideShort: { id in
                model.removeShort(videoID: id)
            }
        ) {
            if !isSearchActive, let count = model.pendingNewCount, count > 0 {
                NewVideosPill(count: count) {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                        model.applyPendingShorts()
                    }
                }
                .padding(.top, 2)
                .padding(.bottom, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
    }

    /// Search results narrowed to shorts. Carries its own `errorToast` because the screen-level
    /// one is bound to `model`, so a failed search would otherwise fail silently.
    private var searchGrid: some View {
        ShortsGrid(
            shorts: searchModel.results?.videos.filter(\.isShort) ?? [],
            canLoadMore: searchModel.results?.continuationToken != nil,
            isLoading: searchModel.isLoading,
            emptyTitle: "No Shorts found",
            emptyMessage: "Try a different search.",
            onLoadMore: { await searchModel.loadMore() },
            onHideShort: nil
        )
        .errorToast($searchModel.errorState)
    }
}

/// The 9:16 grid shared by the recommended feed and the search results. Both callers hand it a
/// page of shorts plus the values that drive lookahead paging and the empty state, so the card
/// layout and the prefetch trigger live in exactly one place.
///
/// The empty state lives inside the `ScrollView` rather than replacing it, because `.refreshable`
/// attaches to the nearest scrollable descendant — swapping in a bare view would leave a user
/// with an empty feed no way to pull for a retry.
@available(iOS 17.0, *)
private struct ShortsGrid<Header: View>: View {
    let shorts: [Video]
    let canLoadMore: Bool
    let isLoading: Bool
    let emptyTitle: String
    let emptyMessage: String
    let onLoadMore: () async -> Void
    var onHideShort: ((String) -> Void)? = nil
    @ViewBuilder var header: () -> Header

    init(
        shorts: [Video],
        canLoadMore: Bool,
        isLoading: Bool,
        emptyTitle: String,
        emptyMessage: String,
        onLoadMore: @escaping () async -> Void,
        onHideShort: ((String) -> Void)? = nil,
        @ViewBuilder header: @escaping () -> Header = { EmptyView() }
    ) {
        self.shorts = shorts
        self.canLoadMore = canLoadMore
        self.isLoading = isLoading
        self.emptyTitle = emptyTitle
        self.emptyMessage = emptyMessage
        self.onLoadMore = onLoadMore
        self.onHideShort = onHideShort
        self.header = header
    }

    @Environment(PlayerStateManager.self) private var player

    var body: some View {
        ScrollView {
            header()

            let lookaheadIDs = Set(shorts.suffix(6).map(\.id))

            if shorts.isEmpty && !isLoading {
                EmptyStateView(
                    systemImage: "rectangle.portrait.on.rectangle.portrait",
                    title: emptyTitle,
                    message: emptyMessage
                )
            }

            LazyVGrid(
                columns: [GridItem(.adaptive(minimum: 150), spacing: 12)],
                spacing: 16
            ) {
                ForEach(shorts) { video in
                    ShortCard(
                        video: video,
                        onTap: {
                            player.loadShortsFeed(shorts, startingAt: video)
                        },
                        onHide: onHideShort != nil ? {
                            onHideShort?(video.id)
                        } : nil
                    )
                    .onAppear {
                        guard lookaheadIDs.contains(video.id), canLoadMore, !isLoading else { return }
                        Task { await onLoadMore() }
                    }
                }
            }
            .padding(.horizontal, 16)

            if canLoadMore && !shorts.isEmpty {
                Color.clear
                    .frame(height: 40)
                    .onAppear {
                        guard !isLoading else { return }
                        Task { await onLoadMore() }
                    }
            }

            if isLoading {
                LoadingView()
                    .padding(.vertical, 16)
            }
        }
    }
}
