import Foundation
import SwiftUI

/// Supported languages for in-app language switching.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system = "system"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case en = "en"
    case de = "de"
    case es = "es"
    case fr = "fr"
    case ru = "ru"

    var id: String { rawValue }

    /// BCP-47 language code, or `nil` if following the device system language.
    var code: String? {
        self == .system ? nil : rawValue
    }

    /// Corresponding `Locale`, or `nil` for system default.
    var locale: Locale? {
        guard let code else { return nil }
        return Locale(identifier: code)
    }

    /// Primary display name in the language's native script.
    var displayName: String {
        switch self {
        case .system:
            return String(localized: "System Default")
        case .zhHans:
            return "简体中文"
        case .zhHant:
            return "繁體中文"
        case .en:
            return "English"
        case .de:
            return "Deutsch"
        case .es:
            return "Español"
        case .fr:
            return "Français"
        case .ru:
            return "Русский"
        }
    }

    /// English or localized subtitle to help identification.
    var subtitle: String? {
        switch self {
        case .system:
            return String(localized: "Follow system language")
        case .zhHans:
            return "Simplified Chinese"
        case .zhHant:
            return "Traditional Chinese"
        case .en:
            return "English"
        case .de:
            return "German"
        case .es:
            return "Spanish"
        case .fr:
            return "French"
        case .ru:
            return "Russian"
        }
    }
}
