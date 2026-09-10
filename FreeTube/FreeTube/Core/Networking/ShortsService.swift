import Foundation
import OSLog

import YouTubeKit

/// Reads the Shorts feed. Backed by YouTube's official InnerTube `reel_watch_sequence`
/// recommendation stream (the same pipeline official YouTube Web uses), with fallback to
/// home shelves and localized discovery.
protocol ShortsServicing: Sendable {
    func fetchRecommended() async throws -> ShortsFeed
    func fetchMore(cursor: ShortsFeedCursor) async throws -> ShortsFeed
}

/// Wraps `ReelWatchSequenceResponse` (+Continuation) to deliver YouTube's genuine personalized
/// Shorts recommendation feed.
final class ShortsService: ShortsServicing {
    private static let targetCount = 10
    private static let maxContinuationPages = 15

    private let client: YouTubeKitClient
    private let log = AppLog(subsystem: "com.tankxu", category: "ShortsService")

    nonisolated init(client: YouTubeKitClient = .shared) {
        self.client = client
    }

    /// Pulls recommended shorts directly from YouTube's official `reel_watch_sequence` recommendation
    /// engine with user cookies and SAPISIDHASH auth headers.
    func fetchRecommended() async throws -> ShortsFeed {
        log.info("Fetching official recommended shorts via reel_watch_sequence")
        do {
            // 1. Fetch the initial recommendation seed from https://www.youtube.com/shorts
            let (seedVideo, sequenceToken) = try await ReelWatchSequenceResponse.fetchInitialSeed(youtubeModel: client.model)
            log.info("Seed videoId=\(seedVideo?.videoId ?? "none", privacy: .public) sequenceToken len=\(sequenceToken.count, privacy: .public)")

            // 2. Fetch the first batch of official recommended shorts
            let response = try await ReelWatchSequenceResponse.sendThrowingRequest(
                youtubeModel: client.model,
                data: [.continuation: sequenceToken]
            )

            var rawYT: [YTVideo] = []
            if let seedVideo {
                rawYT.append(seedVideo)
            }
            rawYT.append(contentsOf: response.results)

            var rawVideos = rawYT.map { Mappers.video(from: $0, isShort: true) }

            // Deduplicate in case the seed is also in entries
            var seen = Set<String>()
            rawVideos = rawVideos.filter { seen.insert($0.id).inserted }

            // 3. Concurrently enrich missing titles & authors via official oEmbed
            let enriched = await ShortsMetadataEnricher.shared.enrich(rawVideos)
            log.info("Official shorts fetched count=\(enriched.count, privacy: .public) nextToken=\(response.continuationToken != nil, privacy: .public)")

            let nextCursor: ShortsFeedCursor? = response.continuationToken.map(ShortsFeedCursor.sequence)
            return ShortsFeed(shorts: enriched, cursor: nextCursor)
        } catch {
            log.error("Official reel_watch_sequence failed: \(String(describing: error), privacy: .public) — falling back to home shelves")
            return try await fetchRecommendedViaHome()
        }
    }

    func fetchMore(cursor: ShortsFeedCursor) async throws -> ShortsFeed {
        do {
            switch cursor {
            case .sequence(let token):
                log.info("fetchMore via reel_watch_sequence continuation")
                let continuation = try await ReelWatchSequenceResponse.Continuation.sendThrowingRequest(
                    youtubeModel: client.model,
                    data: [.continuation: token]
                )

                let rawVideos = continuation.results.map { Mappers.video(from: $0, isShort: true) }
                let enriched = await ShortsMetadataEnricher.shared.enrich(rawVideos)

                let nextCursor = continuation.continuationToken.map(ShortsFeedCursor.sequence)
                log.info("fetchMore sequence returned \(enriched.count, privacy: .public) shorts, hasNext=\(nextCursor != nil, privacy: .public)")
                return ShortsFeed(shorts: enriched, cursor: nextCursor)

            case .home(let token):
                return try await fetchMoreViaHome(token: token)

            case .search(let token, let queryIndex):
                return try await fetchMoreViaSearch(token: token, queryIndex: queryIndex)
            }
        } catch {
            log.error("fetchMore failed: \(String(describing: error), privacy: .public)")
            throw YouTubeServiceError.network(error)
        }
    }

    // MARK: - Fallback: Home feed shelves

    private func fetchRecommendedViaHome() async throws -> ShortsFeed {
        do {
            let response = try await InclusiveHomeResponse.sendThrowingRequest(
                youtubeModel: client.model,
                data: [:]
            )

            var collector = ShortsCollector()
            collector.add(response.page.videos)
            var cursorToken = response.page.continuationToken
            var pagesFollowed = 0

            while collector.scanned.count < Self.targetCount,
                  pagesFollowed < Self.maxContinuationPages,
                  let token = cursorToken {
                let continuation = try await InclusiveHomeResponse.Continuation.sendThrowingRequest(
                    youtubeModel: client.model,
                    data: [.continuation: token]
                )
                collector.add(continuation.page.videos)
                cursorToken = continuation.page.continuationToken
                pagesFollowed += 1
            }

            guard !collector.scanned.isEmpty else {
                log.notice("Home feed carried no shorts — falling back to language-aware discovery")
                return await fetchPersonalizedDiscoveryShorts(queryIndex: 0)
            }

            let shorts = videos(from: collector.scanned)
            let nextCursor: ShortsFeedCursor = cursorToken.map(ShortsFeedCursor.home) ?? .search(token: "", queryIndex: 0)
            return ShortsFeed(shorts: shorts, cursor: nextCursor)
        } catch {
            log.error("fetchRecommendedViaHome failed: \(String(describing: error), privacy: .public)")
            return await fetchPersonalizedDiscoveryShorts(queryIndex: 0)
        }
    }

