import SwiftUI
import AVKit
import UIKit

/// Custom collapsed-player bar sitting directly above the tab bar.
///
/// Layout (left to right):
/// 1. Video title & channel subtitle (leading, expands to fill space)
/// 2. Close (xmark) button (dismisses player completely)
/// 3. Video thumbnail or 144p live video surface (rotated 90° CCW for shorts)
/// 4. Play / Pause button (trailing)
///
/// Placed this way so the Close button is cushioned between the title and the video thumbnail,
/// preventing accidental dismissals when tapping Play/Pause or the video area.
@available(iOS 17.0, *)
struct MiniPlayerBar: View {
    @Environment(PlayerStateManager.self) private var player
    let thumbnail: UIImage?

    private var isShort: Bool {
        player.currentVideo?.isShort == true
    }

    @State private var barHeight: CGFloat = MiniPlayerBar.resolvedTabBarHeight()

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            HStack(spacing: 8) {
                // 1. 标题与副标题（最左边，超长时跑马灯滚动）
                VStack(alignment: .leading, spacing: 2) {
                    MarqueeText(
                        text: player.currentVideo?.title ?? "",
                        font: .preferredSubheadlineSemibold(),
                        textColor: .label
                    )
                    .frame(height: 18)

                    MarqueeText(
                        text: subtitle,
                        font: .preferredFont(forTextStyle: .caption1),
                        textColor: .secondaryLabel
                    )
                    .frame(height: 14)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())

                // 2. X 关闭按钮（位于标题与视频预览之间）
                Button {
                    player.dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close player")

                // 3. 实时视频小窗口 / 缩略图（Shorts 横向放置，顶部在左）
                videoPreview

                // 4. 播放 / 暂停按钮（最右侧）
                Button {
                    player.togglePlayPause()
                } label: {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .foregroundStyle(Color.primary)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(player.isPlaying ? "Pause" : "Play")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)

            // 底部细红线进度条
            GeometryReader { proxy in
                Capsule()
                    .fill(Color.red)
                    .frame(width: proxy.size.width * progress, height: 2)
            }
            .frame(height: 2)
            .accessibilityHidden(true)
        }
        .frame(height: barHeight)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onAppear {
            updateBarHeight()
        }
    }

    private func updateBarHeight() {
        let resolved = Self.resolvedTabBarHeight()
        if abs(resolved - barHeight) > 0.5 {
            barHeight = resolved
        }
    }

    @MainActor
    private static func resolvedTabBarHeight() -> CGFloat {
        for scene in UIApplication.shared.connectedScenes {
            guard let ws = scene as? UIWindowScene else { continue }
            for window in ws.windows {
                func findTabBar(_ view: UIView) -> UITabBar? {
                    if let tb = view as? UITabBar { return tb }
                    for sub in view.subviews {
                        if let found = findTabBar(sub) { return found }
                    }
                    return nil
                }
                if let tabBar = findTabBar(window) {
                    for sub in tabBar.subviews {
                        let className = NSStringFromClass(type(of: sub))
                        if className.contains("Platter") && sub.frame.height > 0 {
                            return sub.frame.height
                        }
                    }
                    let standardHeight = tabBar.bounds.height - window.safeAreaInsets.bottom
                    if standardHeight > 0 {
                        return standardHeight
                    }
                }
            }
        }
        return 62
    }

    // MARK: - Video / Thumbnail Preview

