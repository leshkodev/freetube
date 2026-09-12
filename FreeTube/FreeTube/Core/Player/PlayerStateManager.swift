import Foundation
import AVFoundation
import Combine
import Kingfisher
import OSLog
import SwiftData
import UIKit

/// CLAUDE.md §8: single source of truth for playback. Injected via SwiftUI environment.
/// Mini player and full-screen player both observe this object — neither owns its own `AVPlayer`.
///
/// Combine is used **only** here for `AVPlayer` time-observer bridging, per CLAUDE.md §2.9.
@available(iOS 17.0, *)
@MainActor
@Observable
final class PlayerStateManager {
    enum LoadState: Equatable {
        case idle
        case resolving
        /// File is being fetched. `progress` is 0…1 when known, nil during yt-dlp's mux/merge phase.
        /// `phase` labels which stream is in flight ("video", "audio", "stream") so the UI can show
        /// "Downloading video 42%" instead of two confusing identical bars in a row.
        case downloading(progress: Double?, phase: String?)
        /// An item is installed but has not reached `AVPlayerItem.Status.readyToPlay`. Distinct
        /// from `.readyToPlay` because the surface is still black for the whole interval, which on
        /// a large fixed encode runs to tens of seconds.
        case buffering
        case readyToPlay
        case failed(String)
    }

    /// Where the picture for the loaded item comes from. Resolution changes cost something
    /// different in each case, and one of them cannot change at all.
    enum QualitySource: Equatable {
        /// An HLS master playlist, which advertises every rung. Its URL is carried here so a new
        /// cap can be applied by rebuilding the item on the same manifest, with no re-resolve.
        case adaptive(URL)
        /// One fixed progressive encode, whose resolution is baked into the URL. Changing it
        /// means going back through the resolver.
        case progressive
        /// Separate fixed video and audio encodes, played on two players anchored to one host clock.
        case separated
        /// A file on disk, encoded once when it was downloaded. Nothing to change.
        case locked
    }

    /// A remote video URL and, for adaptive-only responses, a separate audio URL. A nil audio URL
    /// means the video URL is directly playable as either HLS or a progressive encode.
    struct ResolvedStream {
        let url: URL
        let audioURL: URL?
        let userAgent: String?
        let audioUserAgent: String?
        let isAdaptive: Bool

        init(
            url: URL,
            audioURL: URL? = nil,
            userAgent: String? = nil,
            audioUserAgent: String? = nil,
            isAdaptive: Bool
        ) {
            self.url = url
            self.audioURL = audioURL
            self.userAgent = userAgent
            self.audioUserAgent = audioUserAgent
            self.isAdaptive = isAdaptive
        }
    }

    struct PreparedPlayback {
        let videoItem: AVPlayerItem
        let audioItem: AVPlayerItem?
    }

    /// How the transport starts playback. Two players cannot be started with `play()` and kept
    /// together, so the separated path holds them both until each has buffered and then starts them
    /// from one host-clock anchor.
    private enum Transport: Equatable {
        case single
        case held
        /// A start was asked for and is waiting on both items to buffer. Carries the media time to
        /// start from, so a seek that arrives before the buffers do is not lost.
        case armed(from: CMTime)
        /// Both players running from one host-clock anchor. Carries the host time that anchor
        /// takes effect at, because until it arrives both players still report a zero rate and
        /// that must not be read as the user pausing.
        case anchored(takingEffectAt: CMTime)
    }

    // MARK: - Published state

    private(set) var currentVideo: Video?
    /// Cached artwork for the current video. Used both to populate `MPNowPlayingInfoCenter`
    /// (lock-screen + Control Center) and (in the future) any in-app UI that wants a UIImage rather
    /// than the SwiftUI `Image`. Refreshed when the current video changes.
    private(set) var currentArtwork: UIImage?
    private(set) var loadState: LoadState = .idle
    private(set) var isPlaying: Bool = false
    /// Current playback speed, mirrored from `AVPlayer.defaultRate` so SwiftUI can observe it —
    /// `defaultRate` is a plain KVO property and reading it from a view body would not
    /// re-render the speed button. Kept in sync in both directions: the transport-row button
    /// writes through `setPlaybackRate`, and the `defaultRate` KVO below catches changes made
    /// from `AVPlayerViewController`'s own speed menu.
    private(set) var playbackRate: Double
    private(set) var elapsed: TimeInterval = 0
    private(set) var duration: TimeInterval = 0
    private(set) var actualVideoHeight: Int?
    var miniPlayerVisible: Bool = false
    var fullScreenPresented: Bool = false

    // MARK: - AVPlayer

    /// `AVQueuePlayer` to unlock `advanceToNextItem()` and queue introspection for future preload.
    /// IMPORTANT: don't use `replaceCurrentItem(with:)` to load tracks — it's a no-op on
    /// `AVQueuePlayer` when the internal queue is empty (which is our usual state). Use the
    /// `removeAllItems()` + `insert(_:after:)` pattern via `swap(to:)` below.
    let player = AVQueuePlayer()

    /// The audio half of a separated stream. AirPlay, PiP and the system volume and route UI act on
    /// `player` only, so audio does not follow the video to an external route on this path.
    private let companionAudioPlayer = AVPlayer()

    /// A short resolved ahead of the flick that will page to it, so the surface is not black while
    /// the next one resolves and buffers.
    private struct PreparedNext {
        let videoID: String
        let stream: ResolvedStream
    }

    private var preparedNext: PreparedNext?

    /// An `AVPlayerItem` does not buffer until it belongs to an `AVPlayer`, so the prefetched items
    /// have to be installed somewhere to fill. These two players exist only to hold them; they stay
    /// paused at rate zero and are never shown. The items are never handed to the real player,
    /// because AVFoundation refuses to re-associate one ("an AVPlayerItem cannot be associated with
    /// more than one instance of AVPlayer") whether they are detached with `removeAllItems()` or
    /// `replaceCurrentItem(with: nil)`; the consuming side rebuilds items on the resolved stream,
    /// which is where the seconds actually went, and the buffering here leaves the connection and
    /// the CDN warm for them.
    private let prefetchPlayer: AVQueuePlayer = {
        let p = AVQueuePlayer()
        p.isMuted = true
        p.volume = 0
        return p
    }()
    private let prefetchAudioPlayer: AVQueuePlayer = {
        let p = AVQueuePlayer()
        p.isMuted = true
        p.volume = 0
        return p
    }()

    /// How far ahead a prefetched short buffers. Enough to cover the paging gap without spending
    /// bandwidth on a video the user may never reach.
    private static let prefetchBufferDuration: TimeInterval = 2

    private var transport: Transport = .single

    /// How far ahead of now both players are told to start. Long enough that the second `setRate`
    /// call still lands before the anchor, short enough not to read as latency.
    private static let anchorLead = CMTime(value: 200, timescale: 1000)

    // MARK: - Collaborators

    let queue: QueueManager
    private let resolver: any PlaybackResolving
    private let preferences: UserPreferences
    private let log = AppLog(subsystem: "com.tankxu", category: "PlayerStateManager")

    /// Sticky "this queue is endless" intent. Set to `true` whenever the user loads a video
    /// without explicitly skipping recommendations (Home / Search / Mini-player / row taps),
    /// and `false` for curated batch actions like playlist's Play all / Shuffle all. Drives:
    ///   1. The per-load `fillQueueWithRecommendations` call in `resolveAndPlay`.
    ///   2. The auto-advance dead-end recovery in `playNext()` — when the queue runs out and
    ///      repeat is off, we fire a fresh recs fetch using the queue's last item as a seed,
    ///      then advance once new items land. That gives the requested "endless queue" feel:
    ///      whenever you reach the latest item, recommendations refill behind it.
    private var queueAcceptsRecommendations = true

    private var timeObserver: Any?
    private var timeControlStatusObservation: NSKeyValueObservation?
    private var statusCancellable: AnyCancellable?
    private var endObserver: NSObjectProtocol?
    private var itemStatusObservation: NSKeyValueObservation?
    private var itemKeepUpObservation: NSKeyValueObservation?
    private var itemPresentationSizeObservation: NSKeyValueObservation?
    private var audioItemStatusObservation: NSKeyValueObservation?
    private var audioItemKeepUpObservation: NSKeyValueObservation?
    private var itemErrorLogObservation: NSObjectProtocol?
    private var playerErrorObservation: NSKeyValueObservation?
    private var defaultRateObservation: NSKeyValueObservation?
    private var networkObserver: NSObjectProtocol?
    private var pendingResumeTime: TimeInterval?
    private var lastSavedProgressSlot: Int = -1

    init(
        queue: QueueManager = QueueManager(),
        resolver: any PlaybackResolving = PlaybackResolver(),
        preferences: UserPreferences = UserPreferences()
    ) {
        self.queue = queue
        self.resolver = resolver
        self.preferences = preferences
        self.playbackRate = preferences.playbackRate
        // Keep the audio track running when the player view goes off-screen (popup minimize, app
        // backgrounded). Without this, AVPlayer pauses video tracks as soon as their pixel buffer
        // pipeline is no longer visible, which manifests as "audio cuts out the moment you collapse
        // the mini-player." Pairs with the `.playback` AVAudioSession configured at launch.
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        companionAudioPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        // Restore the last-used playback speed. `defaultRate` is what `AVPlayerViewController`'s
        // speed menu writes, and `AVPlayer.play()` resumes at this rate (not the transient `rate`).
        // Setting it *before* installObservers keeps the KVO from firing back and re-saving the
        // same value during launch.
        player.defaultRate = Float(preferences.playbackRate)
        installObservers()
    }

