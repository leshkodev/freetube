import SwiftUI
import SwiftData
import UIKit
import OSLog

/// Reusable trailing ellipsis Menu for `Video` items. Used by search results, history,
/// the playback queue, and anywhere else a video appears in a list. Owns its own favorites
/// `@Query`, share-file sheet, and add-to-playlist sheet so callers just drop it in next to
/// the row's main tap target.
///
/// Auth-gating rules (per product spec):
///   - Open in browser, Copy URL: always shown
///   - Open in… : shown only when the video has a local downloaded file
///   - Add to favorites / Remove from favorites: shown only when signed in
///   - Add to playlist: shown only when signed in
///   - Remove downloaded file: shown only when the video has a local downloaded file
@available(iOS 17.0, *)
struct VideoMoreActionsMenu: View {
    let video: Video
    var onHide: (() -> Void)? = nil

    @Environment(\.modelContext) private var modelContext
    @Query private var favorites: [FavoriteVideo]

    @State private var shareFileURL: URL?
    @State private var addToPlaylistVideo: Video?

    var body: some View {
        Menu {
            menuContent
        } label: {
            Image(systemName: "ellipsis")
                .font(.body)
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Same UIActivityViewController bridge the full-screen player uses for "Open in…".
        // ShareLink would serialize `file://` URLs as plain text inside a Menu and lose the
        // mp4 UTType, so the system share sheet wouldn't show the apps that can handle it.
        .sheet(isPresented: Binding(
            get: { shareFileURL != nil },
            set: { if !$0 { shareFileURL = nil } }
        )) {
            if let url = shareFileURL {
                ActivityShareSheet(activityItems: [url])
            }
        }
        .sheet(item: $addToPlaylistVideo) { video in
            AddToPlaylistSheet(videoID: video.id, videoTitle: video.title)
        }
    }

    @ViewBuilder
    private var menuContent: some View {
        Button {
            if let url = watchURL { UIApplication.shared.open(url) }
        } label: {
            Label("Open in browser", systemImage: "safari")
        }
        if let localFile = DownloadManager.shared.localFile(for: video.id) {
            Button {
                shareFileURL = localFile
            } label: {
                Label("Open in…", systemImage: "square.and.arrow.up")
            }
        }
        Button {
            if let url = watchURL { UIPasteboard.general.string = url.absoluteString }
        } label: {
            Label("Copy URL", systemImage: "link")
        }
        Divider()
        Button {
            toggleFavorite()
        } label: {
            if isFavorite {
                Label("- Local Favorites", systemImage: "star.fill")
            } else {
                Label("+ Local Favorites", systemImage: "star")
            }
        }
        if isSignedIn {
            Button {
                toggleLike()
            } label: {
                if isLiked {
                    Label("Unlike Video", systemImage: "hand.thumbsup.fill")
                } else {
                    Label("Like Video", systemImage: "hand.thumbsup")
                }
            }
            Button {
                addToPlaylistVideo = video
            } label: {
                Label("Add to playlist", systemImage: "text.badge.plus")
            }
        }
        if DownloadManager.shared.localFile(for: video.id) != nil {
            Divider()
            Button(role: .destructive) {
                DownloadManager.shared.deleteDownloaded(videoID: video.id, context: modelContext)
            } label: {
                Label("Remove downloaded file", systemImage: "trash")
            }
        }
        Divider()
        Button {
            let v = video
            Task {
                await PersistenceWriter.shared.recordWatchedIfNotPresent(video: v)
            }
            onHide?()
        } label: {
            Label("Mark as watched", systemImage: "checkmark.circle")
        }
    }

    // MARK: - Helpers

    private var watchURL: URL? {
        URL(string: "https://www.youtube.com/watch?v=\(video.id)")
    }

    private var isSignedIn: Bool {
        if case .loggedIn = AuthState.shared.status { return true }
        return false
    }

    private var isFavorite: Bool {
        favorites.contains { $0.videoID == video.id }
    }

    /// Toggles the local favorite in SwiftData.
    private func toggleFavorite() {
        let wasFavorite = isFavorite
        if wasFavorite {
            for existing in favorites where existing.videoID == video.id {
                modelContext.delete(existing)
            }
        } else {
            modelContext.insert(FavoriteVideo(
                videoID: video.id,
                title: video.title,
                channelName: video.channelName,
                thumbnailURL: video.thumbnailURL
            ))
        }
        try? modelContext.save()
    }

    private var isLiked: Bool {
        LikedVideosRegistry.shared.isLiked(videoID: video.id)
    }

    private func toggleLike() {
        let wasLiked = isLiked
        if wasLiked {
            LikedVideosRegistry.shared.unlike(video.id)
        } else {
            LikedVideosRegistry.shared.like(video.id)
        }
        let log = AppLog(subsystem: "com.tankxu", category: "VideoMoreActionsMenu")
        Task { [videoID = video.id] in
            do {
                let actions: any VideoActionsServicing = VideoActionsService()
                if wasLiked {
                    try await actions.removeRating(videoID: videoID)
                } else {
                    try await actions.like(videoID: videoID)
                }
            } catch {
                log.error("[like] YouTube sync failed for \(videoID, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }
}
