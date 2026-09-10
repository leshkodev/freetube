import Foundation
import Combine
import WebKit
import OSLog

/// Drives the `WKWebView`-based login flow per CLAUDE.md §9.
/// - Loads `accounts.google.com`.
/// - Watches for redirects to `youtube.com` after sign-in.
/// - Reads cookies from `WKWebsiteDataStore.default().httpCookieStore`.
/// - Verifies all required cookies (`SAPISID`, `__Secure-3PAPISID`, `LOGIN_INFO`, `SID`, `HSID`,
///   `SSID`, `APISID`) are present before storing the cookie header in Keychain.
@available(iOS 17.0, *)
@MainActor
final class LoginCoordinator: NSObject, ObservableObject {
    enum State: Equatable {
        case idle
        case loading
        case awaitingCredentials
        case verifying
        case succeeded
        case failed(String)
    }

    @Published private(set) var state: State = .idle

    /// Strong reference to the active WKWebView so that SwiftUI hierarchy updates / app switching
    /// do not recreate the web view or reset the user's progress on multi-step auth / 2FA.
    var currentWebView: WKWebView?

    override init() {
        super.init()
    }

    func resetState() {
        state = .idle
    }

    func reload() {
        currentWebView?.reload()
    }

    func cleanup() {
        currentWebView = nil
    }

    deinit {
        currentWebView = nil
    }

    private let log = AppLog(subsystem: "com.tankxu", category: "LoginCoordinator")
    private let session = SessionManager.shared

    /// Start URL that tells Google "this is a YouTube sign-in" via the `service=youtube` and
    /// `continue=youtube.com/signin?...` parameters.
    /// NOTE: Do NOT include `passive=true` — that causes Google to skip interactive sign-in and
    /// immediately bounce back with 302, causing premature failure.
    static let startURL: URL = {
        var components = URLComponents(string: "https://accounts.google.com/ServiceLogin")!
        components.queryItems = [
            URLQueryItem(name: "service", value: "youtube"),
            URLQueryItem(name: "uilel", value: "3"),
            URLQueryItem(name: "continue", value: "https://www.youtube.com/signin?action_handle_signin=true&next=%2F")
        ]
        return components.url!
    }()
    static let signedInHostFragment = "youtube.com"

    /// Fallback URL to load if we detect Google sign-in completed but the redirect to YouTube
    /// didn't happen automatically.
    static let youTubeLandingURL = URL(string: "https://www.youtube.com/")!

    func handleNavigation(to url: URL?, in webView: WKWebView) {
        guard let url else {
            log.debug("[login] handleNavigation called with nil url")
            return
        }
        log.info("[login] nav → host=\(url.host ?? "?", privacy: .public) path=\(url.path, privacy: .public)")

        if url.host?.contains(Self.signedInHostFragment) == true {
            log.info("[login] reached youtube.com — entering verifying state, will capture cookies")
            state = .verifying
            Task { await captureCookies(from: webView) }
            return
        }

        if isPostSignInGoogleURL(url) {
            log.info("[login] detected post-sign-in Google URL — bouncing to youtube.com to mint YT cookies")
            webView.load(URLRequest(url: Self.youTubeLandingURL))
            return
        }

        // On any accounts.google.com page (entering email, password, 2FA prompt/code), do NOTHING.
        // Never check cookies or touch state here, so the user can interact freely and switch apps.
    }

    /// Heuristic for "Google login completed, now on an account-management page".
    private func isPostSignInGoogleURL(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        if host == "myaccount.google.com" { return true }
        if host == "accounts.google.com" {
            let path = url.path.lowercased()
            return path.contains("manageaccount") || path.contains("checkcookie") || path.contains("/b/")
        }
        return false
    }

    private func captureCookies(from webView: WKWebView) async {
        guard state != .succeeded else { return }

        for attempt in 1...3 {
            let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
            let ytCookies = cookies.filter { $0.domain.hasSuffix("youtube.com") || $0.domain.hasSuffix(".google.com") }
            let presentNames = Set(ytCookies.map(\.name))
            let missing = CookieStore.requiredCookieNames.subtracting(presentNames).sorted().joined(separator: ",")

            log.info("[login] captureCookies (attempt \(attempt)): total=\(cookies.count, privacy: .public) ytScoped=\(ytCookies.count, privacy: .public) missing=[\(missing, privacy: .public)]")

            if let header = CookieStore.shared.makeHeader(from: cookies) {
                log.info("[login] all required cookies captured! Signing in (header length=\(header.count, privacy: .public))")
                await session.signIn(with: header)
                state = .succeeded
                log.info("[login] sign-in succeeded — state=.succeeded")
                cleanup()
                return
            }

            if attempt < 3 {
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
        log.notice("[login] required cookie set incomplete after retries — waiting for next navigation callback")
    }

    /// Wipe WKWebView data store at sign-out time (called from `AccountViewModel.signOut`).
    static func clearWebData() async {
        let types: Set<String> = [
            WKWebsiteDataTypeCookies,
            WKWebsiteDataTypeLocalStorage,
            WKWebsiteDataTypeSessionStorage,
            WKWebsiteDataTypeIndexedDBDatabases,
            WKWebsiteDataTypeWebSQLDatabases
        ]
        await WKWebsiteDataStore.default()
            .removeData(ofTypes: types, modifiedSince: .distantPast)
    }
}
