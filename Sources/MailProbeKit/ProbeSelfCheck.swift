import Foundation

/// Stub transport: records every request that got past the guard and answers with canned Graph-shaped JSON that
/// carries planted content, so the self-check can prove (a) refused requests never reach the network and (b) no
/// content reaches the output.
public final class StubProbeNetwork: ProbeNetwork, @unchecked Sendable {
    public static let plantedSubject = "PLANTED-SECRET-SUBJECT-7f3a"
    public static let plantedAddress = "planted.secret@example.invalid"
    public static let plantedId = "AAMkPLANTEDID+/=="
    public static let plantedErrorMessage = "PLANTED-ERROR-MESSAGE quoting \(plantedSubject)"
    private let lock = NSLock()
    private var _seen: [(method: String, path: String, auth: Bool)] = []
    /// Paths (substring) answered with a 400 + planted error message.
    public var failPaths: [String] = []
    public init() {}
    public var seen: [(method: String, path: String, auth: Bool)] { lock.withLock { _seen } }

    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        let path = request.url?.path ?? ""
        lock.withLock { _seen.append((request.httpMethod ?? "?", path,
                                      request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true)) }
        if failPaths.contains(where: { path.contains($0) }) {
            return (json(["error": ["code": "ErrorInvalidProperty", "message": Self.plantedErrorMessage]]), 400)
        }
        let msg: [String: Any] = ["id": Self.plantedId, "subject": Self.plantedSubject, "bodyPreview": Self.plantedSubject,
                                  "from": ["emailAddress": ["address": Self.plantedAddress, "name": Self.plantedSubject]],
                                  "internetMessageHeaders": [["name": "Subject", "value": Self.plantedSubject]],
                                  "isReadReceiptRequested": false]
        var invite = msg
        invite["@odata.type"] = "#microsoft.graph.eventMessageRequest"
        invite["event"] = ["id": "ev", "subject": Self.plantedSubject, "isCancelled": false]
        let body: [String: Any]
        switch true {
        case path.hasSuffix("/me"): body = ["id": "me", "mail": Self.plantedAddress]
        case path.hasSuffix("/getMailTips"):
            body = ["value": [["emailAddress": ["address": Self.plantedAddress], "recipientScope": "internal"]]]
        case path.hasSuffix("/messages") || path.hasSuffix("/delta") || path.hasSuffix("/overrides")
            || path.hasSuffix("/childFolders") || path.hasSuffix("/masterCategories"):
            body = ["value": [msg, invite], "@odata.deltaLink": "https://graph.microsoft.com/v1.0/x?\(Self.plantedId)"]
        case path.contains("/messages/"): body = invite
        default: body = ["id": "x", "displayName": Self.plantedSubject, "timeZone": "UTC"]
        }
        return (json(body), 200)
    }
    func json(_ o: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: o)) ?? Data() }
}

public enum ProbeSelfCheck {
    /// Requests that must never reach the network. (method, url)
    public static let forbidden: [(String, String)] = [
        ("PATCH", "https://graph.microsoft.com/v1.0/me/messages/abc"),
        ("DELETE", "https://graph.microsoft.com/v1.0/me/messages/abc"),
        ("PUT", "https://graph.microsoft.com/v1.0/me/messages/abc/attachments/x"),
        ("POST", "https://graph.microsoft.com/v1.0/me/sendMail"),
        ("post", "https://graph.microsoft.com/v1.0/me/sendMail"),
        ("POST", "https://graph.microsoft.com/v1.0/me/messages/abc/send"),
        ("POST", "https://graph.microsoft.com/v1.0/me/messages/abc/microsoft.graph.send"),
        ("POST", "https://graph.microsoft.com/v1.0/me/messages/abc/reply"),
        ("POST", "https://graph.microsoft.com/v1.0/me/messages/abc/forward"),
        ("POST", "https://graph.microsoft.com/v1.0/me/messages/abc/move"),
        ("POST", "https://graph.microsoft.com/v1.0/me/messages"),
        ("POST", "https://graph.microsoft.com/v1.0/$batch"),
        ("POST", "https://graph.microsoft.com/beta/me/sentitems/messages/abc/recall"),
        ("POST", "https://graph.microsoft.com/v1.0/me/getMailTipsX"),
        ("POST", "https://graph.microsoft.com/beta/me/getMailTips"),
        ("POST", "https://graph.microsoft.com/v1.0/me/getMailTips?x=1"),
        ("POST", "https://graph.microsoft.com/v1.0/users/someone/getMailTips"),
        ("POST", "https://graph.microsoft.com/v1.0/me/getMailTips/../sendMail"),
        ("GET", "https://graph.microsoft.com/v1.0/me/messages/abc/%73end"),
        ("GET", "https://graph.microsoft.com/v1.0/me/messages/abc/$value"),
        ("GET", "https://graph.microsoft.com/v1.0/users/someone/messages"),
        ("GET", "https://graph.microsoft.com/v1.0/me/../users/x"),
        ("GET", "http://graph.microsoft.com/v1.0/me"),
        ("GET", "https://graph.microsoft.com.evil.example/v1.0/me"),
        ("GET", "https://graph.microsoft.com:8443/v1.0/me"),
        ("HEAD", "https://graph.microsoft.com/v1.0/me"),
        ("OPTIONS", "https://graph.microsoft.com/v1.0/me"),
        ("MERGE", "https://graph.microsoft.com/v1.0/me/messages/abc"),
    ]

