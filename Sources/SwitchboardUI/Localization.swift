import Foundation

nonisolated enum AppLanguage: String, CaseIterable {
    case en, ru, es, de

    static let preferenceKey = "switchboard-language"

    private static let catalogs: [Self: Bundle] = {
        let resources = Bundle.main.url(forResource: "CodexSwitchboard_SwitchboardUI", withExtension: "bundle")
            .flatMap(Bundle.init(url:)) ?? .module
        return Dictionary(uniqueKeysWithValues: [Self.es, .de].compactMap { language in
            guard let url = resources.url(forResource: language.rawValue, withExtension: "lproj"),
                  let bundle = Bundle(url: url) else { return nil }
            return (language, bundle)
        })
    }()

    static func resolve(_ choice: String?, preferred: [String] = Locale.preferredLanguages) -> Self {
        if choice == "system" {
            return preferred.lazy.compactMap { identifier in
                Locale(identifier: identifier).language.languageCode?.identifier
            }.compactMap(Self.init(rawValue:)).first ?? .en
        }
        return choice.flatMap(Self.init(rawValue:)) ?? .en
    }

    var title: String {
        switch self {
        case .en: "English"
        case .ru: "Русский"
        case .es: "Español"
        case .de: "Deutsch"
        }
    }

    var locale: Locale {
        let identifier = switch self {
        case .en: "en_US"
        case .ru: "ru_RU"
        case .es: "es_ES"
        case .de: "de_DE"
        }
        return Locale(identifier: identifier)
    }

    func text(_ en: String, _ ru: String) -> String {
        switch self {
        case .en: en
        case .ru: ru
        case .es, .de: Self.catalogs[self]?.localizedString(forKey: en, value: en, table: nil) ?? en
        }
    }
}