    private func fetchMoreViaHome(token: String) async throws -> ShortsFeed {
        var collector = ShortsCollector()
        var cursorToken: String? = token
        var pagesFollowed = 0

        while collector.scanned.count < Self.targetCount,
              pagesFollowed < Self.maxContinuationPages,
              let currentToken = cursorToken {
            let continuation = try await InclusiveHomeResponse.Continuation.sendThrowingRequest(
                youtubeModel: client.model,
                data: [.continuation: currentToken]
            )
            collector.add(continuation.page.videos)
            cursorToken = continuation.page.continuationToken
            pagesFollowed += 1
        }

        let shorts = videos(from: collector.scanned)
        if !shorts.isEmpty {
            let nextCursor: ShortsFeedCursor = cursorToken.map(ShortsFeedCursor.home) ?? .search(token: "", queryIndex: 0)
            return ShortsFeed(shorts: shorts, cursor: nextCursor)
        }
        if let nextToken = cursorToken {
            return ShortsFeed(shorts: [], cursor: .home(nextToken))
        }
        return await fetchPersonalizedDiscoveryShorts(queryIndex: 0)
    }

    // MARK: - Fallback: Language-aware Discovery Search

    private func fetchMoreViaSearch(token: String, queryIndex: Int) async throws -> ShortsFeed {
        if !token.isEmpty {
            var collector = ShortsCollector()
            var cursorToken: String? = token
            var pagesFollowed = 0

            while collector.scanned.count < Self.targetCount,
                  pagesFollowed < Self.maxContinuationPages,
                  let currentToken = cursorToken {
                let continuation = try await InclusiveSearchResponse.Continuation.sendThrowingRequest(
                    youtubeModel: client.model,
                    data: [.continuation: currentToken]
                )
                collector.add(continuation.page.videos)
                cursorToken = continuation.page.continuationToken
                pagesFollowed += 1
            }

            let shorts = videos(from: collector.scanned)
            if !shorts.isEmpty {
                let nextCursor: ShortsFeedCursor
                if let nextToken = cursorToken {
                    nextCursor = .search(token: nextToken, queryIndex: queryIndex)
                } else {
                    nextCursor = .search(token: "", queryIndex: queryIndex + 1)
                }
                return ShortsFeed(shorts: shorts, cursor: nextCursor)
            }
        }
        return await fetchPersonalizedDiscoveryShorts(queryIndex: queryIndex + 1)
    }

    private func fetchPersonalizedDiscoveryShorts(queryIndex: Int = 0) async -> ShortsFeed {
        let queries = await getPersonalizedQueries()
        let index = queryIndex % queries.count
        let query = queries[index]
        log.info("Fetching fallback discovery shorts for query=\(query, privacy: .public) index=\(index, privacy: .public)")

        do {
            let response = try await InclusiveSearchResponse.sendThrowingRequest(
                youtubeModel: client.model,
                data: [.query: query]
            )

            var collector = ShortsCollector()
            collector.add(response.page.videos)
            var cursorToken = response.page.continuationToken
            var pagesFollowed = 0

            while collector.scanned.count < Self.targetCount,
                  pagesFollowed < Self.maxContinuationPages,
                  let token = cursorToken {
                let continuation = try await InclusiveSearchResponse.Continuation.sendThrowingRequest(
                    youtubeModel: client.model,
                    data: [.continuation: token]
                )
                collector.add(continuation.page.videos)
                cursorToken = continuation.page.continuationToken
                pagesFollowed += 1
            }

            let shorts = videos(from: collector.scanned)
            let nextCursor: ShortsFeedCursor
            if let token = cursorToken {
                nextCursor = .search(token: token, queryIndex: index)
            } else {
                nextCursor = .search(token: "", queryIndex: index + 1)
            }
            return ShortsFeed(shorts: shorts, cursor: nextCursor)
        } catch {
            log.error("Personalized shorts query failed for \(query, privacy: .public): \(String(describing: error), privacy: .public)")
            return ShortsFeed(shorts: [], cursor: .search(token: "", queryIndex: index + 1))
        }
    }

    private func getPersonalizedQueries() async -> [String] {
        let recentChannels = await PersistenceWriter.shared.recentWatchedChannelNames(limit: 10)
        var queries: [String] = []
        for channel in recentChannels {
            queries.append("\(channel) #shorts")
        }

        // Never search bare "#shorts" or "#shortsvideo" which defaults to global trending political topics.
        // Instead, use language-appropriate categorical seeds when history is empty.
        if queries.isEmpty {
            queries = [
                "tech shorts",
                "science shorts",
                "nature shorts",
                "cooking shorts",
                "gaming shorts"
            ]
        }
        return queries
    }

    private func videos(from scanned: [RendererScan.ScannedVideo]) -> [Video] {
        scanned.map { Mappers.video(from: $0.video, isShort: $0.isShort) }
    }

    private struct ShortsCollector {
        private(set) var scanned: [RendererScan.ScannedVideo] = []
        private var seenIDs: Set<String> = []

        mutating func add(_ videos: [RendererScan.ScannedVideo]) {
            for entry in videos where entry.isShort {
                if seenIDs.insert(entry.video.videoId).inserted {
                    scanned.append(entry)
                }
            }
        }
    }
}
