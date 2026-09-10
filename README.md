# FreeTube

A native SwiftUI YouTube client for iOS. Cookie-based authentication, stream-first AVPlayer playback, offline downloads, floating mini player, YouTube Shorts, and universal media extraction — no Google API key required.

For personal use, sideload, or TestFlight only — **not** for public App Store submission.

---

## ⚠️ Disclaimer

FreeTube is a hobby project provided **for personal and educational purposes only**.

- The author is **not responsible** for any potential copyright infringements, terms-of-service violations, or other legal issues arising from your use of this software.
- By using FreeTube you acknowledge that you are **solely responsible** for ensuring your usage complies with YouTube's Terms of Service, the terms of any other site you choose to download from via the "Link" tab, and applicable copyright law in your jurisdiction.
- Downloaded content remains the property of the original rights holders. Do not redistribute material you don't own.
- No warranty of any kind is provided. **Use at your own risk.**

If you do not agree with these terms, do not install or use this software.

---

## Screenshots

<table>
  <tr>
    <td align="center" width="33%">
      <img src="screenshots/01_videos_feed.png" alt="Videos Feed" width="260"><br>
      <sub><b>Videos Feed</b> · Recommended feed with integrated search & mini player</sub>
    </td>
    <td align="center" width="33%">
      <img src="screenshots/02_shorts_feed.png" alt="Shorts Tab" width="260"><br>
      <sub><b>Shorts Feed</b> · Dedicated vertical shorts feed with dedicated search</sub>
    </td>
    <td align="center" width="33%">
      <img src="screenshots/03_player_expanded.png" alt="Expanded Player" width="260"><br>
      <sub><b>Expanded Player</b> · Top red progress bar, playback controls & comments</sub>
    </td>
  </tr>
  <tr>
    <td align="center">
      <img src="screenshots/04_player_vertical.png" alt="Vertical Video Playback" width="260"><br>
      <sub><b>Vertical Playback</b> · Aspect-ratio adaptive playback for Shorts & vertical videos</sub>
    </td>
    <td align="center">
      <img src="screenshots/05_player_actions_menu.png" alt="Player Actions Menu" width="260"><br>
      <sub><b>Player Actions</b> · Active resolution, cellular cap, stream refresh & local favorites</sub>
    </td>
    <td align="center">
      <img src="screenshots/06_mini_player.png" alt="Live Mini Player" width="260"><br>
      <sub><b>Live Mini Player</b> · Real-time preview, marquee title, progress bar & close button</sub>
    </td>
  </tr>
  <tr>
    <td align="center">
      <img src="screenshots/07_downloads.png" alt="Downloads Manager" width="260"><br>
      <sub><b>Downloads Manager</b> · In-flight transfer queue, saved media & badge counters</sub>
    </td>
    <td align="center">
      <img src="screenshots/08_link_downloader.png" alt="Universal Link Downloader" width="260"><br>
      <sub><b>Universal Link Tab</b> · Extract & download media from ~2,000 sites via yt-dlp</sub>
    </td>
    <td align="center">
      <img src="screenshots/09_settings_account.png" alt="Account and Library" width="260"><br>
      <sub><b>Account & Library</b> · Google account info, playlists, history & subscriptions</sub>
    </td>
  </tr>
  <tr>
    <td align="center">
      <img src="screenshots/10_settings_playback.png" alt="Playback and Favorites Settings" width="260"><br>
      <sub><b>Playback Settings</b> · Wi-Fi/cellular quality profiles, progress bar & local favorites</sub>
    </td>
    <td align="center">
      <img src="screenshots/11_settings_language.png" alt="Language Settings Screen" width="260"><br>
      <sub><b>Language Settings</b> · In-app dynamic localization (7 languages supported)</sub>
    </td>
    <td align="center"></td>
  </tr>
</table>

<sub>Screenshots captured on iPhone · Dark appearance.</sub>

---

## Status