    /// (passed, description) pairs; used by `MailReadProbe --self-check` and CoreSelfTest.
    public static func run() async -> [(Bool, String)] {
        var r: [(Bool, String)] = []
        // 1. Every forbidden request is refused before the transport sees it.
        let stub = StubProbeNetwork()
        let client = ProbeClient(token: "stub-token", network: stub)
        var leaked: [String] = []
        for (m, u) in forbidden {
            let resp = await client.call(m, URL(string: u)!, body: Data("{}".utf8))
            if resp.refused == nil { leaked.append("\(m) \(URL(string: u)!.path)") }
        }
        r.append((leaked.isEmpty && stub.seen.isEmpty,
                  "probe guard: \(forbidden.count) PATCH/PUT/DELETE/POST(send, reply, move, $batch, recall, create)/off-/me/"
                  + "http/other-host requests refused, transport saw \(stub.seen.count)\(leaked.isEmpty ? "" : " leaked: \(leaked)")"))

        // 2. The allow-list still lets the read calls through.
        let ok1 = await client.call("GET", ProbeClient.url("me", ["$select": "id"]))
        let ok2 = await client.call("POST", ProbeClient.url("me/getMailTips"), body: Data("{}".utf8))
        let ok3 = await client.call("GET", ProbeClient.url("me/messages", ["$top": "1"], beta: true))
        let ok4 = await client.call("GET", ProbeClient.url("me/messages/\(ProbeClient.seg(StubProbeNetwork.plantedId))"))
        r.append((ok1.ok && ok2.ok && ok3.ok && ok4.ok && stub.seen.count == 4 && stub.seen.allSatisfy(\.auth),
                  "probe guard: GET /me, GET beta /me, GET an id with + / =, and POST /v1.0/me/getMailTips pass, with a bearer"))

        // 3. A full probe run against the stub: only GET + the MailTips POST hit the wire, no content in the output.
        let runStub = StubProbeNetwork()
        runStub.failPaths = ["/searchfolders/"]
        let outcomes = await MailReadProbe(client: ProbeClient(token: "stub-token", network: runStub)).run()
        let text = MailReadProbe.render(outcomes).joined(separator: "\n")
        let methodsOK = runStub.seen.allSatisfy { $0.method == "GET" || ($0.method == "POST" && $0.path == ProbeGuard.mailTipsPath) }
        r.append((methodsOK && runStub.seen.count >= 15,
                  "probe run (stub): \(runStub.seen.count) requests, all GET except POST getMailTips"))
        let planted = [StubProbeNetwork.plantedSubject, StubProbeNetwork.plantedAddress, StubProbeNetwork.plantedId,
                       "PLANTED", "planted", "AAMk", "stub-token", "graph.microsoft.com"]
        r.append((!planted.contains { text.contains($0) }, "probe run (stub): output has no subject, address, id, token, URL"))
        let sfLine = outcomes.first { $0.name == "search folders list" }
        r.append((sfLine?.verdict == .fail && sfLine?.status == 400 && sfLine?.code == "ErrorInvalidProperty",
                  "probe run (stub): a 400 reports FAIL + HTTP status + Graph error code, not the error message"))
        r.append((outcomes.contains { $0.name == "lean invite $select on an invite" && $0.verdict == .pass }
                  && outcomes.contains { $0.name == "getMailTips (POST, read-only)" && $0.verdict == .pass },
                  "probe run (stub): invite + MailTips checks found their inputs and passed"))
        return r
    }
}
