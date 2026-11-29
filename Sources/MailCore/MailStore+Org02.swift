import Foundation
import SQLite3

// MARK: - Private notes + pins (ORG02)
//
// `msg_note`: a per-message private note (the user's own text), sealed like every payload. `msg_pin`: pin-to-top,
// sealed { conversation id, folder id, when }. Both are keyed by message id like `body_text` and go with their
// header: `deleteMessages`, `prune`, `wipe`, `resetHeaders`. A server move that re-keys the message
// (`replace(messageId:with:)`) carries the note, and the pin unless the message landed in Deleted Items.
// Notes are never synced, never in AI prompts (nothing outside this file reads them), and never in search unless
// the caller asks (`noteMatches`, gated by the app's "Search private notes" switch, default off).

public struct MailNote: Codable, Sendable, Hashable {
    public var text: String
    public var updated: Date
    public init(text: String, updated: Date = Date()) { self.text = text; self.updated = updated }
}

public struct MailPin: Codable, Sendable, Hashable {
    public var conversationId: String
    public var folderId: String
    public var pinnedAt: Date
    public init(conversationId: String, folderId: String, pinnedAt: Date = Date()) {
        self.conversationId = conversationId; self.folderId = folderId; self.pinnedAt = pinnedAt
    }
}

extension MailStore {
    static let org02Schema = """
        CREATE TABLE IF NOT EXISTS msg_note(message_id TEXT PRIMARY KEY, payload BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS msg_pin(message_id TEXT PRIMARY KEY, payload BLOB NOT NULL);
        """ + listHeaderSchema
    /// Per-note cap (characters).
    public static let noteMaxLength = 4_000

    // MARK: Notes

    public func note(messageId: String) -> MailNote? {
        guard let d = (try? query("SELECT payload FROM msg_note WHERE message_id=?", [.text(messageId)], { storeBlob($0, 0) }))?.first
        else { return nil }
        return try? unseal(MailNote.self, d)
    }

