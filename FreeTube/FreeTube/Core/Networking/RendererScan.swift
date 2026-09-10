import Foundation

import YouTubeKit

/// Recursive walk over an InnerTube response subtree, collecting every video, channel, and
/// playlist renderer it encounters plus the first continuation token.
///
/// Path-precise decoding is the wrong tool for these responses. YouTube keeps moving the same
/// renderers between shelf shapes — `richGridRenderer`, `richShelfRenderer`, `gridShelfViewModel`,
/// `sectionListRenderer` — and the two callers (`InclusiveSearchResponse` and
/// `InclusiveHomeResponse`) receive different envelopes wrapped around one shared renderer
/// vocabulary. Scanning for the renderer keys themselves survives both envelopes and survives
/// YouTube reshuffling the shelves above them.
nonisolated enum RendererScan {
    struct Page: Sendable {
        let videos: [ScannedVideo]
        let channels: [YTChannel]
        let playlists: [YTPlaylist]
        let continuationToken: String?
    }

    struct ScannedVideo: Sendable {
        let video: YTVideo
        let isShort: Bool
    }

    static func page(from json: JSON) -> Page {
        var accumulator = Accumulator()
        accumulator.visit(json)
        return Page(
            videos: accumulator.videos,
            channels: accumulator.channels,
            playlists: accumulator.playlists,
            continuationToken: accumulator.continuationToken
        )
    }

    private struct Accumulator {
        var videos: [ScannedVideo] = []
        var channels: [YTChannel] = []
        var playlists: [YTPlaylist] = []
        var continuationToken: String?

        private var videoIndexesByID: [String: Int] = [:]
        private var channelIDs: Set<String> = []
        private var playlistIDs: Set<String> = []

        mutating func visit(_ json: JSON) {
            if let token = json[
                "continuationItemRenderer",
                "continuationEndpoint",
                "continuationCommand",
                "token"
            ].string {
                continuationToken = continuationToken ?? token
                return
            }

            let videoRenderer = json["videoRenderer"]
            if videoRenderer.dictionary != nil {
                if let video = YTVideo.decodeJSON(json: videoRenderer) {
                    let url = videoRenderer[
                        "navigationEndpoint",
                        "commandMetadata",
                        "webCommandMetadata",
                        "url"
                    ].string
                    let isShort = url?.hasPrefix("/shorts/") == true
                        || videoRenderer["navigationEndpoint", "reelWatchEndpoint", "videoId"].string != nil
                    append(video, isShort: isShort)
                }
                return
            }

            let channelRenderer = json["channelRenderer"]
            if channelRenderer.dictionary != nil {
                if let channel = YTChannel.decodeJSON(json: channelRenderer),
                   channelIDs.insert(channel.channelId).inserted {
                    channels.append(channel)
                }
                return
            }

            let playlistRenderer = json["playlistRenderer"]
            if playlistRenderer.dictionary != nil {
                if let playlist = YTPlaylist.decodeJSON(json: playlistRenderer),
                   playlistIDs.insert(playlist.playlistId).inserted {
                    playlists.append(playlist)
                }
                return
            }

            let shortLockup = json["shortsLockupViewModel"]
            if shortLockup.dictionary != nil {
                if let video = YTVideo.decodeShortFromLockupJSON(json: shortLockup) {
                    append(video, isShort: true)
                }
                return
            }

            let reelItem = json["reelItemRenderer"]
            if reelItem.dictionary != nil {
                if let video = YTVideo.decodeShortFromJSON(json: reelItem) {
                    append(video, isShort: true)
                }
                return
            }

            let lockup = json["lockupViewModel"]
            if lockup.dictionary != nil {
                if let video = YTVideo.decodeLockupJSON(json: lockup) {
                    append(video, isShort: false)
                } else if let playlist = YTPlaylist.decodeLockupJSON(json: lockup),
                          playlistIDs.insert(playlist.playlistId).inserted {
                    playlists.append(playlist)
                }
                return
            }

            if let array = json.array {
                for element in array {
                    visit(element)
                }
            } else if let dictionary = json.dictionary {
                for value in dictionary.values {
                    visit(value)
                }
            }
        }

        private mutating func append(_ video: YTVideo, isShort: Bool) {
            if let index = videoIndexesByID[video.videoId] {
                if isShort && !videos[index].isShort {
                    videos[index] = ScannedVideo(video: video, isShort: true)
                }
                return
            }

            videoIndexesByID[video.videoId] = videos.count
            videos.append(ScannedVideo(video: video, isShort: isShort))
        }
    }
}
