import Foundation
import SQLite3
import CalendarCore

// MARK: - List headers for Feed / Paper Trail / Bundles (ORG02)
//
// For new Inbox mail of the own mailbox, fetch ONLY `List-Id`, `List-Unsubscribe`, `Precedence` and `Auto-Submitted`
// via `$batch GET /messages/{id}?$select=internetMessageHeaders&$expand=<label + private props>`, 20 per batch, one
// batch at a time, paused while the reader is fetching (`ForegroundMailActivity`), backing off on `Retry-After`.
// Graph has no way to select single headers, so the full list arrives in memory and is cut to the four names before
// anything is stored. Kept sealed in `msg_listhdr` (one row per examined message; an empty list = examined, none of
// the four present). Rows go with their header (delete, prune, wipe, resetHeaders, re-key) and when the label stops
// allowing details on disk. Private / unknown-label / redacted mail is never fetched or stored.
// UNVERIFIED on a tenant: `$select=internetMessageHeaders` inside a batched GET with the extended-property `$expand`.

public enum ListHeaders {
    public static let names: Set<String> = ["list-id", "list-unsubscribe", "precedence", "auto-submitted"]
    static let maxValue = 512

    /// Only the four names, values trimmed and capped.
    public static func keep(_ h: [MessageHeader]) -> [MessageHeader] {
        h.filter { names.contains($0.name.lowercased()) }.map {
            MessageHeader(name: $0.name, value: String($0.value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(maxValue)))
        }
    }

    /// `List-Id: Team news <news.lists.example>` → `news.lists.example` (RFC 2919: the part in angle brackets).
    public static func listId(_ h: [MessageHeader]) -> String? {
        guard let v = h.first(where: { $0.name.caseInsensitiveCompare("List-Id") == .orderedSame })?.value else { return nil }
        if let a = v.lastIndex(of: "<"), let b = v.lastIndex(of: ">"), a < b {
            let s = v[v.index(after: a)..<b].trimmingCharacters(in: .whitespaces).lowercased()
            return s.isEmpty ? nil : s
        }
        let s = v.trimmingCharacters(in: .whitespaces).lowercased()
        return s.isEmpty ? nil : s
    }

    /// Who may have list headers fetched / stored: not private, label known and details allowed on disk.
    public static func allowed(_ m: MailMessage, policy p: ContentPolicy) -> Bool {
        !m.isPrivate && !m.isDraft && p.allowOfflineDetails && !p.redactDetails
    }
}

public struct FetchedListHeaders: Sendable, Equatable {
    public var headers: [MessageHeader]
    public var labelId: String?
    public var isPrivate: Bool
    public init(headers: [MessageHeader], labelId: String?, isPrivate: Bool) {
        self.headers = headers; self.labelId = labelId; self.isPrivate = isPrivate
    }
}

public struct ListHeaderBatch: Sendable, Equatable {
    public var items: [String: FetchedListHeaders] = [:]
    public var throttled: [String] = []
    public var retryAfter: TimeInterval?
    public var gone: [String] = []
    public init(items: [String: FetchedListHeaders] = [:], throttled: [String] = [], retryAfter: TimeInterval? = nil, gone: [String] = []) {
        self.items = items; self.throttled = throttled; self.retryAfter = retryAfter; self.gone = gone
    }
}

/// Only `GraphMailService` conforms (fixtures never fetch).
public protocol ListHeaderSource: Sendable {
    /// Up to `ListHeaderPrefetcher.batchSize` ids of one mailbox. Returned headers are already cut to `ListHeaders.names`.
    func listHeaders(ids: [String], mailbox: String) async throws -> ListHeaderBatch
}

public final class ListHeaderPrefetcher: @unchecked Sendable {
    public static let batchSize = 20
    public static let pause: TimeInterval = 2
    public static let readerQuiet: TimeInterval = 8
    /// Only recent Inbox mail ("new" mail): the newest this many days.
    public static let windowDays = 30

    public struct Pass: Sendable, Equatable {
        public var stored = 0, batches = 0, skipped = 0
        public var waited: [TimeInterval] = []
        public var stoppedEarly = false
    }

    let store: MailStore
    let source: ListHeaderSource
    let sleep: @Sendable (TimeInterval) async -> Void
    private let lock = NSLock()
    private var refused: Set<String> = []

