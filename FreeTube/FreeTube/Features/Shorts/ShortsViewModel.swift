import Foundation
import Observation
import OSLog
import SwiftUI

/// Backs the Shorts tab's recommended feed. Holds one page of shorts plus the cursor that
/// continues them; `ShortsService` decides whether that cursor points at the home browse
/// endpoint or the discovery search fallback.
@available(iOS 17.0, *)
@Observable
@MainActor
final class ShortsViewModel {
    private(set) var shorts: [Video] = []
    private(set) var isLoading: Bool = false
    private(set) var cursor: ShortsFeedCursor?
    var errorState: ErrorState?

    // Stored new shorts fetched in the background when app launches with cache
    private(set) var pendingNewShorts: [Video]?
    private(set) var pendingNewCursor: ShortsFeedCursor?
    private(set) var pendingNewCount: Int?
    private(set) var isSilentRefreshing: Bool = false
    var isVisible: Bool = false
    var hasBeenViewed: Bool = false

    static let shared = ShortsViewModel()

    private let service: any ShortsServicing
    private let log = AppLog(subsystem: "com.tankxu", category: "ShortsViewModel")

    init(service: any ShortsServicing = ShortsService()) {
        self.service = service
    }

    func load() async {
        guard !isLoading else { return }

        // If we have cached shorts and nothing loaded yet, present cache instantly
        if shorts.isEmpty {
            if let cached = FeedCacheManager.shared.loadCachedShorts(), !cached.shorts.isEmpty {
                log.info("Instant load from disk cache: \(cached.shorts.count, privacy: .public) shorts")
                shorts = cached.shorts
                cursor = cached.cursor

                // In the background, silently fetch fresh shorts to check for updates
                Task { await silentCheckForNewShorts() }
                return
            }
        }

        isLoading = true
        defer { isLoading = false }
        do {
            let watchedIDs = await PersistenceWriter.shared.allWatchedVideoIDs()
            let feed = try await service.fetchRecommended()
            var filtered = feed.shorts.filter { !watchedIDs.contains($0.id) }
            var nextCursor = feed.cursor
            var rounds = 0

            // If local history filtering left too few items, keep pulling to fill the screen
            while filtered.count < 10, let cur = nextCursor, rounds < 3 {
                rounds += 1
                let moreFeed = try await service.fetchMore(cursor: cur)
                var seen = Set(filtered.map(\.id)).union(watchedIDs)
                let unwatched = moreFeed.shorts.filter { seen.insert($0.id).inserted }
                filtered.append(contentsOf: unwatched)
                nextCursor = moreFeed.cursor
            }

            shorts = filtered
            cursor = nextCursor

            // Save first batch (up to 50 items) to disk cache
            FeedCacheManager.shared.saveShorts(filtered, cursor: nextCursor)
        } catch {
            log.error("Shorts fetch failed: \(String(describing: error), privacy: .public)")
            errorState = ErrorState(from: error)
        }
    }

    /// Silently fetches latest recommended shorts in background on cold start (aiming for 10 new shorts).
    private func silentCheckForNewShorts() async {
        guard !isSilentRefreshing, !isLoading else { return }
        isSilentRefreshing = true
        defer { isSilentRefreshing = false }

        do {
            let watchedIDs = await PersistenceWriter.shared.allWatchedVideoIDs()
            let feed = try await service.fetchRecommended()
            var filtered = feed.shorts.filter { !watchedIDs.contains($0.id) }
            var nextCursor = feed.cursor
            var rounds = 0

            let currentIDs = Set(shorts.map(\.id))
            var newItems = filtered.filter { !currentIDs.contains($0.id) }

            // Pull until we have at least 10 new items or no more continuation
            while newItems.count < 10, let cur = nextCursor, rounds < 4 {
                rounds += 1
                let moreFeed = try await service.fetchMore(cursor: cur)
                var seen = Set(filtered.map(\.id)).union(watchedIDs)
                let unwatched = moreFeed.shorts.filter { seen.insert($0.id).inserted }
                filtered.append(contentsOf: unwatched)
                nextCursor = moreFeed.cursor
                newItems = filtered.filter { !currentIDs.contains($0.id) }
            }

            if !newItems.isEmpty {
                let displayCount = min(newItems.count, 10)
                log.info("Background fetch found \(newItems.count, privacy: .public) new shorts, hasBeenViewed=\(self.hasBeenViewed, privacy: .public)")
                if !self.hasBeenViewed {
                    // User has NEVER opened Shorts yet: seamlessly apply new feed so switching directly displays fresh content
                    self.shorts = filtered
                    self.cursor = nextCursor
                    self.pendingNewShorts = nil
                    self.pendingNewCursor = nil
                    self.pendingNewCount = nil
                    FeedCacheManager.shared.clearShortsCache()
                    FeedCacheManager.shared.saveShorts(filtered, cursor: nextCursor)
                } else {
                    // User has viewed Shorts (or is viewing): keep existing items stable and present the pill until tapped or refreshed
                    self.pendingNewShorts = filtered
                    self.pendingNewCursor = nextCursor
                    self.pendingNewCount = displayCount
                }
            } else {
                log.info("Background fetch completed: shorts feed is already up to date")
            }
        } catch {
            log.error("Silent background fetch for shorts failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// User tapped the green banner: replace current feed with the freshly fetched new shorts,
    /// clear old cache & thumbnails, save the new list, and reset the banner.
    func applyPendingShorts() {
        guard let newShorts = pendingNewShorts else { return }
        shorts = newShorts
        cursor = pendingNewCursor
        pendingNewShorts = nil
        pendingNewCursor = nil
        pendingNewCount = nil

        FeedCacheManager.shared.clearShortsCache()
        FeedCacheManager.shared.saveShorts(newShorts, cursor: cursor)
    }

    func loadMore() async {
        guard let currentCursor = cursor, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let watchedIDs = await PersistenceWriter.shared.allWatchedVideoIDs()
            var seenIDs = Set(shorts.map(\.id)).union(watchedIDs)
            var newItems: [Video] = []
            var nextCursor: ShortsFeedCursor? = currentCursor
            var rounds = 0

            // Ensure we fetch at least some new unwatched shorts
            while newItems.count < 8, let cur = nextCursor, rounds < 4 {
                rounds += 1
                let feed = try await service.fetchMore(cursor: cur)
                let fresh = feed.shorts.filter { seenIDs.insert($0.id).inserted }
                newItems.append(contentsOf: fresh)
                nextCursor = feed.cursor
            }

            shorts.append(contentsOf: newItems)
            cursor = nextCursor

            // Append to cache if cache < 50 items
            FeedCacheManager.shared.appendShorts(newItems, cursor: nextCursor)
        } catch {
            log.error("Shorts loadMore failed: \(String(describing: error), privacy: .public)")
            errorState = ErrorState(from: error)
        }
    }

    func refresh() async {
        if pendingNewShorts != nil {
            applyPendingShorts()
            return
        }

        // User pull-to-refresh: delete old cache and thumbnails, then re-fetch
        FeedCacheManager.shared.clearShortsCache()
        pendingNewShorts = nil
        pendingNewCursor = nil
        pendingNewCount = nil
        cursor = nil
        shorts = []
        await load()
    }

    func removeShort(videoID: String) {
        withAnimation(.easeInOut(duration: 0.25)) {
            shorts.removeAll { $0.id == videoID }
        }
    }
}
