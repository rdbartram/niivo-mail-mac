import Foundation

// CAE claims challenges and Retry-After: pure HTTP-header parsing shared by the calendar (CalendarCore) and mail
// (MailCore) Graph clients. Lives here because MailCore depends on CalendarCore, not the other way round.

// MARK: - CAE claims challenge

/// Graph's Continuous Access Evaluation / Conditional Access challenge: `401` + `WWW-Authenticate: Bearer …,
/// error="insufficient_claims", claims="<base64 JSON>"` (Learn: "Claims challenges, claims requests and client
/// capabilities"). The decoded JSON goes into MSAL's claims request.
public enum ClaimsChallenge {
    /// The decoded claims JSON, or nil when the header isn't a claims challenge. Accepts several headers (one per
    /// challenge) or one header holding several comma-separated challenges.
    public static func claims(fromWWWAuthenticate headers: [String]) -> String? {
        // `value(forHTTPHeaderField:)` comma-joins repeated headers, so split into one challenge per auth scheme;
        // `error` and `claims` must come from the same challenge.
        for h in headers.flatMap(challenges) {
            let p = parameters(h)
            guard p["error"]?.lowercased() == "insufficient_claims", let raw = p["claims"], !raw.isEmpty else { continue }
            if let json = decodeClaims(raw) { return json }
        }
        return nil
    }

    public static func claims(fromWWWAuthenticate header: String?) -> String? {
        header.flatMap { claims(fromWWWAuthenticate: [$0]) }
    }

    /// One string per challenge: a new challenge starts at an auth-scheme token (`Bearer`, `PoP`, …) that is not
    /// inside a quoted value.
    static func challenges(_ h: String) -> [String] {
        let schemes: Set<String> = ["bearer", "pop", "basic", "digest", "negotiate", "ntlm"]
        var out: [String] = [], cur = "", inQuote = false, escaped = false, word = ""
        func flushWord() {
            if schemes.contains(word.lowercased()), !cur.isEmpty {
                let before = String(cur.dropLast(word.count))
                if before.trimmingCharacters(in: .whitespaces).isEmpty || before.trimmingCharacters(in: .whitespaces).hasSuffix(",") {
                    let t = before.trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
                    if !t.isEmpty { out.append(t) }
                    cur = word
                }
            }
            word = ""
        }
        for ch in h {
            if inQuote {
                cur.append(ch)
                if escaped { escaped = false } else if ch == "\\" { escaped = true } else if ch == "\"" { inQuote = false }
                continue
            }
            if ch == "\"" { inQuote = true; word = ""; cur.append(ch); continue }
            if ch.isLetter { word.append(ch); cur.append(ch); continue }
            if ch == " " || ch == "\t" { flushWord() } else { word = "" }
            cur.append(ch)
        }
        let t = cur.trimmingCharacters(in: CharacterSet(charactersIn: " ,"))
        if !t.isEmpty { out.append(t) }
        return out
    }

    /// `name="quoted"` and `name=token` auth-params (RFC 7235), lower-cased names, within one challenge. First wins.
    static func parameters(_ h: String) -> [String: String] {
        var out: [String: String] = [:]
        let quoted = try! NSRegularExpression(pattern: #"([A-Za-z_][A-Za-z0-9_\-]*)\s*=\s*"((?:[^"\\]|\\.)*)""#)
        let token = try! NSRegularExpression(pattern: #"([A-Za-z_][A-Za-z0-9_\-]*)\s*=\s*([^\s",]+)"#)
        let ns = h as NSString
        var covered: [NSRange] = []
        for m in quoted.matches(in: h, range: NSRange(location: 0, length: ns.length)) {
            let k = ns.substring(with: m.range(at: 1)).lowercased()
            if out[k] == nil { out[k] = ns.substring(with: m.range(at: 2)).replacingOccurrences(of: #"\""#, with: "\"") }
            covered.append(m.range)
        }
        for m in token.matches(in: h, range: NSRange(location: 0, length: ns.length))
        where !covered.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) {
            let k = ns.substring(with: m.range(at: 1)).lowercased()
            if out[k] == nil { out[k] = ns.substring(with: m.range(at: 2)) }
        }
        return out
    }

    /// Base64 (standard or URL-safe, padding optional) → JSON; raw JSON is passed through. Must parse as a JSON object.
    static func decodeClaims(_ raw: String) -> String? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        let candidate: String?
        if t.hasPrefix("{") { candidate = t }
        else {
            var b = t.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            while b.count % 4 != 0 { b += "=" }
            candidate = Data(base64Encoded: b).flatMap { String(data: $0, encoding: .utf8) }
        }
        guard let c = candidate, let d = c.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: d)) is [String: Any] else { return nil }
        return c
    }
}

// MARK: - Retry-After

public enum RetryAfter {
    public static let maxWait: TimeInterval = 3600

    /// Seconds to wait: `Retry-After` as delta-seconds or an HTTP-date (RFC 9110 §10.2.3), clamped to 0…1 h;
    /// `fallback` when absent or unreadable.
    public static func seconds(_ header: String?, now: Date = Date(), fallback: TimeInterval) -> TimeInterval {
        guard let h = header?.trimmingCharacters(in: .whitespaces), !h.isEmpty else { return fallback }
        if let n = Double(h), n.isFinite { return min(max(0, n), maxWait) }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "GMT")
        for fmt in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            f.dateFormat = fmt
            if let d = f.date(from: h) { return min(max(0, d.timeIntervalSince(now)), maxWait) }
        }
        return fallback
    }
}
