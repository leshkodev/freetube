import SwiftUI

import Kingfisher

/// Portrait 9:16 card for one short. The Shorts grid's equivalent of `VideoCard`.
///
/// The ellipsis Menu sits in the title row rather than over the thumbnail for two reasons.
/// `VideoMoreActionsMenu` hard-codes `.foregroundStyle(.secondary)`, which is unreadable over a
/// photo. And it has to be a sibling of the tap target, never nested inside it, or SwiftUI's
/// outer Button consumes the gesture and the tap routes to playback instead of the Menu.
@available(iOS 17.0, *)
struct ShortCard: View {
    let video: Video
    var onTap: () -> Void = {}
    var onHide: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: onTap) {
                thumbnail
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(verbatim: "\(video.title), \(video.viewCountString)"))

            titleRow
        }
    }

    /// A 16:9 thumbnail covering a 9:16 box is about three times as wide as the box, and a
    /// `scaledToFill` image reports that width to the layout — inside a `LazyVGrid` that widens
    /// the whole grid past the screen. Sizing an empty container and hanging the image off it as
    /// an overlay keeps the card exactly one column wide, because an overlay never contributes to
    /// its parent's size.
    private var thumbnail: some View {
        Color.gray.opacity(0.2)
            .aspectRatio(9/16, contentMode: .fit)
            .overlay {
                KFImage(video.thumbnailURL)
                    .thumbnail(size: CGSize(width: 180, height: 320)) {
                        Color.clear
                    }
                    .resizable()
                    .scaledToFill()
            }
            .overlay(alignment: .bottom) {
                HStack(alignment: .bottom, spacing: 4) {
                    if !video.viewCountString.isEmpty {
                        Text(video.viewCountString)
                            .font(.caption2)
                            .foregroundStyle(.white)
                    }

                    Spacer(minLength: 4)

                    if !video.durationString.isEmpty {
                        Text(video.durationString)
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(.black.opacity(0.75))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 16)
                .padding(.bottom, 6)
                .frame(maxWidth: .infinity)
                .background(
                    LinearGradient(
                        colors: [.clear, .black.opacity(0.55)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            // The KFImage overlay is `scaledToFill`, so it reports a frame roughly three times the
            // card's width. Without an explicit content shape the Button inherits that oversized,
            // off-centre hit region and taps on the visible thumbnail land outside it.
            .contentShape(Rectangle())
    }

    private var titleRow: some View {
        HStack(alignment: .top, spacing: 8) {
            Button(action: onTap) {
                HStack(alignment: .top, spacing: 0) {
                    Text(video.title)
                        .font(.footnote)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            VideoMoreActionsMenu(video: video, onHide: onHide)
        }
    }
}
