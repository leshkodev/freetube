import Foundation

/// Finds which audio language YouTube considers the *original* for a video, by reading the HLS
/// master playlist the app is already streaming.
///
/// **Why this has to read the playlist.** YouTube ships one audio rendition per translation, and
/// on a dubbed video every single one is `DEFAULT=NO,AUTOSELECT=YES` — `DEFAULT=YES` only ever
/// shows up on videos that have exactly one track. So the media selection group has no default
/// option and AVPlayer's automatic pass falls back to the device's language, which is why a
/// Chinese video plays its English auto-dub on an English phone.
///
/// The marker YouTube does provide lives in attributes AVFoundation refuses to surface.
/// `AVMediaSelectionOption` exposes only locale, language tag, display name, subtypes and
/// common metadata, and the display name is *formulated* by the framework: a rendition named
/// `"English - original"` in the manifest reaches us as plain `"English"`. Measured, not
/// assumed. The manifest itself still says it, so we read the manifest.
///
/// One small GET against a playlist the CDN edge is already serving us, and no InnerTube call.
enum OriginalAudioTrack {
    /// Language tag of the original-audio rendition, or nil when the playlist has no such
    /// marker (single-track videos, progressive MP4s, local files).
    static func languageTag(inMasterPlaylistAt url: URL, session: URLSession = .shared) async -> String? {
        guard url.pathExtension.lowercased() == "m3u8" || url.absoluteString.contains(".m3u8") else { return nil }
        guard let (data, _) = try? await session.data(from: url), let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return languageTag(inMasterPlaylist: text)
    }

    /// Pure half, so the parsing can be reasoned about without a network call.
    ///
    /// Matches on the `NAME` suffix rather than `YT-EXT-AUDIO-CONTENT-ID`'s `.4` or the
    /// base64 protobuf in `YT-EXT-XTAGS`. All three carry the same fact; the name suffix is the
    /// one that stays ASCII when the manifest is fetched in another locale, and it is the one
    /// that reads as intentional to the next person who opens this file.
    static func languageTag(inMasterPlaylist text: String) -> String? {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            guard line.hasPrefix("#EXT-X-MEDIA:") else { continue }
            let attributes = parseAttributes(String(line.dropFirst("#EXT-X-MEDIA:".count)))
            guard attributes["TYPE"] == "AUDIO",
                  let name = attributes["NAME"],
                  name.range(of: "- original", options: [.caseInsensitive]) != nil,
                  let language = attributes["LANGUAGE"], !language.isEmpty
            else { continue }
            return language
        }
        return nil
    }

    /// Comma-separated `KEY=VALUE` pairs where a value may be quoted and a quoted value may
    /// itself contain commas — the signed `URI="…"` on every rendition line does. Splitting on
    /// "," without tracking quotes shreds those lines, so track them.
    private static func parseAttributes(_ line: String) -> [String: String] {
        var pairs: [String] = []
        var current = ""
        var inQuotes = false
        for character in line {
            switch character {
            case "\"":
                inQuotes.toggle()
                current.append(character)
            case "," where !inQuotes:
                pairs.append(current)
                current = ""
            default:
                current.append(character)
            }
        }
        pairs.append(current)

        var attributes: [String: String] = [:]
        for pair in pairs {
            guard let separator = pair.firstIndex(of: "=") else { continue }
            let key = pair[..<separator].trimmingCharacters(in: .whitespaces)
            var value = String(pair[pair.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
            }
            attributes[key] = value
        }
        return attributes
    }
}
