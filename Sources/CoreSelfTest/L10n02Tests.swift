import Foundation
import MailCore

// L10N02-HOOK: the String Catalog is complete for DE / FR / IT. Reads the raw catalog JSON (not StringCatalog, which
// skips entries it can't parse) and the app sources (every literal `L("…")` key must be in the catalog).

private let l10nLanguages = ["de", "fr", "it"]

private func l10nSourcesRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
}

/// Format specifiers as (argument position, conversion), positional (`%2$@`) or sequential (`%@`). `%%` is a literal.
func l10nSpecifiers(_ s: String) -> [String] {
    let re = try! NSRegularExpression(pattern: "%(?:(\\d+)\\$)?(lld|ld|d|@|f|\\.\\d+f|%)")
    var seq = 0
    var out: [(Int, String)] = []
    for m in re.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
        let conv = (s as NSString).substring(with: m.range(at: 2))
        if conv == "%" { continue }
        if m.range(at: 1).location != NSNotFound {
            out.append((Int((s as NSString).substring(with: m.range(at: 1)))!, conv))
        } else { seq += 1; out.append((seq, conv)) }
    }
    return out.sorted { $0.0 < $1.0 }.map { "\($0.0):\($0.1)" }
}

/// language → values (one per plural form, or the single string unit).
private func l10nValues(_ entry: Any) -> [String: [String]] {
    var out: [String: [String]] = [:]
    guard let locs = (entry as? [String: Any])?["localizations"] as? [String: Any] else { return out }
    for (lang, l) in locs {
        guard let l = l as? [String: Any] else { continue }
        if let v = (l["stringUnit"] as? [String: Any])?["value"] as? String { out[lang] = [v]; continue }
        if let forms = (l["variations"] as? [String: Any])?["plural"] as? [String: Any] {
            out[lang] = forms.values.compactMap { (($0 as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String }
            if forms["other"] == nil { out[lang] = [] }
        }
    }
    return out
}

/// Literal keys passed to `L("…")` in the app target (interpolated literals can't be keys and are skipped).
private func l10nSourceKeys() -> [String: String] {
    let dir = l10nSourcesRoot().appendingPathComponent("CompliantCalendar")
    let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
    let re = try! NSRegularExpression(pattern: #"(?<![A-Za-z0-9_])L\(\s*"((?:[^"\\\n]|\\.)*)""#)
    let concat = try! NSRegularExpression(pattern: #"\s*\+\s*"((?:[^"\\\n]|\\.)*)""#)
    var keys: [String: String] = [:]
    for f in files where f.pathExtension == "swift" {
        guard let src = try? String(contentsOf: f, encoding: .utf8) else { continue }
        let ns = src as NSString
        for m in re.matches(in: src, range: NSRange(src.startIndex..., in: src)) {
            var raw = ns.substring(with: m.range(at: 1))
            // `L("a " + "b")`: literal concatenation across lines is one key.
            var end = m.range.location + m.range.length
            while let c = concat.firstMatch(in: src, options: .anchored, range: NSRange(location: end, length: ns.length - end)) {
                raw += ns.substring(with: c.range(at: 1)); end = c.range.location + c.range.length
            }
            if raw.contains("\\(") { continue }
            keys[l10nUnescape(raw), default: f.lastPathComponent] = f.lastPathComponent
        }
    }
    return keys
}

private func l10nUnescape(_ raw: String) -> String {
    var out = ""
    var it = Array(raw)[...]
    while let c = it.popFirst() {
        guard c == "\\", let d = it.popFirst() else { out.append(c); continue }
        switch d {
        case "n": out.append("\n")
        case "t": out.append("\t")
        case "u":
            _ = it.popFirst()   // {
            var hex = ""
            while let h = it.popFirst(), h != "}" { hex.append(h) }
            if let v = UInt32(hex, radix: 16), let sc = Unicode.Scalar(v) { out.unicodeScalars.append(sc) }
        default: out.append(d)
        }
    }
    return out
}

@MainActor
func runL10n02Tests() async {
    section("L10N02: String Catalog complete for DE / FR / IT")
    let url = l10nSourcesRoot().appendingPathComponent("CompliantCalendar/Resources/Localizable.xcstrings")
    guard let data = try? Data(contentsOf: url),
          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let strings = root["strings"] as? [String: Any] else { check(false, "catalog JSON parses"); return }
    check(root["sourceLanguage"] as? String == "en" && strings.count >= 1000, "catalog parses (\(strings.count) keys, source en)")

    var missing: [String] = [], empty: [String] = [], specMismatch: [String] = [], sharpS: [String] = []
    var pluralKeys: [String] = [], pluralNoSource: [String] = []
    for (key, entry) in strings {
        let v = l10nValues(entry)
        let isPlural = ((entry as? [String: Any])?["localizations"] as? [String: Any])?.values
            .contains { ($0 as? [String: Any])?["variations"] != nil } ?? false
        if isPlural {
            pluralKeys.append(key)
            if (v["en"] ?? []).count < 2 { pluralNoSource.append(key) }
        }
        let want = l10nSpecifiers(key)
        for lang in l10nLanguages {
            guard let vals = v[lang], !vals.isEmpty else { missing.append("\(lang): \(key)"); continue }
            for s in vals {
                if s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { empty.append("\(lang): \(key)") }
                if l10nSpecifiers(s) != want { specMismatch.append("\(lang): \(key) → \(s)") }
                if lang == "de", s.contains("ß") { sharpS.append(key) }
            }
        }
        for s in v["en"] ?? [] where l10nSpecifiers(s) != want { specMismatch.append("en: \(key) → \(s)") }
    }
    check(missing.isEmpty, "every key has DE, FR and IT \(missing.sorted().prefix(5))")
    check(empty.isEmpty, "no empty translation \(empty.sorted().prefix(5))")
    check(specMismatch.isEmpty, "format specifiers match the English source (\(specMismatch.count)) \(specMismatch.sorted().prefix(5))")
    check(sharpS.isEmpty, "Swiss German orthography: no ß \(sharpS.sorted().prefix(3))")
    check(!pluralKeys.isEmpty && pluralNoSource.isEmpty, "\(pluralKeys.count) plural keys, each with EN one / other forms \(pluralNoSource.prefix(3))")
    check(l10nSpecifiers("%1$@ in %2$lld") == l10nSpecifiers("%2$lld: %1$@") && l10nSpecifiers("%@ %lld") == ["1:@", "2:lld"]
          && l10nSpecifiers("100%% %@") == ["1:@"], "specifier parser: positional reorder, sequential, %% literal")

    let used = l10nSourceKeys()
    let notInCatalog = used.keys.filter { strings[$0] == nil }.sorted()
    check(used.count >= 1000 && notInCatalog.isEmpty,
          "every L(\"…\") key in the app is in the catalog (\(used.count) keys, \(notInCatalog.count) missing) \(notInCatalog.prefix(5).map { "\($0) [\(used[$0]!)]" })")

    // Runtime: StringCatalog picks the plural form (FR: 0 and 1 are `one`).
    guard let cat = try? StringCatalog(data: data) else { check(false, "StringCatalog reads the catalog"); return }
    check(cat.table.count == strings.count, "StringCatalog keeps every entry, plural ones included (\(cat.table.count))")
    if let k = pluralKeys.sorted().first {
        let one = cat.string(k, language: "en", count: 1), other = cat.string(k, language: "en", count: 2)
        check(one != other && cat.string(k, language: "fr", count: 0) == cat.string(k, language: "fr", count: 1),
              "plural lookup: EN 1 ≠ 2 (\(one) / \(other)); FR 0 = 1")
    }
    check(StringCatalog.pluralCategory(0, language: "fr") == "one" && StringCatalog.pluralCategory(0, language: "de") == "other"
          && StringCatalog.pluralCategory(1, language: "it") == "one" && StringCatalog.pluralCategory(2, language: "fr") == "other",
          "CLDR categories: FR 0/1 one; DE/IT/EN only 1")
}
