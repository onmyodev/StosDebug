//
//  Localization.swift
//  StosDebug
//
//  In-app language selection (System Default / English / Simplified Chinese).
//
//  SwiftUI Text/Button/Label literals are localised by the String Catalog and
//  follow the `.locale` environment value injected at the root. Programmatic
//  strings (alerts, errors, formatted labels) go through `L10n`, which looks up
//  the selected language's compiled Localizable.strings and therefore follows
//  the same selector without restarting the app.
//

import Foundation
import Combine

nonisolated enum AppLanguage: String, CaseIterable, Identifiable {
    case system
    case english = "en"
    case simplifiedChinese = "zh-Hans"

    static let storageKey = "appLanguage"

    var id: String { rawValue }

    var locale: Locale {
        switch self {
        case .system: return Locale.current
        case .english: return Locale(identifier: "en")
        case .simplifiedChinese: return Locale(identifier: "zh-Hans")
        }
    }

    /// Name shown in the picker, written in the language itself (except the
    /// System Default row, which is translated).
    var displayName: String {
        switch self {
        case .system: return L10n.string("System Default")
        case .english: return "English"
        case .simplifiedChinese: return "简体中文"
        }
    }
}

@MainActor
final class LanguageManager: ObservableObject {
    static let shared = LanguageManager()

    @Published var language: AppLanguage {
        willSet {
            guard newValue != language else { return }
            UserDefaults.standard.set(newValue.rawValue, forKey: AppLanguage.storageKey)
        }
    }

    var locale: Locale { language.locale }

    private init() {
        let stored = UserDefaults.standard.string(forKey: AppLanguage.storageKey)
        language = AppLanguage(rawValue: stored ?? "") ?? .system
    }
}

/// Programmatic localisation helper for the in-app language selector.
nonisolated enum L10n {
    /// Looks up `key` in the selected language (or the system language for
    /// `.system`). English source strings are used as the keys themselves.
    static func string(_ key: String) -> String {
        let code = UserDefaults.standard.string(forKey: AppLanguage.storageKey) ?? AppLanguage.system.rawValue

        if code == AppLanguage.system.rawValue {
            return Bundle.main.localizedString(forKey: key, value: key, table: nil)
        }

        if let path = Bundle.main.path(forResource: code, ofType: "lproj"),
           let bundle = Bundle(path: path) {
            return bundle.localizedString(forKey: key, value: key, table: nil)
        }

        // No .lproj for the selected language: English keys are the fallback.
        return key
    }

    /// `String(format:)` with the localised format string.
    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: string(key), arguments: arguments)
    }
}
