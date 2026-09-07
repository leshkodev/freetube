import SwiftUI
import SwiftData

/// Everything played inside FreeTube, newest first, read straight out of SwiftData.
///
/// **Why this exists.** `HistoryScreen` shows the signed-in account's *server-side* YouTube
/// history, and FreeTube's playback never lands there — the app streams URLs it resolved
/// itself rather than going through YouTube's player, so YouTube's watch beacon is never
/// fired. `PlayerStateManager.recordWatchHistory` has always written a local
/// `WatchHistoryEntry` on every play; until now nothing read that table. This is the reader.
///
/// No view model: the whole screen is one sorted `@Query` plus writes through
/// `PersistenceWriter`, so a view model would be a pass-through with nothing to hold.
@available(iOS 17.0, *)
struct LocalHistoryScreen: View {
    @Query(sort: \WatchHistoryEntry.watchedAt, order: .reverse) private var entries: [WatchHistoryEntry]
    @Environment(PlayerStateManager.self) private var player
    @State private var showingClearConfirmation = false

    var body: some View {
        List {
            ForEach(entries) { entry in
                VideoRow(
                    video: Self.video(from: entry),
                    onTap: { player.load(Self.video(from: entry)) },
                    footnote: Self.watchedRelative(entry.watchedAt)
                )
                .swipeActions(edge: .trailing) {
                    deleteButton(for: entry)
                }
                // Same button on the leading edge so the swipe works whichever way the user
                // reaches for it. Full-swipe off there, so a stray drag can't delete a row
                // without an explicit tap.
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    deleteButton(for: entry)
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle("Local history")
        .navigationBarTitleDisplayMode(.inline)
        .overlay {
            if entries.isEmpty {
                ContentUnavailableView(
                    "No local history",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Videos you play in FreeTube show up here.")
                )
            }
        }
        .toolbar {
            if !entries.isEmpty {
                Button(role: .destructive) {
                    showingClearConfirmation = true
                } label: {
                    Label("Clear all", systemImage: "trash")
                }
            }
        }
        .confirmationDialog(
            "Clear local history?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear", role: .destructive) {
                Task { await PersistenceWriter.shared.clearWatchHistory() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes every entry from FreeTube's own history. Your YouTube account history is not affected.")
        }
    }

    private func deleteButton(for entry: WatchHistoryEntry) -> some View {
        Button(role: .destructive) {
            let videoID = entry.videoID
            Task { await PersistenceWriter.shared.deleteWatchHistory(videoID: videoID) }
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    /// The row is a `VideoRow` so this list and the account-history list stay visually
    /// identical. `publishedRelative` stays nil — the entry knows when it was *watched*, not
    /// when it was uploaded, and that goes in the footnote instead.
    private static func video(from entry: WatchHistoryEntry) -> Video {
        Video(
            id: entry.videoID,
            title: entry.title,
            channelID: "",
            channelName: entry.channelName,
            channelThumbnailURL: nil,
            thumbnailURL: entry.thumbnailURL,
            duration: entry.duration > 0 ? entry.duration : nil,
            viewCount: entry.viewCount,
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

    private static func watchedRelative(_ date: Date) -> String {
        relativeFormatter.localizedString(for: date, relativeTo: .now)
    }
}
