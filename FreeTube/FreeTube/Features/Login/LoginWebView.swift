import SwiftUI
import WebKit
import OSLog

@available(iOS 17.0, *)
struct LoginWebView: UIViewRepresentable {
    @ObservedObject var coordinator: LoginCoordinator

    private static let log = AppLog(subsystem: "com.tankxu", category: "LoginWebView")

    func makeCoordinator() -> Delegate { Delegate(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        // Reuse existing web view instance if one is already active in coordinator so
        // switching out of the app (e.g. to Gmail for 2FA) never resets page progress.
        if let existing = coordinator.currentWebView {
            return existing
        }

        let configuration = WKWebViewConfiguration()
        // Use default persistent data store so 2FA sessions survive app backgrounding (e.g., Gmail tap Yes / 2FA code)
        configuration.websiteDataStore = .default()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        coordinator.currentWebView = webView
        webView.load(URLRequest(url: LoginCoordinator.startURL))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {
        // No-op; the coordinator does the work.
    }

    final class Delegate: NSObject, WKNavigationDelegate {
        let parent: LoginWebView
        init(parent: LoginWebView) { self.parent = parent }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            LoginWebView.log.notice("[webview] WebContent process terminated by system")
            // DO NOT reload here! Reloading on Google challenge/2FA URLs destroys the one-time
            // challenge token and bounces the user back to the initial email input screen.
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            LoginWebView.log.debug("[webview] didStart: \(webView.url?.absoluteString ?? "?", privacy: .public)")
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            LoginWebView.log.debug("[webview] didCommit: \(webView.url?.absoluteString ?? "?", privacy: .public)")
            Task { @MainActor in
                parent.coordinator.handleNavigation(to: webView.url, in: webView)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            LoginWebView.log.debug("[webview] didFinish: \(webView.url?.absoluteString ?? "?", privacy: .public)")
            Task { @MainActor in
                parent.coordinator.handleNavigation(to: webView.url, in: webView)
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            LoginWebView.log.error("[webview] didFail: \(error.localizedDescription, privacy: .public) url=\(webView.url?.absoluteString ?? "?", privacy: .public)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            LoginWebView.log.error("[webview] didFailProvisional: \(error.localizedDescription, privacy: .public) url=\(webView.url?.absoluteString ?? "?", privacy: .public)")
        }
    }
}
