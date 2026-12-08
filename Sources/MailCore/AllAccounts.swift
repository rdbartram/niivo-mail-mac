import Foundation
import CalendarCore

// MULTI-ACCOUNT-PLAN step 4: All Inboxes across accounts + unified search. UI-free so CoreSelfTest drives the code the
// app runs (AllInboxesModel.swift). Rule (docs/ACCOUNTS.md A1–A3): every row stays tagged with its own account; nothing
// here merges a policy, a store or an action across accounts.

// MARK: - Row identity

/// A row of a mixed list. The same Graph message id can exist in two accounts' stores, so a row is (account, id).
public struct UnifiedRowKey: Hashable, Sendable, Comparable {
    public var accountId: String
    public var messageId: String
    public init(accountId: String, messageId: String) { self.accountId = accountId; self.messageId = messageId }

    /// Separator that can't occur in an MSAL home-account id or a Graph id.
    static let sep: Character = "\u{1F}"
    /// Stable string id for SwiftUI / `MailChrome.marked`.
    public var token: String { accountId + String(Self.sep) + messageId }
    public init?(token: String) {
        guard let i = token.firstIndex(of: Self.sep) else { return nil }
        accountId = String(token[..<i]); messageId = String(token[token.index(after: i)...])
        if accountId.isEmpty || messageId.isEmpty { return nil }
    }
    public static func < (a: Self, b: Self) -> Bool { (a.accountId, a.messageId) < (b.accountId, b.messageId) }
}

extension AccountTagged where Value == MailMessage {
    public var key: UnifiedRowKey { UnifiedRowKey(accountId: accountId, messageId: value.id) }
}

// MARK: - Keyset across stores (T2)

/// Position in the merged All Inboxes order: received (whole seconds, as `MailStore` pages) desc, then account id
/// desc, then message id desc. Strictly-older-than semantics, like `MailCursor`.
public struct AccountCursor: Hashable, Sendable {
    public var received: Int64
    public var accountId: String
    public var messageId: String
    public init(received: Int64, accountId: String, messageId: String) {
        self.received = received; self.accountId = accountId; self.messageId = messageId
    }
    public init(_ row: AccountTagged<MailMessage>) {
        self.init(received: Int64(row.value.received.timeIntervalSince1970), accountId: row.accountId, messageId: row.value.id)
    }

    /// The per-store cursor that returns exactly the rows of `account` that sort after this cursor.
    /// - same account: (t, id) — the store's own keyset;
    /// - an account that sorts after this one at second t (smaller id): everything up to and including second t;
    /// - an account that sorts before it (larger id): its rows of second t were already emitted → strictly older than t.
    public func storeCursor(for account: String) -> MailCursor {
        if account == accountId { return MailCursor(received: Date(timeIntervalSince1970: Double(received)), id: messageId) }
        if account < accountId { return MailCursor(received: Date(timeIntervalSince1970: Double(received + 1)), id: "") }
        return MailCursor(received: Date(timeIntervalSince1970: Double(received)), id: "")
    }
}

extension UnifiedInbox {
    /// One account's inboxes for the merged list.
    public struct AccountSource: Sendable {
        public var accountId: String
        public var store: MailStore
        public var folderIds: [String]
        public init(accountId: String, store: MailStore, folderIds: [String]) {
            self.accountId = accountId; self.store = store; self.folderIds = folderIds
        }
    }

    static func sortKey(_ r: AccountTagged<MailMessage>) -> (Int64, String, String) {
        (Int64(r.value.received.timeIntervalSince1970), r.accountId, r.value.id)
    }

    /// Merges tagged rows newest first (received second, account, id — all desc), de-duplicated per (account, id).
    public static func mergeTagged(_ rows: [AccountTagged<MailMessage>], limit: Int) -> [AccountTagged<MailMessage>] {
        var seen = Set<UnifiedRowKey>()
        return Array(rows.sorted { sortKey($0) > sortKey($1) }.filter { seen.insert($0.key).inserted }.prefix(limit))
    }

    /// One page of All Inboxes across accounts, strictly after `before`. Each account / folder is asked for `limit`
    /// rows with its own derived cursor, so the merged page is exact and stable across pages.
    public static func page(accounts: [AccountSource], before: AccountCursor?, limit: Int) -> [AccountTagged<MailMessage>] {
        var all: [AccountTagged<MailMessage>] = []
        for src in accounts {
            let cur = before?.storeCursor(for: src.accountId)
            for fid in src.folderIds {
                let page = (try? src.store.messages(folderId: fid, before: cur, limit: limit)) ?? []
                all += page.map { AccountTagged(accountId: src.accountId, value: $0) }
            }
        }
        return mergeTagged(all, limit: limit)
    }
}

