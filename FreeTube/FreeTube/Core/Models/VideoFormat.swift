import Foundation

/// Adapted from YouTubeKit's `DownloadFormat`. Service layer translates the YouTubeKit type into this.
struct VideoFormat: Identifiable, Hashable, Sendable {
    let id: String
    let url: URL?
    let mimeType: String
    let codec: String?
    let height: Int?
    let width: Int?
    let bitrate: Int?
    let audioSampleRate: Int?
    /// nil identifies the video's original audio. YouTubeKit only attaches locale metadata to
    /// alternate and auto-dubbed tracks.
    let audioLocaleID: String?
    let isDefaultAudio: Bool?
    let isAutoDubbed: Bool?
    let isVideoOnly: Bool
    let isAudioOnly: Bool
    let containsBothTracks: Bool
}
