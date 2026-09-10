import Foundation
import OSLog
import Kingfisher

/// Stored payload for cached Home videos feed.
struct CachedVideosPayload: Codable {
    let sections: [HomeFeedSection]
    let continuationToken: String?
}

/// Stored payload for cached Shorts feed.
struct CachedShortsPayload: Codable {
    let shorts: [Video]
    let cursor: ShortsFeedCursor?
}

/// Manages disk caching for Home videos and Shorts feeds (up to 50 items each)
/// including persistent JSON storage and thumbnail prefetching / purge via Kingfisher.
@MainActor
final class FeedCacheManager {
    static let shared = FeedCacheManager()

    private let maxCacheCount = 50
    private let log = AppLog(subsystem: "com.tankxu", category: "FeedCacheManager")

    private var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("FeedCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var videosCacheURL: URL {
        cacheDirectory.appendingPathComponent("videos_cache.json")
    }

    private var shortsCacheURL: URL {
        cacheDirectory.appendingPathComponent("shorts_cache.json")
    }

    private var currentPrefetcher: ImagePrefetcher?

    private init() {}

    // MARK: - Videos Feed Cache

    /// Load cached video payload from disk.
    func loadCachedVideos() -> CachedVideosPayload? {
        guard FileManager.default.fileExists(atPath: videosCacheURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: videosCacheURL)
            let payload = try JSONDecoder().decode(CachedVideosPayload.self, from: data)
            let count = payload.sections.flatMap { $0.videos }.count
            log.info("Loaded \(count, privacy: .public) cached videos")
            return payload
        } catch {
            log.error("Failed to load cached videos: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Save video sections up to 50 videos total, and prefetch thumbnails.
    func saveVideos(_ sections: [HomeFeedSection], continuationToken: String?) {
        var trimmedSections: [HomeFeedSection] = []
        var totalCount = 0

        for section in sections {
            let remainingSlots = maxCacheCount - totalCount
            guard remainingSlots > 0 else { break }

            if section.videos.count <= remainingSlots {
                trimmedSections.append(section)
                totalCount += section.videos.count
            } else {
                let slicedVideos = Array(section.videos.prefix(remainingSlots))
                trimmedSections.append(HomeFeedSection(id: section.id, title: section.title, videos: slicedVideos))
                totalCount += slicedVideos.count
            }
        }

        let payload = CachedVideosPayload(sections: trimmedSections, continuationToken: continuationToken)
        do {
            let data = try JSONEncoder().encode(payload)
            try data.write(to: videosCacheURL, options: .atomic)
            log.info("Saved \(totalCount, privacy: .public) videos to disk cache")
            prefetchThumbnails(for: trimmedSections.flatMap(\.videos))
        } catch {
            log.error("Failed to save videos cache: \(String(describing: error), privacy: .public)")
        }
    }

    /// Appends newly loaded sections to cache if total cached videos < 50.
    func appendVideos(_ newSections: [HomeFeedSection], continuationToken: String?) {
        guard let existingPayload = loadCachedVideos() else {
            saveVideos(newSections, continuationToken: continuationToken)
            return
        }

        let currentCount = existingPayload.sections.flatMap(\.videos).count
        guard currentCount < maxCacheCount else {
            // Cache already has 50 items. Update continuationToken only.
            let updated = CachedVideosPayload(sections: existingPayload.sections, continuationToken: continuationToken)
            if let data = try? JSONEncoder().encode(updated) {
                try? data.write(to: videosCacheURL, options: .atomic)
            }
            return
        }

        var combined = existingPayload.sections
        var seenIDs = Set(existingPayload.sections.flatMap(\.videos).map(\.id))
        var newAppendedVideos: [Video] = []

        for section in newSections {
            let freshVideos = section.videos.filter { seenIDs.insert($0.id).inserted }
            guard !freshVideos.isEmpty else { continue }

            let remainingSlots = maxCacheCount - (combined.flatMap(\.videos).count)
            guard remainingSlots > 0 else { break }

            let toAdd = Array(freshVideos.prefix(remainingSlots))
            combined.append(HomeFeedSection(id: section.id, title: section.title, videos: toAdd))
            newAppendedVideos.append(contentsOf: toAdd)
        }

        let payload = CachedVideosPayload(sections: combined, continuationToken: continuationToken)
        do {
            let data = try JSONEncoder().encode(payload)
            try data.write(to: videosCacheURL, options: .atomic)
            if !newAppendedVideos.isEmpty {
                let total = combined.flatMap { $0.videos }.count
                log.info("Appended \(newAppendedVideos.count, privacy: .public) videos to disk cache (total \(total, privacy: .public))")
                prefetchThumbnails(for: newAppendedVideos)
            }
        } catch {
            log.error("Failed to append to videos cache: \(String(describing: error), privacy: .public)")
        }
    }

    /// Clears cached videos JSON and deletes their thumbnail image caches from disk and memory.
    func clearVideosCache() {
        let oldThumbnails = (loadCachedVideos()?.sections ?? []).flatMap { $0.videos }.compactMap(\.thumbnailURL)

        try? FileManager.default.removeItem(at: videosCacheURL)
        purgeThumbnails(oldThumbnails)
        log.info("Cleared videos cache and purged \(oldThumbnails.count, privacy: .public) thumbnails")
    }

    // MARK: - Shorts Feed Cache

    /// Load cached shorts payload from disk.
    func loadCachedShorts() -> CachedShortsPayload? {
        guard FileManager.default.fileExists(atPath: shortsCacheURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: shortsCacheURL)
            let payload = try JSONDecoder().decode(CachedShortsPayload.self, from: data)
            log.info("Loaded \(payload.shorts.count, privacy: .public) cached shorts")
            return payload
        } catch {
            log.error("Failed to load cached shorts: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Save shorts up to 50 items total, and prefetch thumbnails.
    func saveShorts(_ shorts: [Video], cursor: ShortsFeedCursor?) {
        let trimmed = Array(shorts.prefix(maxCacheCount))
        let payload = CachedShortsPayload(shorts: trimmed, cursor: cursor)
        do {
            let data = try JSONEncoder().encode(payload)
            try data.write(to: shortsCacheURL, options: .atomic)
            log.info("Saved \(trimmed.count, privacy: .public) shorts to disk cache")
            prefetchThumbnails(for: trimmed)
        } catch {
            log.error("Failed to save shorts cache: \(String(describing: error), privacy: .public)")
        }
    }

    /// Appends newly loaded shorts to cache if total cached shorts < 50.
    func appendShorts(_ newShorts: [Video], cursor: ShortsFeedCursor?) {
        guard let existingPayload = loadCachedShorts() else {
            saveShorts(newShorts, cursor: cursor)
            return
        }

        guard existingPayload.shorts.count < maxCacheCount else {
            // Already has 50 items. Update cursor only.
            let updated = CachedShortsPayload(shorts: existingPayload.shorts, cursor: cursor)
            if let data = try? JSONEncoder().encode(updated) {
                try? data.write(to: shortsCacheURL, options: .atomic)
            }
            return
        }

        var seenIDs = Set(existingPayload.shorts.map(\.id))
        let fresh = newShorts.filter { seenIDs.insert($0.id).inserted }
        guard !fresh.isEmpty else { return }

        let remainingSlots = maxCacheCount - existingPayload.shorts.count
        let toAdd = Array(fresh.prefix(remainingSlots))
        let combined = existingPayload.shorts + toAdd

        let payload = CachedShortsPayload(shorts: combined, cursor: cursor)
        do {
            let data = try JSONEncoder().encode(payload)
            try data.write(to: shortsCacheURL, options: .atomic)
            log.info("Appended \(toAdd.count, privacy: .public) shorts to disk cache (total \(combined.count, privacy: .public))")
            prefetchThumbnails(for: toAdd)
        } catch {
            log.error("Failed to append to shorts cache: \(String(describing: error), privacy: .public)")
        }
    }

    /// Clears cached shorts JSON and deletes their thumbnail image caches from disk and memory.
    func clearShortsCache() {
        let oldThumbnails = (loadCachedShorts()?.shorts ?? []).compactMap(\.thumbnailURL)

        try? FileManager.default.removeItem(at: shortsCacheURL)
        purgeThumbnails(oldThumbnails)
        log.info("Cleared shorts cache and purged \(oldThumbnails.count, privacy: .public) thumbnails")
    }

    // MARK: - Image Prefetching and Purging

    private func prefetchThumbnails(for videos: [Video]) {
        let urls = videos.compactMap(\.thumbnailURL)
        guard !urls.isEmpty else { return }

        let prefetcher = ImagePrefetcher(urls: urls)
        prefetcher.start()
        currentPrefetcher = prefetcher
    }

    private func purgeThumbnails(_ urls: [URL]) {
        for url in urls {
            ImageCache.default.removeImage(forKey: url.cacheKey)
        }
    }
}
