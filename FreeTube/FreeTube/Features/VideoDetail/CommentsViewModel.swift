import Foundation
import Observation

@available(iOS 17.0, *)
@Observable
@MainActor
final class CommentsViewModel {
    private(set) var videoID: String = ""
    private(set) var comments: [Comment] = []
    private(set) var continuationToken: String?
    private(set) var isLoading: Bool = false
    var errorState: ErrorState?
    var translations: [String: String] = [:]

    private let service: any CommentServicing
    private var loadTask: Task<Void, Never>?

    init(service: any CommentServicing = CommentService()) {
        self.service = service
    }

    /// Points the view model at a video, clearing anything loaded for the previous one.
    /// The player reuses a single `CommentsSection` across queue advances, so without this
    /// the first video's thread would stay on screen for every video after it.
    func prepare(for videoID: String) {
        guard self.videoID != videoID else { return }
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        self.videoID = videoID
        comments = []
        continuationToken = nil
        translations = [:]
        errorState = nil
    }

    func load() async {
        let targetID = videoID
        guard !targetID.isEmpty else { return }
        isLoading = true
        defer {
            if videoID == targetID {
                isLoading = false
            }
        }
        do {
            let thread = try await service.fetchComments(videoID: targetID, continuation: nil)
            guard !Task.isCancelled, videoID == targetID else { return }
            comments = thread.comments
            continuationToken = thread.continuationToken
        } catch {
            guard !Task.isCancelled, videoID == targetID else { return }
            errorState = ErrorState(from: error)
        }
    }

    func loadMore() async {
        let targetID = videoID
        guard let token = continuationToken, !isLoading, !targetID.isEmpty else { return }
        isLoading = true
        defer {
            if videoID == targetID {
                isLoading = false
            }
        }
        do {
            let thread = try await service.fetchComments(videoID: targetID, continuation: token)
            guard !Task.isCancelled, videoID == targetID else { return }
            comments.append(contentsOf: thread.comments)
            continuationToken = thread.continuationToken
        } catch {
            guard !Task.isCancelled, videoID == targetID else { return }
            errorState = ErrorState(from: error)
        }
    }

    func toggleLike(_ comment: Comment) async {
        do {
            if comment.isLikedByUser {
                try await service.removeLike(commentID: comment.id)
            } else {
                try await service.like(commentID: comment.id)
            }
        } catch {
            errorState = ErrorState(from: error)
        }
    }

    func toggleDislike(_ comment: Comment) async {
        do {
            if comment.isDislikedByUser {
                try await service.removeDislike(commentID: comment.id)
            } else {
                try await service.dislike(commentID: comment.id)
            }
        } catch {
            errorState = ErrorState(from: error)
        }
    }

    func reply(to comment: Comment, text: String) async {
        do {
            let new = try await service.reply(commentID: comment.id, text: text)
            comments.insert(new, at: 0)
        } catch {
            errorState = ErrorState(from: error)
        }
    }

    func post(_ text: String) async {
        do {
            let new = try await service.create(videoID: videoID, text: text)
            comments.insert(new, at: 0)
        } catch {
            errorState = ErrorState(from: error)
        }
    }

    func edit(_ comment: Comment, text: String) async {
        do {
            let updated = try await service.edit(commentID: comment.id, text: text)
            if let idx = comments.firstIndex(where: { $0.id == comment.id }) {
                comments[idx] = updated
            }
        } catch {
            errorState = ErrorState(from: error)
        }
    }

    func delete(_ comment: Comment) async {
        do {
            try await service.delete(commentID: comment.id)
            comments.removeAll { $0.id == comment.id }
        } catch {
            errorState = ErrorState(from: error)
        }
    }

    func translate(_ comment: Comment, targetLanguage: String = Locale.current.language.languageCode?.identifier ?? "en") async {
        do {
            translations[comment.id] = try await service.translate(commentID: comment.id, targetLanguage: targetLanguage)
        } catch {
            errorState = ErrorState(from: error)
        }
    }
}
