import SwiftUI
import SwiftData
import AVFoundation
import UIKit
import OSLog
import Kingfisher

/// Expanded player content presented by `LNPopupUI` when the popup bar is opened. The popup chrome
/// (close button) is provided by the library — this view renders the surface, transport controls,
/// metadata, and the toggleable comments / queue panel below.
@available(iOS 17.0, *)
struct FullScreenPlayer: View {
    @Environment(PlayerStateManager.self) private var player
    @Environment(\.modelContext) private var modelContext
    /// Reactive list of all favorited videos so menu rendering doesn't have to fetch Core Data on
    /// every redraw (which was the bug DownloadsScreen had: per-row SQL on the main queue).
    @Query private var favorites: [FavoriteVideo]
    /// Read-only here: the cellular shortcut in the More menu names the rung the user chose in
    /// Settings rather than a constant of its own.
    private let preferences = UserPreferences()
    @AppStorage("showTopProgressBar") private var showTopProgressBar: Bool = true
    @AppStorage("showPlayerCloseButton") private var showPlayerCloseButton: Bool = true

    /// What's shown in the lower panel. Comments are the primary video-page content; the user can
    /// switch to the upcoming queue via the transport row.
    @State private var panel: Panel = .comments
    /// Async-loaded description / details for the currently-playing video. Fetched on demand when
    /// the user taps "More" under the channel row.
    @State private var details: VideoInfo?
    /// Are we currently fetching `details`? Drives the spinner in the description area.
    @State private var isLoadingDetails = false
    /// True when the user has expanded the description block — shows full text instead of a
    /// truncated preview, and tries to load extended details (tags etc.) if not yet loaded.
    @State private var isDetailsExpanded = false
    /// File URL the user wants to hand off to another app via the system "Open in…" share sheet.
    /// Non-nil → present the activity controller; tapped row sets this, sheet dismissal clears it.
    @State private var shareFileURL: URL?
    /// Currently-pushed channel (nil = panel mode). When non-nil, the lower section swaps the
    /// metadata + comments/queue panel for a NavigationStack rooted at `ChannelScreen`. Keeping
    /// the NavigationStack **conditionally mounted** is what makes the panel-mode background
    /// match the transport row: SwiftUI's NavigationStack container paints opaque under its
    /// content, so any thinMaterial inside it stacks on top of an opaque layer and reads darker
    /// than the rest of the popup. With the stack absent in panel mode, the outer VStack's
    /// thinMaterial paints through cleanly.
    @State private var pushedChannel: ChannelPresentation?
    /// Path for deeper pushes inside the channel flow (e.g. ChannelScreen → ChannelTabScreen).
    /// Only meaningful while `pushedChannel != nil`.
    @State private var channelPath = NavigationPath()
    /// Non-nil when the user picked "Add to playlist" — drives the `AddToPlaylistSheet`
    /// presentation. We capture the whole `Video` (not just the id) so the sheet can show its
    /// title at the top of the picker.
    @State private var addToPlaylistVideo: Video?
    /// Surfaces an explicit-download failure from the recovery actions menu. Stream failures stay
    /// in `player.loadState`; this is only for the separate persistent download the user requested.
    @State private var downloadErrorMessage: String?
    @State private var subscriptionRegistry = SubscriptionRegistry.shared
    @State private var subscribingChannelIDs: Set<String> = []

    /// Hashable wrapper so `.navigationDestination(for:)` can match the channel id and push
    /// `ChannelScreen` onto `channelPath`.
    struct ChannelPresentation: Identifiable, Hashable {
        let id: String
    }

    enum Panel { case comments, queue }