// MARK: - Mixed list bookkeeping

extension UnifiedRows {
    /// Appends a page to the loaded rows; a row already loaded (same account AND id) is not repeated. A row with the
    /// same id from another account is a different row.
    public static func mergePage(_ loaded: [AccountTagged<MailMessage>], _ page: [AccountTagged<MailMessage>]) -> [AccountTagged<MailMessage>] {
        var seen = Set(loaded.map(\.key))
        return loaded + page.filter { seen.insert($0.key).inserted }
    }

    /// What a mixed list may show: only rows of accounts whose session is open and unlocked (`available`). A locked,
    /// revoked, wiped or removed account's rows are gone, never shown from memory.
    public static func visible(_ rows: [AccountTagged<MailMessage>], available: Set<String>) -> [AccountTagged<MailMessage>] {
        rows.filter { available.contains($0.accountId) }
    }

    /// Removes every row of `accounts` (lock / revoke / wipe of those accounts): the memory copy goes too.
    public static func purge(_ rows: inout [AccountTagged<MailMessage>], accounts: Set<String>) {
        rows.removeAll { accounts.contains($0.accountId) }
    }

    /// Per-row content policy, each from its own account's label engine. No engine for an account (its label tree
    /// isn't there) → fail closed for that row only. Never another account's engine.
    public static func policies(_ rows: [AccountTagged<MailMessage>], mailbox: (UnifiedRowKey) -> String,
                                engine: (String) -> CachedLabelPolicyEngine?) -> [UnifiedRowKey: ContentPolicy] {
        var out: [UnifiedRowKey: ContentPolicy] = [:]
        for r in rows {
            if let e = engine(r.accountId) { out[r.key] = MailContentPolicy.policy(for: r.value, mailbox: mailbox(r.key), engine: e) }
            else { out[r.key] = MailContentPolicy.failClosed(for: r.value) }
        }
        return out
    }
}

// MARK: - Actions across accounts

/// Inverse of a triage action from the header *before* it ran (the app's `TriageUndo.inverse` delegates here).
public enum MailActionInverse {
    public static func of(_ action: MailAction, before m: MailMessage) -> MailAction? {
        switch action {
        case .markRead: return .markRead(m.isRead)
        case .flag: return .flag(m.flag)
        case .categorize: return .categorize(m.categories)
        case .move, .delete, .snooze, .unsnooze: return .move(toFolderId: m.folderId)
        }
    }
}

/// A bulk action over a mixed selection: split per account, planned against each account's own store (Archive /
/// Deleted Items of that account's mailbox — "me" exists in every account), applied through each account's own
/// `MailSync`. One undo entry holds every account's inverse steps.
public enum CrossAccountBulk {
    public struct Part: Sendable, Hashable {
        public var accountId: String
        public var steps: [BulkStep]
        public init(accountId: String, steps: [BulkStep]) { self.accountId = accountId; self.steps = steps }
    }
    public struct Plan: Sendable, Hashable {
        public var parts: [Part]
        /// Inverse steps per account (one ⌘Z for all).
        public var undo: [Part]
        public var skipped: Int
        public var removesFromList: Bool
        public var count: Int { parts.reduce(0) { $0 + $1.steps.count } }
        /// Every row the plan touches.
        public var keys: Set<UnifiedRowKey> {
            Set(parts.flatMap { p in p.steps.map { UnifiedRowKey(accountId: p.accountId, messageId: $0.messageId) } })
        }
    }

    /// Groups keys by account in first-seen order (the list order), ids in list order.
    public static func split(_ keys: [UnifiedRowKey]) -> [(accountId: String, ids: [String])] {
        var order: [String] = []
        var ids: [String: [String]] = [:]
        for k in keys {
            if ids[k.accountId] == nil { order.append(k.accountId) }
            if !(ids[k.accountId]?.contains(k.messageId) ?? false) { ids[k.accountId, default: []].append(k.messageId) }
        }
        return order.map { ($0, ids[$0] ?? []) }
    }

