import SwiftUI
import UIKit

/// Floating green pill banner indicating fresh videos are available.
/// Placed right below the search bar / top of the feed.
@available(iOS 17.0, *)
struct NewVideosPill: View {
    let count: Int
    let onTap: () -> Void

    var body: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            onTap()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up")
                    .font(.caption.weight(.bold))

                Text("Show \(count) new videos")
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(
                Capsule()
                    .fill(Color(red: 0.15, green: 0.68, blue: 0.38))
            )
            .shadow(color: Color.black.opacity(0.12), radius: 4, x: 0, y: 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Show \(count) new videos"))
        .accessibilityHint(Text("Tap to scroll to top and refresh feed"))
    }
}