    public init(store: MailStore, source: ListHeaderSource,
                sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .milliseconds(Int($0 * 1000))) }) {
        self.store = store; self.source = source; self.sleep = sleep
    }

    /// One pass over the own mailbox's Inbox, newest first. Stops on cancellation, an error (offline / throttled /
    /// forbidden) or while the sync reports the mailbox throttled.
    @discardableResult
    public func pass(throttledUntil: [String: Date] = [:], maxBatches: Int = .max, now: Date = Date()) async -> Pass {
        var r = Pass()
        let mb = "me"
        guard let inbox = (try? store.folder(wellKnown: .inbox, mailbox: mb)) ?? nil else { return r }
        let since = now.addingTimeInterval(-Double(Self.windowDays) * 86_400)
        var before: (received: Int64, rid: Int64)?
        var queue: [MailMessage] = []
        while true {
            if Task.isCancelled || r.batches >= maxBatches { r.stoppedEarly = true; return r }
            if let t = throttledUntil[mb], t > now { r.stoppedEarly = true; return r }
            while queue.count < Self.batchSize {
                let page = store.listHeaderCandidates(folderId: inbox.id, since: since, before: before, limit: 200)
                guard let last = page.last else { break }
                before = (last.received, last.rid)
                let known = lock.withLock { refused }
                for c in page {
                    if !known.contains(c.message.id), ListHeaders.allowed(c.message, policy: store.cachePolicy(for: c.message)) {
                        queue.append(c.message)
                    } else { r.skipped += 1 }
                }
            }
            if queue.isEmpty { return r }
            var waits = 0
            while !ForegroundMailActivity.isQuiet(for: Self.readerQuiet), waits < 300, !Task.isCancelled { waits += 1; await sleep(1) }
            let chunk = Array(queue.prefix(Self.batchSize)); queue.removeFirst(chunk.count)
            let res: ListHeaderBatch
            do { res = try await source.listHeaders(ids: chunk.map(\.id), mailbox: mb) }
            catch { r.stoppedEarly = true; return r }
            r.batches += 1
            if Task.isCancelled { r.stoppedEarly = true; return r }   // locked / signed out meanwhile: write nothing
            for h in chunk {
                guard let f = res.items[h.id] else { continue }
                var m = h; m.labelId = f.labelId; m.isPrivate = f.isPrivate   // the response's label / private flag decide
                if m.isPrivate != h.isPrivate || m.labelId != h.labelId { try? store.upsert(message: m) }
                if ListHeaders.allowed(m, policy: store.cachePolicy(for: m)), store.putListHeaders(messageId: h.id, ListHeaders.keep(f.headers)) {
                    r.stored += 1
                } else { lock.withLock { _ = refused.insert(h.id) }; r.skipped += 1 }
            }
            if !res.gone.isEmpty { lock.withLock { refused.formUnion(res.gone) } }
            if let w = res.retryAfter, !res.throttled.isEmpty { r.waited.append(w); await sleep(w) }
            else { await sleep(Self.pause) }
        }
    }
}

// MARK: Store

extension MailStore {
    static let listHeaderSchema = "CREATE TABLE IF NOT EXISTS msg_listhdr(message_id TEXT PRIMARY KEY, payload BLOB NOT NULL);"

    /// Stores the (already cut) headers. Refused unless the header row exists now and its policy still allows it.
    @discardableResult
    public func putListHeaders(messageId: String, _ headers: [MessageHeader]) -> Bool {
        var ok = false
        try? transaction {
            guard let d = try query("SELECT payload FROM messages WHERE id=?", [.text(messageId)], { storeBlob($0, 0) }).first,
                  let m = try? unseal(MailMessage.self, d), ListHeaders.allowed(m, policy: policy(for: m)) else { return }
            try run("INSERT INTO msg_listhdr(message_id,payload) VALUES(?,?) ON CONFLICT(message_id) DO UPDATE SET payload=excluded.payload",
                    [.text(messageId), .blob(try seal(ListHeaders.keep(headers)))])
            ok = true
        }
        return ok
    }

    public func listHeaders(messageId: String) -> [MessageHeader]? {
        guard let d = (try? query("SELECT payload FROM msg_listhdr WHERE message_id=?", [.text(messageId)], { storeBlob($0, 0) }))?.first
        else { return nil }
        return try? unseal([MessageHeader].self, d)
    }

    /// Stored list headers for the given ids (missing = not fetched yet).
    public func listHeaders(ids: [String]) -> [String: [MessageHeader]] {
        var out: [String: [MessageHeader]] = [:]
        for id in ids { if let h = listHeaders(messageId: id) { out[id] = h } }
        return out
    }

    public func listHeaderCount() -> Int { Int((try? scalarInt("SELECT COUNT(*) FROM msg_listhdr")) ?? 0) }
    /// Diagnostics/tests.
    public func debugListHeaderPayloads() -> [Data] { (try? query("SELECT payload FROM msg_listhdr") { storeBlob($0, 0) }) ?? [] }

    /// Headers of `folderId` received at/after `since` with no list-header row yet, newest first.
    func listHeaderCandidates(folderId: String, since: Date, before: (received: Int64, rid: Int64)?, limit: Int)
        -> [(received: Int64, rid: Int64, message: MailMessage)] {
        var sql = "SELECT m.received, m.rid, m.payload FROM messages m WHERE m.folder_id=? AND m.received >= ?"
        var params: [Bind] = [.text(folderId), .int(Int64(since.timeIntervalSince1970))]
        if let before {
            sql += " AND (m.received < ? OR (m.received = ? AND m.rid < ?))"
            params += [.int(before.received), .int(before.received), .int(before.rid)]
        }
        sql += " AND NOT EXISTS (SELECT 1 FROM msg_listhdr h WHERE h.message_id = m.id) ORDER BY m.received DESC, m.rid DESC LIMIT ?"
        params.append(.int(Int64(limit)))
        return ((try? query(sql, params) { s in (sqlite3_column_int64(s, 0), sqlite3_column_int64(s, 1), storeBlob(s, 2)) }) ?? [])
            .compactMap { r in (try? self.unseal(MailMessage.self, r.2)).map { (r.0, r.1, $0) } }
    }
}
