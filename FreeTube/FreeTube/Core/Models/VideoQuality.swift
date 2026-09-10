import Foundation

enum VideoQuality: String, CaseIterable, Identifiable, Sendable {
    case auto
    case p144 = "144p"
    case p240 = "240p"
    case p360 = "360p"
    case p480 = "480p"
    case p720 = "720p"
    case p1080 = "1080p"
    case p1440 = "1440p"
    case p2160 = "2160p"
    case audioOnly

    var id: String { rawValue }

    /// `auto` means "let the ladder re-pick as bandwidth moves", which a single encode cannot do.
    /// Reading it as "take the tallest" chose a 243 MB 1080p encode for a 16-minute video and left
    /// the surface black for 33 seconds before the first frame.
    static let defaultFixedEncodeHeight = 720

    var heightCap: Int? {
        switch self {
        case .auto: return 1080
        case .p144: return 144
        case .p240: return 240
        case .p360: return 360
        case .p480: return 480
        case .p720: return 720
        case .p1080: return 1080
        case .p1440: return 1440
        case .p2160: return 2160
        case .audioOnly: return 0
        }
    }

    var fixedEncodeHeightCap: Int {
        guard self != .auto, let heightCap else { return Self.defaultFixedEncodeHeight }
        return heightCap
    }

    /// Maps a pixel height to the closest matching VideoQuality enum.
    static func from(height: Int) -> VideoQuality {
        if height >= 2000 { return .p2160 }
        if height >= 1350 { return .p1440 }
        if height >= 950 { return .p1080 }
        if height >= 650 { return .p720 }
        if height >= 450 { return .p480 }
        if height >= 320 { return .p360 }
        if height >= 200 { return .p240 }
        return .p144
    }
}