| Area | Status | Description |
|---|---|---|
| **Videos Feed** | ✓ | Search with live suggestions, feed caching, floating "New videos" update pill |
| **YouTube Shorts** | ✓ | Dedicated Shorts tab, waterfall grid feed, swipe/flick paging with prefetching |
| **Video Player** | ✓ | Stream-first AVPlayer (DASH / HLS), top red progress bar, orientation auto-rotation |
| **Player Controls & Actions** | ✓ | Real-time resolution display (`Auto (1080p)`), cellular cap, stream refresh, selectable/copyable description |
| **Adaptive Streaming** | ✓ | Independent quality preferences for Wi-Fi and Cellular networks (e.g. 480p cap on cellular data) |
| **Floating Mini Player** | ✓ | Live video thumbnail preview, marquee scrolling title, synced red progress bar, dismiss button |
| **Local Favorites** | ✓ | Fully decoupled from YouTube Likes; persistent local bookmarking via SwiftData |
| **Watch History** | ✓ | Local SwiftData playback history with daily grouping, 30-day filter cache & mark-as-watched |
| **Google Login & Library** | ✓ | Ephemeral WKWebView cookie auth, Subscriptions, Playlists, Liked videos, Watch Later |
| **Comments** | ✓ | Read, write, reply, rate, and translate comments |
| **Background Audio & PiP** | ✓ | Lock-screen media controls, Now Playing metadata, AirPlay, Picture-in-Picture |
| **Downloads Manager** | ✓ | In-flight transfer queue, quality-matched downloads, parallel fragments, cache auto-eviction |
| **"Link" Downloader** | ✓ | Universal extractor & downloader for ~2,000 sites via embedded yt-dlp + FFmpeg muxing |
| **Localization** | ✓ | 7 languages: English, 简体中文, 繁體中文, Deutsch, Español, Français, Русский |
| **CarPlay** | ✗ | Planned |
| **Chromecast** | ✗ | Out of scope (AirPlay supported) |

---

## Requirements

- Xcode 15 or later
- iOS 17.0 or later (real device recommended — Python / yt-dlp work, but Simulator can be flaky for ffmpeg-heavy paths)
- A Google account (or family-managed account); login is performed inside the app via an ephemeral WebView

---

## Build

```bash
git clone https://github.com/ZPVIP/freetube.git
open FreeTube/FreeTube.xcodeproj
```

Open in Xcode, set your signing team on the FreeTube target, then ⌘R.

Swift Package dependencies resolve automatically. If you hit "No such module 'FFmpegSupport'" or "No such module 'Kingfisher'" warnings from SourceKit, ignore them — `xcodebuild` still produces `BUILD SUCCEEDED`. Product → Clean Build Folder clears the stale index.

---

## Architecture

```
SwiftUI Views
   ↓ @Environment
@Observable ViewModels (Features/*)
   ↓ async / await
Services (Core/Networking/*)        ←  one Service per YouTubeKit response family
   ↓
YouTubeKitClient (cookies + visitor data)  +  DownloadManager (yt-dlp + ffmpeg)
   ↓
b5i/YouTubeKit  +  kewlbear/YoutubeDL-iOS  +  FFmpegSupport
```

**MVVM with a service layer:**

- Views never `import YouTubeKit` or `YoutubeDL`.
- ViewModels never network directly; they call services.
- Services are the only place that talks to YouTubeKit, yt-dlp, or ffmpeg.

See `CLAUDE.md` § 6 for the exact mapping from YouTubeKit response types to service methods.

---

## Tech stack

