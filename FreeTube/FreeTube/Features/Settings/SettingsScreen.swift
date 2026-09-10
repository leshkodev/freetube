import SwiftUI

import Kingfisher

/// Settings leads with the signed-in account and the library menu (watch history, playlists,
/// subscriptions, liked videos, Watch Later), then the app's own preferences. Library used to
/// be its own tab; folding it in here keeps the tab bar at five entries so Downloads stays
/// visible instead of being pushed under the system "More" item.
@available(iOS 17.0, *)
struct SettingsScreen: View {
    @State private var model = SettingsViewModel()
    @State private var libraryModel = LibraryViewModel()
    @State private var accountModel = AccountViewModel()
    enum ActiveSheet: Identifiable {
        case login
        case shareLog(URL)

        var id: String {
            switch self {
            case .login: return "login"
            case .shareLog(let url): return url.absoluteString
            }
        }
    }

    @State private var activeSheet: ActiveSheet?
    @StateObject private var loginCoordinator = LoginCoordinator()
    @State private var showingResetConfirmation = false

    /// Drives the live cache-usage line under the download cache limit picker. The store is
    /// `@Observable`, so reading `entries` here re-renders the view when downloads land or
    /// the cache eviction sweep deletes files.
    @State private var downloads = DownloadsStore.shared

    /// Observed so the "Save logs to file" section re-renders when the writer opens / closes
    /// the current log file.
    @State private var logWriter = LogFileWriter.shared

    @State private var languageManager = LanguageManager.shared

    /// "Are you sure?" confirmation for the destructive Clear-all-logs button.
    @State private var showingClearLogsConfirmation = false

    private var currentCacheBytes: Int64 {
        downloads.entries.reduce(0) { $0 + $1.fileSize }
    }

