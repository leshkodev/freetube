import Foundation
import SwiftUI
import Observation

private var bundleKey: UInt8 = 0

/// A custom Bundle subclass to redirect localized string lookups to the chosen language bundle.
private final class LanguageBundle: Bundle, @unchecked Sendable {
    override func localizedString(forKey key: String, value: String?, table tableName: String?) -> String {
        if let bundle = objc_getAssociatedObject(self, &bundleKey) as? Bundle {
            return bundle.localizedString(forKey: key, value: value, table: tableName)
        }
        return super.localizedString(forKey: key, value: value, table: tableName)
    }
}

extension Bundle {
    static func setLanguage(_ languageCode: String?) {
        defer {
            object_setClass(Bundle.main, LanguageBundle.self)
        }
        guard let languageCode,
              let path = Bundle.main.path(forResource: languageCode, ofType: "lproj"),
              let bundle = Bundle(path: path) else {
            objc_setAssociatedObject(Bundle.main, &bundleKey, nil, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return
        }
        objc_setAssociatedObject(Bundle.main, &bundleKey, bundle, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }
}

/// Central manager for in-app language settings and runtime locale switching.
@Observable
@MainActor
final class LanguageManager {
    static let shared = LanguageManager()

    private static let storageKey = "appLanguage"

    var appLanguage: AppLanguage {
        didSet {
            applyLanguage(appLanguage)
        }
    }

    var locale: Locale? {
        appLanguage.locale
    }

    private init() {
        let stored = UserDefaults.standard.string(forKey: Self.storageKey)
        let lang = stored.flatMap(AppLanguage.init(rawValue:)) ?? .system
        self.appLanguage = lang
        Bundle.setLanguage(lang.code)
    }

    func setLanguage(_ language: AppLanguage) {
        appLanguage = language
    }

    private func applyLanguage(_ language: AppLanguage) {
        UserDefaults.standard.set(language.rawValue, forKey: Self.storageKey)
        if let code = language.code {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
        Bundle.setLanguage(language.code)
    }
}
