import Foundation
import YouTubeKit

/// Represents YouTube's official recommendation feed for Shorts, powered by InnerTube's
/// `/reel/reel_watch_sequence` endpoint.
///
/// Designed cleanly to conform with `YouTubeKit`'s `ContinuableResponse` and `ResponseContinuation`
/// architectures so it can be upstreamed directly to `github.com/b5i/YouTubeKit`.
public struct ReelWatchSequenceResponse: ContinuableResponse, Sendable {
    public typealias ResultsType = YTVideo

    public static let headersTypeIdentifier = "reelWatchSequence"
    public static let continuationHeadersTypeIdentifier = "reelWatchSequenceContinuation"

    public static let headersType: HeaderTypes = .customHeaders(headersTypeIdentifier)
    public static let parametersValidationList: ValidationList = [.continuation: .existenceValidator]

    public var continuationToken: String?
    public var visitorData: String?
    public var results: [YTVideo] = []

    public init(results: [YTVideo] = [], continuationToken: String? = nil, visitorData: String? = nil) {
        self.results = results
        self.continuationToken = continuationToken
        self.visitorData = visitorData
    }

    public static func decodeJSON(json: JSON) -> ReelWatchSequenceResponse {
        var toReturn = ReelWatchSequenceResponse()
        toReturn.visitorData = json["responseContext", "visitorData"].string
        toReturn.continuationToken = json["continuationEndpoint", "continuationCommand", "token"].string

        let entries = json["entries"].arrayValue
        for entry in entries {
            let rwe = entry["command", "reelWatchEndpoint"]
            guard let videoId = rwe["videoId"].string, !videoId.isEmpty else { continue }

            var video = YTVideo(videoId: videoId)

            // Parse thumbnails
            YTThumbnail.appendThumbnails(json: rwe["thumbnail"], thumbnailList: &video.thumbnails)

            // If this entry includes unserializedPrefetchData (like Entry 0), extract rich metadata directly
            let prefetch = rwe["unserializedPrefetchData", "reelItemWatchResponse"]
            if prefetch.exists() {
                extractPrefetchMetadata(prefetch: prefetch, into: &video)
            }

            toReturn.results.append(video)
        }

        return toReturn
    }

    private static func extractPrefetchMetadata(prefetch: JSON, into video: inout YTVideo) {
        // Title & channel from structured description header
        for panel in prefetch["engagementPanels"].arrayValue {
            let vdhr = panel["engagementPanelSectionListRenderer", "content", "structuredDescriptionContentRenderer", "items", 0, "videoDescriptionHeaderRenderer"]
            if vdhr.exists() {
                if let title = vdhr["title", "runs", 0, "text"].string {
                    video.title = title
                }
                if let channelName = vdhr["channel", "simpleText"].string {
                    let channelId = vdhr["channelNavigationEndpoint", "browseEndpoint", "browseId"].string ?? ""
                    video.channel = YTLittleChannelInfos(channelId: channelId, name: channelName)
                    YTThumbnail.appendThumbnails(json: vdhr["channelThumbnail"], thumbnailList: &video.channel!.thumbnails)
                }
                break
            }
        }

        // Fallback: title from accessibility label
        if video.title == nil || video.title?.isEmpty == true {
            let label = prefetch["overlay", "reelPlayerOverlayRenderer", "reelPlayerHeaderSupportedRenderers", "reelPlayerHeaderRenderer", "accessibility", "accessibilityData", "label"].string
            if let label, !label.isEmpty {
                video.title = label
            }
        }

        // Fallback: channel from reelChannelBarViewModel
        if video.channel == nil {
            let channelBar = prefetch["overlay", "reelPlayerOverlayRenderer", "playerOverlay", "reelPlayerOverlayViewModel", "metapanel", "reelMetapanelViewModel", "metadataItems", 0, "reelChannelBarViewModel"]
            if let channelName = channelBar["channelName", "content"].string {
                let channelId = channelBar["channelName", "commandRuns", 0, "onTap", "innertubeCommand", "browseEndpoint", "browseId"].string ?? ""
                video.channel = YTLittleChannelInfos(channelId: channelId, name: channelName)
            }
        }

        // Duration from playerResponse
        if let lengthStr = prefetch["playerResponse", "videoDetails", "lengthSeconds"].string {
            video.timeLength = lengthStr
        } else if let lengthInt = prefetch["playerResponse", "videoDetails", "lengthSeconds"].int {
            video.timeLength = "\(lengthInt)"
        } else if let approxMs = prefetch["playerResponse", "streamingData", "formats", 0, "approxDurationMs"].string,
                  let ms = Int(approxMs) {
            video.timeLength = "\(ms / 1000)"
        }
    }

    public struct Continuation: ResponseContinuation, Sendable {
        public typealias ResultsType = YTVideo

        public static let headersType: HeaderTypes = .customHeaders(continuationHeadersTypeIdentifier)
        public static let parametersValidationList: ValidationList = [.continuation: .existenceValidator]

        public var continuationToken: String?
        public var results: [YTVideo] = []

        public init(results: [YTVideo] = [], continuationToken: String? = nil) {
            self.results = results
            self.continuationToken = continuationToken
        }