| Layer | Library |
|---|---|
| UI | SwiftUI (`@Observable`, iOS 17+) |
| YouTube API | [`b5i/YouTubeKit`](https://github.com/b5i/YouTubeKit) — cookie-based, no API key |
| Stream extraction | [`kewlbear/YoutubeDL-iOS`](https://github.com/kewlbear/YoutubeDL-iOS) (yt-dlp via PythonKit) |
| In-process ffmpeg | `FFmpegSupport` |
| Playback | `AVFoundation` / `AVKit` (`AVQueuePlayer`, `AVPlayerViewController`, `AVPictureInPictureController`) |
| Mini / expanded player | `LNPopupUI` + Custom Floating Mini Player |
| Now-playing animation | `SwimplyPlayIndicator` |
| Images | `Kingfisher` |
| Persistence | `SwiftData` (`@Model` + `@ModelActor` writer for history/favorites/search) + file extended attributes for downloads metadata |
| Secure storage | Keychain via `Security.framework` |
| Logging | `os.Logger`, subsystem `com.tankxu` (matches the app bundle id) |

---

## Playback pipeline

Playback is stream-first. Existing offline files play locally; otherwise AVPlayer starts from HLS, DASH, or progressive streams. The persistent yt-dlp pipeline is reserved for explicit offline downloads, the optional download-before-playback setting, and the compatibility fallback when streaming fails.

```
User taps a video
        │
        ▼
┌─────────────────────────────────────────────────────────────┐
│ Preferred: AVPlayer streaming (no local file)               │
│   • Stream-first DASH / HLS / progressive streams           │
│   • Starts playback immediately without waiting to download │
│   • Independent Wi-Fi and Cellular quality limits           │
│   • Real-time resolution display & stream refresh           │
│   • Top red progress bar & playback position persistence    │
└─────────────────────────────────────────────────────────────┘
        │   unavailable / user taps download
        ▼
┌─────────────────────────────────────────────────────────────┐
│ Fallback / Offline: yt-dlp / YouTubeKit download → mp4      │
│   • Downloads video matching selected playback resolution   │
│   • Mux video + audio in Swift via FFmpegRunner (-c copy)   │
│   • Persists metadata to file xattrs (DownloadsStore)       │
└─────────────────────────────────────────────────────────────┘
```

Normal viewing does not create an offline file. Use the Download button when a video should remain available offline.

---

## YouTube Shorts

FreeTube provides a native, streamlined YouTube Shorts experience:

- **Dedicated Shorts Tab:** Dual-column waterfall grid feed with search tailored for short-form content.
- **Gesture Paging:** Seamless swipe and flick vertically on video playback to browse sequentially through the feed.
- **Instant Prefetching:** The next video stream and poster thumbnail preload in the background to eliminate black frames and buffer stalls during rapid swiping.
- **Aspect-Ratio Adaptation:** Automatic orientation handling and viewport scaling to deliver an optimal full-screen vertical experience.

---

## Downloads & Media Management

FreeTube provides multiple paths for offline and cross-platform media saving:

1. **Explicit Video Download (Download button):** Saves the selected video at priority `.background`, automatically matching the user's active playback resolution.
2. **Playback Fallback / Opt-in:** Used at priority `.userInitiated` only when remote streaming is unavailable or when "Download before playback" is enabled.
3. **"Link" Universal Downloader:** Paste any URL from ~2,000 sites supported by yt-dlp (Vimeo, Twitter/X, TikTok, SoundCloud, Instagram, etc.). `YtDlpInfoService` inspects available formats, renders an interactive format picker, and downloads via `URLDownloadManager`. Optional on-device transcoding to H.264 / MP3 via FFmpeg's `h264_videotoolbox` and `libmp3lame` encoders.

`PythonRunner` implements a two-bucket priority queue: explicit playback taps immediately take precedence over queued background operations.

All downloaded files land in the **Documents root** and are visible in the iOS Files app under "On My iPhone" (gated by `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace` in Info.plist). Metadata (title, channel, original URL, compressed thumbnail, duration) travels with each file as an **extended filesystem attribute (`xattr`)** — keeping the filesystem self-contained without fragile sidecar databases.

---

## Settings & Customization

- **Playback & Network:**
  - **Quality on Wi-Fi:** Preferred resolution limit over Wi-Fi (`Auto`, `1080p`, `720p`, `480p`, etc.).
  - **Quality on Cellular:** Dedicated bandwidth-saving resolution cap (`480p`, `720p`, etc.) when streaming over mobile data.
  - **Download before playback:** Restores persistent offline-first playback mode.
  - **Autoplay next video:** Automatically queues and plays subsequent recommended items.
  - **Rotate full screen to fit video:** Intelligently rotates the display to match the video's aspect ratio (landscape for standard videos, portrait for vertical ones), even with system Orientation Lock engaged.
  - **Show top progress bar:** Displays a persistent red progress indicator along the top edge of the player.
  - **Show close button in player:** Adds an explicit close pill button at the bottom of the video player in addition to swipe-down collapse gestures.
- **History & Favorites:**
  - **Local Favorites:** Star videos directly to local storage via SwiftData, cleanly decoupled from YouTube's remote Likes.
  - **Local Playback History:** Device-side chronological history grouped by day, complete with a 30-day filter cache and mark-as-watched tracking.
- **Downloads:**
  - **Allow cellular data:** Restricts background downloads to Wi-Fi unless explicitly permitted.
  - **Prefetch next video:** Downloads the subsequent queued item ahead of time (available in download-before-playback mode).
  - **Parallel fragments:** Configurable yt-dlp concurrent download fragments (1 to 16).
  - **Cache limit:** Configurable storage ceiling with automatic FIFO eviction when exceeded.
  - **On-Device yt-dlp Updater:** Check and update the embedded Python yt-dlp core directly on-device.

---

## Localization

`Localizable.xcstrings` provides comprehensive localization for 7 languages:

- **English** (`en`)
- **Simplified Chinese** (`zh-Hans` / 简体中文)
- **Traditional Chinese** (`zh-Hant` / 繁體中文)
- **German** (`de` / Deutsch)
- **Spanish** (`es` / Español)
- **French** (`fr` / Français)
- **Russian** (`ru` / Русский)

Language selection can be dynamically updated in **Settings → Language** with immediate in-app UI refresh, completely independent of the system's global language setting.

---

## Workarounds you should know about

These are the non-obvious bits. If you're refactoring `Core/`, read them first.

### Python on iOS doesn't tolerate cross-thread access

`PythonKit` + CPython require single-thread interpreter access. A plain Swift `actor` rotates between cooperative-pool workers and Python crashes. `PythonRunner` uses a **custom `SerialExecutor`** backed by a `DispatchQueue(.utility)` so GCD reuses the same worker thread, plus strict Task chaining via a `pump()` drain so even `await`-induced reentry can't double-enter yt-dlp.

### ffmpeg's C library is not thread-safe

The `+faststart` post-pass crashes on concurrent calls (`EXC_BAD_ACCESS` in `ff_format_shift_data`). `Hook.m`'s `setjmp`/`longjmp` is also unsafe across concurrent invocations. `FFmpegRunner` is a serial actor that all ffmpeg calls go through.

### yt-dlp's ffmpeg merger hangs on iOS

When yt-dlp's Python side calls `subprocess.Popen.communicate` against ffmpeg, the call never returns — `longjmp` tears through the Python interpreter stack. We pass `--ffmpeg-location /dev/null/no-ffmpeg` so yt-dlp fails fast at probe time instead of hanging, then mux ourselves with direct `FFmpegSupport.ffmpeg(...)` calls.

### YouTube's PoT and n-cipher

YouTube has been enforcing Proof-of-Origin Tokens and rotating the `n`-parameter cipher in player.js every 2-8 weeks. We solve the **n-cipher in-process** by faking a `deno` runtime to yt-dlp via JavaScriptCore — see CLAUDE.md §15.11 for the bridge architecture. **PoT** still requires Play-Integrity / DroidGuard attestation which a JS runtime can't provide; tier 3 streaming is the user-facing safety net for PoT-locked content.

### Cookie de-duplication prefers `.youtube.com`

Post-login, Apple's `WKHTTPCookieStore` returns identical cookies under both `.youtube.com` and `.google.com` scopes. YouTube only accepts the `.youtube.com` value. `CookieStore.dedupe` enforces that — length-based tiebreaking failed in practice (both scopes were 12 chars).

### Login WebView must use an ephemeral data store

`WKWebsiteDataStore.default()` reuses prior sessions and captures stale cookies. Login flow uses `.nonPersistent()`.

### `SubscriptionRegistry` reconciles YouTubeKit's gaps

YouTubeKit's `subscribeStatus` parser doesn't follow `pageHeaderRenderer` entity-key indirection. Channel screens always showed "Subscribe" even on subscribed channels until we added a `UserDefaults`-backed registry that subscribe/unsubscribe actions flip optimistically.

### `AVQueuePlayer.replaceCurrentItem(with:)` is a no-op on an empty queue

Use `removeAllItems()` + `insert(_:after:)`. The `loadItem` helper does this correctly.

### Don't log from SwiftUI body paths

`DownloadManager.localFile(for:)` is called from `Menu` bodies re-evaluating dozens of times per second under the player's KVO storm. Even `log.debug` floods the device log. Pure functions called from view bodies must be allocation-free and log-free.

---

## Authentication

1. `LoginScreen` shows a `WKWebView` against `accounts.google.com` using an **ephemeral** `WKWebsiteDataStore`.
2. After redirect to `youtube.com`, the cookies are read, de-duplicated (prefer `.youtube.com` scope), serialized to a Cookie-header string, and stored in Keychain.
3. `SessionManager.bootstrap()` reloads them at every app launch.
4. Required cookies: `SAPISID`, `__Secure-3PAPISID`, `LOGIN_INFO`, `SID`, `HSID`, `SSID`, `APISID`. All must be present for `.loggedIn`.
5. On expiry / 401: Keychain is wiped, `AuthState.loggedOut` is set, root routes to Login.

Cookies typically last 1-2 weeks of inactivity. There is no refresh mechanism — YouTube doesn't expose one for cookie-based clients.

---

## What this app does not do

Honest list:

- **Doesn't bypass YouTube's PoT enforcement.** Affected content streams via HLS instead of downloading. (N-cipher *is* solved in-process via the JSC bridge.)
- **Doesn't attempt App Store distribution.** Sideload, TestFlight, or personal use only.
- **Doesn't include analytics, telemetry, or remote tracking.** Everything logs locally to `os.Logger`.
- **Doesn't have a refresh-token flow.** When session cookies expire, simply sign in again.
- **Doesn't support Chromecast / Google Cast.** AirPlay is fully supported.
- **Doesn't have CarPlay** yet.

---

## Repository layout

```
FreeTube/                    # The Xcode workspace
└── FreeTube/
    ├── App/                 # FreeTubeApp + RootView + AppEnvironment
    ├── Core/
    │   ├── Networking/      # YouTubeKit-backed services
    │   ├── Auth/            # Cookies, Keychain, Login, AuthState, SubscriptionRegistry
    │   ├── Player/          # PlayerStateManager + queue + audio session + now-playing
    │   ├── Download/        # DownloadManager (yt-dlp + ffmpeg + URLSession.background)
    │   ├── Persistence/     # @Model types + PersistenceWriter @ModelActor + DownloadsStore (xattr-backed)
    │   ├── JavaScript/      # JS bridge for yt-dlp's deno-shaped n-cipher solver
    │   └── Models/          # Domain types
    ├── Features/            # One folder per screen (Screen + ViewModel)
    │   ├── Home/            # Videos feed, search, and update pill
    │   ├── Shorts/          # Shorts feed, paging gestures & prefetch
    │   ├── VideoDetail/     # Expanded player, comments & related items
    │   ├── Library/         # Local playback history & local favorites
    │   ├── Downloads/       # Transfer queue & offline management
    │   ├── Fetch/           # Universal "Link" media extractor
    │   └── Settings/        # Playback, network quality, language & downloads settings
    ├── UI/
    │   ├── Player/          # FullScreenPlayer, PlayerSurface, progress overlay, MiniPlayer
    │   ├── Components/      # Cards, rows, sheets, pills
    │   └── Modifiers/       # UI modifiers
    └── Localizable.xcstrings
```

---

## Contributing

Read `CLAUDE.md` first — it documents the constraints, conventions, and the workarounds in `Core/` that are easy to break by accident.

Tests live in `FreeTubeTests/` mirroring the source structure. Run them before opening a PR.

---

## License

Personal-use / sideload distribution. No public re-distribution intended. See the **Disclaimer** at the top of this README for the full terms under which this software is provided.
