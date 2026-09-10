import Foundation
import OSLog
import YouTubeKit

protocol CommentServicing: Sendable {
    func fetchComments(videoID: String, continuation: String?) async throws -> CommentThread
    func fetchReplies(continuation: String) async throws -> CommentThread

    func create(videoID: String, text: String) async throws -> Comment
    func edit(commentID: String, text: String) async throws -> Comment
    func delete(commentID: String) async throws

    func reply(commentID: String, text: String) async throws -> Comment
    func editReply(replyID: String, text: String) async throws -> Comment

    func like(commentID: String) async throws
    func dislike(commentID: String) async throws
    func removeLike(commentID: String) async throws
    func removeDislike(commentID: String) async throws

    func translate(commentID: String, targetLanguage: String) async throws -> String
}

/// Wraps the comment family:
/// `CreateCommentResponse`, `EditCommentResponse`, `DeleteCommentResponse`,
/// `ReplyCommentResponse`, `EditReplyCommandResponse`,
/// `LikeCommentResponse`, `DislikeCommentResponse`, `RemoveLikeCommentResponse`, `RemoveDislikeCommentResponse`,
/// `CommentTranslationResponse`.
/// TODO(YouTubeKit): wire each method to its response type. All require cookies.
final class CommentService: CommentServicing {
    private let client: YouTubeKitClient
    private let session: URLSession
    private let log = AppLog(subsystem: "com.tankxu", category: "CommentService")

    nonisolated init(client: YouTubeKitClient = .shared, session: URLSession = .shared) {
        self.client = client
        self.session = session
    }

    // MARK: - Read

    /// First call (no continuation): fetches `MoreVideoInfosResponse` to obtain the comments
    /// continuation token, then resolves the actual comments via `VideoCommentsResponse`.
    /// Subsequent pages use the continuation token directly.
    func fetchComments(videoID: String, continuation: String?) async throws -> CommentThread {
        let token: String
        if let continuation {
            token = continuation
        } else {
            do {
                let info = try await MoreVideoInfosResponse.sendThrowingRequest(
                    youtubeModel: client.model,
                    data: [.query: videoID]
                )
                guard let initial = info.commentsContinuationToken else {
                    log.notice("MoreVideoInfosResponse returned no commentsContinuationToken")
                    return CommentThread(comments: [], continuationToken: nil)
                }
                token = initial
            } catch {
                throw YouTubeServiceError.network(error)
            }
        }

        let page = try await sendCommentsRequest(VideoCommentsResponse.self, continuation: token)
        return thread(from: page.response.results, continuationToken: page.response.continuationToken, avatars: page.avatars)
    }

    func fetchReplies(continuation: String) async throws -> CommentThread {
        let page = try await sendCommentsRequest(VideoCommentsResponse.Continuation.self, continuation: continuation)
        return thread(from: page.response.results, continuationToken: page.response.continuationToken, avatars: page.avatars)
    }

    private func thread(from results: [YTComment], continuationToken: String?, avatars: [String: URL]) -> CommentThread {
        let comments = results.map { yt in
            Mappers.comment(from: yt, avatarURL: yt.sender.flatMap { avatars[$0.channelId] })
        }
        return CommentThread(comments: comments, continuationToken: continuationToken)
    }

    // MARK: - Raw comments request

