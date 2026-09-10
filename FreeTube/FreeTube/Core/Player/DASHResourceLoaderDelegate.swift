import Foundation
import AVFoundation
import UniformTypeIdentifiers
import OSLog

/// `AVAssetResourceLoaderDelegate` that proxies separated DASH stream requests (video and audio
/// tracks) through a shared `URLSession` with HTTP Keep-Alive connection pooling.
///
/// **The Problem It Solves**:
/// When AVFoundation opens remote separated DASH MP4 containers with `sidx` (Segment Index),
/// CoreMedia probes all subsegments (~170 for a 16-minute video) to build the sample table.
/// AVPlayer sends these probes with `requestsAllDataToEndOfResource = true` (unbounded range)
/// and immediately cancels each request once it receives the 2KB `moof` box.
///
/// Under standard HTTP/1.1, canceling an active unbounded download aborts the TCP stream,
/// forcing CoreMedia to close the socket and perform a fresh TCP + TLS handshake for every single
/// segment probe (~187 TLS handshakes = 55-60 seconds of initial buffering latency).
///
/// **The Fix**:
/// 1. Route requests through our connection-pooled `URLSession`.
/// 2. Bounded Chunking: Clamps `allToEnd` requests to a bounded chunk (128 KB), allowing the
///    HTTP response to finish cleanly and leaving the TCP connection reusable in the Keep-Alive pool.
/// 3. Handshakes drop from ~187 to 1-2, and time to `readyToPlay` drops from ~60s to ~1.6s.
@available(iOS 17.0, *)
final class DASHResourceLoaderDelegate: NSObject, AVAssetResourceLoaderDelegate {
    static let shared = DASHResourceLoaderDelegate()
    static let customScheme = "freetubedash"

    private let log = AppLog(subsystem: "com.tankxu", category: "DASHLoader")
    private let session: URLSession
    private let tasksLock = NSLock()
    private var inFlightTasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    override init() {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 10
        self.session = URLSession(configuration: config)
        super.init()
    }

    private func recordTask(_ task: Task<Void, Never>, for id: ObjectIdentifier) {
        tasksLock.lock()
        inFlightTasks[id] = task
        tasksLock.unlock()
    }

    private func removeTask(for id: ObjectIdentifier) {
        tasksLock.lock()
        inFlightTasks.removeValue(forKey: id)
        tasksLock.unlock()
    }

    private func cancelTask(for id: ObjectIdentifier) {
        tasksLock.lock()
        let task = inFlightTasks.removeValue(forKey: id)
        tasksLock.unlock()
        task?.cancel()
    }

    /// Rewrites a remote HTTPS/HTTP media URL with our custom scheme so AVPlayer routes
    /// all its requests through our connection-pooled URLSession.
    static func rewrite(_ url: URL) -> URL? {
        if url.isFileURL { return nil }
        let s = url.absoluteString
        if s.hasPrefix("https://") {
            return URL(string: "\(customScheme)+https://" + s.dropFirst("https://".count))
        }
        if s.hasPrefix("http://") {
            return URL(string: "\(customScheme)+http://" + s.dropFirst("http://".count))
        }
        return nil
    }

    private static func restoreScheme(_ url: URL) -> URL? {
        let s = url.absoluteString
        let httpsPrefix = "\(customScheme)+https://"
        let httpPrefix = "\(customScheme)+http://"
        if s.hasPrefix(httpsPrefix) {
            return URL(string: "https://" + s.dropFirst(httpsPrefix.count))
        }
        if s.hasPrefix(httpPrefix) {
            return URL(string: "http://" + s.dropFirst(httpPrefix.count))
        }
        return nil
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let reqURL = loadingRequest.request.url,
              reqURL.scheme?.hasPrefix(Self.customScheme) == true,
              let realURL = Self.restoreScheme(reqURL)
        else {
            return false
        }

        let reqID = ObjectIdentifier(loadingRequest)
        let task = Task { [weak self, reqID] in
            await self?.handle(loadingRequest: loadingRequest, realURL: realURL)
            self?.removeTask(for: reqID)
        }
        recordTask(task, for: reqID)
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let reqID = ObjectIdentifier(loadingRequest)
        cancelTask(for: reqID)
    }

    // MARK: - Request Handling

    private func handle(loadingRequest: AVAssetResourceLoadingRequest, realURL: URL) async {
        guard !loadingRequest.isCancelled, !Task.isCancelled else { return }

        var request = URLRequest(url: realURL)
        if let originalHeaders = loadingRequest.request.allHTTPHeaderFields {
            for (header, value) in originalHeaders {
                request.setValue(value, forHTTPHeaderField: header)
            }
        }

        let offset = loadingRequest.dataRequest?.requestedOffset ?? 0
        let requestedLength = loadingRequest.dataRequest?.requestedLength ?? 0
        let allToEnd = loadingRequest.dataRequest?.requestsAllDataToEndOfResource ?? false

        let fetchLength: Int64
        if allToEnd {
            fetchLength = 131072 // 128 KB bounded chunk
        } else {
            fetchLength = max(Int64(requestedLength), 1)
        }
        let endOffset = offset + fetchLength - 1
        request.setValue("bytes=\(offset)-\(endOffset)", forHTTPHeaderField: "Range")

        do {
            let (data, response) = try await session.data(for: request)
            guard !loadingRequest.isCancelled, !Task.isCancelled else { return }

            guard let http = response as? HTTPURLResponse else {
                loadingRequest.finishLoading(with: URLError(.badServerResponse))
                return
            }

            if http.statusCode >= 400 {
                log.error("DASH loader HTTP \(http.statusCode) for \(realURL.absoluteString.prefix(120), privacy: .public)")
                loadingRequest.finishLoading(with: NSError(
                    domain: "DASHLoaderHTTP",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) from \(realURL.host ?? "?")"]
                ))
                return
            }

            if let contentInfo = loadingRequest.contentInformationRequest {
                let rawMime = http.mimeType ?? (realURL.pathExtension.lowercased() == "m4a" ? "audio/mp4" : "video/mp4")
                if let uti = UTType(mimeType: rawMime)?.identifier {
                    contentInfo.contentType = uti
                } else if rawMime.contains("audio") {
                    contentInfo.contentType = "public.mpeg-4-audio"
                } else {
                    contentInfo.contentType = "public.mpeg-4"
                }
                contentInfo.isByteRangeAccessSupported = true

                if let rangeHeader = http.value(forHTTPHeaderField: "Content-Range"),
                   let totalString = rangeHeader.split(separator: "/").last,
                   let total = Int64(totalString) {
                    contentInfo.contentLength = total
                } else {
                    contentInfo.contentLength = http.expectedContentLength
                }
            }

            if let dataRequest = loadingRequest.dataRequest {
                dataRequest.respond(with: data)
            }
            loadingRequest.finishLoading()
        } catch {
            guard !loadingRequest.isCancelled, !Task.isCancelled else { return }
            log.error("DASH loader fetch failed for \(realURL.absoluteString.prefix(120), privacy: .public): \(String(describing: error), privacy: .public)")
            loadingRequest.finishLoading(with: error)
        }
    }
}