    @ViewBuilder
    private var videoPreview: some View {
        ZStack {
            Color.black

            thumbnailLayer

            if player.player.currentItem != nil, canShowLiveVideo {
                MiniPlayerVideoSurface(player: player.player, isShort: isShort)
            }
        }
        .frame(width: 70, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    private var canShowLiveVideo: Bool {
        switch player.loadState {
        case .resolving, .downloading, .failed:
            return false
        case .buffering, .readyToPlay, .idle:
            return true
        }
    }

    @ViewBuilder
    private var thumbnailLayer: some View {
        switch player.loadState {
        case .resolving, .downloading:
            Image(systemName: "arrow.down.circle.fill")
                .resizable()
                .scaledToFit()
                .padding(8)
                .foregroundStyle(.secondary)
        default:
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .frame(width: isShort ? 40 : 70, height: isShort ? 70 : 40)
                    .rotationEffect(isShort ? .degrees(-90) : .zero)
            } else {
                Image(systemName: "play.rectangle.fill")
                    .resizable()
                    .scaledToFit()
                    .padding(6)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var progress: CGFloat {
        if case .downloading(let value, _) = player.loadState {
            return CGFloat(min(1, max(0, value ?? 0)))
        }
        guard player.duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, player.elapsed / player.duration)))
    }

    private var subtitle: String {
        switch player.loadState {
        case .resolving:
            return "Preparing…"
        case .downloading(let progress, let phase):
            guard let progress else { return "Processing…" }
            let percent = Int(progress * 100)
            if let phase, phase == "video" || phase == "audio" {
                return "Downloading \(phase) \(percent)%"
            }
            return "Downloading \(percent)%"
        case .buffering:
            return "Buffering…"
        case .failed(let message):
            return message
        case .idle, .readyToPlay:
            return player.currentVideo?.channelName ?? ""
        }
    }
}

/// Lightweight AVPlayerLayer-backed UIView for rendering live video inside the mini player bar.
/// When `isShort` is true, the video is rendered horizontally with the top rotated to the left.
@available(iOS 17.0, *)
private struct MiniPlayerVideoSurface: UIViewRepresentable {
    let player: AVPlayer
    let isShort: Bool

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.player = player
        view.isShort = isShort
        return view
    }

    func updateUIView(_ uiView: PlayerLayerView, context: Context) {
        uiView.player = player
        uiView.isShort = isShort
    }

    final class PlayerLayerView: UIView {
        var isShort: Bool = false {
            didSet {
                if oldValue != isShort {
                    setNeedsLayout()
                }
            }
        }

        var player: AVPlayer? {
            get { playerLayer.player }
            set { playerLayer.player = newValue }
        }

        override class var layerClass: AnyClass {
            AVPlayerLayer.self
        }

        var playerLayer: AVPlayerLayer {
            layer as! AVPlayerLayer
        }

        override init(frame: CGRect) {
            super.init(frame: frame)
            setup()
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            setup()
        }

        private func setup() {
            backgroundColor = .black
            clipsToBounds = true
            isUserInteractionEnabled = false
            playerLayer.videoGravity = .resizeAspectFill
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            let w = bounds.width
            let h = bounds.height
            guard w > 0, h > 0 else { return }

            if isShort {
                // Portrait 9:16 video: size layer to (h, w) and rotate -90° (CCW)
                // so the video lies horizontally with top on the left.
                playerLayer.bounds = CGRect(x: 0, y: 0, width: h, height: w)
                playerLayer.position = CGPoint(x: w / 2, y: h / 2)
                playerLayer.transform = CATransform3DMakeRotation(-.pi / 2, 0, 0, 1)
            } else {
                playerLayer.bounds = bounds
                playerLayer.position = CGPoint(x: w / 2, y: h / 2)
                playerLayer.transform = CATransform3DIdentity
            }
        }
    }
}

// MARK: - Marquee Text (跑马灯)

/// Lightweight UIKit-backed marquee label that scrolls continuously when text exceeds container width.
/// Automatically pauses at the start of each cycle, loops smoothly without seams, and softly fades
/// out at the trailing edge.
private struct MarqueeText: UIViewRepresentable {
    let text: String
    let font: UIFont
    let textColor: UIColor

    func makeUIView(context: Context) -> MarqueeUIView {
        let view = MarqueeUIView()
        view.update(text: text, font: font, textColor: textColor)
        return view
    }

    func updateUIView(_ uiView: MarqueeUIView, context: Context) {
        uiView.update(text: text, font: font, textColor: textColor)
    }
}

private final class MarqueeUIView: UIView {
    private let contentView = UIView()
    private let label1 = UILabel()
    private let label2 = UILabel()
    private let maskLayer = CAGradientLayer()

    private var currentText: String = ""
    private var currentFont: UIFont = .systemFont(ofSize: 15)
    private var currentTextColor: UIColor = .label
    private var lastWidth: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        clipsToBounds = true
        isUserInteractionEnabled = false
        backgroundColor = .clear

