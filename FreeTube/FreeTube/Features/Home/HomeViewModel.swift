import SwiftUI
import Foundation
import Observation
import OSLog

@available(iOS 17.0, *)
@Observable
@MainActor
final class HomeViewModel {
    private(set) var sections: [HomeFeedSection] = []
    private(set) var isLoading: Bool = false
    private(set) var continuationToken: String?
    var errorState: ErrorState?

    // Stored new videos fetched in the background when app launches with cache
    private(set) var pendingNewSections: [HomeFeedSection]?
    private(set) var pendingNewContinuationToken: String?
    private(set) var pendingNewCount: Int?
    private(set) var isSilentRefreshing: Bool = false
    var isVisible: Bool = false
    var hasBeenViewed: Bool = false

    private let service: any HomeServicing
    private let log = AppLog(subsystem: "com.tankxu", category: "HomeViewModel")

    init(service: any HomeServicing = HomeService()) {
        self.service = service
    }

    func load() async {
        guard !isLoading else { return }

        // If we have cached videos and nothing loaded yet, present cache instantly
        if sections.isEmpty {
            if let cached = FeedCacheManager.shared.loadCachedVideos(), !cached.sections.isEmpty {
                let count = cached.sections.flatMap { $0.videos }.count
                log.info("Instant load from disk cache: \(count, privacy: .public) videos")
                sections = cached.sections
                continuationToken = cached.continuationToken

                // Concurrently trigger Shorts background load as well
                Task { await ShortsViewModel.shared.load() }

                // In the background, silently fetch fresh videos to check for updates
                Task { await silentCheckForNewVideos() }
                return
            }
        }

        // Concurrently trigger Shorts background load
        Task { await ShortsViewModel.shared.load() }

        isLoading = true
        defer { isLoading = false }
        do {
            let watchedIDs = await PersistenceWriter.shared.allWatchedVideoIDs()
            let feed = try await service.fetchHome()
            var currentSections = filterWatched(from: feed.sections, watchedIDs: watchedIDs)
            var token = feed.continuationToken
            var rounds = 0

            // If local history filtering left too few items, keep pulling to fill the screen
            while currentSections.flatMap(\.videos).count < 8, let t = token, rounds < 3 {
                rounds += 1
                let moreFeed = try await service.fetchMore(continuation: t)
                let moreSections = filterWatched(from: moreFeed.sections, watchedIDs: watchedIDs)
                currentSections.append(contentsOf: moreSections)
                token = moreFeed.continuationToken
            }

            sections = currentSections
            continuationToken = token

            // Save first batch (up to 50 items) to disk cache
            FeedCacheManager.shared.saveVideos(currentSections, continuationToken: token)
        } catch {
            log.error("Home fetch failed: \(String(describing: error), privacy: .public)")
            errorState = ErrorState(from: error)
        }
    }

