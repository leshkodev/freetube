import SwiftUI
import LNPopupUI
import Kingfisher
import OSLog
import UIKit

/// Top-level tabbed shell. CLAUDE.md §8: mini-player sits above the tab bar and persists across tabs.
///
/// Tab layout (5):
/// - Videos (search field, recent searches, and the home video feed in one screen)
/// - Shorts (vertical 9:16 grid of recommended shorts, with its own search scoped to shorts)
/// - Link (yt-dlp-powered universal downloader; pastes any link from ~2,000 supported sites)
/// - Downloads (saved videos + live transfer queue with progress)
/// - Settings (account + library rows on top, then preferences, quality, reset-session)
@available(iOS 17.0, *)
struct RootView: View {
    @Environment(PlayerStateManager.self) private var player
    @State private var selectedTab: Tab = .search
    /// Direct observation of the shared download manager — no AsyncStream subscription needed since
    /// `DownloadManager` is itself `@Observable`. Both this view (for the badge) and `DownloadsScreen`
    /// (for the list) read the same source of truth.
    @State private var downloads = DownloadManager.shared
    /// Cached thumbnail for the current video so the mini-player bar shows the actual preview instead
    /// of a placeholder icon. Loaded via Kingfisher's cache when `currentVideo` changes.
    @State private var thumbnail: UIImage?

    @Environment(\.locale) private var locale

    enum Tab: Hashable {
        case search, shorts, link, downloads, settings
    }

    private var activeDownloadsCount: Int {
        downloads.activeTasks.filter { snapshot in
            switch snapshot.state {
            case .queued, .downloading, .paused: return true
            case .completed, .failed: return false
            }
        }.count
    }

    var body: some View {
        @Bindable var player = player

        TabView(selection: $selectedTab) {
            HomeScreen()
                .tabItem { Label("Videos", systemImage: "magnifyingglass") }
                .tag(Tab.search)

            ShortsScreen()
                .tabItem { Label("Shorts", systemImage: "rectangle.portrait.on.rectangle.portrait.fill") }
                .tag(Tab.shorts)

            FetchScreen()
                .tabItem { Label("Link", systemImage: "link") }
                .tag(Tab.link)

            DownloadsScreen()
                .tabItem {
                    Label("Downloads", systemImage: "arrow.down.circle")
                }
                .badge(activeDownloadsCount > 0 ? activeDownloadsCount : 0)
                .tag(Tab.downloads)

            SettingsScreen()
                .tabItem { Label("Settings", systemImage: "gearshape.fill") }
                .tag(Tab.settings)
        }
        .popup(
            isBarPresented: $player.miniPlayerVisible,
            isPopupOpen: $player.fullScreenPresented
        ) {
            FullScreenPlayer()
                .environment(\.locale, locale)
        }
        // `.drag` enables LNPopupUI's pull-down-from-content gesture for collapsing the
        // expanded player. Previously we had `.snap` here PLUS a hand-rolled `DragGesture` in
        // `FullScreenPlayer.body` — the two raced each other and the visible offset wouldn't
        // track the finger during the drag once playback became interactive. `.drag` alone is
        // what LNPopupUI ships for this exact use case; the popup bar's own tap-to-open still
        // works the same.
        .popupInteractionStyle(UIViewController.PopupInteractionStyle.drag)
        .popupCloseButtonStyle(LNPopupCloseButton.Style.none)
        .popupBarCustomView {
            MiniPlayerBar(thumbnail: thumbnail)
                .environment(\.locale, locale)
        }

        .task {
            await SessionManager.shared.bootstrap()
        }
        // Refresh the cached thumbnail whenever the user picks a new video. The mini-player's
        // `popupImage` reads this so it shows the actual preview instead of a placeholder icon.
        .onChange(of: player.currentVideo?.id, initial: true) {
            loadThumbnailForCurrentVideo()
        }
        // Force a light-content status bar (white glyphs) while the full-screen player is up.
        // SwiftUI's `.preferredColorScheme(.dark)` on the popup content doesn't propagate through
        // LNPopupUI's hosting chain to UIKit's status-bar style, but flipping the window's
        // `overrideUserInterfaceStyle = .dark` does — UIKit recomputes the status bar trait from
        // that, gets `.dark`, and switches the bar to light content. We restore `.unspecified` when
        // the popup collapses so the rest of the app honors the system appearance again.
        .onChange(of: player.fullScreenPresented) { _, presented in
            updateStatusBarOverride(forFullScreenOpen: presented)
        }
        // Menu-bar / keyboard-shortcut driven tab switching from `MacCommands`. The
        // notification is meaningful only on Mac (where the menu bar exists) and on iPad
        // with a hardware keyboard; everywhere else nobody posts it and this is a no-op.
        .onReceive(NotificationCenter.default.publisher(for: .freetubeSelectTab)) { note in
            if let tab = note.object as? Tab {
                selectedTab = tab
            }
        }
    }

    private func updateStatusBarOverride(forFullScreenOpen open: Bool) {
        let scene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first
        window?.overrideUserInterfaceStyle = open ? .dark : .unspecified
    }

    /// Refreshes `thumbnail` whenever the current video changes. Tries three sources in order:
    ///  1. Kingfisher's in-memory cache for the video's `thumbnailURL` (synchronous → no flash).
    ///  2. `DownloadsStore`'s xattr-stored compressed thumbnail (for videos played from the Downloads tab,
    ///     where the `Video` object the screen built has `thumbnailURL == nil`).
    ///  3. Async Kingfisher fetch from disk/network if neither of the above hit.
    /// Clears `thumbnail` immediately first so we don't show the previous video's preview while
    /// the new one is loading.
    private func loadThumbnailForCurrentVideo() {
        thumbnail = nil

        guard let video = player.currentVideo else { return }

        // 1. Synchronous in-memory cache for the thumbnail URL.
        if let url = video.thumbnailURL,
           let cached = ImageCache.default.retrieveImageInMemoryCache(forKey: url.cacheKey) {
            thumbnail = cached
            return
        }

        // 2. Xattr-stored thumbnail for downloaded videos. `DownloadsStore` keeps the
        // current snapshot in memory, so the lookup is synchronous and the compressed JPEG
        // bytes decode straight to a `UIImage`.
        let videoID = video.id
        if let data = DownloadsStore.shared.thumbnail(forVideoID: videoID),
           let image = UIImage(data: data) {
            self.thumbnail = image
            return
        }

        // 3. Async network/disk-cache fetch (in parallel with the xattr lookup above —
        // whichever completes first and matches the current video wins).
        guard let url = video.thumbnailURL else { return }
        KingfisherManager.shared.retrieveImage(with: url) { [videoID = video.id] result in
            guard case .success(let value) = result else { return }
            Task { @MainActor in
                // Guard against a race: if the user has already switched to another video while
                // this fetch was inflight, don't stomp the new thumbnail with the stale one.
                guard self.player.currentVideo?.id == videoID else { return }
                self.thumbnail = value.image
            }
        }
    }

}