    /// - Parameters:
    ///   - targets: the rows (with their mailbox in their own account).
    ///   - folder: (account, well-known folder, mailbox) → that account's folder id.
    public static func plan(_ op: BulkOp, targets: [(key: UnifiedRowKey, message: MailMessage, mailbox: String)],
                            folder: (String, WellKnownFolder, String) -> String?) -> Plan {
        var parts: [Part] = [], undo: [Part] = []
        var skipped = 0, removes = false
        let byKey = Dictionary(targets.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        for (acc, ids) in split(targets.map(\.key)) {
            let ts = ids.compactMap { byKey[UnifiedRowKey(accountId: acc, messageId: $0)] }.map { BulkTarget(message: $0.message, mailbox: $0.mailbox) }
            let p = BulkPlanner.plan(op, targets: ts) { w, mb in folder(acc, w, mb) }
            skipped += p.skipped
            removes = removes || p.removesFromList
            guard !p.steps.isEmpty else { continue }
            parts.append(Part(accountId: acc, steps: p.steps))
            let before = Dictionary(ts.map { ($0.message.id, $0.message) }, uniquingKeysWith: { a, _ in a })
            let inv = p.steps.compactMap { s in
                before[s.messageId].flatMap { MailActionInverse.of(s.action, before: $0) }.map { BulkStep(messageId: s.messageId, action: $0) }
            }
            if !inv.isEmpty { undo.append(Part(accountId: acc, steps: inv)) }
        }
        return Plan(parts: parts, undo: undo, skipped: skipped, removesFromList: removes)
    }

    /// Runs every part on its own account's engine (`engines`: account → that account's `MailSync`, resolved from its
    /// session). An account without an engine now (locked / ended) counts as failed; nothing is ever sent through
    /// another account's engine.
    public static func apply(_ parts: [Part], engines: [String: MailSync]) async -> (done: Int, failed: Int) {
        var done = 0, failed = 0
        for p in parts {
            guard let s = engines[p.accountId] else { failed += p.steps.count; continue }
            let r = await s.apply(p.steps)
            done += r.done; failed += r.failed
        }
        return (done, failed)
    }

    /// Undo: each account's inverse steps on its own engine, through its server-move id remaps.
    public static func undo(_ parts: [Part], engines: [String: MailSync]) async -> (done: Int, failed: Int) {
        var done = 0, failed = 0
        for p in parts {
            guard let s = engines[p.accountId] else { failed += p.steps.count; continue }
            let r = await s.undo(p.steps)
            done += r.done; failed += r.failed
        }
        return (done, failed)
    }
}

// MARK: - Unified search

public enum UnifiedSearch {
    /// Merges each account's box result (each searched in its own store with its own blind index) into one list.
    /// Newest: by (received, account, id) desc. Best match: scores of different indexes aren't comparable, so the
    /// per-account rankings interleave rank by rank (accounts in the given order). Every hit keeps its account.
    public static func merge(_ perAccount: [(accountId: String, result: MailBoxResult)], sort: MailSearchSort,
                             limit: Int) -> [AccountTagged<MailMessage>] {
        switch sort {
        case .newest:
            let all = perAccount.flatMap { a in a.result.newest.map { AccountTagged(accountId: a.accountId, value: $0) } }
            return Array(all.sorted { ($0.value.received, $0.accountId, $0.value.id) > ($1.value.received, $1.accountId, $1.value.id) }
                .reduce(into: (seen: Set<UnifiedRowKey>(), out: [AccountTagged<MailMessage>]())) { acc, r in
                    if acc.seen.insert(r.key).inserted { acc.out.append(r) }
                }.out.prefix(limit))
        case .bestMatch:
            var out: [AccountTagged<MailMessage>] = []
            var seen = Set<UnifiedRowKey>()
            let lists = perAccount.map { a in a.result.ranked.map { AccountTagged(accountId: a.accountId, value: $0) } }
            var i = 0
            while out.count < limit, lists.contains(where: { i < $0.count }) {
                for l in lists where i < l.count && out.count < limit { if seen.insert(l[i].key).inserted { out.append(l[i]) } }
                i += 1
            }
            return out
        }
    }
}

/// Who the main search box's results belong to (`SearchBoxState.key`). A result computed for another key (the user
/// left All Inboxes, or focus moved) is dropped, never shown.
public enum SearchBoxKey: Hashable, Sendable {
    case account(String?)
    case allAccounts
    public func accepts(_ resultKey: SearchBoxKey) -> Bool { self == resultKey }
}
