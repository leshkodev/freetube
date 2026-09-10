import Foundation
import Observation

@available(iOS 17.0, *)
@Observable
@MainActor
final class SettingsViewModel {
    /// Write-through target for every editable row below. Deliberately `@ObservationIgnored`:
    /// `UserPreferences` is a `@AppStorage`-backed value facade whose setters are `nonmutating`,
    /// so assigning through it never trips `@Observable`'s mutation hook and the Form would keep
    /// rendering the pre-edit value until the view was rebuilt from scratch. The stored
    /// properties below are the observable source of truth; each `didSet` persists to
    /// `UserDefaults`.
    @ObservationIgnored private var preferences = UserPreferences()

    var preferredQualityWifi: VideoQuality {
        didSet { preferences.preferredQualityWifi = preferredQualityWifi }
    }

    var preferredQualityCellular: VideoQuality {
        didSet { preferences.preferredQualityCellular = preferredQualityCellular }
    }

    var appearanceMode: AppearanceMode {
        didSet { preferences.appearanceMode = appearanceMode }
    }

    var allowCellularDownloads: Bool {
        didSet { preferences.allowCellularDownloads = allowCellularDownloads }
    }

    var alwaysDownloadBeforePlayback: Bool {
        didSet { preferences.alwaysDownloadBeforePlayback = alwaysDownloadBeforePlayback }
    }

    var autoplayNext: Bool {
        didSet { preferences.autoplayNext = autoplayNext }
    }

    var autoRotateFullScreen: Bool {
        didSet { preferences.autoRotateFullScreen = autoRotateFullScreen }
    }

    var showTopProgressBar: Bool {
        didSet { preferences.showTopProgressBar = showTopProgressBar }
    }

    var showPlayerCloseButton: Bool {
        didSet { preferences.showPlayerCloseButton = showPlayerCloseButton }
    }

    var prefetchNextInQueue: Bool {
        didSet { preferences.prefetchNextInQueue = prefetchNextInQueue }
    }

    var restrictedSearchMode: Bool {
        didSet { preferences.restrictedSearchMode = restrictedSearchMode }
    }

    var downloadCacheLimit: DownloadCacheLimit {
        didSet {
            preferences.downloadCacheLimit = downloadCacheLimit
            // Apply the new cap immediately so the user doesn't have to download a new video to
            // see eviction kick in. `DownloadsStore.enforceCacheLimit` no-ops on `.unlimited`
            // (nil bytes) and posts the change notification once files have been removed.
            DownloadsStore.shared.enforceCacheLimit(downloadCacheLimit.bytes)
        }
    }

    var concurrentFragments: Int {
        didSet { preferences.concurrentFragments = concurrentFragments }
    }

    init() {
        let preferences = UserPreferences()
        preferredQualityWifi = preferences.preferredQualityWifi
        preferredQualityCellular = preferences.preferredQualityCellular
        appearanceMode = preferences.appearanceMode
        allowCellularDownloads = preferences.allowCellularDownloads
        alwaysDownloadBeforePlayback = preferences.alwaysDownloadBeforePlayback
        autoplayNext = preferences.autoplayNext
        autoRotateFullScreen = preferences.autoRotateFullScreen
        showTopProgressBar = preferences.showTopProgressBar
        showPlayerCloseButton = preferences.showPlayerCloseButton
        prefetchNextInQueue = preferences.prefetchNextInQueue
        restrictedSearchMode = preferences.restrictedSearchMode
        downloadCacheLimit = preferences.downloadCacheLimit
        concurrentFragments = preferences.concurrentFragments
    }

    // MARK: - Diagnostics

    /// Two-way binding for the "Save logs to file" toggle. Routes through
    /// `LogFileWriter.shared.setEnabled(_:)` so the writer starts/stops in addition to the
    /// persisted flag flipping — otherwise the toggle would change state on disk but
    /// nothing would actually start capturing until the next launch.
    var logToFile: Bool {
        get { LogFileWriter.shared.isEnabled }
        set { LogFileWriter.shared.setEnabled(newValue) }
    }

    /// Convenience pass-through so the Settings view doesn't need to import the writer
    /// directly when binding actions to its state.
    var currentLogFileURL: URL? { LogFileWriter.shared.currentLogFileURL }

    func clearLogFiles() {
        LogFileWriter.shared.clearAllLogs()
    }

    // MARK: - yt-dlp updater

    /// Currently-loaded yt-dlp version (e.g. `"2026.3.17"`). Empty until `YtDlpUpdater` has run
    /// at least once — the package's own first-run download happens before that, but the
    /// updater is what reads `__version__` back. Empty-string fallback keeps the Settings row
    /// renderable even when this hasn't been populated yet.
    var ytDlpVersion: String { preferences.ytDlpVersion }

    /// Display string for the last successful yt-dlp refresh, formatted in the user's locale.
    /// `nil` ⇒ "Never" in the UI (initial-install state before the TTL check has fired).
    var ytDlpLastUpdatedDisplay: String? {
        guard let date = preferences.lastYtDlpUpdate else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    /// Drives the "Update now" button — disable while a refresh is in flight (either the
    /// launch-time TTL one or a previous user tap).
    var isUpdatingYtDlp: Bool { YtDlpUpdater.shared.isUpdating }

    /// Status line shown beneath the button: success / no-change / failure / hidden.
    var ytDlpUpdateStatus: YtDlpUpdater.UpdateResult? { YtDlpUpdater.shared.lastResult }

    /// User tapped "Update now". Forwards to the shared updater; the awaiting Task runs to
    /// completion even if the user leaves the Settings screen (we want the version row to
    /// reflect the new value when they come back).
    func updateYtDlpNow() {
        Task { await YtDlpUpdater.shared.updateNow() }
    }
}