        addSubview(contentView)
        contentView.backgroundColor = .clear
        contentView.isUserInteractionEnabled = false
        contentView.addSubview(label1)
        contentView.addSubview(label2)

        label1.backgroundColor = .clear
        label2.backgroundColor = .clear
        label2.isHidden = true

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(appWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func appWillEnterForeground() {
        restartAnimationIfNeeded()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            restartAnimationIfNeeded()
        }
    }

    func update(text: String, font: UIFont, textColor: UIColor) {
        let textChanged = (text != currentText)
        let fontChanged = (font != currentFont)
        let colorChanged = (textColor != currentTextColor)

        if !textChanged && !fontChanged && !colorChanged {
            return
        }

        if textChanged || fontChanged {
            contentView.layer.removeAnimation(forKey: "marquee")
        }

        currentText = text
        currentFont = font
        currentTextColor = textColor

        label1.text = text
        label1.font = font
        label1.textColor = textColor

        label2.text = text
        label2.font = font
        label2.textColor = textColor

        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }

        let widthChanged = abs(w - lastWidth) > 0.5
        lastWidth = w

        let textSize = label1.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: h))
        let textWidth = ceil(textSize.width)

        if textWidth <= w {
            // Fits within bounds: static layout, no animation
            contentView.layer.removeAnimation(forKey: "marquee")
            contentView.transform = .identity
            contentView.frame = bounds
            label1.frame = CGRect(x: 0, y: 0, width: w, height: h)
            label2.isHidden = true
            layer.mask = nil
        } else {
            // Overflows: marquee continuous loop
            let gap: CGFloat = 36
            label1.frame = CGRect(x: 0, y: 0, width: textWidth, height: h)
            label2.frame = CGRect(x: textWidth + gap, y: 0, width: textWidth, height: h)
            label2.isHidden = false

            contentView.frame = CGRect(x: 0, y: 0, width: (textWidth + gap) * 2, height: h)
            updateMask(width: w, height: h)

            if widthChanged || contentView.layer.animation(forKey: "marquee") == nil {
                startAnimation(distance: textWidth + gap)
            }
        }
    }

    private func updateMask(width: CGFloat, height: CGFloat) {
        let fadeWidth: CGFloat = 14
        let fadeStart = max(0, (width - fadeWidth) / width)

        maskLayer.frame = CGRect(x: 0, y: 0, width: width, height: height)
        maskLayer.startPoint = CGPoint(x: 0, y: 0.5)
        maskLayer.endPoint = CGPoint(x: 1, y: 0.5)
        maskLayer.colors = [
            UIColor.black.cgColor,
            UIColor.black.cgColor,
            UIColor.clear.cgColor
        ]
        maskLayer.locations = [0.0, NSNumber(value: Double(fadeStart)), 1.0]
        layer.mask = maskLayer
    }

    private func startAnimation(distance: CGFloat) {
        contentView.layer.removeAnimation(forKey: "marquee")

        let speed: CGFloat = 28 // points per second
        let scrollDuration = Double(distance / speed)
        let pauseDuration: Double = 2.0
        let totalDuration = scrollDuration + pauseDuration
        let pauseFraction = pauseDuration / totalDuration

        let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
        animation.keyTimes = [0.0, NSNumber(value: pauseFraction), 1.0]
        animation.values = [0.0, 0.0, -distance]
        animation.duration = totalDuration
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        animation.timingFunctions = [
            CAMediaTimingFunction(name: .linear),
            CAMediaTimingFunction(name: .linear)
        ]

        contentView.layer.add(animation, forKey: "marquee")
    }

    private func restartAnimationIfNeeded() {
        setNeedsLayout()
        layoutIfNeeded()
    }
}

private extension UIFont {
    static func preferredSubheadlineSemibold() -> UIFont {
        let descriptor = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .subheadline)
            .addingAttributes([
                .traits: [UIFontDescriptor.TraitKey.weight: UIFont.Weight.semibold]
            ])
        return UIFont(descriptor: descriptor, size: 0)
    }
}
