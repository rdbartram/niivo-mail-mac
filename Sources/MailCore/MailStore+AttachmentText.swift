import Foundation
import SQLite3
import CalendarCore

// MARK: - Extracted attachment text (ATTACH-TEXT)
//
// `attachment_text` holds the text the background attachment pass (AttachmentPrefetch.swift) extracted from a message's
// file attachments, sealed like `body_text`, keyed by message id. A row's presence means "examined" (an empty payload
// = nothing extractable / no attachments), so the queue converges and never re-decrypts the window. Rows go with their
// header at the same sites as `body_text` (`deleteMessages`, `prune`, `wipe`, `resetHeaders`, label tightened in
// `upsert`). Used by the keyword index and, gated like the body, the AI draft context (`AIAttachmentContext`);
// never embeddings.

extension MailStore {
    /// Per-message cap on stored attachment text (UTF-8 bytes).
    public static let attachmentTextMaxBytes = 48 * 1024

    public func attachmentText(messageId: String) throws -> String? {
        guard let d = try query("SELECT payload FROM attachment_text WHERE message_id=?", [.text(messageId)], { storeBlob($0, 0) }).first
        else { return nil }
        return String(data: try openData(d), encoding: .utf8)
    }

    public func attachmentTextCount() throws -> (rows: Int, withText: Int) {
        let rows = Int(try scalarInt("SELECT COUNT(*) FROM attachment_text") ?? 0)
        var withText = 0
        for d in try query("SELECT payload FROM attachment_text", [], { storeBlob($0, 0) }) {
            if let s = try? openData(d), !s.isEmpty { withText += 1 }
        }
        return (rows, withText)
    }

    /// Attachment text for the index, nil when none (never touches the network).
    func indexAttachments(_ id: String) -> String? {
        guard let t = try? attachmentText(messageId: id), !t.isEmpty else { return nil }
        return t
    }

    /// Store extracted text ("" = examined, nothing to index). Refused (false) unless the header row exists NOW, its
    /// prefetched body is stored (the label / private flag were checked against the server) and the persist rule
    /// still allows details for it. Re-weights the row's keyword tokens when there is text.
    @discardableResult
    public func putAttachmentText(messageId: String, text: String) throws -> Bool {
        var stored = false
        try transaction {
            guard let row = try query("SELECT rid, payload FROM messages WHERE id=?", [.text(messageId)], { s in
                (sqlite3_column_int64(s, 0), storeBlob(s, 1)) }).first,
                  let header = try? unseal(MailMessage.self, row.1),
                  try scalarInt("SELECT COUNT(*) FROM body_text WHERE message_id=?", [.text(messageId)]) == 1 else { return }
            let p = policy(for: header)
            guard p.allowOfflineDetails, !p.redactDetails, !p.bodyIsProtected else { return }
            let capped = Self.capUTF8(text, maxBytes: Self.attachmentTextMaxBytes)
            try run("INSERT INTO attachment_text(message_id,payload) VALUES(?,?) ON CONFLICT(message_id) DO UPDATE SET payload=excluded.payload",
                    [.text(messageId), .blob(try sealData(Data(capped.utf8)))])
            if !capped.isEmpty {
                let ib = indexBody(messageId)
                let ix = BlindIndex.weighted(for: header, details: true, key: indexKey, body: ib?.text, bodyIsHTML: ib?.isHTML,
                                             attachments: capped)
                try run("DELETE FROM tokens WHERE rid=?", [.int(row.0)])
                for (h, w) in ix.tokens { try run("INSERT OR IGNORE INTO tokens(h,rid,w) VALUES(?,?,?)", [.blob(h), .int(row.0), .int(Int64(w))]) }
                try run("UPDATE messages SET dl=? WHERE rid=?", [.int(ix.dl), .int(row.0)])
            }
            stored = true
        }
        if stored && !text.isEmpty { bumpSearchGeneration() }
        return stored
    }

    /// Headers of `mailbox` received at/after `since` whose body text is stored but attachments not yet examined,
    /// newest first, strictly older than `before`. The caller filters on `hasAttachments` (sealed payload) and marks
    /// the rest examined.
    public func attachmentTextCandidates(mailbox: String, since: Date, before: (received: Int64, rid: Int64)?, limit: Int,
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
        sql += """
             AND EXISTS (SELECT 1 FROM body_text b WHERE b.message_id = m.id)
             AND NOT EXISTS (SELECT 1 FROM attachment_text a WHERE a.message_id = m.id)
             ORDER BY m.received DESC, m.rid DESC LIMIT ?
            """
        params.append(.int(Int64(limit)))
        return try query(sql, params) { s in (sqlite3_column_int64(s, 0), sqlite3_column_int64(s, 1), storeBlob(s, 2)) }
            .compactMap { r in (try? self.unseal(MailMessage.self, r.2)).map { (r.0, r.1, $0) } }
    }
}

// MARK: - AI context (FOLLOWUP-0.2)

public enum AIAttachmentContext {
    /// The original's stored attachment text for an AI prompt, or nil. Store work: call off the main thread.
    /// Fail closed: the message must be `.content` for the routed tier (same rule as its body) AND the persist policy
    /// must still allow its details on disk. `AIPromptBuilder.add` applies the tier gate again and the size cap.
    public static func load(store: MailStore, message m: MailMessage, mailbox: String, gate: AIGatePolicy, tier: AITier) -> String? {
        guard gate.exposure(m, mailbox: mailbox, tier: tier) == .content else { return nil }
        let p = store.cachePolicy(for: m)
        guard p.allowOfflineDetails, !p.redactDetails, !p.bodyIsProtected, !m.isPrivate else { return nil }
        guard let t = store.indexAttachments(m.id) else { return nil }
        return String(t.prefix(AIPromptBuilder.attachmentTextLimit))
    }
}
