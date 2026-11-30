import Foundation
import SQLite3
import CalendarCore

// MARK: - Prefetched plain-text bodies (PREFETCH-HOOK)
//
// `body_text` holds the background-fetched TEXT body (BodyPrefetch.swift) for search / embeddings / Related. It is
// separate from the `bodies` LRU on purpose: the reader expects `MailMessage.body` to be the HTML it fetched together
// with attachments, and `MailSync.fetchBody` returns early on any cached body. Keyed by message id (rids can be
// reused). Rows go with their header (`deleteMessages`, `prune`, `wipe`, `resetHeaders`) and when the label no longer
// lets details live on disk (`upsert`). A row's presence is the prefetch queue state, so an empty body is stored too.

extension MailStore {
    /// Per-message cap on stored text (UTF-8 bytes, cut on a character boundary).
    public static let bodyTextMaxBytes = 32 * 1024

    /// The persist policy the store applies to this header (exposed for the prefetch gate).
    public func cachePolicy(for m: MailMessage) -> ContentPolicy { policy(for: m) }

    public func bodyText(messageId: String) throws -> String? {
        guard let d = try query("SELECT payload FROM body_text WHERE message_id=?", [.text(messageId)], { storeBlob($0, 0) }).first
        else { return nil }
        return String(data: try openData(d), encoding: .utf8)
    }

    public func bodyTextCount() throws -> Int { Int(try scalarInt("SELECT COUNT(*) FROM body_text") ?? 0) }

    /// Store prefetched text. Refused (false) unless the header row exists NOW and the persist rule still allows
    /// details for it, so a batch landing after sign-out / wipe / a label change writes nothing. Re-queues embedding.
    @discardableResult
    public func putBodyText(messageId: String, text: String) throws -> Bool {
        var stored = false
        try transaction {
            guard let row = try query("SELECT rid, received, payload FROM messages WHERE id=?", [.text(messageId)], { s in
                (sqlite3_column_int64(s, 0), sqlite3_column_int64(s, 1), storeBlob(s, 2)) }).first,
                  let header = try? unseal(MailMessage.self, row.2) else { return }
            let p = policy(for: header)
            guard p.allowOfflineDetails, !p.redactDetails, !p.bodyIsProtected else { return }
            let capped = Self.capUTF8(text, maxBytes: Self.bodyTextMaxBytes)
            try run("INSERT INTO body_text(message_id,payload) VALUES(?,?) ON CONFLICT(message_id) DO UPDATE SET payload=excluded.payload",
                    [.text(messageId), .blob(try sealData(Data(capped.utf8)))])
            try semantic?.bodyChanged(rid: row.0, received: Date(timeIntervalSince1970: Double(row.1)))
            // Keyword index: re-weight this row with the body terms (the reader's cached body wins when present).
            let ib = indexBody(messageId)
            let ix = BlindIndex.weighted(for: header, details: true, key: indexKey, body: ib?.text, bodyIsHTML: ib?.isHTML,
                                         attachments: indexAttachments(messageId))
            try run("DELETE FROM tokens WHERE rid=?", [.int(row.0)])
            for (h, w) in ix.tokens { try run("INSERT OR IGNORE INTO tokens(h,rid,w) VALUES(?,?,?)", [.blob(h), .int(row.0), .int(Int64(w))]) }
            try run("UPDATE messages SET dl=? WHERE rid=?", [.int(ix.dl), .int(row.0)])
            stored = true
        }
        if stored { bumpSearchGeneration() }
        return stored
    }

    /// Headers of `mailbox` received at/after `since` with no stored text yet, newest first, strictly older than
    /// `before` (received, rid). Walks `messages_by_mailbox`; eligibility needs the sealed payload, so the caller filters.
    public func bodyTextCandidates(mailbox: String, since: Date, before: (received: Int64, rid: Int64)?, limit: Int,
                                   capBytes: Int = MailStore.textCacheCapBytes)
        throws -> [(received: Int64, rid: Int64, message: MailMessage)] {
        var sql = """
            SELECT m.received, m.rid, m.payload FROM messages m INDEXED BY messages_by_mailbox
            WHERE m.mailbox=? AND m.received >= ?
            """
        var params: [Bind] = [.text(mailbox), .int(Int64(since.timeIntervalSince1970))]
        if let before {
            sql += " AND (m.received < ? OR (m.received = ? AND m.rid < ?))"
            params += [.int(before.received), .int(before.received), .int(before.rid)]
        }
        // PLATFORM02-HOOK: text cap floor (MailStore+TextCap.swift): evicted mail isn't fetched again.
        if let floor = textCapFloor(capBytes: capBytes) { sql += " AND m.received > ?"; params.append(.int(floor)) }
        sql += " AND NOT EXISTS (SELECT 1 FROM body_text b WHERE b.message_id = m.id) ORDER BY m.received DESC, m.rid DESC LIMIT ?"
        params.append(.int(Int64(limit)))
        return try query(sql, params) { s in (sqlite3_column_int64(s, 0), sqlite3_column_int64(s, 1), storeBlob(s, 2)) }
            .compactMap { r in (try? self.unseal(MailMessage.self, r.2)).map { (r.0, r.1, $0) } }
    }

    static func capUTF8(_ s: String, maxBytes: Int) -> String {
        guard s.utf8.count > maxBytes else { return s }
        var out = "", n = 0
        for ch in s {
            let c = ch.utf8.count
            if n + c > maxBytes { break }
            out.append(ch); n += c
        }
        return out
    }
}
