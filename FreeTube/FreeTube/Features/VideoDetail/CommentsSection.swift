import SwiftUI

@available(iOS 17.0, *)
struct CommentsSection: View {
    let videoID: String
    @State private var model = CommentsViewModel()
    /// Expanded by default. The chevron pill lets the user collapse the body if they need the
    /// room back; that choice carries across videos, so a collapsed section stays collapsed
    /// when the queue advances.
    @State private var isExpanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header

            if isExpanded {
                if model.isLoading && model.comments.isEmpty {
                    LoadingView()
                        .padding(.vertical, 12)
                } else {
                    ForEach(Array(model.comments.enumerated()), id: \.element.id) { index, comment in
                        CommentRow(
                            comment: comment,
                            onLike: { Task { await model.toggleLike(comment) } },
                            onDislike: { Task { await model.toggleDislike(comment) } },
                            onReply: { /* TODO: present reply sheet */ },
                            onTranslate: { Task { await model.translate(comment) } }
                        )
                        if let translation = model.translations[comment.id] {
                            Text(translation)
                                .font(.footnote)
                                .padding(.horizontal)
                                .padding(.bottom, 4)
                        }
                        // Infinite scroll: trigger pagination when the user is within 5 rows of the
                        // bottom, so the next page is ready before they hit it.
                        if index == max(0, model.comments.count - 5) {
                            Color.clear.frame(height: 1)
                                .onAppear {
                                    if model.continuationToken != nil && !model.isLoading {
                                        Task { await model.loadMore() }
                                    }
                                }
                        }
                    }
                    if model.isLoading {
                        LoadingView()
                    }
                }
            }
        }
        .errorToast(Bindable(model).errorState)
        // Keyed on `videoID`, not on mount: the player keeps one `CommentsSection` alive across
        // queue advances, so a plain `.task` would only ever fire for the first video watched.
        .task(id: videoID) {
            model.prepare(for: videoID)
            if isExpanded && model.comments.isEmpty && !model.isLoading {
                await model.load()
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        HStack {
            SectionHeader(title: "Comments")
            Spacer()
            Button {
                isExpanded.toggle()
                // Lazy-load on first expand. Subsequent toggles just hide/show what's already
                // loaded — no extra network calls.
                if isExpanded && model.comments.isEmpty && !model.isLoading {
                    Task { await model.load() }
                }
            } label: {
                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal)
    }
}