        public static func decodeJSON(json: JSON) -> Continuation {
            let base = ReelWatchSequenceResponse.decodeJSON(json: json)
            return Continuation(results: base.results, continuationToken: base.continuationToken)
        }
    }

    // MARK: - Headers & Registration

    /// Registers the custom headers on the given `YouTubeModel` so that InnerTube dispatches
    /// requests for `.customHeaders("reelWatchSequence")` and its continuation correctly.
    public static func installHeaders(on model: YouTubeModel) {
        model.customHeadersFunctions[headersTypeIdentifier] = { [weak model] in
            makeHeaders(youtubeModel: model)
        }
        model.customHeadersFunctions[continuationHeadersTypeIdentifier] = { [weak model] in
            makeHeaders(youtubeModel: model)
        }
    }

    public static func makeHeaders(youtubeModel: YouTubeModel?) -> HeadersList {
        let locale = youtubeModel?.selectedLocale ?? Locale.preferredLanguages.first ?? "zh-CN"
        let hl = youtubeModel?.selectedLocaleLanguageCode ?? "zh"
        let gl = (youtubeModel?.selectedLocaleCountryCode ?? "US").uppercased()

        return HeadersList(
            url: URL(string: "https://www.youtube.com/youtubei/v1/reel/reel_watch_sequence")!,
            method: .POST,
            headers: [
                .init(name: "Accept", content: "*/*"),
                .init(name: "Accept-Encoding", content: "gzip, deflate, br"),
                .init(name: "Host", content: "www.youtube.com"),
                .init(name: "User-Agent", content: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.2 Safari/605.1.15"),
                .init(name: "Accept-Language", content: "\(locale);q=0.9"),
                .init(name: "Origin", content: "https://www.youtube.com/"),
                .init(name: "Referer", content: "https://www.youtube.com/"),
                .init(name: "Connection", content: "keep-alive"),
                .init(name: "Content-Type", content: "application/json"),
                .init(name: "X-Origin", content: "https://www.youtube.com")
            ],
            addQueryAfterParts: [
                .init(index: 0, encode: false, content: .continuation)
            ],
            httpBody: [
                "{\"context\":{\"client\":{\"hl\":\"\(hl)\",\"gl\":\"\(gl)\",\"userAgent\":\"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.2 Safari/605.1.15,gzip(gfe)\",\"clientName\":\"WEB\",\"clientVersion\":\"2.20260907.06.00\",\"osName\":\"Macintosh\",\"osVersion\":\"10_15_7\",\"platform\":\"DESKTOP\",\"clientFormFactor\":\"UNKNOWN_FORM_FACTOR\",\"userInterfaceTheme\":\"USER_INTERFACE_THEME_DARK\",\"timeZone\":\"Europe/Zurich\",\"browserName\":\"Safari\",\"browserVersion\":\"16.2\",\"utcOffsetMinutes\":60}},\"sequenceParams\":\"",
                "\"}"
            ],
            parameters: [
                .init(name: "prettyPrint", content: "false")
            ]
        )
    }

    // MARK: - Initial Seed Fetcher

    /// Fetches the initial seed video and `sequenceContinuation` token by requesting `https://www.youtube.com/shorts`
    /// carrying the user's authentication cookies and SAPISIDHASH headers.
    public static func fetchInitialSeed(youtubeModel: YouTubeModel) async throws -> (firstVideo: YTVideo?, sequenceToken: String) {
        let url = URL(string: "https://www.youtube.com/shorts")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.2 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        request.setValue("\(youtubeModel.selectedLocale);q=0.9", forHTTPHeaderField: "Accept-Language")

        if !youtubeModel.cookies.isEmpty {
            request.setValue(youtubeModel.cookies, forHTTPHeaderField: "Cookie")
            if let hash = youtubeModel.generateSAPISIDHASHForCookies(youtubeModel.cookies) {
                request.setValue("SAPISIDHASH \(hash)", forHTTPHeaderField: "Authorization")
            }
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200...299).contains(httpResponse.statusCode) else {
            throw URLError(.badServerResponse)
        }

        guard let html = String(data: data, encoding: .utf8) else {
            throw URLError(.cannotDecodeRawData)
        }

        // Extract ytInitialData
        guard let pattern = try? NSRegularExpression(pattern: "ytInitialData\\s*=\\s*(\\{.+?\\});\\s*<\\/script>", options: []),
              let match = pattern.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let jsonRange = Range(match.range(at: 1), in: html) else {
            throw URLError(.cannotParseResponse)
        }

        let jsonString = String(html[jsonRange])
        guard let jsonData = jsonString.data(using: .utf8),
              let json = try? JSON(data: jsonData) else {
            throw URLError(.cannotParseResponse)
        }

        guard let sequenceToken = json["sequenceContinuation"].string, !sequenceToken.isEmpty else {
            throw URLError(.cannotParseResponse)
        }

        var firstVideo: YTVideo? = nil
        let firstRwe = json["replacementEndpoint", "reelWatchEndpoint"]
        if let videoId = firstRwe["videoId"].string, !videoId.isEmpty {
            var v = YTVideo(videoId: videoId)
            YTThumbnail.appendThumbnails(json: firstRwe["thumbnail"], thumbnailList: &v.thumbnails)
            firstVideo = v
        }

        return (firstVideo, sequenceToken)
    }
}
