import Foundation
import OSLog
import YouTubeKit

struct SearchResult: Sendable {
    let videos: [Video]
    let channels: [Channel]
    let playlists: [Playlist]
    let continuationToken: String?
}

protocol SearchServicing: Sendable {
    func search(query: String, restricted: Bool) async throws -> SearchResult
    func fetchMore(continuation: String) async throws -> SearchResult
    func autocomplete(query: String) async throws -> [SearchSuggestion]
}

/// Wraps `SearchResponse` (+Continuation, +Restricted) and `AutoCompletionResponse`.
final class SearchService: SearchServicing {
    private let client: YouTubeKitClient
    private let log = AppLog(subsystem: "com.tankxu", category: "SearchService")

    nonisolated init(client: YouTubeKitClient = .shared) {
        self.client = client
    }

    func search(query: String, restricted: Bool) async throws -> SearchResult {
        log.info("Search query=\(query, privacy: .public) restricted=\(restricted, privacy: .public)")
        do {
            if restricted {
                let response = try await InclusiveSearchResponse.Restricted.sendThrowingRequest(
                    youtubeModel: client.model,
                    data: [.query: query]
                )
                return mapResults(response.page)
            } else {
                let response = try await InclusiveSearchResponse.sendThrowingRequest(
                    youtubeModel: client.model,
                    data: [.query: query]
                )
                return mapResults(response.page)
            }
        } catch {
            throw YouTubeServiceError.network(error)
        }
    }

    func fetchMore(continuation: String) async throws -> SearchResult {
        do {
            let response = try await InclusiveSearchResponse.Continuation.sendThrowingRequest(
                youtubeModel: client.model,
                data: [.continuation: continuation]
            )
            return mapResults(response.page)
        } catch {
            throw YouTubeServiceError.network(error)
        }
    }

    func autocomplete(query: String) async throws -> [SearchSuggestion] {
        do {
            let response = try await AutoCompletionResponse.sendThrowingRequest(
                youtubeModel: client.model,
                data: [.query: query]
            )
            return response.autoCompletionEntries.map { SearchSuggestion(text: $0) }
        } catch {
            throw YouTubeServiceError.network(error)
        }
    }

    private func mapResults(_ page: RendererScan.Page) -> SearchResult {
        let shortsCount = page.videos.lazy.filter(\.isShort).count
        log.info("Search decoded videos=\(page.videos.count, privacy: .public) shorts=\(shortsCount, privacy: .public) channels=\(page.channels.count, privacy: .public) playlists=\(page.playlists.count, privacy: .public)")
        return SearchResult(
            videos: page.videos.map { Mappers.video(from: $0.video, isShort: $0.isShort) },
            channels: page.channels.map { Mappers.channel(from: $0) },
            playlists: page.playlists.map { Mappers.playlist(from: $0) },
            continuationToken: page.continuationToken
        )
    }
}