    var body: some View {
        // Single dark-blur material under EVERYTHING — status bar inset, video chrome, transport,
        // comments, queue. Removing per-section backgrounds and using one full-screen material lets
        // the popup read as one continuous translucent surface instead of three stacked tones.
        //
        // **Why the outer `GeometryReader`:** we want the video to always be full-width
        // regardless of how wide vs tall the popup is. `.aspectRatio(16/9, .fit)` clamps the
        // video to whichever dimension is tighter — on iPhone portrait that's always width
        // (the screen is much taller than 16:9), but on Mac (Designed-for-iPad) and iPad
        // landscape the window is wider than 16:9 so `.fit` height-clamps and the video sits
        // letterboxed inside black side bars. Reading the available width via
        // `GeometryReader` and sizing the ZStack to `proxy.size.width × width*9/16`
        // explicitly removes the clamp — full-width on every idiom.
        GeometryReader { proxy in
            // 16:9 of the available width (doubled for vertical Shorts), but never taller than the window can actually show.
            // In a landscape window `width * 9 / 16` comes out taller than the window itself
            // (874 wide gives a 491pt surface in a 402pt-tall window), the VStack overflows, and
            // the inline surface ends up partly off-screen — which left `AVPlayerViewController`
            // animating its full-screen exit back into a frame the user cannot see, so tapping
            // the close button looked like it did nothing. The reserve is the transport row plus
            // the title line underneath it.
            let isShort = player.currentVideo?.isShort == true
            let baseHeight = (proxy.size.width * 9 / 16) * (isShort ? 2 : 1)
            let surfaceHeight = min(baseHeight, max(120, proxy.size.height - 140))
            VStack(spacing: 0) {
                if showTopProgressBar {
                    TopProgressBar()
                        .frame(width: proxy.size.width, height: 2)
                }

                // Pinning the ZStack keeps the surface a stable height across
                // .resolving → .downloading → .readyToPlay (the underlying
                // AVPlayerViewController has zero intrinsic size while loading; the explicit
                // frame here is what stops the layout from jumping when the user taps a queue
                // item).
                ZStack {
                    Color.black

                    // Immediately render the video's thumbnail as placeholder while loading
                    if let thumbnailURL = player.currentVideo?.thumbnailURL, player.loadState != .readyToPlay {
                        KFImage(thumbnailURL)
                            .placeholder {
                                Color.black
                            }
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: proxy.size.width, height: surfaceHeight)
                            .clipped()
                    }

                    // AVPlayerViewController has a noticeable one-time initialization cost, so it
                    // stays out of the first tap transaction.
                    if player.player.currentItem != nil {
                        PlayerSurface(
                            player: player.player,
                            autoRotatesFullScreen: preferences.autoRotateFullScreen,
                            showTopProgressBar: showTopProgressBar,
                            isShort: isShort,
                            state: player,
                            onNext: { player.playNext() },
                            onPrevious: { player.playPrevious() }
                        )
                    }
                    DownloadProgressOverlay(state: player.loadState)
                }
                .frame(width: proxy.size.width, height: surfaceHeight)
                .clipped()
            // Pull-down-to-dismiss starting from the video surface.
            //
            // `AVPlayerViewController`'s internal `UIPanGestureRecognizer`s (scrubber, system
            // controls) consume touches before they can reach LNPopupUI's outer pan, so the
            // library's `.popupInteractionStyle(.drag)` only works when the gesture starts on
            // SwiftUI views below the video (comments / queue). `.simultaneousGesture` is the
            // escape hatch: SwiftUI composes this `DragGesture` with the UIKit recognizers
            // underneath instead of arbitrating between them, so AVPlayerViewController's
            // controls keep working AND we can detect a downward pull and dismiss the popup
            // imperatively. LNPopupUI animates the collapse — we just flip the binding.
            .simultaneousGesture(
                DragGesture(minimumDistance: 30, coordinateSpace: .global)
                    .onEnded { value in
                        let mostlyDown = value.translation.height > 90
                            && abs(value.translation.width) < value.translation.height
                        let fastFlick = value.predictedEndTranslation.height > 180
                        if mostlyDown || fastFlick {
                            @Bindable var p = player
                            p.fullScreenPresented = false
                        }
                    }
            )

            transportRow
                .padding(.vertical, 10)

            Divider()

            if let video = player.currentVideo {
                // **Two render modes for the lower section, picked by `pushedChannel`:**
                //
                // 1. **Panel mode (default, channel == nil):** plain ScrollView, NO
                //    NavigationStack. The outer VStack's `.background { thinMaterial }` paints
                //    behind it directly — exactly the same backdrop the transport row above
                //    shows. This is what makes the visual treatment consistent.
                //
                // 2. **Channel-pushed mode (channel != nil):** NavigationStack rooted at
                //    `ChannelScreen`, with its own thinMaterial inside since the stack's UIKit
                //    container paints opaque. Channel's own internal NavigationLinks (to
                //    ChannelTabScreen / PlaylistScreen) push further into this stack.
                //
                // The previous version kept the NavigationStack mounted in both modes — that
                // forced us to paint an inner thinMaterial under the comments/queue panel,
                // which stacked on top of the stack's opaque container and read noticeably
                // darker than the transport row. Mounting the stack only when needed fixes it.
                Group {
                    if let channel = pushedChannel {
                        channelStack(channel)
                    } else {
                        panel(video)
                    }
                }
                // Reset description state, (best-effort) prefetch the snippet, AND pop any
                // pushed channel screen whenever the user picks a new video — otherwise tapping
                // the next video in the queue would leave a stale channel push on screen.
                .onChange(of: video.id, initial: true) { _, _ in
                    details = nil
                    isDetailsExpanded = false
                    pushedChannel = nil
                    channelPath = NavigationPath()
                    prefetchDescriptionIfAvailable(for: video)
                }
            }
        }
        // One continuous material under EVERYTHING, including the top safe-area inset (status bar).
        // VStack content still respects safe area; only the material extends behind the inset.
        .background {
            Rectangle()
                .fill(.thinMaterial)
                .ignoresSafeArea()
        }
        // Ensure the system status bar stays visible and gets light-content (white) glyphs against
        // the dark material. LNPopupUI's `LNPopupContentHostingController` is a UIHostingController
        // subclass that doesn't override status bar style, so SwiftUI's colorScheme drives it.
        .preferredColorScheme(.dark)
        .statusBarHidden(false)
        // Presents UIActivityViewController for the "Open in…" menu action. Wrapping shareFileURL
        // in a `Binding<Bool>` that flips when the URL is set/cleared so the sheet lifecycle
        // matches the user's intent.
        .sheet(isPresented: Binding(
            get: { shareFileURL != nil },
            set: { if !$0 { shareFileURL = nil } }
        )) {
            if let url = shareFileURL {
                ActivityShareSheet(activityItems: [url])
            }
        }
        // "Add to playlist" sheet, presented when the menu sets `addToPlaylistVideo`. The sheet
        // owns its own playlist fetch + "Create new playlist" form — we just hand it the video.
        .sheet(item: $addToPlaylistVideo) { video in
            AddToPlaylistSheet(videoID: video.id, videoTitle: video.title)
        }
        .alert("Download failed", isPresented: Binding(
            get: { downloadErrorMessage != nil },
            set: { if !$0 { downloadErrorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(downloadErrorMessage ?? "The video could not be downloaded.")
        }
        // Pull-down-to-dismiss is handled by LNPopupUI via `.popupInteractionStyle(...)` in
        // RootView. We don't install a custom DragGesture here — it would race with the system
        // gesture arbitration the popup hosts (and with AVPlayerViewController's own touch
        // handling once the video surface goes interactive). That was the bug where the
        // expanded player wouldn't visibly follow the finger during a downward swipe once
        // playback started; the close was only happening on touch-up.

        // Make the VStack fill the GeometryReader's bounds. Without this, the VStack only
        // claims the natural content height (video + transport + divider + panel intrinsic
        // height) and the `.background { thinMaterial }` doesn't extend below that. On
        // smaller-than-content windows (Mac shrunk) this is invisible; on larger ones
        // (Mac maximized) you'd see an unfilled gap below the panel.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Bottom-anchored Close button. The button itself is the glass surface
        // (`.buttonStyle(.glass)` on iOS 26), centered with transparent space around it so
        // the popup's `thinMaterial` background reads through on either side. `.safeAreaInset`
        // pushes the panel's ScrollView content up so nothing gets stuck behind the button,
        // and the inset respects the bottom home-indicator / window safe area automatically.
        .safeAreaInset(edge: .bottom) {
            if showPlayerCloseButton {
                HStack {
                    Spacer()
                    closeFullScreenButton
                    Spacer()
                }
                .padding(.bottom, 8)
            }
        }
        }
    }

    // MARK: - Close button

    /// Bottom-bar Close pill. iOS 26 ships `.buttonStyle(.glass)` which renders a real
    /// glass-material capsule — that's what gives it the visual weight that matches the
    /// `prominentClearGlass` close button LNPopupUI shows in the popup chrome. Pre-iOS-26
    /// fallback uses `.bordered` with `.regularMaterial` Capsule background — visually
    /// close but not the same liquid-glass effect.
    @ViewBuilder
    private var closeFullScreenButton: some View {
        let label = Label("Close", systemImage: "chevron.down")
            .labelStyle(.titleAndIcon)
            .font(.body.weight(.semibold))
            .padding(.horizontal, 24)
            .padding(.vertical, 10)

        if #available(iOS 26.0, *) {
            Button {
                @Bindable var p = player
                p.fullScreenPresented = false
            } label: {
                label
            }
            .buttonStyle(.glass)
            .controlSize(.large)
            .tint(.primary)
            .accessibilityLabel("Close full screen player")
        } else {
            Button {
                @Bindable var p = player
                p.fullScreenPresented = false
            } label: {
                label
                    .background(.regularMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close full screen player")
        }
    }

    // MARK: - Lower section: panel vs channel-push

    /// Default panel mode. No NavigationStack wrapping — the outer popup's `.thinMaterial`
    /// shows through directly, giving the same backdrop as the transport row above.
    @ViewBuilder
    private func panel(_ video: Video) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                metadata(video)
                detailsSection(video: video)
                switch self.panel {
                case .comments:
                    CommentsSection(videoID: video.id)
                case .queue:
                    queuePanel
                }
            }
            .padding(.vertical)
        }
        .scrollContentBackground(.hidden)
    }

