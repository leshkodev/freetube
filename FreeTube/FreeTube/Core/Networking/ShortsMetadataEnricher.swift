import Foundation
import OSLog

/// Concurrently enriches Short video metadata (title, author, duration) using YouTube's official
/// lightweight player endpoint, with fallback to oEmbed.
///
/// InnerTube's `/reel/reel_watch_sequence` returns stream URLs only for the head of the sequence,
/// omitting durations and titles for subsequent entries. This enricher fills in titles, authors,
/// and video lengths concurrently so the grid UI renders duration badges and clean titles.
final class ShortsMetadataEnricher: Sendable {
    static let shared = ShortsMetadataEnricher()

    private actor Cache {
        private var storage: [String: (title: String, author: String, duration: TimeInterval?)] = [:]

        func get(_ id: String) -> (title: String, author: String, duration: TimeInterval?)? {
            storage[id]
        }

        func set(_ id: String, title: String, author: String, duration: TimeInterval?) {
            storage[id] = (title, author, duration)
        }
    }

    private let cache = Cache()
    private let log = AppLog(subsystem: "com.tankxu", category: "ShortsMetadataEnricher")

    private init() {}

    /// Enriches a batch of videos concurrently, returning the updated list in original order.
    func enrich(_ videos: [Video]) async -> [Video] {
        await withTaskGroup(of: (index: Int, video: Video).self) { group in
            for (index, video) in videos.enumerated() {
                group.addTask {
                    let enriched = await self.enrichSingle(video)
                    return (index, enriched)
                }
            }

            var results: [(index: Int, video: Video)] = []
            for await item in group {
                results.append(item)
            }

            results.sort { $0.index < $1.index }
            return results.map(\.video)
        }
    }

    private func enrichSingle(_ video: Video) async -> Video {
        let hasValidTitle = !video.title.isEmpty && !video.title.hasPrefix("Short ")
        let hasValidChannel = !video.channelName.isEmpty
        let hasValidDuration = video.duration != nil && (video.duration ?? 0) > 0

        // If all metadata is already complete, skip network
        if hasValidTitle && hasValidChannel && hasValidDuration {
            return video
        }

        // Check in-memory cache
        if let cached = await cache.get(video.id) {
            return videoWith(
                video,
                title: cached.title,
                author: cached.author,
                duration: cached.duration ?? video.duration
            )
        }

        // 1. Try YouTube's fast player endpoint for title, author, and lengthSeconds
        if let playerMeta = await fetchPlayerDetails(videoID: video.id) {
            let finalTitle = !playerMeta.title.isEmpty ? playerMeta.title : video.title
            let finalAuthor = !playerMeta.author.isEmpty ? playerMeta.author : video.channelName
            let finalDuration = playerMeta.duration ?? video.duration

            await cache.set(video.id, title: finalTitle, author: finalAuthor, duration: finalDuration)
            return videoWith(video, title: finalTitle, author: finalAuthor, duration: finalDuration)
        }

        // 2. Fallback to oEmbed for title and author if player API was blocked
        let oembedMeta = await fetchOEmbed(videoID: video.id)
        let finalTitle = oembedMeta?.title ?? video.title
        let finalAuthor = oembedMeta?.author ?? video.channelName
        await cache.set(video.id, title: finalTitle, author: finalAuthor, duration: video.duration)
        return videoWith(video, title: finalTitle, author: finalAuthor, duration: video.duration)
    }

    private func fetchPlayerDetails(videoID: String) async -> (title: String, author: String, duration: TimeInterval?)? {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/player") else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 4.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")

        let body: [String: Any] = [
            "context": [
                "client": [
                    "hl": "zh-CN",
                    "gl": "US",
                    "clientName": "WEB",
                    "clientVersion": "2.20260907.06.00"
                ]
            ],
            "videoId": videoID
        ]

        guard let httpBody = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        request.httpBody = httpBody

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                return nil
            }

            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let videoDetails = json["videoDetails"] as? [String: Any] else {
                return nil
            }

            let title = videoDetails["title"] as? String ?? ""
            let author = videoDetails["author"] as? String ?? ""
            let lengthStr = videoDetails["lengthSeconds"] as? String
            let duration = lengthStr.flatMap(Double.init)

            return (title: title, author: author, duration: duration)
        } catch {
            return nil
        }
    }

    private func fetchOEmbed(videoID: String) async -> (title: String, author: String)? {
        guard let url = URL(string: "https://www.youtube.com/oembed?url=https://www.youtube.com/watch?v=\(videoID)&format=json") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 3.0
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
                return nil
            }

            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }

            let title = json["title"] as? String ?? ""
            let author = json["author_name"] as? String ?? ""
            return (title: title, author: author)
        } catch {
            return nil
        }
    }

    private func videoWith(_ video: Video, title: String, author: String, duration: TimeInterval? = nil) -> Video {
        Video(
            id: video.id,
            title: title.isEmpty ? video.title : title,
            channelID: video.channelID,
            channelName: author.isEmpty ? video.channelName : author,
            channelThumbnailURL: video.channelThumbnailURL,
            thumbnailURL: video.thumbnailURL,
            duration: duration ?? video.duration,
            viewCount: video.viewCount,
            publishedAt: video.publishedAt,
            publishedRelative: video.publishedRelative,
            descriptionSnippet: video.descriptionSnippet,
            isLive: video.isLive,
            isShort: true
        )
    }
}
