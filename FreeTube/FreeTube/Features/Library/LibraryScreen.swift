import SwiftUI
import SwiftData
import Kingfisher

/// Library is the user's home for everything tied to their YouTube account. When signed in we
/// render the account header followed by a menu of six destinations:
///   - Watch history (`HistoryScreen` backed by `HistoryResponse`)
///   - Playlists (list of user-owned playlists from `AccountLibraryResponse`)
///   - Your videos (the user's own uploads — opens `ChannelScreen(channelID:)`)
///   - Subscriptions (channels you follow — opens `SubscriptionsScreen`)
///   - Liked videos (special playlist `VLLL` — opens `PlaylistScreen`)
///   - Watch later (special playlist `VLWL` — opens `PlaylistScreen`)
///
/// When signed out we show a single sign-in CTA and hide the menu. Tapping any item while
/// signed out would route to an error toast — clearer to just gate the whole menu.
@available(iOS 17.0, *)
struct LibraryScreen: View {
    @State private var libraryModel = LibraryViewModel()
    @State private var accountModel = AccountViewModel()
    @State private var authState = AuthState.shared
    @State private var showingLogin = false

    private var isSignedIn: Bool {
        if case .loggedIn = authState.status { return true }
        return false
    }

    /// AccountInfosResponse and AccountLibraryResponse are independent authenticated endpoints.
    /// Prefer the dedicated profile response, then fall back to the user's owned-playlist channel
    /// metadata when `account/account_menu` is temporarily rejected by YouTube.
    private var displayedAccountInfo: AccountInfo? {
        accountModel.info ?? libraryModel.library?.accountInfo
    }

    var body: some View {
        NavigationStack {
            List {
                accountSection
                if isSignedIn {
                    menuSection
                }
            }
            .navigationTitle("Library")
            .task(id: authState.status) {
                await loadAuthenticatedContent()
            }
            .refreshable {
                await loadAuthenticatedContent()
            }
            .sheet(isPresented: $showingLogin) {
                LoginScreen()
                    .onDisappear {
                        // After the login sheet closes, re-fetch account info — if cookies
                        // landed, the next `fetchAccountInfo` will return non-nil and the menu
                        // appears immediately.
                        Task {
                            await loadAuthenticatedContent()
                        }
                    }
            }
            .errorToast(Bindable(libraryModel).errorState)
        }
    }

    // MARK: - Account header