    /// Sends the comments request ourselves and decodes the bytes twice: once through
    /// YouTubeKit's own parser, once through `avatarsByChannelID` for the author avatars.
    ///
    /// **Why not `sendThrowingRequest`.** YouTube moved the comment author avatar out of
    /// `commentEntityPayload.avatar.image.sources[]` and into
    /// `commentEntityPayload.author.avatarThumbnailUrl`. YouTubeKit still reads the old path
    /// (`VideoCommentsResponse.decodeJSON`), so `YTComment.sender.thumbnails` comes back empty
    /// for every comment and each row renders the grey placeholder circle forever. Upstream
    /// hasn't caught up, and the affected decoder is a static method on a struct, so there's
    /// nothing to subclass — same situation, and same remedy, as
    /// `ChannelVideosFallbackService`. Owning the request lets us read the field YouTubeKit
    /// misses off the very bytes it parsed, with no second round trip.
    ///
    /// The request is `YouTubeModel.getVideoCommentsHeaders()` reproduced: same endpoint, same
    /// client context, same cookie plus SAPISIDHASH pair, so the response — including the
    /// `loggedOut` flag that gates like/dislike action tokens — is what YouTubeKit would have
    /// received.
    private func sendCommentsRequest<Response: YouTubeResponse>(
        _ type: Response.Type,
        continuation: String
    ) async throws -> (response: Response, avatars: [String: URL]) {
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/next?prettyPrint=false")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "Origin")
        request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
        request.setValue("https://www.youtube.com", forHTTPHeaderField: "X-Origin")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        let cookies = client.cookies
        if !cookies.isEmpty {
            request.setValue(cookies, forHTTPHeaderField: "Cookie")
            if let hash = client.model.generateSAPISIDHASHForCookies(cookies) {
                request.setValue(hash, forHTTPHeaderField: "Authorization")
            }
        }
        request.httpBody = Self.requestBody(continuation: continuation)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw YouTubeServiceError.network(error)
        }
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            log.error("comments HTTP \(http.statusCode, privacy: .public)")
            throw YouTubeServiceError.network(NSError(domain: "CommentService", code: http.statusCode))
        }

        do {
            // This service inherits the project's MainActor default. A comments page is large,
            // and parsing it twice here used to block scrolling and taps just as the rows appeared.
            // Both decoders are pure, so keep that CPU work off the UI actor.
            return try await Task.detached(priority: .userInitiated) {
                let decoded = try Response.decodeData(data: data)
                return (decoded, Self.avatarsByChannelID(data))
            }.value
        } catch {
            throw YouTubeServiceError.decoding(error)
        }
    }

    /// `channelId` → avatar URL, read from the entity mutations that back every comment on the
    /// page. Keyed by channel rather than by comment id because the entity key YouTube assigns
    /// a comment payload is not the comment identifier, and one author's avatar is the same on
    /// every comment they left.
    private nonisolated static func avatarsByChannelID(_ data: Data) -> [String: URL] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let updates = root["frameworkUpdates"] as? [String: Any],
              let batch = updates["entityBatchUpdate"] as? [String: Any],
              let mutations = batch["mutations"] as? [[String: Any]]
        else { return [:] }

        var avatars: [String: URL] = [:]
        for mutation in mutations {
            guard let payload = mutation["payload"] as? [String: Any],
                  let comment = payload["commentEntityPayload"] as? [String: Any],
                  let author = comment["author"] as? [String: Any],
                  let channelID = author["channelId"] as? String,
                  let urlString = author["avatarThumbnailUrl"] as? String,
                  let url = URL(string: urlString)
            else { continue }
            avatars[channelID] = url
        }
        return avatars
    }

    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.2 Safari/605.1.15"

    private static func requestBody(continuation: String) -> Data {
        let payload: [String: Any] = [
            "context": [
                "client": [
                    "hl": Locale.current.language.languageCode?.identifier ?? "en",
                    "gl": Locale.current.region?.identifier ?? "US",
                    "deviceMake": "Apple",
                    "userAgent": "\(userAgent),gzip(gfe)",
                    "clientName": "WEB",
                    "clientVersion": "2.20260213.01.00",
                    "osName": "Macintosh",
                    "osVersion": "10_15_7",
                    "platform": "DESKTOP",
                    "clientFormFactor": "UNKNOWN_FORM_FACTOR",
                    "browserName": "Safari",
                    "browserVersion": "16.2"
                ],
                "user": ["lockedSafetyMode": false],
                "request": ["useSsl": true]
            ],
            "continuation": continuation
        ]
        return (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
    }

    // MARK: - Author-side mutation

    func create(videoID: String, text: String) async throws -> Comment {
        log.info("Create comment on \(videoID, privacy: .public)")
        throw YouTubeServiceError.notAuthenticated
    }

    func edit(commentID: String, text: String) async throws -> Comment {
        throw YouTubeServiceError.notAuthenticated
    }

    func delete(commentID: String) async throws {
        throw YouTubeServiceError.notAuthenticated
    }

    func reply(commentID: String, text: String) async throws -> Comment {
        throw YouTubeServiceError.notAuthenticated
    }

    func editReply(replyID: String, text: String) async throws -> Comment {
        throw YouTubeServiceError.notAuthenticated
    }

    // MARK: - Reactions

    func like(commentID: String) async throws {
        throw YouTubeServiceError.notAuthenticated
    }

    func dislike(commentID: String) async throws {
        throw YouTubeServiceError.notAuthenticated
    }

    func removeLike(commentID: String) async throws {
        throw YouTubeServiceError.notAuthenticated
    }

    func removeDislike(commentID: String) async throws {
        throw YouTubeServiceError.notAuthenticated
    }

    // MARK: - Translation

    func translate(commentID: String, targetLanguage: String) async throws -> String {
        throw YouTubeServiceError.notAuthenticated
    }
}
