import Foundation

import YouTubeKit

/// Home feed decoder that keeps the Shorts shelves YouTubeKit drops.
///
/// YouTubeKit's `HomeScreenResponse` only decodes `richItemRenderer > content > videoRenderer` and
/// `lockupViewModel`, so it silently discards the shorts shelves
/// (`richSectionRenderer > content > richShelfRenderer > contents[] > richItemRenderer > content >
/// shortsLockupViewModel`) that the Shorts tab needs. Handing whole subtrees to `RendererScan`
/// picks those up without committing to a shelf path YouTube is free to change.
nonisolated struct InclusiveHomeResponse: YouTubeResponse {
    static let headersType: HeaderTypes = .home
    static let parametersValidationList: ValidationList = [:]

    let page: RendererScan.Page
    let visitorData: String?

    static func decodeJSON(json: JSON) -> InclusiveHomeResponse {
        let tabs = json["contents", "twoColumnBrowseResultsRenderer", "tabs"].array ?? []
        let selectedTab = tabs.first { $0["tabRenderer", "selected"].bool ?? false }
        return InclusiveHomeResponse(
            page: RendererScan.page(from: selectedTab?["tabRenderer", "content"] ?? JSON.null),
            visitorData: json["responseContext", "visitorData"].string
        )
    }

    struct Continuation: YouTubeResponse {
        static let headersType: HeaderTypes = .homeVideosContinuationHeader
        /// YouTubeKit's own `HomeScreenResponse.Continuation` also demands `.visitorData` here, but
        /// `YouTubeModel` injects it into the request data before validating (YouTubeModel.swift:121),
        /// so omitting it keeps the call site identical to the one `HomeService.fetchMore` uses.
        static let parametersValidationList: ValidationList = [.continuation: .existenceValidator]

        let page: RendererScan.Page

        static func decodeJSON(json: JSON) -> Continuation {
            Continuation(page: RendererScan.page(from: json["onResponseReceivedActions"]))
        }
    }
}