    /// NavigationStack rooted at `ChannelScreen`. Mounted only when `pushedChannel != nil`.
    /// Internal `NavigationLink`s inside `ChannelScreen` push onto `channelPath`; popping the
    /// last item via our back button returns to panel mode.
    @ViewBuilder
    private func channelStack(_ root: ChannelPresentation) -> some View {
        NavigationStack(path: $channelPath) {
            channelDestination(root, isRoot: true)
                .navigationDestination(for: ChannelPresentation.self) { channel in
                    channelDestination(channel, isRoot: false)
                }
        }
    }

    /// Single channel destination — used for both the root channel (pushed from the player) and
    /// any further pushes via NavigationLink. The back button pops `channelPath` when there's
    /// something on it, otherwise clears `pushedChannel` to return to panel mode.
    @ViewBuilder
    private func channelDestination(_ channel: ChannelPresentation, isRoot: Bool) -> some View {
        ZStack(alignment: .topLeading) {
            ChannelScreen(channelID: channel.id)
                .toolbar(.hidden, for: .navigationBar)
                // Solid black, matching the playlist push inside this same NavigationStack.
                // We deliberately don't use `.thinMaterial` here — pushed destinations inside
                // the popup body use opaque black for visual consistency with PlaylistScreen,
                // while the panel-mode comments/queue area keeps the popup's outer thinMaterial.
                .background {
                    Color.black.ignoresSafeArea()
                }
                // Reserve room for the player's outer bottom Close button so the last
                // ChannelScreen row isn't hidden behind the glass capsule. The outer
                // `.safeAreaInset(edge: .bottom)` (line ~193) reserves it on the outermost
                // container, but the NavigationStack inside `channelStack` creates a fresh
                // UIHostingController whose internal `List` ignores that ancestor inset
                // — same propagation gap the playback-queue panel hit. Mirroring the inset
                // here lifts the List's content above the Close button.
                .safeAreaInset(edge: .bottom) {
                    if showPlayerCloseButton {
                        Color.clear.frame(height: Self.closeButtonReserveHeight)
                    }
                }

            Button {
                if !channelPath.isEmpty {
                    channelPath.removeLast()
                } else {
                    pushedChannel = nil
                }
            } label: {
                Image(systemName: "chevron.left")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.ultraThinMaterial, in: Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .padding(.leading, 12)
            .padding(.top, 8)
        }
    }

    // MARK: - Metadata

    @ViewBuilder
    private func metadata(_ video: Video) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(video.title)
                .font(.title3.weight(.semibold))
            channelRow(video)
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private func channelRow(_ video: Video) -> some View {
        HStack(spacing: 12) {
            if !video.channelID.isEmpty {
                Button {
                    pushedChannel = ChannelPresentation(id: video.channelID)
                } label: {
                    channelInfo(video)
                }
                .buttonStyle(.plain)
            } else {
                channelInfo(video)
            }

            Spacer()

            if shouldShowSubscribeButton(for: video) {
                subscribeButton(for: video)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: subscriptionRegistry.contains(video.channelID))
    }

    @ViewBuilder
    private func channelInfo(_ video: Video) -> some View {
        HStack(spacing: 12) {
            KFImage(video.channelThumbnailURL)
                .thumbnail(size: CGSize(width: 32, height: 32)) {
                    Circle().fill(.gray.opacity(0.2))
                }
                .resizable()
                .scaledToFill()
                .frame(width: 32, height: 32)
                .clipShape(Circle())

            Text(video.channelName)
                .font(.subheadline)
                .lineLimit(1)
            if let published = video.publishedRelative, !published.isEmpty {
                Text(published)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else if let published = video.publishedAt {
                Text(published, style: .relative)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .contentShape(Rectangle())
    }

    private func shouldShowSubscribeButton(for video: Video) -> Bool {
        guard isSignedIn, !video.channelID.isEmpty else { return false }
        return !subscriptionRegistry.contains(video.channelID)
    }

    @ViewBuilder
    private func subscribeButton(for video: Video) -> some View {
        Button {
            Task {
                await subscribe(to: video.channelID)
            }
        } label: {
            HStack(spacing: 4) {
                if subscribingChannelIDs.contains(video.channelID) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else {
                    Text("Subscribe")
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.red, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(subscribingChannelIDs.contains(video.channelID))
        .fixedSize()
        .layoutPriority(1)
        .transition(.opacity.combined(with: .scale(scale: 0.85)))
    }

    private func subscribe(to channelID: String) async {
        guard !channelID.isEmpty else { return }
        subscribingChannelIDs.insert(channelID)
        defer { subscribingChannelIDs.remove(channelID) }
        do {
            try await SubscriptionService().subscribe(channelID: channelID)
        } catch {
            let log = AppLog(subsystem: "com.tankxu", category: "FullScreenPlayer")
            log.error("[FullScreenPlayer] failed to subscribe to \(channelID, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Description / details (between channel row and comments)

    /// Shows the video description in a YouTube-like collapsed-by-default block. Snippet first
    /// (if the model has one), with a "More" button under the channel row that expands the block
    /// and fetches the full details payload (description text + view count + tags etc.).
    @ViewBuilder
    private func detailsSection(video: Video) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if isDetailsExpanded {
                expandedDetailsBody(video: video)
            } else {
                collapsedDetailsBody(video: video)
            }
        }
        .padding(.horizontal)
    }

    @ViewBuilder
    private func collapsedDetailsBody(video: Video) -> some View {
        if let snippet = inlineDescriptionSnippet(video: video) {
            Text(snippet)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        Button {
            isDetailsExpanded = true
            loadDetailsIfNeeded(for: video)
        } label: {
            HStack(spacing: 6) {
                Text("More")
                Image(systemName: "chevron.down")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func expandedDetailsBody(video: Video) -> some View {
        // Full description text (from the loaded details, falling back to the search-result snippet).
        // Uses SelectableText so users can select ranges of text and copy them, matching comment rows.
        if let text = details?.descriptionText ?? video.descriptionSnippet, !text.isEmpty {
            SelectableText(text: text)
        } else if isLoadingDetails {
            HStack {
                ProgressView().controlSize(.small)
                Text("Loading details…").font(.caption).foregroundStyle(.secondary)
            }
        }

        // Quick stats line: views • published date • duration.
        let statsRow = detailsStatsRow(video: video)
        if !statsRow.isEmpty {
            Text(statsRow)
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        // Like count if we got it from the details payload.
        if let likes = details?.likeCount, likes > 0 {
            Text("\(formatCount(likes)) likes")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        Button {
            isDetailsExpanded = false
        } label: {
            HStack(spacing: 6) {
                Text("Show less")
                Image(systemName: "chevron.up")
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Picks the description text to render in the 2-line collapsed preview. Prefer the loaded
    /// details (more complete), fall back to the search-result snippet.
    private func inlineDescriptionSnippet(video: Video) -> String? {
        let raw = details?.descriptionText ?? video.descriptionSnippet
        guard let raw, !raw.isEmpty else { return nil }
        return raw
    }

    /// `42K views • 3 days ago • 4:32`, omitting any pieces we don't have.
    private func detailsStatsRow(video: Video) -> String {
        var parts: [String] = []
        if let views = video.viewCount, views > 0 {
            parts.append("\(formatCount(views)) views")
        }
        if let published = video.publishedAt {
            let relative = RelativeDateTimeFormatter()
            relative.unitsStyle = .short
            parts.append(relative.localizedString(for: published, relativeTo: .now))
        }
        if !video.durationString.isEmpty {
            parts.append(video.durationString)
        }
        return parts.joined(separator: " • ")
    }

    private func formatCount(_ n: Int) -> String {
        if n >= 1_000_000_000 { return String(format: "%.1fB", Double(n) / 1_000_000_000) }
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    /// Best-effort: if `descriptionSnippet` is already on the `Video` (from search/home), we have
    /// something to show without hitting the network. Don't preemptively fetch the full details —
    /// the user might never tap "More".
    private func prefetchDescriptionIfAvailable(for video: Video) {
        // Intentional no-op. The fetch happens on the user's first "More" tap.
        _ = video
    }

    /// Lazy fetch invoked when the user expands the description. One `VideoService.fetchInfo`
    /// call per video; subsequent expansions reuse the cached result in `details`.
    private func loadDetailsIfNeeded(for video: Video) {
        guard details == nil, !isLoadingDetails else { return }
        isLoadingDetails = true
        Task { [videoID = video.id] in
            defer { Task { @MainActor in isLoadingDetails = false } }
            do {
                let info = try await VideoService().fetchInfo(id: videoID)
                await MainActor.run {
                    // Drop the result if the user switched videos before this returned.
                    guard player.currentVideo?.id == videoID else { return }
                    details = info
                }
            } catch {
                // Network failure is non-fatal — collapsed view still shows the snippet if any.
            }
        }
    }

    // MARK: - Transport

    @ViewBuilder
    private var transportRow: some View {
        // Keep the first and last controls at the row edges, then divide the remaining width
        // evenly between adjacent controls. This uses the full row and leaves a clear gap between
        // every tap target.
        HStack(spacing: 0) {
            Button { player.playPrevious() } label: {
                Image(systemName: "backward.fill").font(.title3)
            }
            .disabled(!hasPrevious)

            Spacer(minLength: 0)

            Button { player.playNext() } label: {
                Image(systemName: "forward.fill").font(.title3)
            }
            .disabled(!hasNext)

            Spacer(minLength: 0)

            queueToggleButton

            Spacer(minLength: 0)

            Button { player.seekRelative(by: -15) } label: {
                Image(systemName: "gobackward.15").font(.title3)
            }

            Spacer(minLength: 0)

            Button { player.seekRelative(by: 15) } label: {
                Image(systemName: "goforward.15").font(.title3)
            }

            Spacer(minLength: 0)

            Button { player.cyclePlaybackRate() } label: {
                Text(verbatim: player.playbackRateLabel)
                    .font(.system(size: 19, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .frame(minWidth: 32, minHeight: 44)
            }
            .accessibilityLabel("Playback speed")
            .accessibilityValue(Text(verbatim: player.playbackRateLabel))

            Spacer(minLength: 0)

            moreActionsMenu
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
    }

    /// Per-video resolution, or an inert row when the video plays off disk.
    ///
    /// The locked case is a separate row rather than a disabled `Menu`, because `.disabled` on a
    /// `Menu` only dims its label: the submenu still opens, and every rung in it does nothing,
    /// which reads as broken rather than unavailable.
    @ViewBuilder
    private var resolutionMenu: some View {
        if player.canChangeQuality {
            resolutionPicker
        } else {
            Button {} label: {
                Label {
                    Text("Resolution")
                } icon: {
                    Image(systemName: "rectangle.on.rectangle")
                }
                Text(player.actualVideoHeight.map { "Downloaded (\($0)p)" } ?? "Downloaded quality")
            }
            .disabled(true)
        }
    }

    /// "Follow settings" resolves to the Wi-Fi or cellular preference for the connection in use,
    /// so the checkmark shows what is actually in effect rather than the literal override value.
    @ViewBuilder
    private var resolutionPicker: some View {
        Menu {
            Button {
                player.setVideoQuality(nil)
            } label: {
                Label {
                    Text("Follow settings")
                } icon: {
                    if player.videoQualityOverride == nil { Image(systemName: "checkmark") }
                }
            }
            Divider()
            ForEach(VideoQuality.allCases.filter { $0 != .audioOnly }) { quality in
                Button {
                    player.setVideoQuality(quality)
                } label: {
                    Label {
                        Text(quality.rawValue)
                    } icon: {
                        if player.videoQualityOverride == quality { Image(systemName: "checkmark") }
                    }
                }
            }
        } label: {
            Label {
                Text("Resolution")
            } icon: {
                Image(systemName: "rectangle.on.rectangle")
            }
            Text(verbatim: player.resolutionMenuSubtitle)
        }
    }

    /// One-tap shortcut to the resolution the user picked for cellular in Settings, so capping a
    /// video on the move takes one tap instead of a walk into the submenu. Hidden when the value
    /// is already what a pick would produce, and when the source cannot change resolution.
    @ViewBuilder
    private var cellularResolutionShortcut: some View {
        let cellular = preferences.preferredQualityCellular
        if player.canChangeQuality, player.videoQualityOverride != cellular {
            Button {
                player.setVideoQuality(cellular)
            } label: {
                Label(
                    "Cellular (\(cellular.rawValue))",
                    systemImage: "antenna.radiowaves.left.and.right"
                )
            }
        }
    }

    private var hasPrevious: Bool {
        guard let current = player.queue.current else { return false }
        return player.queue.items.firstIndex(of: current).map { $0 > 0 } ?? false
    }

    private var hasNext: Bool {
        guard let current = player.queue.current else { return false }
        return player.queue.items.firstIndex(of: current).map { $0 + 1 < player.queue.items.count } ?? false
    }

    // MARK: - More-actions menu (three dots)

    @ViewBuilder
    private var moreActionsMenu: some View {
        Menu {
            // Resolution lives here rather than in the video surface's own bottom-right menu.
            // That menu is AVPlayerViewController's, and AVKit exposes no way to add to it on
            // iOS: both `transportBarCustomMenuItems` and `contextualActions` are declared
            // API_UNAVAILABLE(ios). Its Playback Speed and Audio entries are built in.
            resolutionMenu
            cellularResolutionShortcut

            if let video = player.currentVideo {
                let localFile = DownloadManager.shared.localFile(for: video.id)
                if playbackFailed {
                    Button {
                        player.load(video)
                    } label: {
                        Label("Retry playback", systemImage: "arrow.clockwise")
                    }
                }
                if localFile == nil {
                    Button {
                        download(video)
                    } label: {
                        Label("Download video", systemImage: "arrow.down.circle")
                    }
                }
                Button {
                    player.refreshPlayback()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                Divider()
                Button {
                    if let url = watchURL(video) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Open in browser", systemImage: "safari")
                }
                // System "Open in…" share sheet for the downloaded mp4 — only shown when the file
                // is already on disk. We avoid `ShareLink` here because for `file://` URLs inside
                // a `Menu` it sometimes serializes the URL as text and the share sheet doesn't
                // show the apps that handle the mp4 UTType. Going through `UIActivityViewController`
                // directly is the reliable path for file activity items.
                if let localFile {
                    Button {
                        shareFileURL = localFile
                    } label: {
                        Label("Open in…", systemImage: "square.and.arrow.up")
                    }
                }
                Button {
                    if let url = watchURL(video) {
                        UIPasteboard.general.string = url.absoluteString
                    }
                } label: {
                    Label("Copy URL", systemImage: "link")
                }
                Button {
                    UIPasteboard.general.string = watchURLAtCurrentTime(video).absoluteString
                } label: {
                    Label("Copy URL at current time", systemImage: "clock")
                }
                Divider()
                // Favorites are stored in local SwiftData, available for all videos regardless of login status.
                Button {
                    toggleFavorite(video)
                } label: {
                    if isFavorite(video) {
                        Label("- Local Favorites", systemImage: "star.fill")
                    } else {
                        Label("+ Local Favorites", systemImage: "star")
                    }
                }
                // YouTube Like + add-to-playlist are auth-gated. When signed out, both actions
                // are hidden — the YouTube endpoints they call would just throw
                // `.notAuthenticated` and the user would see a useless error toast.
                if isSignedIn {
                    Button {
                        toggleLike(video)
                    } label: {
                        if isLiked(video) {
                            Label("Unlike Video", systemImage: "hand.thumbsup.fill")
                        } else {
                            Label("Like Video", systemImage: "hand.thumbsup")
                        }
                    }
                    Button {
                        addToPlaylistVideo = video
                    } label: {
                        Label("Add to playlist", systemImage: "text.badge.plus")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title2)
        }
    }

    /// True when `AuthState` reports a logged-in session. Drives auth-gated visibility of the
    /// "Add to favorites" and "Add to playlist" menu items.
    private var isSignedIn: Bool {
        if case .loggedIn = AuthState.shared.status { return true }
        return false
    }

    private func watchURL(_ video: Video) -> URL? {
        URL(string: "https://www.youtube.com/watch?v=\(video.id)")
    }

    private var playbackFailed: Bool {
        if case .failed = player.loadState { return true }
        return false
    }

    /// `youtu.be/<id>?t=<seconds>` is the canonical share-with-timestamp URL YouTube understands.
    private func watchURLAtCurrentTime(_ video: Video) -> URL {
        let seconds = Int(player.elapsed)
        return URL(string: "https://youtu.be/\(video.id)?t=\(seconds)")
            ?? URL(string: "https://youtu.be/\(video.id)")!
    }

    /// Starts the normal persistent-download pipeline from the failed-playback recovery menu.
    /// DownloadManager publishes queue/progress state to the Downloads tab; this view only needs
    /// to surface a terminal error if the explicit request cannot be completed.
    private func download(_ video: Video) {
        let quality = player.currentPlaybackQuality
        Task {
            do {
                _ = try await DownloadManager.shared.ensureDownloaded(
                    video: video,
                    quality: quality,
                    priority: .userInitiated
                )
            } catch {
                downloadErrorMessage = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
            }
        }
    }

    /// O(N) check against the already-loaded `favorites` array — no Core Data per call. With
    /// reasonable favorite counts this is effectively free, and avoids the per-menu-render SQL hit
    /// that was lagging the UI elsewhere.
    private func isFavorite(_ video: Video) -> Bool {
        favorites.contains(where: { $0.videoID == video.id })
    }

    /// Toggles the video in the local SwiftData favorites table.
    private func toggleFavorite(_ video: Video) {
        let wasFavorite = favorites.contains(where: { $0.videoID == video.id })
        if wasFavorite {
            for existing in favorites where existing.videoID == video.id {
                modelContext.delete(existing)
            }
        } else {
            modelContext.insert(FavoriteVideo(
                videoID: video.id,
                title: video.title,
                channelName: video.channelName,
                thumbnailURL: video.thumbnailURL
            ))
        }
        try? modelContext.save()
    }

    private func isLiked(_ video: Video) -> Bool {
        LikedVideosRegistry.shared.isLiked(
            videoID: video.id,
            serverLiked: details?.video.id == video.id && details?.isLikedByUser == true
        )
    }

    private func toggleLike(_ video: Video) {
        let wasLiked = isLiked(video)
        if wasLiked {
            LikedVideosRegistry.shared.unlike(video.id)
            if details?.video.id == video.id {
                details = details.map { info in
                    VideoInfo(
                        video: info.video,
                        descriptionText: info.descriptionText,
                        likeCount: max(0, (info.likeCount ?? 1) - 1),
                        isLikedByUser: false,
                        isDislikedByUser: false,
                        recommended: info.recommended,
                        streamingURL: info.streamingURL,
                        formats: info.formats
                    )
                }
            }
        } else {
            LikedVideosRegistry.shared.like(video.id)
            if details?.video.id == video.id {
                details = details.map { info in
                    VideoInfo(
                        video: info.video,
                        descriptionText: info.descriptionText,
                        likeCount: (info.likeCount ?? 0) + 1,
                        isLikedByUser: true,
                        isDislikedByUser: false,
                        recommended: info.recommended,
                        streamingURL: info.streamingURL,
                        formats: info.formats
                    )
                }
            }
        }

        let log = AppLog(subsystem: "com.tankxu", category: "FullScreenPlayer")
        Task {
            do {
                let actions: any VideoActionsServicing = VideoActionsService()
                if wasLiked {
                    try await actions.removeRating(videoID: video.id)
                } else {
                    try await actions.like(videoID: video.id)
                }
            } catch {
                log.error("[like] YouTube sync failed for \(video.id, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }

    // MARK: - Queue toggle

    @ViewBuilder
    private var queueToggleButton: some View {
        // Apple Music style: when active, draw a soft capsule highlight behind the icon. We
        // intentionally do NOT recolor the glyph itself — the user's eye is drawn by the
        // capsule shape, the icon stays the same color so it doesn't look like a different button.
        Button {
            withAnimation(.snappy) {
                panel = (panel == .queue) ? .comments : .queue
            }
        } label: {
            Image(systemName: "list.bullet")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 44, height: 28)
                .background {
                    if panel == .queue {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Queue controls (shuffle + repeat)

    /// Shuffle pill — active = capsule highlight behind the glyph, same icon color. Tap toggles
    /// `QueueManager.isShuffleOn` which rebuilds the play order on the queue manager itself.
    @ViewBuilder
    private var shuffleButton: some View {
        Button {
            player.queue.isShuffleOn.toggle()
        } label: {
            Image(systemName: "shuffle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 36, height: 28)
                .background {
                    if player.queue.isShuffleOn {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    /// Repeat pill — cycles through .off → .all → .one → .off. Active states (.all and .one) get
    /// the capsule highlight; `.one` swaps to the `repeat.1` SF Symbol so the user can see the
    /// single-track variant at a glance.
    @ViewBuilder
    private var repeatButton: some View {
        Button {
            switch player.queue.repeatMode {
            case .off: player.queue.repeatMode = .all
            case .all: player.queue.repeatMode = .one
            case .one: player.queue.repeatMode = .off
            }
        } label: {
            Image(systemName: player.queue.repeatMode == .one ? "repeat.1" : "repeat")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.primary)
                .frame(width: 36, height: 28)
                .background {
                    if player.queue.repeatMode != .off {
                        Capsule().fill(.ultraThinMaterial)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Queue panel sizing

    /// Fixed height of one queue row's content area. 56pt accommodates the 80×45 thumbnail with
    /// a hair of breathing room. Combined with our `.listRowInsets(top: 4, bottom: 4)` each row
    /// occupies 64pt of vertical space in the List.
    private static let queueRowHeight: CGFloat = 56

    /// Approximate bottom footprint of the player's Close button (label vertical padding +
    /// glass-button chrome + the wrapping HStack's `.padding(.bottom, 8)`). Used to inset
    /// any pushed channel/playlist content via `.safeAreaInset(edge: .bottom)` so the last
    /// row isn't hidden behind the close pill. SwiftUI adds the home-indicator safe area
    /// on top of this automatically — we only need to reserve the button height itself.
    private static let closeButtonReserveHeight: CGFloat = 56
    /// Per-row footprint including insets, used by `queueListHeight` below.
    private static let queueRowFootprint: CGFloat = queueRowHeight + 8 // 4pt top + 4pt bottom insets

    /// Total height we hand to the queue `List`. Sized for the actual number of items + a 32pt
    /// bottom margin so the last row's edit-handle / swipe affordance isn't truncated.
    private var queueListHeight: CGFloat {
        let count = max(1, player.queue.items.count)
        return CGFloat(count) * Self.queueRowFootprint + 32
    }

    // MARK: - Queue panel

    @ViewBuilder
    private var queuePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionHeader(title: "Up next")
                Spacer()
                shuffleButton
                repeatButton
            }
            .padding(.horizontal)
            // `List` is the cleanest source of drag-to-reorder + swipe-to-delete in SwiftUI. We're
            // already inside a ScrollView, so we cap the list with a generous fixed height so it
            // doesn't try to consume the outer scroll's gesture space.
            List {
                ForEach(player.queue.items) { video in
                    queueRow(video)
                        .listRowBackground(Color.clear)
                        // Pin a deterministic row height so the outer `.frame(height:)` below can
                        // calculate the exact List size — otherwise iOS's auto-sized rows end up
                        // slightly taller than our estimate and the last row gets clipped.
                        .frame(height: Self.queueRowHeight)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                }
                .onMove { source, destination in
                    let from = source.first ?? 0
                    player.queue.move(from: from, to: destination)
                }
                .onDelete { offsets in
                    for index in offsets.sorted(by: >) {
                        player.queue.remove(at: index)
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.editMode, .constant(.active))
            .scrollDisabled(true)
            // Row height (`queueRowHeight`) + insets (`4+4`) + a tail margin so the last row's
            // bottom edge isn't flush with the next sibling view in the outer scroll.
            .frame(height: queueListHeight)
        }
    }

    @ViewBuilder
    private func queueRow(_ video: Video) -> some View {
        HStack(spacing: 0) {
            Button {
                player.load(video)
            } label: {
                HStack(spacing: 12) {
                    // Thumbnail with duration badge in the bottom-right corner — same affordance
                    // YouTube uses on its own video tiles. Costs no extra row height.
                    ZStack(alignment: .bottomTrailing) {
                        KFImage(video.thumbnailURL)
                            .thumbnail(size: CGSize(width: 80, height: 45)) {
                                Color.gray.opacity(0.2)
                            }
                            .resizable()
                            .scaledToFill()
                            .frame(width: 80, height: 45)
                            .clipped()
                            .clipShape(RoundedRectangle(cornerRadius: 4))

                        if !video.durationString.isEmpty {
                            Text(video.durationString)
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 3))
                                .padding(3)
                        }
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(video.title)
                            .font(.subheadline)
                            .lineLimit(2)
                        // Channel name + playback count joined by a middle dot. Either piece can be
                        // empty (older listings sometimes omit view count), filter before joining so
                        // there are no stray separators.
                        Text(queueRowMetadata(for: video))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if video.id == player.currentVideo?.id {
                        // Animated audio bars instead of the static speaker glyph. Animates only
                        // for the matched row; other rows render nothing because the parent `if`
                        // gates mounting.
                        NowPlayingIndicator(videoID: video.id)
                    }
                }
            }
            .buttonStyle(.plain)

            // Sibling of the load-button so taps land in the Menu instead of the row's
            // play handler. Same actions as the row would get in search/history/library.
            VideoMoreActionsMenu(video: video)
        }
    }

    /// "Channel • 1.2M views" for the queue row's second line. Drops the dot if either side is
    /// missing so we never render a dangling separator.
    private func queueRowMetadata(for video: Video) -> String {
        [video.channelName, video.viewCountString]
            .filter { !$0.isEmpty }
            .joined(separator: " • ")
    }
}

/// Thin 2px red progress bar placed directly above the video in the windowed player.
@available(iOS 17.0, *)
private struct TopProgressBar: View {
    @Environment(PlayerStateManager.self) private var player

    private var progress: CGFloat {
        if case .downloading(let value, _) = player.loadState {
            return CGFloat(min(1, max(0, value ?? 0)))
        }
        guard player.duration > 0 else { return 0 }
        return CGFloat(min(1, max(0, player.elapsed / player.duration)))
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Color.black.opacity(0.3)
                Color.red
                    .frame(width: proxy.size.width * progress, height: 2)
            }
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }
}
