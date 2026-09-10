import SwiftUI
import AVKit

import Kingfisher

/// CLAUDE.md §8: "Use `AVPlayerViewController` wrapped in `UIViewControllerRepresentable` for the
/// video surface. Get free system controls, AirPlay, PiP."
@available(iOS 17.0, *)
struct PlayerSurface: UIViewControllerRepresentable {
    let player: AVPlayer
    var showsControls: Bool = true
    /// **PiP must be triggered explicitly by the user via the AVPlayerViewController PiP button**
    /// — never on app backgrounding. The auto-on-background behavior was disorienting (audio
    /// would continue with a tiny floating window appearing the moment the user switched apps)
    /// and burned battery. The PiP button itself still works because `allowsPictureInPicturePlayback`
    /// stays on. Default is `false` for `entersPiPAutomatically`.
    var entersPiPAutomatically: Bool = false
    /// Turn the interface to match the video's shape when it goes full screen. User setting,
    /// because it deliberately overrides the device's Orientation Lock (see `FullScreenOrientation`).
    var autoRotatesFullScreen: Bool = false
    /// Whether to show the thin red progress bar at the top of the video.
    var showTopProgressBar: Bool = true
    /// Gates the vertical-flick paging, which is a shorts-feed interaction and would be wrong on
    /// long-form video.
    var isShort: Bool = false
    /// Source of the loading-thumbnail placeholder that covers the surface while a short is
    /// resolving, so paging the shorts feed lands on a picture instead of a black rectangle. Read
    /// through observation rather than as plain values because SwiftUI stops re-evaluating this
    /// representable for as long as AVKit's full-screen presentation is up, which is exactly the
    /// interval the placeholder exists for.
    var state: PlayerStateManager?
    var onNext: () -> Void = {}
    var onPrevious: () -> Void = {}

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = showsControls
        controller.canStartPictureInPictureAutomaticallyFromInline = entersPiPAutomatically
        controller.allowsPictureInPicturePlayback = true
        controller.delegate = context.coordinator
        context.coordinator.showTopProgressBar = showTopProgressBar
        context.coordinator.state = state
        context.coordinator.attachGestures(to: controller)
        context.coordinator.configurePlaceholder()
        if let state {
            context.coordinator.trackPlaceholder(state)
            context.coordinator.trackProgress(state)
        }
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        controller.player = player
        controller.showsPlaybackControls = showsControls
        controller.canStartPictureInPictureAutomaticallyFromInline = entersPiPAutomatically
        context.coordinator.showTopProgressBar = showTopProgressBar
        context.coordinator.state = state
        context.coordinator.autoRotatesFullScreen = autoRotatesFullScreen
        context.coordinator.isShort = isShort
        context.coordinator.onNext = onNext
        context.coordinator.onPrevious = onPrevious
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(autoRotatesFullScreen: autoRotatesFullScreen, showTopProgressBar: showTopProgressBar)
    }

    /// Owns the full-screen orientation behavior and the gestures over the video.
    /// `AVPlayerViewController` gives no other hook: its expand button is the system's own and the
    /// two delegate callbacks below are the only notice an app gets that the transition is
    /// starting, which is also how the gestures learn whether they are full screen.
    final class Coordinator: NSObject, AVPlayerViewControllerDelegate, UIGestureRecognizerDelegate {
        var autoRotatesFullScreen: Bool
        var showTopProgressBar: Bool {
            didSet {
                if !showTopProgressBar {
                    fullscreenProgressBar.removeFromSuperview()
                } else if isFullScreen, let view = presentedFullScreenView {
                    attachFullScreenProgressBar(to: view)
                }
            }
        }
        var isShort = false
        var onNext: () -> Void = {}
        var onPrevious: () -> Void = {}
        weak var state: PlayerStateManager?
        private var isFullScreen = false
        private var wasPlayingBeforeExit = false
        private var recognizers: [UIGestureRecognizer] = []
        private let placeholder = UIImageView()
        private let fullscreenProgressBar = FullScreenProgressBarView()
        private var placeholderURL: URL?
        private weak var controller: AVPlayerViewController?

        init(autoRotatesFullScreen: Bool, showTopProgressBar: Bool) {
            self.autoRotatesFullScreen = autoRotatesFullScreen
            self.showTopProgressBar = showTopProgressBar
        }

        /// The recognizers go on the controller's own root view, not on `contentOverlayView`:
        /// AVKit's controls container sits above the overlay and swallows the touches before they
        /// reach it, so nothing attached there ever fires. Simultaneous recognition (below) is
        /// what keeps AVKit's own controls working from the root view.
        func attachGestures(to controller: AVPlayerViewController) {
            self.controller = controller
            recognizers = [makeDoubleTap()] + [UISwipeGestureRecognizer.Direction.up, .down].map(makeSwipe)
            moveOverlays(to: controller.view, placeholderHost: controller.contentOverlayView)
        }

        func configurePlaceholder() {
            placeholder.contentMode = .scaleAspectFit
            placeholder.backgroundColor = .black
            placeholder.clipsToBounds = true
            placeholder.isHidden = true
        }

        /// Re-arms itself on every change, so the placeholder follows the player for the life of
        /// the surface.
        func trackPlaceholder(_ state: PlayerStateManager) {
            withObservationTracking {
                showPlaceholder(state.loadState != .readyToPlay, url: state.currentVideo?.thumbnailURL)
            } onChange: { [weak self] in
                Task { @MainActor in self?.trackPlaceholder(state) }
            }
        }

        private func showPlaceholder(_ visible: Bool, url: URL?) {
            if url != placeholderURL {
                placeholderURL = url
                placeholder.kf.setImage(with: url)
            }
            placeholder.isHidden = !visible || url == nil
        }

        func trackProgress(_ state: PlayerStateManager) {
            withObservationTracking {
                let elapsed = state.elapsed
                let duration = state.duration
                let progress = duration > 0 ? CGFloat(min(1, max(0, elapsed / duration))) : 0
                if self.isFullScreen && self.showTopProgressBar {
                    self.fullscreenProgressBar.setProgress(progress)
                }
            } onChange: { [weak self] in
                Task { @MainActor in self?.trackProgress(state) }
            }
        }

        private func attachFullScreenProgressBar(to view: UIView) {
            guard showTopProgressBar else {
                fullscreenProgressBar.removeFromSuperview()
                return
            }
            fullscreenProgressBar.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: 1)
            fullscreenProgressBar.autoresizingMask = [.flexibleWidth, .flexibleBottomMargin]
            view.addSubview(fullscreenProgressBar)
            view.bringSubviewToFront(fullscreenProgressBar)
            fullscreenProgressBar.isHidden = false
            if let state {
                let progress = state.duration > 0 ? CGFloat(min(1, max(0, state.elapsed / state.duration))) : 0
                fullscreenProgressBar.setProgress(progress)
            }
        }

        private func makeDoubleTap() -> UITapGestureRecognizer {
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
            tap.numberOfTapsRequired = 2
            tap.delegate = self
            return tap
        }

        private func makeSwipe(_ direction: UISwipeGestureRecognizer.Direction) -> UISwipeGestureRecognizer {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(handleSwipe))
            swipe.direction = direction
            swipe.delegate = self
            return swipe
        }

        /// Adding a recognizer to a new view removes it from the old one, so this both installs
        /// and relocates. Relocation is the whole reason the recognizers are held as properties:
        /// while `AVPlayerViewController` is presented full screen its own view is detached from
        /// the window and receives no touches at all, so the gestures have to ride on whatever
        /// view AVKit put on screen instead. The thumbnail placeholder rides along for the same
        /// reason: `contentOverlayView` goes off screen with the controller's own view, so it is
        /// invisible for exactly the full-screen paging this feature exists for.
        private func moveOverlays(to view: UIView?, placeholderHost: UIView?) {
            guard let view else { return }
            recognizers.forEach(view.addGestureRecognizer)
            guard let placeholderHost else { return }
            // Autoresizing rather than constraints because this runs on every relocation, and
            // constraints pinned to the previous host would have to be torn down each time.
            placeholder.frame = placeholderHost.bounds
            placeholder.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            placeholderHost.addSubview(placeholder)
        }

        /// AVKit dismisses its full-screen presentation on a vertical pan, which on a short would
        /// fire alongside the paging swipe and drop the user out of full screen mid-page. Making
        /// those pans wait on the swipes suppresses the dismissal only when a swipe actually
        /// recognizes, and `gestureRecognizerShouldBegin` keeps the swipes from recognizing at all
        /// outside a full-screen short, so drag-to-dismiss is untouched everywhere else.
        private func deferAVKitPans(under view: UIView, depth: Int = 0) {
            guard depth < 6 else { return }
            for pan in view.gestureRecognizers ?? [] where type(of: pan) == UIPanGestureRecognizer.self {
                swipes.forEach(pan.require(toFail:))
            }
            view.subviews.forEach { deferAVKitPans(under: $0, depth: depth + 1) }
        }

        private var swipes: [UISwipeGestureRecognizer] {
            recognizers.compactMap { $0 as? UISwipeGestureRecognizer }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard gestureRecognizer is UISwipeGestureRecognizer else { return true }
            return isFullScreen && isShort
        }

        /// The view AVKit actually shows in its full-screen presentation. There is no delegate
        /// callback that hands it over, so it has to be found by walking the presentation chain.
        private var presentedFullScreenView: UIView? {
            let scene = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
            guard var top = scene?.keyWindow?.rootViewController else { return nil }
            while let next = top.presentedViewController { top = next }
            return top.view
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc private func handleDoubleTap() {
            if isFullScreen {
                wasPlayingBeforeExit = (state?.isPlaying == true)
                    || (controller?.player?.timeControlStatus == .playing)
                    || (controller?.player?.rate != 0)
            }
            setFullScreen(!isFullScreen)
        }

        @objc private func handleSwipe(_ recognizer: UISwipeGestureRecognizer) {
            guard isFullScreen, isShort else { return }
            if recognizer.direction == .up { onNext() } else { onPrevious() }
        }

        /// `AVPlayerViewController` exposes no public way to enter or leave its full-screen
        /// presentation, so this drives the private selectors, which is acceptable because the
        /// project ships by sideload and TestFlight only and never goes through App Store review
        /// (CLAUDE.md §1 and §2.3); a future iOS that drops them leaves the double tap inert
        /// rather than crashing.
        private func setFullScreen(_ enter: Bool) {
            guard let controller else { return }
            let selector = NSSelectorFromString(
                enter
                    ? "enterFullScreenAnimated:completionHandler:"
                    : "exitFullScreenAnimated:completionHandler:"
            )
            guard controller.responds(to: selector) else { return }
            controller.perform(selector, with: true, with: nil)
        }

        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willBeginFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator
        ) {
            isFullScreen = true
            coordinator.animate(alongsideTransition: nil) { [weak self] _ in
                guard let self, let view = self.presentedFullScreenView else { return }
                self.moveOverlays(to: view, placeholderHost: view)
                self.deferAVKitPans(under: view)
                self.attachFullScreenProgressBar(to: view)
            }
            guard autoRotatesFullScreen,
                  let size = playerViewController.player?.currentItem?.presentationSize,
                  let mask = FullScreenOrientation.mask(forVideoSized: size)
            else { return }
            // After the transition, not before: at will-begin time the full-screen view
            // controller is not on screen yet, so the orientation request is resolved against
            // the popup's own hosting controller and rejected as portrait-only.
            coordinator.animate(alongsideTransition: nil) { _ in
                FullScreenOrientation.request(mask)
            }
        }

        func playerViewController(
            _ playerViewController: AVPlayerViewController,
            willEndFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator
        ) {
            let wasPlaying = wasPlayingBeforeExit
                || (state?.isPlaying == true)
                || (playerViewController.player?.timeControlStatus == .playing)
                || (playerViewController.player?.rate != 0)
            wasPlayingBeforeExit = false
            fullscreenProgressBar.removeFromSuperview()

            coordinator.animate(alongsideTransition: { [weak self] _ in
                if wasPlaying {
                    self?.resumePlayback(for: playerViewController)
                }
            }) { [weak self, weak playerViewController] context in
                guard let self, let playerViewController else { return }
                if context.isCancelled {
                    self.isFullScreen = true
                    if let view = self.presentedFullScreenView {
                        self.moveOverlays(to: view, placeholderHost: view)
                        self.deferAVKitPans(under: view)
                        self.attachFullScreenProgressBar(to: view)
                    }
                    if wasPlaying {
                        self.resumePlayback(for: playerViewController)
                    }
                    return
                }

                self.isFullScreen = false
                self.moveOverlays(
                    to: playerViewController.view,
                    placeholderHost: playerViewController.contentOverlayView
                )
                if wasPlaying {
                    self.resumePlayback(for: playerViewController)
                }
                // Only ever back to portrait. The rest of the app is a portrait feed, and leaving a
                // locked phone sideways after the video closes is the part that would feel broken.
                guard self.autoRotatesFullScreen else { return }
                // Deferred for the same reason as the entry request: a geometry update issued while
                // the dismissal transition is in flight gets dropped, and the app is left sideways
                // over its portrait layout.
                FullScreenOrientation.request(.portrait)
            }

            // Secondary check in case AVKit pauses after the animation completion
            if wasPlaying {
                Task { @MainActor [weak self, weak playerViewController] in
                    try? await Task.sleep(nanoseconds: 120_000_000)
                    guard let self, let playerViewController else { return }
                    if !self.isFullScreen && (self.state?.isPlaying == false || playerViewController.player?.rate == 0) {
                        self.resumePlayback(for: playerViewController)
                    }
                }
            }
        }

        private func resumePlayback(for controller: AVPlayerViewController) {
            if let state {
                state.play()
            } else {
                controller.player?.play()
            }
        }
    }
}

/// Thin 1pt red progress line overlaid at the very top of the full-screen view.
private final class FullScreenProgressBarView: UIView {
    private let trackView = UIView()
    private let fillView = UIView()
    private var progress: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = .clear
        isUserInteractionEnabled = false

        trackView.backgroundColor = UIColor.black.withAlphaComponent(0.3)
        addSubview(trackView)

        fillView.backgroundColor = .systemRed
        addSubview(fillView)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        trackView.frame = bounds
        fillView.frame = CGRect(x: 0, y: 0, width: bounds.width * progress, height: bounds.height)
    }

    func setProgress(_ newProgress: CGFloat) {
        let clamped = min(1, max(0, newProgress))
        guard abs(clamped - progress) > 0.0001 else { return }
        progress = clamped
        fillView.frame = CGRect(x: 0, y: 0, width: bounds.width * progress, height: bounds.height)
    }
}
