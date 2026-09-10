import Foundation
import SwiftData

/// Background actor for every SwiftData write the app performs.
///
/// **Why an actor:** SwiftData `ModelContext` is not thread-safe — it must only be used from the
/// thread/actor that created it. The `@ModelActor` macro generates an initializer that constructs
/// a context bound to this actor's isolated executor, so all writes happen on a single dedicated
/// background queue and never block the main thread. `@Query` views observing the main context
/// still pick up changes automatically once `save()` lands (SwiftData propagates persistent-store
/// notifications back to the main context).
///
/// **What's serialized here:** WatchHistory, FavoriteVideo, SearchHistory writes. (Downloads
/// moved to file-system + xattr storage in `DownloadsStore` — no SwiftData involved.)
/// Reads (favorite lookup, recent history, etc.) still go through SwiftUI `@Query` or the main
/// context — those are reactive and indexed.
@available(iOS 17.0, *)
@ModelActor
actor PersistenceWriter {
    static let shared = PersistenceWriter(modelContainer: PersistenceController.sharedContainer)

    private var cachedWatchedIDs: Set<String>? = nil
    private var cacheTimestamp: Date? = nil

    // MARK: - WatchHistoryEntry

    /// Bump `watchedAt` on a play, or insert a new row. One indexed-column fetch + one write.
    func upsertWatchHistory(
        videoID: String,
        title: String,
        channelName: String,
        thumbnailURL: URL?,
        duration: TimeInterval,
        viewCount: Int?
    ) {
        let target = videoID
        let descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.videoID == target })
        if let existing = try? modelContext.fetch(descriptor).first {
            existing.watchedAt = .now
            existing.title = title
            existing.channelName = channelName
            existing.thumbnailURL = thumbnailURL
            existing.duration = duration
            existing.viewCount = viewCount
        } else {
            modelContext.insert(WatchHistoryEntry(
                videoID: videoID,
                title: title,
                channelName: channelName,
                thumbnailURL: thumbnailURL,
                duration: duration,
                viewCount: viewCount
            ))
        }
        try? modelContext.save()
        cachedWatchedIDs?.insert(videoID)
    }

    /// Updates playback position and total duration for a video in watch history.
    func updatePlaybackPosition(videoID: String, position: TimeInterval, duration: TimeInterval) {
        let target = videoID
        let descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.videoID == target })
        guard let existing = try? modelContext.fetch(descriptor).first else { return }
        existing.lastPosition = position
        if duration > 0 {
            existing.duration = duration
        }
        try? modelContext.save()
    }

    /// Removes one row. Drives swipe-to-delete on the local history list.
    func deleteWatchHistory(videoID: String) {
        let target = videoID
        let descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.videoID == target })
        guard let entry = try? modelContext.fetch(descriptor).first else { return }
        modelContext.delete(entry)
        try? modelContext.save()
        cachedWatchedIDs?.remove(videoID)
    }

    func clearWatchHistory() {
        guard let entries = try? modelContext.fetch(FetchDescriptor<WatchHistoryEntry>()) else { return }
        for entry in entries { modelContext.delete(entry) }
        try? modelContext.save()
        cachedWatchedIDs = []
        cacheTimestamp = .now
    }

    /// Checks if a video exists in watch history. If not, records it as watched at .now.
    func recordWatchedIfNotPresent(video: Video) {
        let target = video.id
        let descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.videoID == target })
        if (try? modelContext.fetch(descriptor).first) != nil {
            return
        }
        modelContext.insert(WatchHistoryEntry(
            videoID: video.id,
            title: video.title,
            channelName: video.channelName,
            thumbnailURL: video.thumbnailURL,
            watchedAt: .now,
            duration: video.duration ?? 0,
            viewCount: video.viewCount
        ))
        try? modelContext.save()
        cachedWatchedIDs?.insert(video.id)
    }

    /// Returns video IDs recorded in watch history within the last `days` days (default 30).
    /// Uses an in-memory cache with a 5-minute TTL to eliminate disk I/O on repeated refreshes.
    func recentWatchedVideoIDs(days: Int = 30) -> Set<String> {
        let now = Date.now
        if let cached = cachedWatchedIDs, let stamp = cacheTimestamp, now.timeIntervalSince(stamp) < 300 {
            return cached
        }

        let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: now) ?? now.addingTimeInterval(-TimeInterval(days * 86400))
        let descriptor = FetchDescriptor<WatchHistoryEntry>(
            predicate: #Predicate { $0.watchedAt >= cutoff }
        )
        guard let entries = try? modelContext.fetch(descriptor) else {
            return cachedWatchedIDs ?? []
        }
        let ids = Set(entries.map(\.videoID))
        cachedWatchedIDs = ids
        cacheTimestamp = now
        return ids
    }

    /// Backwards-compatible facade: returns watched video IDs from the past 30 days.
    func allWatchedVideoIDs() -> Set<String> {
        recentWatchedVideoIDs(days: 30)
    }

    /// Returns up to `limit` unique channel names from recent watch history.
    func recentWatchedChannelNames(limit: Int = 10) -> [String] {
        var descriptor = FetchDescriptor<WatchHistoryEntry>(
            sortBy: [SortDescriptor(\.watchedAt, order: .reverse)]
        )
        descriptor.fetchLimit = 50
        guard let entries = try? modelContext.fetch(descriptor) else { return [] }
        var seen = Set<String>()
        var names: [String] = []
        for entry in entries {
            let name = entry.channelName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && seen.insert(name).inserted {
                names.append(name)
                if names.count >= limit { break }
            }
        }
        return names
    }

    // MARK: - FavoriteVideo

    /// Toggles favorite state for a video.
    func toggleFavorite(video: Video) {
        let target = video.id
        let descriptor = FetchDescriptor<FavoriteVideo>(predicate: #Predicate { $0.videoID == target })
        if let existing = try? modelContext.fetch(descriptor).first {
            modelContext.delete(existing)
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

    /// Removes one favorite entry.
    func deleteFavorite(videoID: String) {
        let target = videoID
        let descriptor = FetchDescriptor<FavoriteVideo>(predicate: #Predicate { $0.videoID == target })
        guard let entry = try? modelContext.fetch(descriptor).first else { return }
        modelContext.delete(entry)
        try? modelContext.save()
    }

    /// Removes all favorite entries.
    func clearFavorites() {
        guard let entries = try? modelContext.fetch(FetchDescriptor<FavoriteVideo>()) else { return }
        for entry in entries { modelContext.delete(entry) }
        try? modelContext.save()
    }
}

