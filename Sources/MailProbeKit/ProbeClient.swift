import Foundation

// MailReadProbe's only way onto the network. Every request — live or stubbed — goes through `ProbeClient.call`, and
// `ProbeGuard` decides before a URLRequest exists. Read-only by construction:
//   * GET on https://graph.microsoft.com/{v1.0|beta}/me[/…] only (own mailbox; no /users, no other host, no http).
//   * POST only on exactly /v1.0/me/getMailTips — a query that returns recipient info and sends nothing.
//   * Everything else (PATCH, PUT, DELETE, any other POST incl. /sendMail, /send, /reply…, /$batch) is refused.
//   * Even for GET: action segments (send, reply, move, …) and `$value` (raw MIME = content) are refused.

public enum ProbeGuard {
    public static let host = "graph.microsoft.com"
    /// The one non-GET call allowed: MailTips is a POST by API shape but read-only (Learn: user-getmailtips).
    public static let mailTipsPath = "/v1.0/me/getMailTips"
    /// Path segments that name a mutating action. Refused for every method (a GET on them is pointless anyway).
    static let actionSegments: Set<String> = [
        "send", "sendmail", "reply", "replyall", "forward", "createreply", "createreplyall", "createforward",
        "move", "copy", "recall", "markasjunk", "markasnotjunk", "reportmessage", "permanentdelete", "$batch",
        "$value", "accept", "decline", "tentativelyaccept", "cancel", "dismissreminder", "snoozereminder",
    ]

    /// nil = allowed; otherwise the reason (no URL, no ids — safe to print).
    public static func refusal(method: String, url: URL) -> String? {
        let m = method.uppercased()
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "unparseable URL" }
        guard c.scheme?.lowercased() == "https" else { return "not https" }
        guard c.host?.lowercased() == host, c.port == nil, c.user == nil, c.password == nil else { return "not Graph" }
        // Split the encoded path, then decode per segment: an encoded "/" in an id stays inside its segment, and an
        // encoded action name ("%73end") still matches.
        let raw = c.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        let segments = raw.map { ($0.removingPercentEncoding ?? String($0)).lowercased() }
        // ["", "v1.0"|"beta", "me", …]
        guard segments.count >= 3, segments[0].isEmpty, ["v1.0", "beta"].contains(segments[1]), segments[2] == "me"
        else { return "not under /me" }
        if segments.dropFirst().contains(where: { $0.isEmpty || $0 == ".." || $0 == "." }) { return "path not canonical" }
        let path = c.path   // decoded, for the exact MailTips match
        if let s = segments.dropFirst(3).first(where: { seg in
            // Strip an OData cast prefix (microsoft.graph.send) before matching.
            let base = seg.hasPrefix("microsoft.graph.") ? String(seg.dropFirst("microsoft.graph.".count)) : seg
            return actionSegments.contains(base)
        }) { return "action segment \(s.prefix(24))" }
        switch m {
        case "GET": return nil
        case "POST":
            // Exact match, case-sensitive like the app sends it; no query string.
            return path == mailTipsPath && (c.query ?? "").isEmpty ? nil : "POST outside the allow-list"
        default: return "method \(m.prefix(10)) refused"
        }
    }
}

/// The transport under the guard. Live: URLSession. Self-check: a stub that records what reached it.
public protocol ProbeNetwork: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

public struct URLSessionProbeNetwork: ProbeNetwork {
    public init() {}
    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        // Ephemeral, no cache, and redirects refused: a 3xx would otherwise be followed to another host without
        // passing ProbeGuard again. The 3xx status itself is reported.
        let (d, r) = try await Self.session.data(for: request, delegate: NoRedirect())
        return (d, (r as? HTTPURLResponse)?.statusCode ?? 0)
    }

    public static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil; c.httpCookieStorage = nil; c.httpShouldSetCookies = false; c.urlCredentialStorage = nil
        return URLSession(configuration: c)
    }()
}

/// Refuses every redirect (the completion handler gets nil, so the 3xx response is returned as is).
public final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest) async -> URLRequest? { nil }
}

public struct ProbeResponse: @unchecked Sendable {
    /// 0 = never sent (refused) or transport error.
    public var status: Int
    /// Graph `error.code` only; `error.message` is never kept (it can quote content).
    public var errorCode: String?
    public var refused: String?
    public var transportFailed = false
    /// Parsed body for field-presence checks. Never printed.
    public var json: [String: Any]?
    public var ok: Bool { (200..<300).contains(status) }
    public var isAuth: Bool { status == 401 || status == 403 }
}

public struct ProbeClient: Sendable {
    let token: String
    let network: ProbeNetwork
    public init(token: String, network: ProbeNetwork) { self.token = token; self.network = network }

    public static func url(_ path: String, _ q: [String: String] = [:], beta: Bool = false) -> URL {
        var c = URLComponents()
        c.scheme = "https"; c.host = ProbeGuard.host
        c.percentEncodedPath = "/\(beta ? "beta" : "v1.0")/\(path)"   // ids are pre-encoded with seg()
        if !q.isEmpty { c.queryItems = q.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        return c.url!
    }

    /// Percent-encode one id for a path segment (ids are opaque; `/` or `+` must not split or alter the path).
    public static func seg(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.=~"))) ?? id
    }

    public func call(_ method: String, _ url: URL, body: Data? = nil, prefer: [String] = []) async -> ProbeResponse {
        if let why = ProbeGuard.refusal(method: method, url: url) {
            return ProbeResponse(status: 0, refused: why)
        }
        var r = URLRequest(url: url)
        r.httpMethod = method.uppercased()
        r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if !prefer.isEmpty { r.setValue(prefer.joined(separator: ", "), forHTTPHeaderField: "Prefer") }
        if let body { r.httpBody = body; r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        r.timeoutInterval = 30
        do {
            let (data, status) = try await network.send(r)
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let code = (obj?["error"] as? [String: Any])?["code"] as? String
            return ProbeResponse(status: status, errorCode: code, json: obj)
        } catch {
            return ProbeResponse(status: 0, transportFailed: true)   // the error text is not printed (may hold the URL)
        }
    }
}
