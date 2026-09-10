import Foundation
import Network
import OSLog

/// Which kind of connection the device is on right now, so playback can pick the quality the
/// user chose for it.
///
/// `nonisolated` and lock-guarded on purpose. CLAUDE.md §15.12 makes an unannotated type
/// `@MainActor` in this project, and this is read from `UserPreferences`, which is a value type
/// constructed on whatever actor its caller happens to be on. A main-actor singleton would drag
/// every one of those call sites onto the main actor.
///
/// `DownloadManager` keeps its own `NWPathMonitor` for the cellular download gate. That one
/// answers "may I start a transfer", this one answers "which quality did the user pick", and
/// they are read at different points in different lifetimes. Sharing one monitor would tie the
/// download gate's lifecycle to the player's for no gain.
final class NetworkMonitor: @unchecked Sendable {
    static let shared = NetworkMonitor()

    /// Posted when the device moves between Wi-Fi and cellular. `PlayerStateManager` listens so
    /// a video that started at the Wi-Fi quality re-applies the cellular one when the user walks
    /// out of the house mid-video.
    static let connectionDidChange = Notification.Name("com.tankxu.NetworkMonitor.connectionDidChange")

    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var wifi = true
    private let log = AppLog(subsystem: "com.tankxu", category: "NetworkMonitor")

    /// True on Wi-Fi or a wired connection, false on cellular. Also true before the first path
    /// update lands, because starting up as "cellular" would briefly cap a Wi-Fi user to their
    /// cellular quality on the very first video of a session.
    var isOnWiFi: Bool {
        lock.lock()
        defer { lock.unlock() }
        return wifi
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let onWiFi = !path.usesInterfaceType(.cellular)
            lock.lock()
            let changed = onWiFi != wifi
            wifi = onWiFi
            lock.unlock()
            if changed {
                log.info("network → \(onWiFi ? "wifi" : "cellular", privacy: .public)")
                NotificationCenter.default.post(name: Self.connectionDidChange, object: nil)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.tankxu.NetworkMonitor"))
    }
}
