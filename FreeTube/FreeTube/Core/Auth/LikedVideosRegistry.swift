import Foundation
import Observation
import OSLog

/// Local registry for video like state.
///
/// Mirrors `SubscriptionRegistry` to provide instant optimistic UI updates and local persistence
/// for like/unlike state across app sessions and views.
@available(iOS 17.0, *)
@Observable
@MainActor
final class LikedVideosRegistry {
    static let shared = LikedVideosRegistry()

    nonisolated fileprivate static let likedKey = "com.tankxu.likedVideos"
    nonisolated fileprivate static let unlikedKey = "com.tankxu.unlikedVideos"

    private(set) var likedIDs: Set<String> = []
    private(set) var unlikedIDs: Set<String> = []
    private let log = AppLog(subsystem: "com.tankxu", category: "LikedVideosRegistry")

    private init() {
        load()
    }

    func isLiked(videoID: String, serverLiked: Bool = false) -> Bool {
        if unlikedIDs.contains(videoID) {
            return false
        }
        if likedIDs.contains(videoID) {
            return true
        }
        return serverLiked
    }

    func like(_ videoID: String) {
        guard !videoID.isEmpty else { return }
        unlikedIDs.remove(videoID)
        likedIDs.insert(videoID)
        persist()
        log.info("[liked-reg] like \(videoID, privacy: .public)")
    }

    func unlike(_ videoID: String) {
        guard !videoID.isEmpty else { return }
        likedIDs.remove(videoID)
        unlikedIDs.insert(videoID)
        persist()
        log.info("[liked-reg] unlike \(videoID, privacy: .public)")
    }

    func clear() {
        likedIDs.removeAll()
        unlikedIDs.removeAll()
        UserDefaults.standard.removeObject(forKey: Self.likedKey)
        UserDefaults.standard.removeObject(forKey: Self.unlikedKey)
        log.info("[liked-reg] cleared")
    }

    private func load() {
        if let data = UserDefaults.standard.data(forKey: Self.likedKey),
           let array = try? JSONDecoder().decode([String].self, from: data) {
            likedIDs = Set(array)
        }
        if let data = UserDefaults.standard.data(forKey: Self.unlikedKey),
           let array = try? JSONDecoder().decode([String].self, from: data) {
            unlikedIDs = Set(array)
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(Array(likedIDs)) {
            UserDefaults.standard.set(data, forKey: Self.likedKey)
        }
        if let data = try? JSONEncoder().encode(Array(unlikedIDs)) {
            UserDefaults.standard.set(data, forKey: Self.unlikedKey)
        }
    }
}
