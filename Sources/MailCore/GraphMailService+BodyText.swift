import Foundation
import CalendarCore

// MARK: - Body prefetch over $batch (PREFETCH-HOOK, BodyPrefetch.swift)
//
// UNVERIFIED against a live tenant: per-sub-request `Prefer` header inside JSON batching, `uniqueBody` honouring
// `outlook.body-content-type="text"`, and the two-clause extended-property `$expand` inside a batched GET.

extension GraphMailService: BodyTextSource {
    static let bodyTextPrefer = #"outlook.body-content-type="text""#

    /// Relative URL of one sub-request (the batch takes paths relative to /v1.0).
    func bodyTextRequestURL(id: String, mailbox: String) -> String {
        let enc = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.~="))) ?? id
        let abs = url("\(p(mailbox))/messages/\(enc)", ["$select": "id,uniqueBody", "$expand": Self.expandLabel]).absoluteString
        return abs.replacingOccurrences(of: "https://graph.microsoft.com/v1.0", with: "")
    }

    public func bodyTexts(ids: [String], mailbox: String) async throws -> BodyTextBatch {
        guard !ids.isEmpty else { return BodyTextBatch() }
        let reqs: [[String: Any]] = ids.prefix(BodyPrefetcher.batchSize).enumerated().map { i, id in
            ["id": "\(i)", "method": "GET", "url": bodyTextRequestURL(id: id, mailbox: mailbox),
             "headers": ["Prefer": Self.bodyTextPrefer]]
        }
        let resp: GMBodyBatch = try await send(url("$batch"), method: "POST", mailbox: mailbox, json: ["requests": reqs])
        let out = Self.parseBodyBatch(resp, ids: Array(ids.prefix(BodyPrefetcher.batchSize)), tenant: labelTenant)
        if let w = out.retryAfter { throttle?.record(mailbox: mailbox, retryAfter: w) }   // the sync cadence backs off too
        return out
    }

    static func parseBodyBatch(_ resp: GMBodyBatch, ids: [String], tenant: String?) -> BodyTextBatch {
        var out = BodyTextBatch()
        for r in resp.responses {
            guard let i = Int(r.id), i >= 0, i < ids.count else { continue }
            let id = ids[i]
            switch r.status {
            case 200:
                guard let b = r.body else { continue }
                let probe = GMMessage(id: id, singleValueExtendedProperties: b.singleValueExtendedProperties ?? [])
                out.bodies[id] = FetchedBodyText(text: b.uniqueBody?.content ?? "",
                                                 isText: (b.uniqueBody?.contentType ?? "text").lowercased() == "text",
                                                 labelId: probe.labelReading(tenant: tenant).labelId, isPrivate: probe.privateFromProps)
            case 429, 503, 504:
                out.throttled.append(id)
                let h = r.headers?.first { $0.key.lowercased() == "retry-after" }?.value
                out.retryAfter = max(out.retryAfter ?? 0, RetryAfter.seconds(h, fallback: 10))
            case 403, 404: out.gone.append(id)
            default: continue
            }
        }
        return out
    }
}

struct GMBodyBatch: Decodable {
    struct Body: Decodable {
        var uniqueBody: GMMessage.Body?
        var singleValueExtendedProperties: [GMMessage.Prop]?
    }
    struct R: Decodable {
        var id: String; var status: Int; var headers: [String: String]?; var body: Body?
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: K.self)
            id = try c.decode(String.self, forKey: .id); status = try c.decode(Int.self, forKey: .status)
            headers = try? c.decode([String: String].self, forKey: .headers)
            body = status == 200 ? try? c.decode(Body.self, forKey: .body) : nil   // error bodies don't decode as messages
        }
        enum K: String, CodingKey { case id, status, headers, body }
    }
    var responses: [R]
}
