import Foundation

/// Runtime reader for a String Catalog (`Localizable.xcstrings`, JSON). The Command Line Tools have no
/// `xcstringstool`, so SwiftPM can't compile the catalog into `.strings` tables; the app ships the raw catalog in its
/// resource bundle (`.copy`) and looks strings up here. Keys are the British English source strings; format keys use
/// `%@` / `%lld` like Xcode-extracted keys; keys with two or more arguments are positional (`%1$@ … %2$lld`).
/// Counted strings use Xcode's `variations.plural` (`one` / `other`, plus `en` forms for the source); the form is
/// picked by the first integer argument.
public struct StringCatalog: Sendable {
    public let sourceLanguage: String
    /// key → language → value (the `other` form for plural entries)
    public let table: [String: [String: String]]
    /// key → language → plural category (`one`, `other`, …) → value
    public let plurals: [String: [String: [String: String]]]

    public init(sourceLanguage: String = "en", table: [String: [String: String]] = [:],
                plurals: [String: [String: [String: String]]] = [:]) {
        self.sourceLanguage = sourceLanguage; self.table = table; self.plurals = plurals
    }

    public init(data: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let strings = root["strings"] as? [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        var t: [String: [String: String]] = [:]
        var pl: [String: [String: [String: String]]] = [:]
        func unitValue(_ any: Any?) -> String? {
            ((any as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
        }
        for (key, entry) in strings {
            guard let locs = (entry as? [String: Any])?["localizations"] as? [String: Any] else { continue }
            var langs: [String: String] = [:]
            for (lang, l) in locs {
                if let v = unitValue(l) { langs[lang] = v; continue }
                guard let forms = ((l as? [String: Any])?["variations"] as? [String: Any])?["plural"] as? [String: Any] else { continue }
                var byCategory: [String: String] = [:]
                for (category, f) in forms { if let v = unitValue(f) { byCategory[category] = v } }
                guard let other = byCategory["other"] else { continue }
                langs[lang] = other
                pl[key, default: [:]][lang] = byCategory
            }
            if !langs.isEmpty { t[key] = langs }
        }
        sourceLanguage = root["sourceLanguage"] as? String ?? "en"
        table = t
        plurals = pl
    }

    public init(contentsOf url: URL) throws { try self.init(data: Data(contentsOf: url)) }

    public static let supported = ["en", "de", "fr", "it"]

    /// First supported language in `preferred` (e.g. `Locale.preferredLanguages`: "de-CH", "fr-CH"), else English.
    public static func resolve(_ choice: UILanguage, preferred: [String]) -> String {
        if choice != .system { return choice.rawValue }
        for p in preferred {
            let base = String(p.lowercased().prefix { $0 != "-" && $0 != "_" })
            if supported.contains(base) { return base }
        }
        return "en"
    }

    /// Translation of `key` in `language`; the key itself (English source) when missing.
    public func string(_ key: String, language: String) -> String {
        table[key]?[language] ?? key
    }

    /// Plural-aware lookup: the form for `count` (CLDR category for `language`), else `other`, else the key.
    public func string(_ key: String, language: String, count: Int) -> String {
        guard let forms = plurals[key]?[language] ?? plurals[key]?[sourceLanguage] else { return string(key, language: language) }
        return forms[Self.pluralCategory(count, language: language)] ?? forms["other"] ?? key
    }

    /// CLDR cardinal category for the shipped languages: French treats 0 and 1 as `one`; DE / EN / IT only 1.
    /// (Large-number `many` in FR / IT falls back to `other`.)
    public static func pluralCategory(_ n: Int, language: String) -> String {
        if language == "fr" { return (n == 0 || n == 1) ? "one" : "other" }
        return n == 1 ? "one" : "other"
    }

    public func isPlural(_ key: String) -> Bool { plurals[key] != nil }

    public func has(_ key: String, language: String) -> Bool { table[key]?[language] != nil }
}