    private var formattedCacheUsage: String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: currentCacheBytes)
    }

    var body: some View {
        NavigationStack {
            Form {
                accountSection
                if accountModel.info != nil {
                    menuSection
                }

                Section("General") {
                    NavigationLink {
                        LanguageSettingsScreen()
                    } label: {
                        LabeledContent {
                            Text(languageManager.appLanguage.displayName)
                                .foregroundStyle(.secondary)
                        } label: {
                            Label("Language", systemImage: "globe")
                        }
                    }
                }

                Section {
                    Picker("Quality on Wi-Fi", selection: Bindable(model).preferredQualityWifi) {
                        ForEach(VideoQuality.allCases) { quality in
                            Text(quality.rawValue).tag(quality)
                        }
                    }
                    Picker("Quality on cellular", selection: Bindable(model).preferredQualityCellular) {
                        ForEach(VideoQuality.allCases) { quality in
                            Text(quality.rawValue).tag(quality)
                        }
                    }
                    Toggle("Download before playback", isOn: Bindable(model).alwaysDownloadBeforePlayback)
                    Toggle("Autoplay next video", isOn: Bindable(model).autoplayNext)
                    Toggle("Rotate full screen to fit video¹", isOn: Bindable(model).autoRotateFullScreen)
                    Toggle("Show top progress bar", isOn: Bindable(model).showTopProgressBar)
                    Toggle("Show close button in player²", isOn: Bindable(model).showPlayerCloseButton)
                } header: {
                    Text("Playback")
                } footer: {
                    playbackFooter
                }

                Section("History & Favorites") {
                    NavigationLink {
                        LocalHistoryScreen()
                    } label: {
                        Label("Local playback history", systemImage: "clock.arrow.circlepath")
                    }
                    NavigationLink {
                        FavoritesScreen()
                    } label: {
                        Label("Favorites", systemImage: "star")
                    }
                }

                Section("Search") {
                    Toggle("Restricted search mode", isOn: Bindable(model).restrictedSearchMode)
                }

                Section {
                    Toggle("Allow cellular data", isOn: Bindable(model).allowCellularDownloads)
                    Toggle("Prefetch next video", isOn: Bindable(model).prefetchNextInQueue)
                        .disabled(!model.alwaysDownloadBeforePlayback)
                    Picker("Cache limit", selection: Bindable(model).downloadCacheLimit) {
                        ForEach(DownloadCacheLimit.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                    Picker("Parallel fragments", selection: Bindable(model).concurrentFragments) {
                        ForEach([1, 2, 4, 8, 16], id: \.self) { value in
                            Text(value == 1 ? "1 (sequential)" : "\(value)").tag(value)
                        }
                    }
                } header: {
                    Text("Downloads")
                } footer: {
                    downloadsFooter
                }

                Section {
                    LabeledContent("Version") {
                        Text(model.ytDlpVersion.isEmpty ? "Not yet loaded" : model.ytDlpVersion)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    LabeledContent("Last updated") {
                        Text(model.ytDlpLastUpdatedDisplay ?? "Never")
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        model.updateYtDlpNow()
                    } label: {
                        HStack {
                            Label("Update now", systemImage: "arrow.down.circle")
                            if model.isUpdatingYtDlp {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(model.isUpdatingYtDlp)

                    if let status = model.ytDlpUpdateStatus {
                        switch status {
                        case .success(let version):
                            Label("Updated to \(version)", systemImage: "checkmark.circle")
                                .foregroundStyle(.green)
                                .font(.footnote)
                        case .noChange(let version):
                            Label("Already at latest (\(version))", systemImage: "checkmark.circle")
                                .foregroundStyle(.secondary)
                                .font(.footnote)
                        case .failure(let message):
                            Label(message, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.red)
                                .font(.footnote)
                        }
                    }
                } header: {
                    Text(verbatim: "yt-dlp")
                } footer: {
                    Text("yt-dlp is the engine that resolves YouTube stream URLs. FreeTube auto-refreshes it every 7 days from the official GitHub release. Tap Update now if a video stops playing — newer versions often fix breakage caused by YouTube's API changes.")
                }

                Section {
                    Toggle("Save logs to file", isOn: Bindable(model).logToFile)
                    if model.logToFile, let url = logWriter.currentLogFileURL {
                        LabeledContent("Current log") {
                            Text(url.lastPathComponent)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Button {
                        // Prefer the active file; fall back to the latest historical one
                        // so the Share button still works right after the toggle is flipped
                        // off (writer closes the file, currentLogFileURL goes nil, but the
                        // file is still on disk and shareable).
                        if let url = logWriter.currentLogFileURL ?? LogFileWriter.allLogFiles().first {
                            activeSheet = .shareLog(url)
                        }
                    } label: {
                        Label("Share latest log…", systemImage: "square.and.arrow.up")
                    }
                    .disabled(LogFileWriter.allLogFiles().isEmpty)
                    if MacIntegration.isRunningOnMac {
                        Button {
                            MacIntegration.revealInFinder(LogFileWriter.logsDirectory())
                        } label: {
                            Label("Show log folder", systemImage: "folder")
                        }
                    }
                    Button(role: .destructive) {
                        showingClearLogsConfirmation = true
                    } label: {
                        Label("Clear all logs", systemImage: "trash")
                    }
                    .disabled(LogFileWriter.allLogFiles().isEmpty)
                } header: {
                    Text("Diagnostics")
                } footer: {
                    Text("When enabled, every app launch creates a new log file under Documents/Logs/ (visible in the Files app). Each file starts with the app version, build, iOS version, and device model, followed by timestamped entries from FreeTube's subsystem. Useful for sharing diagnostics with the developer when something breaks in TestFlight or sideload installs.")
                }

                Section {
                    Button {
                        showingResetConfirmation = true
                    } label: {
                        Label("Reset session", systemImage: "arrow.counterclockwise")
                            .foregroundStyle(.white)
                    }
                } header: {
                    Text("Troubleshooting")
                } footer: {
                    Text("Wipes stored cookies and the visitor token. The next playback attempt will run anonymously. Use this if playback or sign-in is stuck.")
                }

                Section {
                    Text("FreeTube is a personal/sideload-only YouTube client. It uses YouTubeKit (cookie-based, no Google API key) plus yt-dlp for downloads. YouTube can change its internal API at any time — please be patient when things break.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)

                    LabeledContent("Version") {
                        Text(buildDateString)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    Link(destination: URL(string: "https://github.com/ZPVIP/freetube")!) {
                        HStack {
                            Text("My repository")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("ZPVIP/freetube")
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.up.right.square")
                                .foregroundStyle(.tertiary)
                                .font(.footnote)
                        }
                    }

                    Link(destination: URL(string: "https://github.com/leshkodev/freetube")!) {
                        HStack {
                            Text("Original repository")
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("leshkodev/freetube")
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.up.right.square")
                                .foregroundStyle(.tertiary)
                                .font(.footnote)
                        }
                    }
                } header: {
                    Text("About")
                }
            }
            .navigationTitle("Settings")
            .task { await reloadLibrary() }
            .refreshable { await reloadLibrary() }
            .errorToast(Bindable(libraryModel).errorState)
            .confirmationDialog("Reset session?", isPresented: $showingResetConfirmation, titleVisibility: .visible) {
                Button("Reset", role: .destructive) {
                    Task { await SessionManager.shared.handleExpiredSession() }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This signs you out and clears cached cookies.")
            }
            .sheet(item: $activeSheet) { sheet in
                switch sheet {
                case .login:
                    LoginScreen(coordinator: loginCoordinator)
                        .onDisappear {
                            Task { await reloadLibrary() }
                        }
                case .shareLog(let url):
                    ActivityShareSheet(activityItems: [url])
                }
            }
            .confirmationDialog(
                "Delete all log files?",
                isPresented: $showingClearLogsConfirmation,
                titleVisibility: .visible
            ) {
                Button("Delete", role: .destructive) {
                    model.clearLogFiles()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes every file under Documents/Logs/. If \"Save logs to file\" is on, a fresh log file will be opened for new entries.")
            }
        }
    }

    @ViewBuilder
    private var playbackFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(
                model.autoRotateFullScreen
                    ? "1. Going full screen turns the screen to match the video's shape — sideways for a wide video, upright for a vertical one — even while the device's Orientation Lock is on."
                    : "1. Going full screen leaves the screen where it is."
            )
            Text(
                model.showPlayerCloseButton
                    ? "2. A Close button is shown at the bottom of the video player. You can also press and swipe down on the video to collapse the player."
                    : "2. The Close button is hidden. You can collapse the player by pressing and swiping down on the video."
            )
        }
    }

    @ViewBuilder
    private var downloadsFooter: some View {
        Text("Parallel fragments controls how many HLS/DASH chunks yt-dlp fetches at once inside a single download — higher values are faster on good connections; values above 8 can trigger YouTube rate-limiting.")
    }

    private var buildDateString: String {
        guard let executablePath = Bundle.main.executablePath,
              let attributes = try? FileManager.default.attributesOfItem(atPath: executablePath),
              let modDate = attributes[.modificationDate] as? Date else {
            return "2026.09.09"
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy.MM.dd"
        return formatter.string(from: modDate)
    }

    private func reloadLibrary() async {
        await accountModel.load()
        if accountModel.info != nil { await libraryModel.load() }
    }

    // MARK: - Account header

    @ViewBuilder
    private var accountSection: some View {
        Section {
            if let info = accountModel.info {
                HStack(spacing: 12) {
                    KFImage(info.avatarURL)
                        .thumbnail(size: CGSize(width: 56, height: 56)) {
                            Circle().fill(.gray.opacity(0.2))
                        }
                        .resizable()
                        .scaledToFill()
                        .frame(width: 56, height: 56)
                        .clipShape(Circle())
                    VStack(alignment: .leading) {
                        Text(info.displayName).font(.headline)
                        if let handle = info.handle, !handle.isEmpty {
                            Text(handle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Sign out") {
                        Task {
                            await accountModel.signOut()
                            libraryModel.clear()
                        }
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Button {
                    activeSheet = .login
                } label: {
                    Label("Sign in to YouTube", systemImage: "person.crop.circle.badge.plus")
                }
            }
        } footer: {
            if accountModel.info == nil {
                Text("Sign in to access your watch history, playlists, liked videos, and Watch Later.")
            }
        }
    }

    // MARK: - Menu

    /// Five destinations as a single section (Movies removed — YouTubeKit doesn't expose it).
    /// Each row renders a custom `HStack { icon, VStack(title, subtitle) }` so we can show a
    /// count under the title. Subtitles are best-effort: when the library response hasn't
    /// loaded yet they read "—" and update reactively once `libraryModel.library` populates.
    @ViewBuilder
    private var menuSection: some View {
        Section {
            menuRow(
                title: "Watch history",
                subtitle: countSubtitle(libraryModel.library?.historyCount, noun: "video"),
                systemImage: "clock.fill"
            ) {
                HistoryScreen()
            }

            menuRow(
                title: "Playlists",
                subtitle: countSubtitle(libraryModel.library?.playlists.count, noun: "playlist"),
                systemImage: "rectangle.stack.fill"
            ) {
                UserPlaylistsScreen(playlists: libraryModel.library?.playlists ?? [])
            }

            menuRow(
                title: "Your videos",
                subtitle: "Your YouTube channel",
                systemImage: "person.crop.rectangle.fill"
            ) {
                if let channelID = libraryModel.library?.userChannelID {
                    ChannelScreen(channelID: channelID)
                } else {
                    EmptyStateView(
                        systemImage: "person.crop.rectangle.fill",
                        title: "No channel detected",
                        message: "Your YouTube channel ID wasn't returned in the library response. Try refreshing the Library screen."
                    )
                }
            }

            menuRow(
                title: "Subscriptions",
                subtitle: "Channels you follow",
                systemImage: "person.2.fill"
            ) {
                SubscribedChannelsScreen()
            }

            // VLLL — YouTube's well-known playlist ID for the signed-in user's Liked Videos.
            menuRow(
                title: "Liked videos",
                subtitle: countSubtitle(libraryModel.library?.likedCount, noun: "video"),
                systemImage: "hand.thumbsup.fill"
            ) {
                PlaylistScreen(playlistID: "VLLL")
            }

            // VLWL — Watch Later.
            menuRow(
                title: "Watch later",
                subtitle: countSubtitle(libraryModel.library?.watchLaterCount, noun: "video"),
                systemImage: "clock.arrow.circlepath"
            ) {
                PlaylistScreen(playlistID: "VLWL")
            }
        }
    }

    /// Custom row builder so we can put the count under the title (the system's `Label` only
    /// shows a single line of text next to its icon). Pushes the given destination in the
    /// surrounding NavigationStack.
    @ViewBuilder
    private func menuRow<Destination: View>(
        title: String,
        subtitle: String,
        systemImage: String,
        @ViewBuilder destination: () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: 14) {
                Image(systemName: systemImage)
                    .font(.title3)
                    .foregroundStyle(.tint)
                    .frame(width: 28, alignment: .center)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.body)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Builds the "N videos" / "N playlists" subtitle. When the library response hasn't
    /// returned yet (count is nil), we render "—" rather than a hardcoded "0" so the user can
    /// tell "still loading" from "actually empty".
    private func countSubtitle(_ count: Int?, noun: String) -> String {
        guard let count else { return "—" }
        let plural = count == 1 ? noun : noun + "s"
        return "\(count) \(plural)"
    }
}