    /// Silently fetches the latest home feed in background on cold start,
    /// comparing with current cached feed to see if new videos arrived (aiming for 10 new videos).
    private func silentCheckForNewVideos() async {
        guard !isSilentRefreshing, !isLoading else { return }
        isSilentRefreshing = true
        defer { isSilentRefreshing = false }

        do {
            let watchedIDs = await PersistenceWriter.shared.allWatchedVideoIDs()
            let feed = try await service.fetchHome()
            var freshSections = filterWatched(from: feed.sections, watchedIDs: watchedIDs)
            var token = feed.continuationToken
            var rounds = 0

            let currentIDs = Set(sections.flatMap { $0.videos }.map(\.id))
            var newItems = freshSections.flatMap { $0.videos }.filter { !currentIDs.contains($0.id) }

            // Pull until we have at least 10 new items or no more continuation
            while newItems.count < 10, let t = token, rounds < 4 {
                rounds += 1
                let moreFeed = try await service.fetchMore(continuation: t)
                let moreSections = filterWatched(from: moreFeed.sections, watchedIDs: watchedIDs)
                freshSections.append(contentsOf: moreSections)
                token = moreFeed.continuationToken
                newItems = freshSections.flatMap { $0.videos }.filter { !currentIDs.contains($0.id) }
            }

            if !newItems.isEmpty {
                let displayCount = min(newItems.count, 10)
                log.info("Background fetch found \(newItems.count, privacy: .public) new videos, hasBeenViewed=\(self.hasBeenViewed, privacy: .public)")
                if !self.hasBeenViewed {
                    // User has NEVER opened Videos yet: seamlessly apply new feed so switching directly displays fresh content
                    self.sections = freshSections
                    self.continuationToken = token
                    self.pendingNewSections = nil
                    self.pendingNewContinuationToken = nil
                    self.pendingNewCount = nil
                    FeedCacheManager.shared.clearVideosCache()
                    FeedCacheManager.shared.saveVideos(freshSections, continuationToken: token)
                } else {
                    // User has viewed Videos (or is viewing): keep existing items stable and present the pill until tapped or refreshed
                    self.pendingNewSections = freshSections
                    self.pendingNewContinuationToken = token
                    self.pendingNewCount = displayCount
                }
            } else {
                log.info("Background fetch completed: feed is already up to date")
            }
        } catch {
            log.error("Silent background fetch failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// User tapped the green banner: replace current feed with the freshly fetched new videos,
    /// clear old cache & thumbnails, save the new list, and reset the banner.
    func applyPendingVideos() {
        guard let newSections = pendingNewSections else { return }
        sections = newSections
        continuationToken = pendingNewContinuationToken
        pendingNewSections = nil
        pendingNewContinuationToken = nil
        pendingNewCount = nil

        FeedCacheManager.shared.clearVideosCache()
        FeedCacheManager.shared.saveVideos(newSections, continuationToken: continuationToken)
    }

    func loadMore() async {
        guard let token = continuationToken, !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let watchedIDs = await PersistenceWriter.shared.allWatchedVideoIDs()
            var nextToken: String? = token
            var newSections: [HomeFeedSection] = []
            var rounds = 0

            let existingIDs = Set(sections.flatMap(\.videos).map(\.id))
            var seen = watchedIDs.union(existingIDs)

            while newSections.flatMap(\.videos).count < 6, let cur = nextToken, rounds < 3 {
                rounds += 1
                let feed = try await service.fetchMore(continuation: cur)
                let fresh = incomingSections(from: feed.sections, seenIDs: &seen)
                newSections.append(contentsOf: fresh)
                nextToken = feed.continuationToken
            }

            sections.append(contentsOf: newSections)
            continuationToken = nextToken

            // Append to cache if cache < 50 items
            FeedCacheManager.shared.appendVideos(newSections, continuationToken: nextToken)
        } catch {
            errorState = ErrorState(from: error)
        }
    }

    func refresh() async {
        if pendingNewSections != nil {
            applyPendingVideos()
            return
        }

        // User pull-to-refresh: delete old cache and thumbnails, then re-fetch
        FeedCacheManager.shared.clearVideosCache()
        pendingNewSections = nil
        pendingNewContinuationToken = nil
        pendingNewCount = nil
        continuationToken = nil
        sections = []
        await load()
    }

    func removeVideo(videoID: String) {
        withAnimation(.easeInOut(duration: 0.25)) {
            sections = sections.compactMap { section in
                let remaining = section.videos.filter { $0.id != videoID }
                if remaining.isEmpty {
                    return nil
                }
                return HomeFeedSection(id: section.id, title: section.title, videos: remaining)
            }
        }
    }

    private func filterWatched(from sections: [HomeFeedSection], watchedIDs: Set<String>) -> [HomeFeedSection] {
        var seen = watchedIDs
        return incomingSections(from: sections, seenIDs: &seen)
    }

    private func incomingSections(from sections: [HomeFeedSection], seenIDs: inout Set<String>) -> [HomeFeedSection] {
        sections.compactMap { section in
            let remaining = section.videos.filter { seenIDs.insert($0.id).inserted }
            if remaining.isEmpty {
                return nil
            }
            return HomeFeedSection(id: section.id, title: section.title, videos: remaining)
        }
    }
}
