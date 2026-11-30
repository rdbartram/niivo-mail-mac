import Foundation
import CalendarCore

// ORG02: list headers over $batch (Organise02ListHeaders.swift). Same sub-request shape as the body prefetch.

extension GraphMailService: ListHeaderSource {
    func listHeaderRequestURL(id: String, mailbox: String) -> String {
        let enc = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.~="))) ?? id
        let abs = url("\(p(mailbox))/messages/\(enc)", ["$select": "id,internetMessageHeaders", "$expand": Self.expandLabel]).absoluteString
        return abs.replacingOccurrences(of: "https://graph.microsoft.com/v1.0", with: "")
    }

    public func listHeaders(ids: [String], mailbox: String) async throws -> ListHeaderBatch {
        guard !ids.isEmpty else { return ListHeaderBatch() }
        let chunk = Array(ids.prefix(ListHeaderPrefetcher.batchSize))
        let reqs: [[String: Any]] = chunk.enumerated().map { i, id in
            ["id": "\(i)", "method": "GET", "url": listHeaderRequestURL(id: id, mailbox: mailbox)]
        }
        let resp: GMListHeaderBatch = try await send(url("$batch"), method: "POST", mailbox: mailbox, json: ["requests": reqs])
        let out = Self.parseListHeaderBatch(resp, ids: chunk, tenant: labelTenant)
        if let w = out.retryAfter { throttle?.record(mailbox: mailbox, retryAfter: w) }
        return out
    }

    static func parseListHeaderBatch(_ resp: GMListHeaderBatch, ids: [String], tenant: String?) -> ListHeaderBatch {
        var out = ListHeaderBatch()
        for r in resp.responses {
            guard let i = Int(r.id), i >= 0, i < ids.count else { continue }
            let id = ids[i]
            switch r.status {
            case 200:
                guard let b = r.body else { continue }
                let probe = GMMessage(id: id, singleValueExtendedProperties: b.singleValueExtendedProperties ?? [])
                let all = (b.internetMessageHeaders ?? []).compactMap { h in h.name.map { MessageHeader(name: $0, value: h.value ?? "") } }
                out.items[id] = FetchedListHeaders(headers: ListHeaders.keep(all), labelId: probe.labelReading(tenant: tenant).labelId,
                                                   isPrivate: probe.privateFromProps)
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

    /// Tests: parse a raw `$batch` response body.
    public static func debugParseListHeaderBatch(_ data: Data, ids: [String]) throws -> ListHeaderBatch {
        parseListHeaderBatch(try JSONDecoder().decode(GMListHeaderBatch.self, from: data), ids: ids, tenant: nil)
    }
}

struct GMListHeaderBatch: Decodable {
    struct Body: Decodable {
        var internetMessageHeaders: [GMHeaders.H]?
        var singleValueExtendedProperties: [GMMessage.Prop]?
    }
    struct R: Decodable {
        var id: String; var status: Int; var headers: [String: String]?; var body: Body?
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: K.self)
            id = try c.decode(String.self, forKey: .id); status = try c.decode(Int.self, forKey: .status)
            headers = try? c.decode([String: String].self, forKey: .headers)
            body = status == 200 ? try? c.decode(Body.self, forKey: .body) : nil
        }
        enum K: String, CodingKey { case id, status, headers, body }
    }
    var responses: [R]
}
