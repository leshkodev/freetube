import Foundation

/// Where the next page of a shorts feed comes from. The token alone is ambiguous — the home
/// browse and the search endpoint take different continuation headers — so the source travels
/// with it.
enum ShortsFeedCursor: Sendable, Hashable, Codable {
    case sequence(String)
    case home(String)
    case search(token: String, queryIndex: Int)
}

/// One page of the Shorts tab: the shorts themselves plus the cursor that continues them, nil
/// when the feed has no further pages.
struct ShortsFeed: Sendable {
    let shorts: [Video]
    let cursor: ShortsFeedCursor?
}