    /// Empty text deletes. Refused (false) unless the header exists now (a save landing after wipe writes nothing).
    @discardableResult
    public func setNote(messageId: String, text: String) throws -> Bool {
        let t = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.noteMaxLength))
        var ok = false
        try transaction {
            guard try scalarInt("SELECT COUNT(*) FROM messages WHERE id=?", [.text(messageId)]) ?? 0 > 0 else { return }
            if t.isEmpty { try run("DELETE FROM msg_note WHERE message_id=?", [.text(messageId)]) }
            else {
                try run("INSERT INTO msg_note(message_id,payload) VALUES(?,?) ON CONFLICT(message_id) DO UPDATE SET payload=excluded.payload",
                        [.text(messageId), .blob(try seal(MailNote(text: t)))])
            }
            ok = true
        }
        return ok
    }

    public func noteIds() -> Set<String> {
        Set((try? query("SELECT message_id FROM msg_note") { storeText($0, 0) }) ?? [])
    }

    /// Diagnostics/tests: the raw sealed note payloads.
    public func debugNotePayloads() -> [Data] { (try? query("SELECT payload FROM msg_note") { storeBlob($0, 0) }) ?? [] }

    public func noteCount() -> Int { Int((try? scalarInt("SELECT COUNT(*) FROM msg_note")) ?? 0) }

    /// Message ids whose note contains every term (case-insensitive). Only when the user turned note search on.
    public func noteMatches(_ q: String, limit: Int = 200) -> [String] {
        let terms = q.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return [] }
        let rows = (try? query("SELECT message_id, payload FROM msg_note") { (storeText($0, 0), storeBlob($0, 1)) }) ?? []
        return Array(rows.compactMap { id, d -> String? in
            guard let n = try? unseal(MailNote.self, d) else { return nil }
            let t = n.text.lowercased()
            return terms.allSatisfy { t.contains($0) } ? id : nil
        }.prefix(limit))
    }

    // MARK: Pins

    @discardableResult
    public func setPinned(messageId: String, _ on: Bool) throws -> Bool {
        var ok = false
        try transaction {
            guard let m = try query("SELECT payload FROM messages WHERE id=?", [.text(messageId)], { s in try self.unseal(MailMessage.self, storeBlob(s, 0)) }).first
            else { return }
            if on {
                try run("INSERT INTO msg_pin(message_id,payload) VALUES(?,?) ON CONFLICT(message_id) DO UPDATE SET payload=excluded.payload",
                        [.text(messageId), .blob(try seal(MailPin(conversationId: m.conversationId, folderId: m.folderId)))])
            } else {
                try run("DELETE FROM msg_pin WHERE message_id=?", [.text(messageId)])
            }
            ok = true
        }
        return ok
    }

    /// Every pin by message id.
    public func pins() -> [String: MailPin] {
        let rows = (try? query("SELECT message_id, payload FROM msg_pin") { (storeText($0, 0), storeBlob($0, 1)) }) ?? []
        var out: [String: MailPin] = [:]
        for (id, d) in rows { if let p = try? unseal(MailPin.self, d) { out[id] = p } }
        return out
    }

    /// Pinned headers of one folder (current folder of the row, not the one recorded at pin time).
    public func pinnedMessages(folderId: String) -> [MailMessage] {
        (try? query("SELECT m.payload FROM msg_pin p JOIN messages m ON m.id = p.message_id WHERE m.folder_id=? ORDER BY m.received DESC",
                    [.text(folderId)]) { s in try self.unseal(MailMessage.self, storeBlob(s, 0)) }) ?? []
    }

    // MARK: Lifecycle (called from MailStore.swift, ORG02 hooks; inside its transactions)

    func org02Forget(messageId id: String) throws {
        try run("DELETE FROM msg_note WHERE message_id=?", [.text(id)])
        try run("DELETE FROM msg_pin WHERE message_id=?", [.text(id)])
        try run("DELETE FROM msg_listhdr WHERE message_id=?", [.text(id)])
    }

    func org02Prune(mailbox: String, before t: Int64) throws {
        try run("DELETE FROM msg_note WHERE message_id IN (SELECT id FROM messages WHERE mailbox=? AND received < ?)", [.text(mailbox), .int(t)])
        try run("DELETE FROM msg_pin WHERE message_id IN (SELECT id FROM messages WHERE mailbox=? AND received < ?)", [.text(mailbox), .int(t)])
        try run("DELETE FROM msg_listhdr WHERE message_id IN (SELECT id FROM messages WHERE mailbox=? AND received < ?)", [.text(mailbox), .int(t)])
    }

    static let org02WipeSQL = "DELETE FROM msg_note; DELETE FROM msg_pin; DELETE FROM msg_listhdr;"

    /// Rows to carry across a re-key (read before the old row is deleted).
    func org02Carry(_ id: String) -> (note: Data?, pin: Data?, listHeaders: Data?) {
        ((try? query("SELECT payload FROM msg_note WHERE message_id=?", [.text(id)], { storeBlob($0, 0) }))?.first,
         (try? query("SELECT payload FROM msg_pin WHERE message_id=?", [.text(id)], { storeBlob($0, 0) }))?.first,
         (try? query("SELECT payload FROM msg_listhdr WHERE message_id=?", [.text(id)], { storeBlob($0, 0) }))?.first)
    }

    /// Label tightened (details no longer allowed on disk): list headers go, like body_text.
    func org02LabelTightened(_ id: String) throws { try run("DELETE FROM msg_listhdr WHERE message_id=?", [.text(id)]) }

    func org02Restore(_ carry: (note: Data?, pin: Data?, listHeaders: Data?), to new: MailMessage) throws {
        if let h = carry.listHeaders, ListHeaders.allowed(new, policy: policy(for: new)) {
            try run("INSERT OR REPLACE INTO msg_listhdr(message_id,payload) VALUES(?,?)", [.text(new.id), .blob(h)])
        }
        if let n = carry.note {
            try run("INSERT OR REPLACE INTO msg_note(message_id,payload) VALUES(?,?)", [.text(new.id), .blob(n)])
        }
        if carry.pin != nil {
            let deleted = ((try? folder(id: new.folderId)) ?? nil)?.wellKnown == .deleteditems
            if !deleted {
                try run("INSERT OR REPLACE INTO msg_pin(message_id,payload) VALUES(?,?)",
                        [.text(new.id), .blob(try seal(MailPin(conversationId: new.conversationId, folderId: new.folderId)))])
            }
        }
    }
}
