import Foundation

extension Locale {
    func artistLabel(_ name: String) -> String {
        name.isEmpty || name.caseInsensitiveCompare("Unknown artist") == .orderedSame
            ? appCatalogString("Unknown artist") : name
    }

    func songCountLabel(_ count: Int, hasMore: Bool = false) -> String {
        if hasMore { return String(format: appCatalogString("%lld+ songs"), locale: self, Int64(count)) }
        if count == 1 { return appCatalogString("1 song") }
        return String(format: appCatalogString("%lld songs"), locale: self, Int64(count))
    }

    /// Resolve a catalog key in the same language SwiftUI is displaying.
    /// Missing keys keep their original text, including punctuation in provider errors.
    func appCatalogString(_ key: String) -> String {
        let available = Bundle.main.localizations
        let code = language.languageCode?.identifier
        let script = code.flatMap { code in language.script.map { code + "-" + $0.identifier } }
        let candidates = [identifier(.bcp47), script, code].compactMap { $0 }
        let localization = candidates.lazy.compactMap { candidate in
            available.first { $0.caseInsensitiveCompare(candidate) == .orderedSame }
        }.first
            ?? Bundle.preferredLocalizations(from: available, forPreferences: [identifier]).first
        guard let localization,
              let path = Bundle.main.path(forResource: localization, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return key }
        return bundle.localizedString(forKey: key, value: key, table: nil)
    }
}