    /// Tear-down hook for tests / app lifecycle. Call before releasing the manager. We avoid `deinit`
    /// here so we don't have to reach into main-actor-isolated state from a nonisolated context.
    func tearDownObservers() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let networkObserver { NotificationCenter.default.removeObserver(networkObserver) }
        timeObserver = nil
        endObserver = nil
        networkObserver = nil
        itemKeepUpObservation?.invalidate()
        itemPresentationSizeObservation?.invalidate()
        itemPresentationSizeObservation = nil
        audioItemStatusObservation?.invalidate()
        audioItemKeepUpObservation?.invalidate()
    }

    // MARK: - Public commands

    /// Loads a video for playback.
    ///
    /// - Parameter skipRecommendations: when `true`, suppresses the post-play "fill queue with
    ///   YouTube recommendations" call. Pass this from explicit batch actions that already
    ///   populated a curated queue — playlist's Play all / Shuffle all — so the user's queue
    ///   stays exactly what they chose. Default is `false` so single-video taps from Home /
    ///   Search / Mini-player still get the YouTube-app-style autoplay chain.
    /// Play a local file already on disk — used by the **Link** tab's completed downloads.
    ///
    /// **Why a separate entry point and not `load(video:)`:** the YouTube-shaped resolver in
    /// `resolveAndPlay` calls `DownloadManager.ensureDownloaded` which keys off `videoID` and
    /// looks for `Documents/<id>.mp4`. URL-fetched files live under `Documents/<title>.mp4`
    /// and don't have a YouTube `videoID`, so threading them
    /// through the normal path would either crash or silently re-trigger a yt-dlp download.
    /// This method skips resolution entirely — the file is already there, just play it.
    ///
    /// **What we skip vs the normal load path:** watch-history upsert (URL files aren't in
    /// the YouTube `WatchHistoryEntry` schema), queue recommendation fill (no related-video
    /// surface for arbitrary URLs), and `ensureDownloaded` (file is on disk).
    /// **What we keep:** `currentVideo` (synthetic so the mini-player title/subtitle still
    /// render), `miniPlayerVisible` flipped true so LNPopupUI shows the bar, NowPlayingCenter
    /// update for lock-screen artwork, and the standard observe/loadItem flow so errors and
    /// playback state still surface through the existing UI.
    func loadLocalFile(at fileURL: URL, title: String, source: String?, thumbnailURL: URL?) {
        log.info("loadLocalFile path=\(fileURL.path, privacy: .public) title=\"\(title, privacy: .public)\"")
        if isPlaying { pause() }
        if !player.items().isEmpty { player.removeAllItems() }

        // Synthetic Video so the existing mini-player + FullScreenPlayer chrome (which read
        // `currentVideo` everywhere) work without conditional branches. Channel name reuses
        // the extractor ("YouTube", "Vimeo", …) — closest analogue for arbitrary URLs.
        let synthetic = Video(
            id: "fetch-" + UUID().uuidString,
            title: title,
            channelID: "",
            channelName: source ?? "Link",
            channelThumbnailURL: nil,
            thumbnailURL: thumbnailURL,
            duration: nil,
            viewCount: nil,
            publishedAt: nil,
            descriptionSnippet: nil,
            isLive: false,
            isShort: false
        )
        currentVideo = synthetic
        // Bypass the queue's YouTube-related tracking — URL files don't participate in the
        // recommendation chain. setCurrent appends to the queue dataset for upcoming-up UI;
        // we just zero it for arbitrary files.
        queueAcceptsRecommendations = false
        miniPlayerVisible = true
        fullScreenPresented = true
        elapsed = 0
        duration = 0
        refreshArtwork(for: synthetic)

        let item = AVPlayerItem(url: fileURL)
        isCurrentVideoDownloaded = true
        qualitySource = .locked
        loadItem(item)
        updateNowPlaying()
        play()
    }

    /// Seeds the queue with the shorts feed itself and skips recommendations, because appending long-form recommendations behind the feed would make an upward flick leave Shorts.
    func loadShortsFeed(_ shorts: [Video], startingAt video: Video) {
        queue.replace(with: shorts, startAt: shorts.firstIndex(of: video) ?? 0)
        load(video, skipRecommendations: true)
    }

    /// - Parameter presentPlayer: Expands the popup for a user-selected video. Internal transport
    ///   changes pass `false` so auto-advance and the mini-player's next/previous buttons preserve
    ///   the presentation state the user chose instead of unexpectedly reopening the player.
    func load(
        _ video: Video,
        autoplay: Bool = true,
        skipRecommendations: Bool = false,
        presentPlayer: Bool = true,
        resumeTime: TimeInterval? = nil
    ) {
        log.info("load(\(video.id, privacy: .public)) autoplay=\(autoplay, privacy: .public) skipRecs=\(skipRecommendations, privacy: .public) presentPlayer=\(presentPlayer, privacy: .public) resumeTime=\(String(describing: resumeTime), privacy: .public)")
        queueAcceptsRecommendations = !skipRecommendations

        // Cancel any pending resolution task so older tasks don't race or leak
        resolveTask?.cancel()
        prefetchShortTask?.cancel()
        prefetchShortTask = nil

        // A resolution picked from the More menu applies to that one video. The next one starts
        // from the Wi-Fi / cellular preference again.
        videoQualityOverride = nil
        // Reset quality source and download state so previous video state (e.g. adaptive short URL or locked) doesn't leak!
        qualitySource = .progressive
        isCurrentVideoDownloaded = false
        appliedQuality = .auto
        actualVideoHeight = nil
        lastSavedProgressSlot = -1

        // Resume position resolution: explicit resumeTime wins; otherwise look up saved 5-second progress for non-shorts
        if let explicitResume = resumeTime {
            pendingResumeTime = explicitResume
            log.info("load: explicit resumeTime set to \(Int(explicitResume), privacy: .public)s for \(video.id, privacy: .public)")
        } else if !video.isShort {
            let saved = savedPlaybackProgress(for: video.id)
            if saved >= 5 {
                pendingResumeTime = saved
                log.info("load: resuming saved progress at \(Int(saved), privacy: .public)s for \(video.id, privacy: .public)")
            } else {
                pendingResumeTime = nil
            }
        } else {
            pendingResumeTime = nil
        }

        // Pause and tear down anything currently playing. Otherwise we'd keep streaming audio from
        // the previous video while the new one's file is downloading — which is what the user kept
        // hearing when they tapped "next" mid-download.
        if isPlaying {
            log.info("load: pausing current playback before resolving new video")
            pause()
        }
        if !player.items().isEmpty {
            log.debug("load: clearing AVQueuePlayer items (\(self.player.items().count, privacy: .public) entries)")
            player.removeAllItems()
        }
        companionAudioPlayer.pause()
        companionAudioPlayer.replaceCurrentItem(with: nil)

        // Drop stale prefetch if the newly loaded video isn't the prefetched one
        if preparedNext?.videoID != video.id {
            preparedNext = nil
            prefetchPlayer.removeAllItems()
            prefetchAudioPlayer.removeAllItems()
        }

        currentVideo = video
        // Keep the queue coherent. Fresh taps from search/home append the video; subsequent calls
        // from `playNext()` / `playPrevious()` find it already there and just update `currentIndex`.
        queue.setCurrent(video)
        miniPlayerVisible = true
        if presentPlayer {
            fullScreenPresented = true
        }
        loadState = .resolving
        // Wipe transport state from the previous video so a stray time-observer tick during the
        // transition (the periodic callback can fire AFTER currentVideo flips but BEFORE the new
        // AVPlayerItem is installed) doesn't carry the old item's elapsed/duration into a save —
        // that's what showed phantom progress bars on cells the user never played.
        elapsed = 0
        duration = 0
        refreshArtwork(for: video)
        resolveTask = Task { [weak self] in
            await self?.resolveAndPlay(video: video, autoplay: autoplay, skipRecommendations: skipRecommendations)
        }
    }

    private var resolveTask: Task<Void, Never>?
    private var prefetchShortTask: Task<Void, Never>?
    private var progressObservationTask: Task<Void, Never>?
    private var lastAdvanceTimestamp: TimeInterval = 0

    /// Polls `DownloadManager.shared.progressByVideoID` and updates `loadState` so the UI sees a
    /// live progress bar when playback is explicitly configured to download first or streaming
    /// resolution has failed. The dictionary updates synchronously via
    /// `@Observable`, but we still need an explicit poll loop because `loadState` lives on the
    /// player and SwiftUI views don't observe `DownloadManager` from this file's call site.
    private func startProgressObservation(for videoID: String) {
        progressObservationTask?.cancel()
        progressObservationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let progress = DownloadManager.shared.progressByVideoID[videoID]
                let phase = DownloadManager.shared.phaseByVideoID[videoID]
                if case .downloading = self.loadState {
                    self.loadState = .downloading(progress: progress, phase: phase)
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }

    private func stopProgressObservation() {
        progressObservationTask?.cancel()
        progressObservationTask = nil
    }

    /// Upserts a `WatchHistoryEntry` so the Library's "Recents" section reflects what the user
    /// played. Same-id taps just bump `watchedAt` so the row floats to the top. The actor hop keeps
    /// the SQL write off the main thread; @Query observers see the change automatically once the
    /// background context saves.
    private func recordWatchHistory(video: Video) {
        let videoID = video.id
        let title = video.title
        let channelName = video.channelName
        let thumbnailURL = video.thumbnailURL
        let duration = video.duration ?? 0
        let viewCount = video.viewCount
        Task {
            await PersistenceWriter.shared.upsertWatchHistory(
                videoID: videoID,
                title: title,
                channelName: channelName,
                thumbnailURL: thumbnailURL,
                duration: duration,
                viewCount: viewCount
            )
        }
    }

    func play() {
        log.info("play()")
        isPlaying = true
        switch transport {
        case .single:
            player.play()
        case .held, .anchored:
            transport = .armed(from: player.currentTime())
            readinessChanged()
        case .armed:
            readinessChanged()
        }
    }

    func pause() {
        log.info("pause()")
        player.pause()
        if transport != .single {
            companionAudioPlayer.pause()
            transport = .held
        }
        isPlaying = false
        if let currentVideo, !currentVideo.isShort {
            let isFinished = (duration > 10 && elapsed >= duration - 5) || (duration > 0 && elapsed / duration >= 0.95)
            let pos = isFinished ? 0 : quantizeToFiveSeconds(elapsed)
            savePlaybackProgress(videoID: currentVideo.id, position: pos, duration: duration)
        }
    }

    /// Resolution chosen for the video playing right now, overriding the Settings default.
    /// Cleared on every `load`, because it is a choice about one video and not a preference.
    private(set) var videoQualityOverride: VideoQuality?

    /// True strictly when the video playing is confirmed to be playing off a local on-disk file.
    private(set) var isCurrentVideoDownloaded: Bool = false

    /// Where the loaded item's picture comes from, which decides what a resolution change costs.
    private(set) var qualitySource: QualitySource = .progressive

    /// The quality the loaded item was built at. A change is only worth acting on when it moves
    /// this, which is what keeps a Wi-Fi/cellular hop from reloading an item needlessly.
    private var appliedQuality: VideoQuality = .auto

    /// False while the picture comes off disk, so the More menu can gray the Resolution entry out.
    /// In resolving state, users can always change resolution to restart resolution at that quality.
    var canChangeQuality: Bool {
        if case .resolving = loadState { return true }
        return !isCurrentVideoDownloaded && qualitySource != .locked
    }

    /// What the current video is actually capped to, whether that came from the per-video
    /// override or from the Wi-Fi / cellular preference for the connection in use.
    var activeVideoQuality: VideoQuality {
        videoQualityOverride ?? preferences.preferredQuality
    }

    /// Label displayed in the Resolution menu: shows e.g. "Auto (1080p)" when auto is active
    /// and the actual presentation height is resolved, or "Auto" / fixed quality name otherwise.
    var resolutionMenuSubtitle: String {
        if activeVideoQuality == .auto {
            if let actualVideoHeight {
                return "Auto (\(actualVideoHeight)p)"
            } else {
                return "Auto"
            }
        } else {
            return activeVideoQuality.rawValue
        }
    }

    /// The actual playback quality of the currently playing video.
    /// If an override is set and not auto, uses that.
    /// Otherwise, if actualVideoHeight is resolved, maps to the matching VideoQuality.
    /// Falls back to activeVideoQuality.
    var currentPlaybackQuality: VideoQuality {
        if let override = videoQualityOverride, override != .auto {
            return override
        }
        if activeVideoQuality != .auto {
            return activeVideoQuality
        }
        if let actualHeight = actualVideoHeight {
            return VideoQuality.from(height: actualHeight)
        }
        return activeVideoQuality
    }

    /// Picks a resolution for the current video only. Pass `nil` to go back to following Settings.
    func setVideoQuality(_ quality: VideoQuality?) {
        log.info("setVideoQuality → \(quality?.rawValue ?? "settings default", privacy: .public)")
        videoQualityOverride = quality
        applyActiveQuality()
    }

    /// Rebuilds the current item at `activeVideoQuality`, resuming where playback was.
    private func applyActiveQuality() {
        let target = activeVideoQuality
        guard let video = currentVideo else { return }

        // Local files have their resolution fixed at download time.
        if isCurrentVideoDownloaded {
            log.info("quality: item plays off disk, resolution was fixed at download time")
            return
        }

        // If currently resolving, cancel the in-flight resolution task and restart with the target quality.
        if case .resolving = loadState {
            log.info("quality: currently resolving, restarting resolution for \(video.id, privacy: .public) at \(target.rawValue, privacy: .public)")
            appliedQuality = target
            resolveTask?.cancel()
            resolveTask = Task { [weak self] in
                await self?.resolveAndPlay(video: video, autoplay: true)
            }
            return
        }

        guard target != appliedQuality else { return }
        let resumeAt = elapsed
        let wasPlaying = isPlaying

        switch qualitySource {
        case .locked:
            log.info("quality: item plays off disk, resolution was fixed at download time")
        case .adaptive(let url):
            log.info("quality: reloading manifest at \(target.rawValue, privacy: .public), resuming at \(Int(resumeAt), privacy: .public)s")
            appliedQuality = target
            swapIn(url: url, resumeAt: resumeAt, wasPlaying: wasPlaying)
        case .progressive, .separated:
            log.info("quality: re-resolving \(video.id, privacy: .public) at \(target.rawValue, privacy: .public), resuming at \(Int(resumeAt), privacy: .public)s")
            appliedQuality = target
            loadState = .resolving
            resolveTask?.cancel()
            resolveTask = Task { [weak self] in
                guard let self else { return }
                guard let stream = await self.resolveStreamingURL(videoID: video.id, quality: target) else {
                    self.log.error("quality: re-resolve failed for \(video.id, privacy: .public), keeping current stream")
                    return
                }
                guard !Task.isCancelled, self.currentVideo?.id == video.id else { return }
                do {
                    let prepared = try await self.makePlayerItem(for: stream)
                    guard !Task.isCancelled, self.currentVideo?.id == video.id else { return }
                    self.qualitySource = self.qualitySource(for: stream)
                    self.applyResolutionCap(to: prepared.videoItem)
                    self.loadItem(prepared.videoItem, companionAudioItem: prepared.audioItem)
                    self.seek(to: resumeAt)
                    if wasPlaying { self.play() }
                } catch {
                    self.log.error("quality: could not build replacement item for \(video.id, privacy: .public): \(String(describing: error), privacy: .public)")
                }
            }
        }
    }

    /// Installs a fresh item for `url` capped at the active quality and picks playback back up
    /// where it was. The seek and the conditional resume are what make a resolution change read
    /// as a switch rather than a restart.
    private func swapIn(url: URL, resumeAt: TimeInterval, wasPlaying: Bool) {
        let item = AVPlayerItem(url: url)
        applyResolutionCap(to: item)
        loadItem(item)
        seek(to: resumeAt)
        if wasPlaying { play() }
        confirmSwitch(on: item)
    }

    /// One line naming the rung AVPlayer actually settled on after a resolution change.
    ///
    /// A cap is a request against whatever rungs the ladder has, so this is what separates
    /// "the pick did nothing" from "the pick applied and the ladder bottoms out higher". It is
    /// also the check that caught the mid-item cap being ignored in the first place.
    private func confirmSwitch(on item: AVPlayerItem) {
        let target = activeVideoQuality
        Task { [weak self, weak item] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, let item, self.player.currentItem === item else { return }
            let kbps = Int((item.accessLog()?.events.last?.indicatedBitrate ?? 0) / 1000)
            self.log.info("quality: asked for \(target.rawValue, privacy: .public), serving \(Int(item.presentationSize.height), privacy: .public)p at \(kbps, privacy: .public)kbps")
        }
    }

    /// `.zero` is AVFoundation's "no limit", which is what `auto` should mean. Anything else
    /// caps the height and derives a 16:9 width, since `preferredMaximumResolution` wants a
    /// size and only the height is meaningful to the variant ladder.
    private func applyResolutionCap(to item: AVPlayerItem) {
        guard let height = activeVideoQuality.heightCap, height > 0 else {
            item.preferredMaximumResolution = .zero
            return
        }
        let capped = CGFloat(height)
        item.preferredMaximumResolution = CGSize(width: capped * 16 / 9, height: capped)
    }

    /// Updates `actualVideoHeight` from presentationSize, matching standard YouTube resolution rungs.
    private func updateActualVideoHeight(from size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let rawHeight = Int(round(min(size.width, size.height)))
        let standard: Int
        if rawHeight >= 2000 {
            standard = 2160
        } else if rawHeight >= 1350 {
            standard = 1440
        } else if rawHeight >= 950 {
            standard = 1080
        } else if rawHeight >= 650 {
            standard = 720
        } else if rawHeight >= 450 {
            standard = 480
        } else if rawHeight >= 320 {
            standard = 360
        } else if rawHeight >= 220 {
            standard = 240
        } else if rawHeight >= 120 {
            standard = 144
        } else {
            standard = rawHeight
        }
        if actualVideoHeight != standard {
            actualVideoHeight = standard
            log.info("actualVideoHeight updated: \(standard)p (raw=\(Int(size.width))x\(Int(size.height)))")
        }
    }

    /// Speeds the transport-row button cycles through, in order.
    static let playbackRateLadder: [Double] = [1.0, 1.5, 2.0]

    /// `"1x"` / `"1.5x"` / `"2x"`. Pure formatting with no words in it — render with
    /// `Text(verbatim:)` so it never reaches the string catalog (CLAUDE.md §14).
    var playbackRateLabel: String {
        String(format: "%gx", playbackRate)
    }

    /// Advances to the next speed on the ladder, wrapping back to 1x past the end. A rate the
    /// user set from `AVPlayerViewController`'s speed menu can sit off the ladder (0.5x, 1.25x);
    /// "next one above the current" lands such a rate back on the ladder instead of jumping.
    func cyclePlaybackRate() {
        let next = Self.playbackRateLadder.first { $0 > playbackRate + 0.001 } ?? Self.playbackRateLadder[0]
        setPlaybackRate(next)
    }

    /// Sets the speed for this and every subsequent video.
    ///
    /// `defaultRate` is what carries the choice forward: it belongs to the player, not the
    /// item, and `play()` resumes at it, so advancing the queue keeps the speed without any
    /// per-item re-application. It only takes effect on the *next* `play()` though, so we also
    /// write the live `rate` when something is already playing — otherwise a tap mid-video
    /// would do nothing audible until the next track.
    func setPlaybackRate(_ rate: Double) {
        guard rate > 0 else { return }
        log.info("setPlaybackRate → \(rate, privacy: .public)")
        playbackRate = rate
        player.defaultRate = Float(rate)
        switch transport {
        case .single:
            if isPlaying { player.rate = Float(rate) }
        case .anchored:
            anchor(from: player.currentTime())
        case .held, .armed:
            break
        }
        preferences.playbackRate = rate
    }

    func togglePlayPause() {
        log.info("togglePlayPause() (isPlaying=\(self.isPlaying, privacy: .public))")
        isPlaying ? pause() : play()
    }

    func seek(to seconds: TimeInterval) {
        log.info("seek(to: \(seconds, privacy: .public)s)")
        elapsed = seconds
        let time = CMTime(seconds: seconds, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        guard transport != .single else { return }
        companionAudioPlayer.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
        switch transport {
        case .armed, .anchored, .held:
            if isPlaying {
                player.pause()
                companionAudioPlayer.pause()
                // A seek empties both buffers, and the arm gate is what waits for them to refill.
                transport = .armed(from: time)
                readinessChanged()
            } else {
                transport = .held
            }
        case .single:
            break
        }
    }

    func seekRelative(by delta: TimeInterval) {
        log.info("seekRelative(by: \(delta, privacy: .public)s)")
        seek(to: max(0, min(elapsed + delta, duration)))
    }

    // MARK: - Playback Progress Tracking & Refresh

    private static let progressKeyPrefix = "freetube_progress_"
    private static let durationKeyPrefix = "freetube_duration_"

    /// Quantizes playback seconds to a 5-second boundary (e.g. 23s -> 20s).
    func quantizeToFiveSeconds(_ seconds: TimeInterval) -> TimeInterval {
        let s = Int(seconds)
        return TimeInterval(s / 5 * 5)
    }

    /// Fetches saved playback position for a video in seconds (quantized to 5s).
    func savedPlaybackProgress(for videoID: String) -> TimeInterval {
        UserDefaults.standard.double(forKey: Self.progressKeyPrefix + videoID)
    }

    /// Saves or clears progress for a video. If playback reached the end (>95% or remaining <5s), clears progress.
    private func savePlaybackProgress(videoID: String, position: TimeInterval, duration: TimeInterval) {
        let key = Self.progressKeyPrefix + videoID
        let durKey = Self.durationKeyPrefix + videoID

        let isFinished = (duration > 10 && position >= duration - 5) || (duration > 0 && position / duration >= 0.95)

        if isFinished || position < 5 {
            UserDefaults.standard.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: durKey)
            Task {
                await PersistenceWriter.shared.updatePlaybackPosition(videoID: videoID, position: 0, duration: duration)
            }
        } else {
            let quantized = quantizeToFiveSeconds(position)
            UserDefaults.standard.set(quantized, forKey: key)
            if duration > 0 {
                UserDefaults.standard.set(duration, forKey: durKey)
            }
            Task {
                await PersistenceWriter.shared.updatePlaybackPosition(videoID: videoID, position: quantized, duration: duration)
            }
        }
    }

    /// Records progress periodically (called from timeObserver, firing only on 5-second boundaries).
    private func recordPeriodicProgress() {
        guard let currentVideo, !currentVideo.isShort else { return }
        guard duration > 0, elapsed >= 0 else { return }

        let isFinished = (duration > 10 && elapsed >= duration - 5) || (elapsed / duration >= 0.95)
        if isFinished {
            if lastSavedProgressSlot != 0 {
                lastSavedProgressSlot = 0
                savePlaybackProgress(videoID: currentVideo.id, position: 0, duration: duration)
            }
            return
        }

        let slot = Int(elapsed) / 5
        if slot != lastSavedProgressSlot {
            lastSavedProgressSlot = slot
            let quantized = TimeInterval(slot * 5)
            savePlaybackProgress(videoID: currentVideo.id, position: quantized, duration: duration)
        }
    }

    /// Refreshes current video playback, reloading the stream and resuming from current progress.
    func refreshPlayback() {
        guard let video = currentVideo else { return }
        let targetTime: TimeInterval
        if elapsed >= 1 {
            targetTime = quantizeToFiveSeconds(elapsed)
            savePlaybackProgress(videoID: video.id, position: targetTime, duration: duration)
        } else {
            let saved = savedPlaybackProgress(for: video.id)
            targetTime = saved >= 5 ? saved : 0
        }
        log.info("refreshPlayback: reloading \(video.id, privacy: .public) at \(Int(targetTime), privacy: .public)s")
        load(video, autoplay: true, skipRecommendations: true, presentPlayer: false, resumeTime: targetTime > 0 ? targetTime : nil)
    }

    func playNext() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastAdvanceTimestamp > 0.3 else {
            log.notice("playNext: debounced (rapid taps)")
            return
        }
        lastAdvanceTimestamp = now

        log.info("playNext() — queue size=\(self.queue.items.count, privacy: .public) currentIndex=\(self.queue.currentIndex, privacy: .public)")
        if let next = queue.advance() {
            load(next, skipRecommendations: next.isShort, presentPlayer: false)
            return
        }
        // Queue at end. If this queue accepts recommendations and the user hasn't asked for
        // repeat-all/repeat-one, refill from the last item's recommendations and try advancing
        // again — that's the "endless queue" behavior: every time we hit the bottom, more recs
        // refill behind us.
        guard queueAcceptsRecommendations,
              queue.repeatMode == .off,
              let seed = queue.items.last else {
            log.notice("playNext: queue at end, no recs refill (acceptsRecs=\(self.queueAcceptsRecommendations, privacy: .public), repeat=\(String(describing: self.queue.repeatMode), privacy: .public))")
            return
        }
        log.info("playNext: queue at end, refilling recs from seed=\(seed.id, privacy: .public)")
        Task { [weak self] in
            guard let self else { return }
            let countBefore = self.queue.items.count
            await self.fillQueueWithRecommendations(for: seed)
            guard self.queue.items.count > countBefore else {
                self.log.notice("playNext: refill produced no new items, giving up")
                return
            }
            if let next = self.queue.advance() {
                self.load(next, skipRecommendations: next.isShort, presentPlayer: false)
            }
        }
    }

    func playPrevious() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastAdvanceTimestamp > 0.3 else {
            log.notice("playPrevious: debounced (rapid taps)")
            return
        }
        lastAdvanceTimestamp = now

        log.info("playPrevious() — queue size=\(self.queue.items.count, privacy: .public) currentIndex=\(self.queue.currentIndex, privacy: .public)")
        guard let previous = queue.previous() else {
            log.notice("playPrevious: at start of queue, nothing to go back to")
            return
        }
        load(previous, skipRecommendations: previous.isShort, presentPlayer: false)
    }

    func dismiss() {
        log.info("dismiss()")
        pause()
        miniPlayerVisible = false
        fullScreenPresented = false
        currentVideo = nil
        loadState = .idle
        player.removeAllItems()
        companionAudioPlayer.replaceCurrentItem(with: nil)
        transport = .single
        NowPlayingCenter.clear()
    }

    // MARK: - Internals

    /// Swap the player to a new item using the `AVQueuePlayer`-correct pattern. `replaceCurrentItem`
    /// is documented to be a no-op when the player's internal queue is empty (which is our usual
    /// state since the playable URL is short-lived and we never preload), so we always tear the
    /// queue down to nothing first and then insert. Also wires KVO so we hear about decode/auth
    /// failures the moment they happen (CoreMedia's `CFByteFlume err=-12939` style messages don't
    /// surface a structured `NSError` otherwise).
    private func loadItem(_ item: AVPlayerItem, companionAudioItem: AVPlayerItem? = nil) {
        log.info("loadItem: removeAllItems + insert (asset=\(Self.assetLabel(for: item), privacy: .public))")
        prefetchPlayer.removeAllItems()
        prefetchAudioPlayer.removeAllItems()
        player.removeAllItems()

        var targetItem = item
        if !player.canInsert(targetItem, after: nil) {
            log.warning("loadItem: item cannot be inserted (already attached), cloning asset")
            targetItem = AVPlayerItem(asset: item.asset)
        }

        guard player.canInsert(targetItem, after: nil) else {
            log.error("loadItem: still cannot insert item into player, aborting insert")
            return
        }
        player.insert(targetItem, after: nil)
        companionAudioPlayer.pause()
        companionAudioPlayer.replaceCurrentItem(with: companionAudioItem)
        transport = companionAudioItem == nil ? .single : .held
        player.automaticallyWaitsToMinimizeStalling = true
        companionAudioPlayer.automaticallyWaitsToMinimizeStalling = true
        log.debug("loadItem: queue size after insert=\(self.player.items().count, privacy: .public)")
        loadState = .buffering
        observe(item: targetItem)
        observeCompanionAudio(item: companionAudioItem)
        Task { await selectOriginalAudioTrack(for: targetItem) }
    }

    /// A player allowed to wait out a stall ignores `setRate(_:time:atHostTime:)` and raises
    /// `NSInvalidArgumentException` for a non-zero rate, so the pair gives up automatic stall
    /// avoidance here rather than on load. Both items have already buffered by this point, and
    /// leaving the flag alone while they do keeps their loading behavior at the default.
    private func anchor(from mediaTime: CMTime) {
        player.automaticallyWaitsToMinimizeStalling = false
        companionAudioPlayer.automaticallyWaitsToMinimizeStalling = false
        // An item that has not reached `readyToPlay` reports a non-numeric current time, and the
        // first anchor is armed from exactly that moment.
        let startAt = mediaTime.isNumeric ? mediaTime : .zero
        let hostTime = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), Self.anchorLead)
        let rate = Float(playbackRate)
        player.setRate(rate, time: startAt, atHostTime: hostTime)
        companionAudioPlayer.setRate(rate, time: startAt, atHostTime: hostTime)
        transport = .anchored(takingEffectAt: hostTime)
    }

    private var bothItemsReady: Bool {
        guard let video = player.currentItem, let audio = companionAudioPlayer.currentItem else {
            return false
        }
        return video.status == .readyToPlay && audio.status == .readyToPlay
            && video.isPlaybackLikelyToKeepUp && audio.isPlaybackLikelyToKeepUp
    }

    private func readinessChanged() {
        switch transport {
        case .single:
            if player.currentItem?.status == .readyToPlay { loadState = .readyToPlay }
        case .held, .anchored:
            if bothItemsReady { loadState = .readyToPlay }
        case .armed(let mediaTime):
            guard bothItemsReady else { return }
            loadState = .readyToPlay
            anchor(from: mediaTime)
        }
    }

    /// Names an item's asset for the log without leaking it. A YouTube HLS URL carries its
    /// signature in the *path* as well as the query, so the whole URL is sensitive (CLAUDE.md §2.6)
    /// and only the host can be printed.
    private static func assetLabel(for item: AVPlayerItem) -> String {
        guard let url = (item.asset as? AVURLAsset)?.url else { return "asset" }
        return url.isFileURL ? url.lastPathComponent : (url.host ?? "remote")
    }

    /// Forces the original-language audio on videos YouTube has auto-dubbed.
    ///
    /// AVPlayer picks by device language here, because a dubbed video's renditions are all
    /// `DEFAULT=NO` and the selection group therefore has no default option. `OriginalAudioTrack`
    /// carries the reasoning and reads the marker out of the HLS master playlist, since
    /// `AVMediaSelectionOption.displayName` arrives formulated with the marker stripped —
    /// verified against a 22-track video, where the original reached us as plain `"English"`.
    ///
    /// Automatic selection is deliberately left on and overridden only for this group, and only
    /// once a track has positively been matched. Where the marker is absent, AVPlayer's own
    /// choice beats a guess of ours.
    private func selectOriginalAudioTrack(for item: AVPlayerItem) async {
        guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible),
              group.options.count > 1
        else { return }
        guard let url = (item.asset as? AVURLAsset)?.url,
              let tag = await OriginalAudioTrack.languageTag(inMasterPlaylistAt: url)
        else {
            log.info("audio: \(group.options.count, privacy: .public) tracks, no original marker in playlist")
            return
        }
        guard let original = group.options.first(where: { matchesLanguage(tag, $0) }) else {
            log.info("audio: original is \(tag, privacy: .public) but no track carries that tag")
            return
        }
        log.info("audio: selecting original \(tag, privacy: .public) (\(original.displayName, privacy: .public)) of \(group.options.count, privacy: .public) tracks")
        item.select(original, in: group)
    }

    /// The manifest's `LANGUAGE` and AVFoundation's `extendedLanguageTag` come from the same
    /// attribute, so they normally match outright. The prefix comparison is there for the case
    /// where one side carries a region or script subtag the other drops.
    private func matchesLanguage(_ tag: String, _ option: AVMediaSelectionOption) -> Bool {
        guard let optionTag = option.extendedLanguageTag else { return false }
        if optionTag.caseInsensitiveCompare(tag) == .orderedSame { return true }
        let base = { (value: String) in value.split(separator: "-").first.map(String.init) ?? value }
        return base(optionTag).caseInsensitiveCompare(base(tag)) == .orderedSame
    }

    private func observe(item: AVPlayerItem) {
        itemStatusObservation?.invalidate()
        itemKeepUpObservation?.invalidate()
        itemPresentationSizeObservation?.invalidate()
        if let token = itemErrorLogObservation { NotificationCenter.default.removeObserver(token) }

        itemPresentationSizeObservation = item.observe(\.presentationSize, options: [.new, .initial]) { [weak self] item, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.player.currentItem === item else { return }
                self.updateActualVideoHeight(from: item.presentationSize)
            }
        }

        itemStatusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            guard let self else { return }
            Task { @MainActor in
                switch item.status {
                case .unknown:
                    self.log.info("AVPlayerItem status: unknown")
                case .readyToPlay:
                    self.log.info("AVPlayerItem status: readyToPlay (duration=\(item.duration.seconds, privacy: .public)s)")
                    guard self.player.currentItem === item else { return }
                    self.updateActualVideoHeight(from: item.presentationSize)
                    self.readinessChanged()
                case .failed:
                    let err = item.error as NSError?
                    self.log.error("AVPlayerItem status: FAILED domain=\(err?.domain ?? "?", privacy: .public) code=\(err?.code ?? 0, privacy: .public) info=\(String(describing: err?.userInfo), privacy: .public)")
                    guard self.player.currentItem === item else { return }
                    self.player.pause()
                    self.isPlaying = false
                    self.loadState = .failed("Couldn't play this stream. You can still use Download to save this video.")
                @unknown default:
                    break
                }
            }
        }

        itemKeepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new, .initial]) { [weak self] item, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.player.currentItem === item else { return }
                self.readinessChanged()
            }
        }

        itemErrorLogObservation = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            guard let entry = item?.errorLog()?.events.last else { return }
            self?.log.error("AVPlayerItem error-log: domain=\(entry.errorDomain, privacy: .public) code=\(entry.errorStatusCode, privacy: .public) comment=\(entry.errorComment ?? "", privacy: .public) URI=\(entry.uri ?? "", privacy: .public)")
        }
    }

    private func observeCompanionAudio(item: AVPlayerItem?) {
        audioItemStatusObservation?.invalidate()
        audioItemKeepUpObservation?.invalidate()
        guard let item else { return }
        audioItemStatusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] item, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.companionAudioPlayer.currentItem === item else { return }
                if item.status == .failed {
                    let error = item.error as NSError?
                    self.log.error("Companion audio status: FAILED domain=\(error?.domain ?? "?", privacy: .public) code=\(error?.code ?? 0, privacy: .public)")
                    self.pause()
                    self.loadState = .failed("Couldn't play this stream. You can still use Download to save this video.")
                    return
                }
                self.log.info("Companion audio status: \(item.status == .readyToPlay ? "readyToPlay" : "unknown", privacy: .public)")
                self.readinessChanged()
            }
        }
        audioItemKeepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new, .initial]) { [weak self] item, _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.companionAudioPlayer.currentItem === item else { return }
                self.readinessChanged()
            }
        }
    }

    private func resolveAndPlay(video: Video, autoplay: Bool, skipRecommendations: Bool = false) async {
        log.info("resolveAndPlay: start for \(video.id, privacy: .public)")
        guard !Task.isCancelled else { return }
        if let slot = preparedNext, slot.videoID == video.id {
            preparedNext = nil
            prefetchPlayer.removeAllItems()
            prefetchAudioPlayer.removeAllItems()
            if let prepared = try? await makePlayerItem(for: slot.stream), currentVideo?.id == video.id {
                guard !Task.isCancelled else { return }
                appliedQuality = activeVideoQuality
                log.info("shorts prefetch: consuming prepared stream for \(video.id, privacy: .public)")
                startPlayback(
                    video: video,
                    prepared: prepared,
                    stream: slot.stream,
                    isLocal: false,
                    autoplay: autoplay,
                    skipRecommendations: skipRecommendations
                )
                return
            }
        }
        if preparedNext != nil {
            preparedNext = nil
            prefetchPlayer.removeAllItems()
            prefetchAudioPlayer.removeAllItems()
        }
        // Playback is stream-first so tapping Play starts quickly and does not silently create an
        // offline file. Existing downloads still win because they are instant and work offline.
        // Users can opt back into download-first behavior in Settings. If the preferred remote
        // path is unavailable, the download pipeline remains the final compatibility fallback.
        let requestedQuality = activeVideoQuality
        appliedQuality = requestedQuality
        let stream: ResolvedStream
        let isLocal: Bool
        if let localURL = DownloadManager.shared.localFile(for: video.id) {
            stream = ResolvedStream(url: localURL, isAdaptive: false)
            isLocal = true
            log.info("resolveAndPlay: cache hit for \(video.id, privacy: .public)")
        } else if preferences.alwaysDownloadBeforePlayback {
            do {
                stream = ResolvedStream(url: try await downloadForPlayback(video), isAdaptive: false)
                isLocal = true
            } catch {
                guard !Task.isCancelled else { return }
                log.error("resolveAndPlay: download-first path failed for \(video.id, privacy: .public): \(String(describing: error), privacy: .public) — trying remote stream")
                guard let remote = await resolveStreamingURL(videoID: video.id, quality: requestedQuality) else {
                    guard !Task.isCancelled else { return }
                    log.error("resolveAndPlay: streaming fallback also unavailable for \(video.id, privacy: .public)")
                    loadState = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
                    return
                }
                stream = remote
                isLocal = false
                log.info("resolveAndPlay: remote fallback selected for \(video.id, privacy: .public)")
            }
        } else if let remote = await resolveStreamingURL(videoID: video.id, quality: requestedQuality) {
            stream = remote
            isLocal = false
            log.info("resolveAndPlay: remote stream selected for \(video.id, privacy: .public)")
        } else {
            guard !Task.isCancelled else { return }
            // Streaming mode must never silently turn a Play tap into a full persistent download.
            // The old fallback is exactly why the UI still showed "Downloading…" even though the
            // setting promised immediate streaming. Keep explicit downloads behind the Download
            // button (or the user-selected download-before-playback setting) and surface a useful
            // error here instead.
            log.error("resolveAndPlay: no remote stream for \(video.id, privacy: .public); refusing implicit download")
            loadState = .failed("Couldn't resolve a playable stream. You can still use Download to save this video.")
            return
        }
        guard !Task.isCancelled, currentVideo?.id == video.id else { return }
        let prepared: PreparedPlayback
        do {
            prepared = try await makePlayerItem(for: stream)
        } catch {
            guard !Task.isCancelled else { return }
            log.error("resolveAndPlay: could not build player item for \(video.id, privacy: .public): \(String(describing: error), privacy: .public)")
            loadState = .failed("Couldn't prepare this stream for playback. You can still use Download to save this video.")
            return
        }
        guard !Task.isCancelled, currentVideo?.id == video.id else { return }
        startPlayback(
            video: video,
            prepared: prepared,
            stream: stream,
            isLocal: isLocal,
            autoplay: autoplay,
            skipRecommendations: skipRecommendations
        )
    }

    /// The half of `resolveAndPlay` that runs once an item exists, shared by the resolve path and
    /// the prefetch-slot fast path.
    private func startPlayback(
        video: Video,
        prepared: PreparedPlayback,
        stream: ResolvedStream,
        isLocal: Bool,
        autoplay: Bool,
        skipRecommendations: Bool
    ) {
        isCurrentVideoDownloaded = isLocal
        qualitySource = isLocal ? .locked : qualitySource(for: stream)
        applyResolutionCap(to: prepared.videoItem)
        loadItem(prepared.videoItem, companionAudioItem: prepared.audioItem)
        if let resumeAt = pendingResumeTime, resumeAt >= 5 {
            pendingResumeTime = nil
            log.info("startPlayback: resuming \(video.id, privacy: .public) from \(Int(resumeAt), privacy: .public)s")
            seek(to: resumeAt)
        }
        updateNowPlaying()
        if autoplay { play() }
        recordWatchHistory(video: video)
        log.info("resolveAndPlay: finished happy-path for \(video.id, privacy: .public)")
        if video.isShort {
            prefetchShortTask?.cancel()
            prefetchShortTask = Task { [weak self] in await self?.prefetchNextShort() }
        }
        // Fire-and-forget queue fill — uses YouTube's `/next` (WEB) endpoint, independent of the
        // resolver's `/player` (IOS) endpoint, so it can't interfere with playback that's already
        // running. Failures are logged but never surface to the user; queue stays as-is on error.
        //
        // Suppressed only when the caller explicitly asks (playlist's Play all / Shuffle all).
        // Every other entry point — single video taps from Home/Search/Mini-player, queue-row
        // taps, Next/Previous, and even tapping an individual playlist video — gets the
        // autoplay-style recommendation fill, so the player keeps advancing past the seed.
        // In download-first mode, background-prefetch the **single** next queue item so it's ready
        // when the user taps Next (or auto-advance kicks in). We deliberately only preload one —
        // `PythonRunner` serializes every yt-dlp invocation and we don't want a long preload chain blocking the user's
        // explicit play taps. The current item is already fully on disk and playing from local
        // file at this point, so kicking off the next download doesn't interrupt anything.
        //
        // **Ordering matters.** For non-playlist taps, the queue starts with just `[currentVideo]`
        // — recommendations haven't arrived yet. If we fire prefetch here unconditionally,
        // `queue.upcomingItems(count: 1)` returns empty and the prefetch silently no-ops. So:
        //   - Playlist Play All / Shuffle All path (`skipRecommendations: true`): the caller has
        //     pre-populated the queue, so prefetch can run immediately.
        //   - Default path (recommendations enabled): defer prefetch to the tail of the
        //     recommendations Task so it sees the freshly-appended "up next".
        if !skipRecommendations {
            Task { [weak self] in
                await self?.fillQueueWithRecommendations(for: video)
                await self?.prefetchNextUpcoming()
            }
        } else {
            if video.publishedRelative?.isEmpty != false, video.publishedAt == nil {
                Task { [weak self] in
                    await self?.loadMissingMetadata(for: video)
                }
            }
            prefetchNextUpcoming()
        }
    }

    /// Resolves and starts buffering the next short so a flick pages to a picture instead of black.
    /// Distinct from `prefetchNextUpcoming`, which downloads a file with yt-dlp and only runs in
    /// download-before-playback mode; this one is streaming-only and always on for shorts.
    ///
    /// Speculative, so every failure is silent: it must never surface an error or touch `loadState`.
    private func prefetchNextShort() async {
        guard !Task.isCancelled else { return }
        guard let next = queue.upcomingItems(count: 1).first, next.isShort else { return }
        guard preparedNext?.videoID != next.id else { return }
        guard let stream = await resolveStreamingURL(videoID: next.id, quality: activeVideoQuality) else { return }
        guard !Task.isCancelled else { return }
        guard let prepared = try? await makePlayerItem(for: stream) else { return }
        guard !Task.isCancelled else { return }
        prepared.videoItem.preferredForwardBufferDuration = Self.prefetchBufferDuration
        prepared.audioItem?.preferredForwardBufferDuration = Self.prefetchBufferDuration
        prefetchPlayer.removeAllItems()
        prefetchAudioPlayer.removeAllItems()
        prefetchPlayer.insert(prepared.videoItem, after: nil)
        if let audioItem = prepared.audioItem { prefetchAudioPlayer.insert(audioItem, after: nil) }
        preparedNext = PreparedNext(videoID: next.id, stream: stream)
        log.info("shorts prefetch: buffering \(next.id, privacy: .public)")
    }

    /// Fires `DownloadManager.ensureDownloaded` for just the next queued video, in the background.
    /// Idempotent: returns instantly if the file is already on disk, and coalesces with any
    /// existing in-flight download for the same ID, so re-prefetching on every successful play is
    /// cheap.
    ///
    /// Available only in download-before-playback mode and user-gated by
    /// `UserPreferences.prefetchNextInQueue`. Streaming mode never silently writes queue items to
    /// disk.
    private func prefetchNextUpcoming() {
        guard preferences.alwaysDownloadBeforePlayback else {
            log.debug("prefetch: streaming mode, skipping")
            return
        }
        guard preferences.prefetchNextInQueue else {
            log.debug("prefetch: disabled in settings, skipping")
            return
        }
        guard let next = queue.upcomingItems(count: 1).first else { return }
        log.info("prefetch: queuing \(next.id, privacy: .public) for background download")
        Task { [preferredQuality = preferences.preferredQuality] in
            _ = try? await DownloadManager.shared.ensureDownloaded(
                video: next,
                quality: preferredQuality
            )
        }
    }

    /// Runs the persistent download path for playback and keeps the player's progress overlay in
    /// sync. This is used only when the user opted into download-first playback or when no remote
    /// stream could be resolved.
    private func downloadForPlayback(_ video: Video) async throws -> URL {
        loadState = .downloading(progress: 0, phase: nil)
        startProgressObservation(for: video.id)
        defer { stopProgressObservation() }
        let url = try await DownloadManager.shared.ensureDownloaded(
            video: video,
            quality: activeVideoQuality,
            priority: .userInitiated
        )
        log.info("resolveAndPlay: downloaded local file for \(video.id, privacy: .public)")
        return url
    }

    /// Remote URL resolver. Walks five tiers, returning the first one that produces a URL
    /// `AVPlayer` can open directly:
    ///   1. iOS-client HLS manifest (adaptive bitrate, best playback experience)
    ///   2. iOS-client progressive MP4 (muxed audio+video, no n-decoding needed)
    ///   3. TVHTML5 HLS manifest
    ///   4. TVHTML5 progressive MP4
    ///   5. yt-dlp metadata-only extraction, preferring its master HLS manifest
    ///
    /// Why HLS is preferred: HLS chunks use short-lived signatures attached to the manifest
    /// rather than the player.js-derived `n` cipher, and YouTube doesn't typically PoT-stamp
    /// HLS the way it does DASH. When HLS isn't exposed (some kids/family content), the iOS
    /// client's `defaultFormats` still include direct progressive URLs that work without the
    /// player.js scrape — that's our second tier. Returns nil only when all four tiers fail.
    private func resolveStreamingURL(videoID: String, quality: VideoQuality) async -> ResolvedStream? {
        guard !Task.isCancelled else { return nil }
        let service = VideoService()
        if let info = try? await service.fetchInfo(id: videoID) {
            guard !Task.isCancelled else { return nil }
            if let hls = info.streamingURL, await Self.validateHLSMaster(hls) {
                return ResolvedStream(url: hls, isAdaptive: true)
            }
            logFormats(videoID: videoID, source: "IOS", formats: info.formats)
            if let progressive = Self.pickProgressiveURL(from: info.formats, maxHeight: quality.fixedEncodeHeightCap) {
                return ResolvedStream(url: progressive, isAdaptive: false)
            }
        }
        guard !Task.isCancelled else { return nil }
        if let info = try? await service.fetchInfoViaTVHTML5(id: videoID) {
            guard !Task.isCancelled else { return nil }
            if let hls = info.streamingURL, await Self.validateHLSMaster(hls) {
                return ResolvedStream(url: hls, isAdaptive: true)
            }
            logFormats(videoID: videoID, source: "TVHTML5", formats: info.formats)
            if let progressive = Self.pickProgressiveURL(from: info.formats, maxHeight: quality.fixedEncodeHeightCap) {
                return ResolvedStream(url: progressive, isAdaptive: false)
            }
            // CRITICAL: TVHTML5 provides video-only + audio-only DASH MP4 formats free of Proof-of-Origin-Token.
            // Playing them via companionAudioPlayer starts instantly (~200ms) without falling back to yt-dlp!
            if let separated = Self.pickSeparatedStream(from: info.formats, maxHeight: quality.fixedEncodeHeightCap) {
                log.info("resolveStreamingURL: TVHTML5 separated stream selected for \(videoID, privacy: .public)")
                return separated
            }
        }
        guard !Task.isCancelled else { return nil }

        // YouTubeKit's player clients increasingly return only PoT-locked adaptive formats. The
        // download pipeline already has a maintained yt-dlp + JavaScript challenge bridge, so use
        // its metadata-only `extract_info(download=False)` path as the final stream resolver. A
        // format-level HLS URL is usually video-only; `manifest_url` is the master playlist that
        // advertises both video variants and audio renditions, which AVPlayer combines natively.
        do {
            log.info("resolveStreamingURL: falling back to yt-dlp probe for \(videoID, privacy: .public)")
            let media = try await Self.withTimeout(seconds: 15) {
                try await YtDlpInfoService().probe(
                    url: "https://www.youtube.com/watch?v=\(videoID)"
                )
            }
            guard !Task.isCancelled else { return nil }
            if let manifest = media.formats.compactMap(\.manifestURL).first,
               await Self.validateHLSMaster(manifest) {
                log.info("resolveAndPlay: yt-dlp master HLS selected for \(videoID, privacy: .public)")
                return ResolvedStream(url: manifest, isAdaptive: true)
            }
            if let separated = Self.pickSeparatedStream(
                from: media.formats,
                maxHeight: quality.fixedEncodeHeightCap
            ) {
                log.info("resolveAndPlay: yt-dlp adaptive pair selected for \(videoID, privacy: .public)")
                return separated
            }
            if let progressive = media.formats
                .filter({ $0.isProgressive && $0.protocolKind == .https && $0.url != nil })
                .filter({ ($0.height ?? .max) <= quality.fixedEncodeHeightCap })
                .sorted(by: { ($0.height ?? 0) > ($1.height ?? 0) })
                .first?.url {
                log.info("resolveAndPlay: yt-dlp progressive stream selected for \(videoID, privacy: .public)")
                return ResolvedStream(url: progressive, isAdaptive: false)
            }
            log.notice("resolveAndPlay: yt-dlp returned no AVPlayer-compatible stream for \(videoID, privacy: .public)")
        } catch {
            log.error("resolveAndPlay: yt-dlp stream probe failed or timed out for \(videoID, privacy: .public): \(String(describing: error), privacy: .public)")
        }
        return nil
    }

    private struct TimeoutError: LocalizedError {
        var errorDescription: String? { "Operation timed out." }
    }

    /// Runs `operation` under a hard deadline and abandons it when the deadline passes.
    ///
    /// Deliberately unstructured. A `withThrowingTaskGroup` cannot return until every child task
    /// has finished, so racing a `Task.sleep` against the operation inside a group does nothing
    /// when the operation is stuck somewhere uncancellable — which is exactly the case here. The
    /// yt-dlp probe runs synchronous CPython on `PythonRunner`'s serial executor and Python has no
    /// safe interrupt point (CLAUDE.md §15.1), so a wedged interpreter used to hold the group open
    /// past the deadline forever and leave the player pinned on `.resolving`.
    ///
    /// The work task is detached so the deadline can release the caller while it keeps running.
    /// Whatever it eventually produces is discarded.
    private nonisolated static func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let relay = FirstOutcome<T>()
        let work = Task.detached(priority: .utility) {
            do {
                let value = try await operation()
                await relay.settle(.success(value))
            } catch {
                await relay.settle(.failure(error))
            }
        }
        let deadline = Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            await relay.settle(.failure(TimeoutError()))
        }
        defer {
            work.cancel()
            deadline.cancel()
        }
        return try await relay.outcome.get()
    }

    /// One-shot relay that hands the caller whichever of two racing tasks reports back first.
    private actor FirstOutcome<T: Sendable> {
        private var settled: Result<T, Error>?
        private var waiter: CheckedContinuation<Result<T, Error>, Never>?

        var outcome: Result<T, Error> {
            get async {
                if let settled { return settled }
                return await withCheckedContinuation { waiter = $0 }
            }
        }

        func settle(_ result: Result<T, Error>) {
            guard settled == nil else { return }
            settled = result
            waiter?.resume(returning: result)
            waiter = nil
        }
    }

    /// Dumps a one-line digest for each format so we can see what YouTube actually returned for
    /// content where the current heuristics produced no playable URL. Strips the URL down to its
    /// path prefix and the presence/absence of the `n=` cipher parameter — full URLs are sensitive
    /// (time-limited signed) and would leak into logs unredacted otherwise.
    private func logFormats(videoID: String, source: String, formats: [VideoFormat]) {
        log.info("formats[\(source, privacy: .public)] id=\(videoID, privacy: .public) count=\(formats.count, privacy: .public)")
        for f in formats {
            let hasURL = f.url != nil
            let hasN: Bool = {
                guard let q = f.url?.query else { return false }
                return q.contains("&n=") || q.hasPrefix("n=")
            }()
            let kind: String = f.containsBothTracks ? "muxed" : (f.isVideoOnly ? "videoOnly" : (f.isAudioOnly ? "audioOnly" : "?"))
            log.info("  itag=\(f.id, privacy: .public) kind=\(kind, privacy: .public) h=\(f.height ?? -1, privacy: .public) mime=\(f.mimeType, privacy: .public) hasURL=\(hasURL, privacy: .public) hasN=\(hasN, privacy: .public)")
        }
    }

    /// Picks the highest-quality progressive (audio+video muxed) format within the user's
    /// quality ceiling. AVPlayer can play these directly via `AVPlayerItem(url:)`; the audio-only
    /// and video-only adaptive streams would need an AVMutableComposition setup, which we skip
    /// here on purpose — this is the streaming-fallback path, not a full DASH player.
    private static func pickProgressiveURL(from formats: [VideoFormat], maxHeight: Int) -> URL? {
        formats
            .filter { $0.containsBothTracks && $0.url != nil }
            .filter { ($0.height ?? .max) <= maxHeight }
            .sorted { ($0.height ?? 0) > ($1.height ?? 0) }
            .first?
            .url
    }

    /// Chooses an AVFoundation-compatible video/audio pair. H.264 is required because YouTubeKit
    /// documents that AV1 cannot be inserted into AVMutableComposition.
    private static func pickSeparatedStream(from formats: [VideoFormat], maxHeight: Int) -> ResolvedStream? {
        let videos = formats
            .filter { $0.isVideoOnly && $0.url != nil }
            .filter { ($0.height ?? .max) <= maxHeight }
            .filter { $0.mimeType.lowercased().contains("mp4") }
        let h264 = videos.filter { $0.codec?.lowercased().hasPrefix("avc1") == true }
        guard let video = (h264.isEmpty ? videos.filter { $0.codec?.lowercased().hasPrefix("av01") != true } : h264)
            .sorted(by: {
                if ($0.height ?? 0) != ($1.height ?? 0) { return ($0.height ?? 0) > ($1.height ?? 0) }
                return ($0.bitrate ?? 0) > ($1.bitrate ?? 0)
            })
            .first,
              let videoURL = video.url
        else { return nil }

        let audioCandidates = formats.filter {
            $0.isAudioOnly && $0.url != nil && $0.mimeType.lowercased().contains("mp4")
        }
        let original = audioCandidates.filter { $0.audioLocaleID == nil && $0.isAutoDubbed != true }
        let accountDefault = audioCandidates.filter { $0.isDefaultAudio == true }
        // No DRC tie-break here, unlike the yt-dlp overload: YouTubeKit carries no `isDrc` flag and
        // its synthesized format ids drop yt-dlp's `-drc` suffix, so the two are indistinguishable.
        guard let audio = (original.isEmpty ? (accountDefault.isEmpty ? audioCandidates : accountDefault) : original)
            .sorted(by: { ($0.bitrate ?? 0) > ($1.bitrate ?? 0) })
            .first,
              let audioURL = audio.url
        else { return nil }

        return ResolvedStream(url: videoURL, audioURL: audioURL, isAdaptive: false)
    }

    private static func pickSeparatedStream(from formats: [RemoteFormat], maxHeight: Int) -> ResolvedStream? {
        let videoCandidates = formats.filter {
            $0.isVideoOnly
                && $0.protocolKind == .https
                && $0.url != nil
                && ($0.height ?? .max) <= maxHeight
        }
        let h264 = videoCandidates.filter { ($0.vcodec ?? "").lowercased().hasPrefix("avc1") }
        let mp4 = videoCandidates.filter { $0.ext.lowercased() == "mp4" }
        let videoPool = h264.isEmpty ? (mp4.isEmpty ? videoCandidates : mp4) : h264
        guard let video = videoPool.sorted(by: {
            if ($0.height ?? 0) != ($1.height ?? 0) {
                return ($0.height ?? 0) > ($1.height ?? 0)
            }
            return ($0.vbr ?? 0) > ($1.vbr ?? 0)
        }).first, let videoURL = video.url else { return nil }

        let audioCandidates = formats.filter {
            $0.isAudioOnly && $0.protocolKind == .https && $0.url != nil
        }
        let mp4Audio = audioCandidates.filter {
            let ext = $0.ext.lowercased()
            return ext == "m4a" || ext == "mp4"
        }
        let audioPool = mp4Audio.isEmpty ? audioCandidates : mp4Audio
        guard let audio = audioPool.sorted(by: {
            if ($0.abr ?? 0) != ($1.abr ?? 0) { return ($0.abr ?? 0) > ($1.abr ?? 0) }
            return !$0.isDRC && $1.isDRC
        }).first, let audioURL = audio.url else {
            return nil
        }
        return ResolvedStream(
            url: videoURL,
            audioURL: audioURL,
            userAgent: video.userAgent,
            audioUserAgent: audio.userAgent,
            isAdaptive: false
        )
    }

    /// A separated stream arrives as two signed URLs, played on two players kept together by
    /// anchoring both to the host clock rather than by seeking either into line.
    ///
    /// Remote separated DASH MP4 containers with `sidx` trigger ~170 serial metadata probes from
    /// AVFoundation. `DASHResourceLoaderDelegate` pools HTTP connections and bounds range requests,
    /// collapsing ~187 individual TLS handshakes down to 1-2 connections and reducing startup
    /// buffering from ~60s to ~1.6s.
    private func makePlayerItem(for stream: ResolvedStream) async throws -> PreparedPlayback {
        let videoItem = AVPlayerItem(asset: streamingAsset(url: stream.url, userAgent: stream.userAgent))
        guard let audioURL = stream.audioURL else {
            return PreparedPlayback(videoItem: videoItem, audioItem: nil)
        }
        let audioItem = AVPlayerItem(asset: streamingAsset(url: audioURL, userAgent: stream.audioUserAgent))
        return PreparedPlayback(videoItem: videoItem, audioItem: audioItem)
    }

    private let dashLoaderQueue = DispatchQueue(label: "com.tankxu.dashloader", qos: .userInitiated)

    private func streamingAsset(url: URL, userAgent: String?) -> AVURLAsset {
        let isHLS = url.path.hasSuffix(".m3u8") || url.absoluteString.contains(".m3u8")
        if !isHLS, !url.isFileURL, let rewritten = DASHResourceLoaderDelegate.rewrite(url) {
            var options: [String: Any] = [:]
            if let userAgent {
                options["AVURLAssetHTTPHeaderFieldsKey"] = ["User-Agent": userAgent]
            }
            let asset = AVURLAsset(url: rewritten, options: options.isEmpty ? nil : options)
            asset.resourceLoader.setDelegate(DASHResourceLoaderDelegate.shared, queue: dashLoaderQueue)
            return asset
        }

        guard let userAgent else { return AVURLAsset(url: url) }
        return AVURLAsset(
            url: url,
            options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": userAgent]]
        )
    }

    private func qualitySource(for stream: ResolvedStream) -> QualitySource {
        if stream.isAdaptive { return .adaptive(stream.url) }
        if stream.audioURL != nil { return .separated }
        return .progressive
    }

    /// YouTube can return HTTP 200 for a master whose child playlists all return 404, which
    /// AVPlayer reports only after the resolver has already declared success.
    ///
    /// Only the master is read whole, because its references have to be parsed. The children are
    /// range-probed and run together: reading them in full, one after another, spent roughly 420 KB
    /// and three serial round trips before playback could start on every HLS video.
    private nonisolated static func validateHLSMaster(_ url: URL) async -> Bool {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 12
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        guard let master = await fetchPlaylist(at: url, session: session) else { return false }
        let references = playlistReferences(in: master, relativeTo: url)
        guard let videoURL = references.video.first else { return false }
        async let videoReachable = probePlaylist(at: videoURL, session: session)
        async let audioReachable = anyPlaylistReachable(references.audio, session: session)
        let (video, audio) = await (videoReachable, audioReachable)
        return video && audio
    }

    /// A master can advertise a dozen language renditions, so they are probed together.
    private nonisolated static func anyPlaylistReachable(_ urls: [URL], session: URLSession) async -> Bool {
        guard !urls.isEmpty else { return true }
        return await withTaskGroup(of: Bool.self) { group in
            for url in urls {
                group.addTask { await probePlaylist(at: url, session: session) }
            }
            for await reachable in group where reachable {
                group.cancelAll()
                return true
            }
            return false
        }
    }

    /// A server that ignores the range header answers 200 with the whole body, which is equally
    /// conclusive, so both codes count.
    private nonisolated static func probePlaylist(at url: URL, session: URLSession) async -> Bool {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.timeoutInterval = 8
        request.setValue("bytes=0-255", forHTTPHeaderField: "Range")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == 200 || http.statusCode == 206
            else { return false }
            return String(decoding: data, as: UTF8.self).hasPrefix("#EXTM3U")
        } catch {
            return false
        }
    }

    private nonisolated static func fetchPlaylist(at url: URL, session: URLSession) async -> String? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
        request.timeoutInterval = 8
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8),
                  text.contains("#EXTM3U")
            else { return nil }
            return text
        } catch {
            return nil
        }
    }

    private nonisolated static func playlistReferences(
        in playlist: String,
        relativeTo masterURL: URL
    ) -> (video: [URL], audio: [URL]) {
        let lines = playlist.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var video: [URL] = []
        var audio: [URL] = []
        var expectsVideoURI = false
        for line in lines {
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                expectsVideoURI = true
                continue
            }
            if expectsVideoURI, !line.hasPrefix("#") {
                if let resolved = URL(string: line, relativeTo: masterURL)?.absoluteURL {
                    video.append(resolved)
                }
                expectsVideoURI = false
                continue
            }
            guard line.hasPrefix("#EXT-X-MEDIA:"), line.contains("TYPE=AUDIO"),
                  let marker = line.range(of: "URI=\"")
            else { continue }
            let remainder = line[marker.upperBound...]
            guard let closingQuote = remainder.firstIndex(of: "\"") else { continue }
            let value = String(remainder[..<closingQuote])
            if let resolved = URL(string: value, relativeTo: masterURL)?.absoluteURL {
                audio.append(resolved)
            }
        }
        return (uniqueURLs(video), uniqueURLs(audio))
    }

    private nonisolated static func uniqueURLs(_ urls: [URL]) -> [URL] {
        var seen: Set<URL> = []
        return urls.filter { seen.insert($0).inserted }
    }

    /// Fetches `MoreVideoInfosResponse` for the current video and appends the recommended videos to
    /// the queue. This is what makes the player behave like the YouTube app: tap any video and a
    /// fresh "up next" queue is ready to advance when the current track ends.
    private func fillQueueWithRecommendations(for seed: Video) async {
        do {
            let info = try await VideoService().fetchMoreInfo(id: seed.id)
            applyMetadata(from: info.video, to: seed)
            // Only append recommendations that aren't already queued, preserving the user's own
            // ordering if they came from a "Play all" playlist load.
            let existingIDs = Set(queue.items.map(\.id))
            let toAppend = info.recommended.filter { !existingIDs.contains($0.id) }
            for rec in toAppend {
                queue.append(rec)
            }
            log.info("Queued \(toAppend.count, privacy: .public) recommendations for \(seed.id, privacy: .public)")
        } catch {
            log.notice("Recommendation fetch failed for \(seed.id, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// Playlist playback suppresses recommendation loading, but the listing may also omit the
    /// upload date. Fetch only in that missing-data case and keep the curated queue unchanged.
    private func loadMissingMetadata(for seed: Video) async {
        guard let info = try? await VideoService().fetchMoreInfo(id: seed.id) else { return }
        applyMetadata(from: info.video, to: seed)
    }

    /// Fills metadata omitted by listing endpoints while keeping playback and queue identity in
    /// sync. Existing listing values win because they often include better thumbnails and duration.
    private func applyMetadata(from details: Video, to seed: Video) {
        guard let current = currentVideo, current.id == seed.id else { return }
        let currentPublished = current.publishedRelative.flatMap { $0.isEmpty ? nil : $0 }
        let detailPublished = details.publishedRelative.flatMap { $0.isEmpty ? nil : $0 }
        let enriched = Video(
            id: current.id,
            title: current.title.isEmpty ? details.title : current.title,
            channelID: current.channelID.isEmpty ? details.channelID : current.channelID,
            channelName: current.channelName.isEmpty ? details.channelName : current.channelName,
            channelThumbnailURL: current.channelThumbnailURL ?? details.channelThumbnailURL,
            thumbnailURL: current.thumbnailURL ?? details.thumbnailURL,
            duration: current.duration ?? details.duration,
            viewCount: current.viewCount ?? details.viewCount,
            publishedAt: current.publishedAt ?? details.publishedAt,
            publishedRelative: currentPublished ?? detailPublished,
            descriptionSnippet: current.descriptionSnippet ?? details.descriptionSnippet,
            isLive: current.isLive,
            isShort: current.isShort
        )
        guard enriched != current else { return }
        currentVideo = enriched
        queue.updateCurrent(enriched)
    }

    private func installObservers() {
        // Periodic time observation via Combine-friendly bridging.
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            Task { @MainActor in
                self.elapsed = time.seconds.isFinite ? time.seconds : 0
                if let item = self.player.currentItem {
                    let total = self.playbackDuration(reportedBy: item)
                    if total.isFinite { self.duration = total }
                    if item.presentationSize.width > 0 && item.presentationSize.height > 0 {
                        self.updateActualVideoHeight(from: item.presentationSize)
                    }
                }
                self.updateNowPlaying()
                self.recordPeriodicProgress()
            }
        }

        // Walking out of the house mid-video moves the device to cellular, and the quality the
        // user chose for cellular has to take effect on the video already playing, not just the
        // next one. A per-video override wins over the connection, so this only fires while the
        // player is following Settings.
        _ = NetworkMonitor.shared.isOnWiFi
        networkObserver = NotificationCenter.default.addObserver(
            forName: NetworkMonitor.connectionDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.currentVideo != nil, self.videoQualityOverride == nil else { return }
                self.log.info("network changed → re-applying \(self.activeVideoQuality.rawValue, privacy: .public)")
                self.applyActiveQuality()
            }
        }

        // Auto-advance on item end — strictly for the currently playing item
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            Task { @MainActor in
                guard let item = notification.object as? AVPlayerItem,
                      item === self.player.currentItem else {
                    return
                }
                if let currentVideo = self.currentVideo {
                    self.savePlaybackProgress(videoID: currentVideo.id, position: 0, duration: self.duration)
                }
                if self.preferences.autoplayNext { self.playNext() }
            }
        }

        // Mirror AVPlayer's transport state into our `isPlaying` flag so the custom transport row
        // under the video title (and the popup-bar play/pause glyph) reflects taps on the native
        // AVPlayerViewController controls. Without this, hitting the native pause button on the
        // video surface left our SwiftUI button showing "Pause" forever.
        // Persist user-driven speed changes from AVPlayerViewController's built-in speed menu.
        // The menu writes to `defaultRate`; KVO catches the write and we save it to prefs so the
        // next app launch starts at the same speed.
        defaultRateObservation = player.observe(\.defaultRate, options: [.new]) { [weak self] _, change in
            guard let self else { return }
            guard let newValue = change.newValue else { return }
            let rate = Double(newValue)
            // Sanity: defaultRate of 0 would mean "paused on play()" which YouTube/AVPlayerViewController
            // never offers as a user option. Ignore any such bogus write.
            guard rate > 0 else { return }
            Task { @MainActor in
                if abs(rate - self.playbackRate) > 0.001 {
                    self.log.info("playbackRate changed → \(rate, privacy: .public) (persisting)")
                    self.playbackRate = rate
                    self.preferences.playbackRate = rate
                }
            }
        }

        timeControlStatusObservation = player.observe(\.timeControlStatus, options: [.new, .initial]) { [weak self] avPlayer, _ in
            guard let self else { return }
            let status = avPlayer.timeControlStatus
            Task { @MainActor in
                switch status {
                case .playing:
                    if !self.isPlaying {
                        self.log.info("KVO timeControlStatus → playing (sync isPlaying=true)")
                        self.isPlaying = true
                    }
                    if case .held = self.transport {
                        self.transport = .armed(from: avPlayer.currentTime())
                        self.readinessChanged()
                    }
                case .paused:
                    // A start still waiting on both buffers has not begun, so this is the state it
                    // will start from and not the user stopping it.
                    if case .armed = self.transport { break }
                    if case .anchored(let effectiveAt) = self.transport {
                        let now = CMClockGetTime(CMClockGetHostTimeClock())
                        guard CMTimeCompare(now, effectiveAt) >= 0 else { break }
                        self.companionAudioPlayer.pause()
                        self.transport = .held
                    }
                    if self.isPlaying {
                        self.log.info("KVO timeControlStatus → paused (sync isPlaying=false)")
                        self.isPlaying = false
                    }
                case .waitingToPlayAtSpecifiedRate:
                    // Buffering / stalled. Treat as "playing" so the UI still shows pause icon,
                    // matching what the native AVPlayerViewController shows.
                    if !self.isPlaying {
                        self.isPlaying = true
                    }
                @unknown default:
                    break
                }
            }
        }
    }

    /// AVFoundation reads twice the real length out of YouTube's separated encodes, both halves
    /// alike: a video YouTube itself reports as 986.2s comes back as 1972.44s of video and 1972.49s
    /// of audio. The listing already carries the real length, so it wins whenever the two disagree
    /// beyond rounding. `AVPlayerViewController`'s own scrubber reads the item and still shows the
    /// doubled value; nothing here can reach it.
    private func playbackDuration(reportedBy item: AVPlayerItem) -> TimeInterval {
        let reported = item.duration.seconds
        guard let known = currentVideo?.duration, known > 0 else { return reported }
        guard reported.isFinite, abs(known - reported) <= 5 else { return known }
        return reported
    }

    private func updateNowPlaying() {
        guard let video = currentVideo else { return }
        NowPlayingCenter.update(
            title: video.title,
            artist: video.channelName,
            duration: duration,
            elapsed: elapsed,
            rate: isPlaying ? 1.0 : 0.0,
            artwork: currentArtwork
        )
    }

    /// Resolves an artwork image for the given video and stores it in `currentArtwork`. Tries three
    /// sources in order:
    ///  1. Kingfisher's in-memory cache for the video's `thumbnailURL` (synchronous → no flicker).
    ///  2. `DownloadsStore`'s xattr-stored compressed thumbnail (for videos played from the Downloads tab,
    ///     where the constructed `Video` has `thumbnailURL == nil`).
    ///  3. Async network/disk fetch through Kingfisher.
    /// Clears artwork immediately so the previous video's preview doesn't linger on the lock screen.
    private func refreshArtwork(for video: Video) {
        currentArtwork = nil

        if let url = video.thumbnailURL,
           let cached = ImageCache.default.retrieveImageInMemoryCache(forKey: url.cacheKey) {
            currentArtwork = cached
            updateNowPlaying()
            return
        }

        // Xattr fallback for downloaded-only videos. `DownloadsStore.thumbnail(forVideoID:)`
        // is synchronous (the entries snapshot lives in memory) so we can decode + assign
        // inline rather than through a Task / background actor.
        let videoID = video.id
        if let data = DownloadsStore.shared.thumbnail(forVideoID: videoID),
           let image = UIImage(data: data) {
            currentArtwork = image
            updateNowPlaying()
        }

        // Async network/disk fetch as last resort.
        guard let url = video.thumbnailURL else { return }
        KingfisherManager.shared.retrieveImage(with: url) { [weak self, videoID = video.id] result in
            guard case .success(let value) = result else { return }
            Task { @MainActor in
                guard let self else { return }
                // Drop the result if the user switched videos while the fetch was inflight.
                guard self.currentVideo?.id == videoID else { return }
                self.currentArtwork = value.image
                self.updateNowPlaying()
            }
        }
    }
}
