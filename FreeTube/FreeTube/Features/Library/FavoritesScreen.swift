import SwiftUI
import SwiftData

/// All videos favorited by the user, newest first, read straight out of SwiftData.
///
/// Follows the same pattern as `LocalHistoryScreen`: sorted `@Query` plus writes
/// through `PersistenceWriter` and SwiftData `modelContext`.
@available(iOS 17.0, *)
struct FavoritesScreen: View {
    @Query(sort: \FavoriteVideo.savedAt, order: .reverse) private var favorites: [FavoriteVideo]
    @Environment(PlayerStateManager.self) private var player
    @State private var showingClearConfirmation = false

    var body: some View {
        List {
            ForEach(favorites) { entry in
                VideoRow(
                    video: Self.video(from: entry),
                    onTap: { player.load(Self.video(from: entry)) },
                    showsMoreMenu: true,
                    footnote: Self.favoritedRelative(entry.savedAt)
                )
                .swipeActions(edge: .trailing) {
                    deleteButton(for: entry)
                }
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    deleteButton(for: entry)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Favorites")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if favorites.isEmpty {
                ContentUnavailableView(
                    "No favorites",
                    systemImage: "star",
                    description: Text("Videos you favorite show up here.")
                )
            }
        }
        .toolbar {
            if !favorites.isEmpty {
                Button(role: .destructive) {
                    showingClearConfirmation = true
                } label: {
                    Label("Clear all", systemImage: "trash")
                }
            }
        }
        .confirmationDialog(
            "Clear all favorites?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear", role: .destructive) {
                Task { await PersistenceWriter.shared.clearFavorites() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes every entry from FreeTube's favorites.")
        }
    }

    private func deleteButton(for entry: FavoriteVideo) -> some View {
        Button(role: .destructive) {
            let videoID = entry.videoID
            Task { await PersistenceWriter.shared.deleteFavorite(videoID: videoID) }
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    private static func video(from entry: FavoriteVideo) -> Video {
        Video(
            id: entry.videoID,
            title: entry.title,
            channelID: "",
            channelName: entry.channelName,
            channelThumbnailURL: nil,
            thumbnailURL: entry.thumbnailURL,
            duration: nil,
            viewCount: nil,
            publishedAt: nil,
            descriptionSnippet: nil,
            isLive: false,
            isShort: false
        )
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    private static func favoritedRelative(_ date: Date) -> String {
        relativeFormatter.localizedString(for: date, relativeTo: .now)
    }
}