    @ViewBuilder
    private var accountSection: some View {
        Section {
            if let info = displayedAccountInfo {
                HStack(spacing: 12) {
                    KFImage(info.avatarURL)
                        .thumbnail(size: CGSize(width: 56, height: 56)) {
                            Circle().fill(.gray.opacity(0.2))
                        }
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(Circle())
                    VStack(alignment: .leading) {
                        Text(info.displayName).font(.headline)
                        if let handle = info.handle, !handle.isEmpty {
                            Text(handle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Sign out") {
                        Task {
                            await accountModel.signOut()
                            libraryModel.clear()
                        }
                    }
                    .buttonStyle(.bordered)
                }
            } else if isSignedIn {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                        .frame(width: 56, height: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("YouTube account")
                            .font(.headline)
                        Text("Signed in")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Sign out") {
                        Task {
                            await accountModel.signOut()
                            libraryModel.clear()
                        }
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Button {
                    showingLogin = true
                } label: {
                    Label("Sign in to YouTube", systemImage: "person.crop.circle.badge.plus")
                }
            }
        } footer: {
            if !isSignedIn {
                Text("Sign in to access your watch history, playlists, liked videos, and Watch Later.")
            }
        }
    }

    /// Account metadata and library contents come from two independent YouTube endpoints. A
    /// failure of `account/account_menu` must not suppress the library menu or prevent the
    /// `FElibrary` request from running when a valid cookie session is already present.
    private func loadAuthenticatedContent() async {
        guard isSignedIn else { return }

        async let accountLoad: Void = accountModel.load()
        async let libraryLoad: Void = libraryModel.load()
        _ = await (accountLoad, libraryLoad)
    }

    // MARK: - Menu

    /// Five destinations as a single section (Movies removed — YouTubeKit doesn't expose it).
    /// Each row renders a custom `HStack { icon, VStack(title, subtitle) }` so we can show a
    /// count under the title. Subtitles are best-effort: when the library response hasn't
    /// loaded yet they read "—" and update reactively once `libraryModel.library` populates.
    @ViewBuilder
    private var menuSection: some View {
        Section {
            menuRow(
                title: "Watch history",
                subtitle: countSubtitle(libraryModel.library?.historyCount, noun: "video"),
                systemImage: "clock.fill"
            ) {
                HistoryScreen()
            }

            menuRow(
                title: "Playlists",
                subtitle: countSubtitle(libraryModel.library?.playlists.count, noun: "playlist"),
                systemImage: "rectangle.stack.fill"
            ) {
                UserPlaylistsScreen(playlists: libraryModel.library?.playlists ?? [])
            }

            menuRow(
                title: "Your videos",
                subtitle: "Your YouTube channel",
                systemImage: "person.crop.rectangle.fill"
            ) {
                if let channelID = libraryModel.library?.userChannelID {
                    ChannelScreen(channelID: channelID)
                } else {
                    EmptyStateView(
                        systemImage: "person.crop.rectangle.fill",
                        title: "No channel detected",
                        message: "Your YouTube channel ID wasn't returned in the library response. Try refreshing the Library screen."
                    )
                }
            }

            menuRow(
                title: "Subscriptions",
                subtitle: "Channels you follow",
                systemImage: "person.2.fill"
            ) {
                SubscribedChannelsScreen()
            }

            // VLLL — YouTube's well-known playlist ID for the signed-in user's Liked Videos.
            menuRow(
                title: "Liked videos",
                subtitle: countSubtitle(libraryModel.library?.likedCount, noun: "video"),
                systemImage: "hand.thumbsup.fill"
            ) {
                if let library = libraryModel.library {
                    PlaylistScreen(
                        playlistID: "VLLL",
                        initialDetails: libraryPlaylistDetails(
                            id: "VLLL",
                            title: "Liked videos",
                            videos: library.likedVideos,
                            totalCount: library.likedCount
                        )
                    )
                } else {
                    LoadingView()
                }
            }

            // VLWL — Watch Later.
            menuRow(
                title: "Watch later",
                subtitle: countSubtitle(libraryModel.library?.watchLaterCount, noun: "video"),
                systemImage: "clock.arrow.circlepath"
            ) {
                if let library = libraryModel.library {
                    PlaylistScreen(
                        playlistID: "VLWL",
                        initialDetails: libraryPlaylistDetails(
                            id: "VLWL",
                            title: "Watch later",
                            videos: library.watchLater,
                            totalCount: library.watchLaterCount
                        )
                    )
                } else {
                    LoadingView()
                }
            }
        }
    }

    /// Builds a normal PlaylistScreen payload from the authenticated Library response. The
    /// response exposes the latest items but no continuation token, so the screen deliberately
    /// presents that reliable snapshot instead of retrying the failing playlist browse endpoint.
    private func libraryPlaylistDetails(
        id: String,
        title: String,
        videos: [Video],
        totalCount: Int?
    ) -> PlaylistDetails {
        let hasMoreThanPreview = totalCount.map { $0 > videos.count } ?? false
        let description = hasMoreThanPreview
            ? "Showing the latest \(videos.count) of \(totalCount ?? videos.count) videos returned by YouTube Library."
            : nil
        let playlist = Playlist(
            id: id,
            title: title,
            channelID: displayedAccountInfo?.channelID,
            channelName: displayedAccountInfo?.displayName,
            thumbnailURL: videos.first?.thumbnailURL,
            videoCount: totalCount ?? videos.count,
            descriptionText: description,
            isOwnedByUser: true
        )
        return PlaylistDetails(playlist: playlist, videos: videos, continuationToken: nil)
    }

    /// Custom row builder so we can put the count under the title (the system's `Label` only
    /// shows a single line of text next to its icon). Pushes the given destination in the
    /// surrounding NavigationStack.
    @ViewBuilder
    private func menuRow<Destination: View>(
        title: String,
        subtitle: String,
        systemImage: String,
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 28, alignment: .center)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Builds the "N videos" / "N playlists" subtitle. When the library response hasn't
    /// returned yet (count is nil), we render "—" rather than a hardcoded "0" so the user can
    /// tell "still loading" from "actually empty".
    private func countSubtitle(_ count: Int?, noun: String) -> String {
        guard let count else { return "—" }
        let plural = count == 1 ? noun : noun + "s"
        return "\(count) \(plural)"
    }
}

// MARK: - User playlists list

/// Simple list of user-owned playlists. Each row pushes `PlaylistScreen` for the playlist's
/// detail view (videos + actions). Reuses `PlaylistRow` so the visual matches search/channel.
@available(iOS 17.0, *)
private struct UserPlaylistsScreen: View {
    let playlists: [Playlist]

    var body: some View {
        Group {
            if playlists.isEmpty {
                EmptyStateView(
                    systemImage: "rectangle.stack",
                    title: "No playlists",
                    message: "Playlists you create on YouTube will appear here."
                )
            } else {
                List {
                    ForEach(playlists) { playlist in
                        NavigationLink {
                            PlaylistScreen(playlistID: playlist.id)
                        } label: {
                            PlaylistRow(playlist: playlist, showsMoreMenu: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Playlists")
        .navigationBarTitleDisplayMode(.inline)
    }
}
