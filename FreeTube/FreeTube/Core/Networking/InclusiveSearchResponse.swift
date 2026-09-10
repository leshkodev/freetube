import Foundation

import YouTubeKit

/// Search response decoder that keeps Shorts alongside YouTubeKit's regular search results.
///
/// YouTube currently places Shorts inside `gridShelfViewModel` entries containing
/// `shortsLockupViewModel`. YouTubeKit's `SearchResponse` only decodes video, channel, and
/// playlist renderers, so those shelf entries otherwise disappear before `SearchService` sees
/// them. The recursive renderer walk lives in `RendererScan`, shared with
/// `InclusiveHomeResponse`; it also accepts the older `reelItemRenderer` representation.
nonisolated struct InclusiveSearchResponse: YouTubeResponse {
    static let headersType: HeaderTypes = .search
    static let parametersValidationList: ValidationList = [.query: .existenceValidator]

    let page: RendererScan.Page
    let visitorData: String?

    static func decodeJSON(json: JSON) -> InclusiveSearchResponse {
        let primaryContents = json[
            "contents",
            "twoColumnSearchResultsRenderer",
            "primaryContents",
            "sectionListRenderer",
            "contents"
        ]
        return InclusiveSearchResponse(
            page: RendererScan.page(from: primaryContents),
            visitorData: json["responseContext", "visitorData"].string
        )
    }

    struct Restricted: YouTubeResponse {
        static let headersType: HeaderTypes = .restrictedSearch
        static let parametersValidationList: ValidationList = [.query: .existenceValidator]

        let page: RendererScan.Page

        static func decodeJSON(json: JSON) -> Restricted {
            let primaryContents = json[
                "contents",
                "twoColumnSearchResultsRenderer",
                "primaryContents",
                "sectionListRenderer",
                "contents"
            ]
            return Restricted(page: RendererScan.page(from: primaryContents))
        }
    }

    struct Continuation: YouTubeResponse {
        static let headersType: HeaderTypes = .searchContinuationHeaders
        static let parametersValidationList: ValidationList = [.continuation: .existenceValidator]

        let page: RendererScan.Page

        static func decodeJSON(json: JSON) -> Continuation {
            Continuation(page: RendererScan.page(from: json))
        }
    }
}
