import Foundation
import CalendarCore

// MARK: - Attachment listing over $batch (ATTACH-TEXT, AttachmentPrefetch.swift)
//
// UNVERIFIED against a live tenant: `$select` on the attachments collection inside a batched GET.
//   GET /messages/{id}/attachments?$select=id,name,contentType,size,isInline   (20 per $batch)
// Bytes come from `attachmentBytes` (GraphMailService+Inline.swift, `/$value`, never cached).

extension GraphMailService: AttachmentTextSource {
    func attachmentListRequestURL(id: String, mailbox: String) -> String {
        let enc = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_.~="))) ?? id
        let abs = url("\(p(mailbox))/messages/\(enc)/attachments", ["$select": "id,name,contentType,size,isInline"]).absoluteString
        return abs.replacingOccurrences(of: "https://graph.microsoft.com/v1.0", with: "")
    }

    public func attachmentLists(ids: [String], mailbox: String) async throws -> AttachmentListBatch {
        guard !ids.isEmpty else { return AttachmentListBatch() }
        let some = Array(ids.prefix(BodyPrefetcher.batchSize))
        let reqs: [[String: Any]] = some.enumerated().map { i, id in
            ["id": "\(i)", "method": "GET", "url": attachmentListRequestURL(id: id, mailbox: mailbox)]
        }
        let resp: GMAttachmentListBatch = try await send(url("$batch"), method: "POST", mailbox: mailbox, json: ["requests": reqs])
        let out = Self.parseAttachmentListBatch(resp, ids: some)
        if let w = out.retryAfter { throttle?.record(mailbox: mailbox, retryAfter: w) }
        return out
    }

    static func parseAttachmentListBatch(_ resp: GMAttachmentListBatch, ids: [String]) -> AttachmentListBatch {
        var out = AttachmentListBatch()
        for r in resp.responses {
            guard let i = Int(r.id), i >= 0, i < ids.count else { continue }
            let id = ids[i]
            switch r.status {
            case 200:
                // File attachments only (item / reference attachments carry no bytes to extract).
                if (r.body?.value ?? []).contains(where: { $0.model.kind != .file }) { out.partial.insert(id) }   // EXTRAS02
                out.lists[id] = (r.body?.value ?? []).filter { $0.model.kind == .file }.map {
                    AttachmentInfo(id: $0.id, name: $0.name ?? "attachment", contentType: $0.contentType ?? "application/octet-stream",
                                   size: $0.size ?? 0, isInline: $0.isInline ?? false)
                }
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

struct GMAttachmentListBatch: Decodable {
    struct Body: Decodable { var value: [GCAttachment]? }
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
