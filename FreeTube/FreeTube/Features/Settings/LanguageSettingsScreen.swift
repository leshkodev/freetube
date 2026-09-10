import SwiftUI

/// Settings subpage allowing the user to explicitly select the app's display language.
@available(iOS 17.0, *)
struct LanguageSettingsScreen: View {
    @State private var languageManager = LanguageManager.shared

    var body: some View {
        List {
            Section {
                ForEach(AppLanguage.allCases) { lang in
                    Button {
                        languageManager.setLanguage(lang)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(lang.displayName)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                if let subtitle = lang.subtitle {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if languageManager.appLanguage == lang {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.tint)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } footer: {
                Text("Select your preferred language. Changing the language updates the interface immediately.")
            }
        }
        .navigationTitle("Language")
        .navigationBarTitleDisplayMode(.inline)
    }
}
