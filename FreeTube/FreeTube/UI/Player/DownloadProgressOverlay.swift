import SwiftUI

/// Non-intrusive status overlay displayed in the top-right corner over the video thumbnail
/// while streams are resolving or buffering, keeping the center of the thumbnail unobstructed.
@available(iOS 17.0, *)
struct DownloadProgressOverlay: View {
    let state: PlayerStateManager.LoadState

    var body: some View {
        ZStack(alignment: .topTrailing) {
            switch state {
            case .resolving:
                topRightBadge(label: "Resolving stream…", progress: nil)
            case .buffering:
                topRightBadge(label: "Buffering…", progress: nil)
            case .downloading(let progress, let phase):
                topRightBadge(label: label(for: progress, phase: phase), progress: progress)
            case .failed(let message):
                failedOverlay(message: message)
            case .idle, .readyToPlay:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .transition(.opacity)
    }

    /// Sleek frosted-glass badge positioned in the top-right corner over the thumbnail.
    @ViewBuilder
    private func topRightBadge(label: LocalizedStringKey, progress: Double?) -> some View {
        HStack(spacing: 7) {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(.white)
                .scaleEffect(0.75)

            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.white)

            if let progress {
                Text("\(Int(progress * 100))%")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.35))
        .clipShape(Capsule())
        .shadow(color: Color.black.opacity(0.2), radius: 6, x: 0, y: 2)
        .padding(.top, 12)
        .padding(.trailing, 12)
    }

    /// Prominent centered card for failure state so the user clearly sees what went wrong.
    @ViewBuilder
    private func failedOverlay(message: String) -> some View {
        ZStack {
            Color.black.opacity(0.65).ignoresSafeArea()
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title)
                    .foregroundStyle(.yellow)

                Text(message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
            }
            .padding(.vertical, 16)
            .background(.ultraThinMaterial)
            .background(Color.black.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }

    /// Phrasing rules:
    /// - "Downloading video" / "Downloading audio" when we know which stream is in flight
    /// - "Processing video…" between phases (yt-dlp switching from video → audio, or post-download mux)
    /// - "Downloading" as a generic fallback
    private func label(for progress: Double?, phase: String?) -> LocalizedStringKey {
        guard progress != nil else { return "Processing video…" }
        if let phase, phase == "video" {
            return "Downloading video"
        } else if let phase, phase == "audio" {
            return "Downloading audio"
        }
        return "Downloading"
    }
}
