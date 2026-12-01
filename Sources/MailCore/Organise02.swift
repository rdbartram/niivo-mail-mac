import Foundation

// ORG02: organise / views, wave 0.2 — pure decisions (covered by CoreSelfTest/Organise02Tests.swift).
//  * `Org02List`        — the new virtual lists (Screener, Feed, Paper Trail, a search folder), carried in `FilterList`.
//  * `RuleReplay`       — "Run rules now": a client-side evaluator for the server rule shapes (MailRules.swift).
//  * `MailKindClassifier` — Feed (newsletters) / Paper Trail (receipts, notifications) from synced header fields.
//  * `Screener`         — first-time senders.
//  * `Org02Arrange`     — pin-to-top + bundles over the listed rows.
//  * `SearchFolderSpec` — Outlook search folders (Graph `mailSearchFolder`) + a small OData filter builder.
// Nothing here touches the store or the network; app wiring is CompliantCalendar/Organise02.swift.

// MARK: - Lists

public enum Org02List: Sendable, Hashable {
    case screener(mailbox: String)
    case feed(mailbox: String)
    case paperTrail(mailbox: String)
    case searchFolder(id: String, mailbox: String)

    var kind: String {
        switch self { case .screener: "screener"; case .feed: "feed"; case .paperTrail: "paper"; case .searchFolder(let id, _): "sf=" + id }
    }
    public var mailbox: String {
        switch self { case .screener(let mb), .feed(let mb), .paperTrail(let mb), .searchFolder(_, let mb): mb }
    }
    /// Encoded after `FilterList.prefix` as `o2:<mailbox>:<kind>`.
    public var idSuffix: String { "o2:\(mailbox):\(kind)" }
    public init?(mailbox: String, rest: String) {
        switch rest {
        case "screener": self = .screener(mailbox: mailbox)
        case "feed": self = .feed(mailbox: mailbox)
        case "paper": self = .paperTrail(mailbox: mailbox)
        default:
            guard rest.hasPrefix("sf="), rest.count > 3 else { return nil }
            self = .searchFolder(id: String(rest.dropFirst(3)), mailbox: mailbox)
        }
    }
    public var title: String {
        switch self {
        case .screener: "Screener"
        case .feed: "Feed"
        case .paperTrail: "Paper Trail"
        case .searchFolder(let id, _): Org02ListCache.shared.title(for: id) ?? "Search Folder"
        }
    }
    public var symbol: String {
        switch self {
        case .screener: "person.crop.circle.badge.questionmark"
        case .feed: "newspaper"
        case .paperTrail: "doc.text"
        case .searchFolder: "folder.badge.gearshape"
        }
    }
}

/// Rows of the ORG02 lists, computed off the main thread by the app model and read here (no store work on the
/// list path). Memory only; cleared on detach / wipe. Keyed by owner (the session binding, MULTI-ACCOUNT-PLAN
/// hubs-follow-session): it holds one owner's rows at a time, and a write computed for another owner (a refresh that
/// finished after a lock / switch) is dropped, so one account's rows never show under another.
public final class Org02ListCache: @unchecked Sendable {
    public static let shared = Org02ListCache()
    private let lock = NSLock()
    private var rows: [String: [MailMessage]] = [:]
    private var titles: [String: String] = [:]
    private var _owner: String?
    public init() {}
    /// Whose rows these are (nil: nobody's — empty, every write dropped).
    public var owner: String? { lock.withLock { _owner } }
    /// A new owner starts empty; the same owner keeps its rows.
    public func bind(owner: String?) {
        lock.withLock {
            guard owner != _owner || owner == nil else { return }
            _owner = owner; rows = [:]; titles = [:]
        }
    }
    @discardableResult
    public func set(_ list: Org02List, _ r: [MailMessage], owner: String?) -> Bool {
        lock.withLock { guard owner != nil, owner == _owner else { return false }; rows[list.idSuffix] = r; return true }
    }
    public func rows(_ list: Org02List) -> [MailMessage] { lock.withLock { rows[list.idSuffix] ?? [] } }
    @discardableResult
    public func setTitle(_ t: String, for searchFolderId: String, owner: String?) -> Bool {
        lock.withLock { guard owner != nil, owner == _owner else { return false }; titles[searchFolderId] = t; return true }
    }
    public func title(for searchFolderId: String) -> String? { lock.withLock { titles[searchFolderId] } }
    public func reset() { bind(owner: nil) }
}

// MARK: - Run rules now

public enum RuleReplay {
    public enum SkipReason: Sendable, Hashable {
        case disabled, broken, unsupportedCondition(String), unsupportedAction(String), noSupportedAction
        /// After a skipped rule that has "stop processing more rules": later rules can't be decided safely.
        case afterUnsupportedStop(String)
        public var text: String {
            switch self {
            case .disabled: "turned off"
            case .broken: "the server marks it as broken"
            case .unsupportedCondition(let c): "condition \"\(c)\" can't be checked on this Mac"
            case .unsupportedAction(let a): "action \"\(a)\" isn't run client-side"
            case .noSupportedAction: "no action to run"
            case .afterUnsupportedStop(let r): "comes after \"\(r)\", which stops rule processing and was skipped"
            }
        }
    }

    /// Why a rule can't be replayed on the client (nil = it can). Never partially applied: one unsupported
    /// condition, exception or action skips the whole rule.
    public static func unsupported(_ r: MailRule) -> SkipReason? {
        if !r.isEnabled { return .disabled }
        if r.hasError { return .broken }
        if let c = unsupportedCondition(r.conditions) { return .unsupportedCondition(c) }
        if let e = r.exceptions, let c = unsupportedCondition(e) { return .unsupportedCondition("except " + c) }
        let a = r.actions
        if a.copyToFolder != nil { return .unsupportedAction("copy to folder") }
        if a.permanentDelete == true { return .unsupportedAction("permanently delete") }
        if a.markImportance != nil { return .unsupportedAction("mark importance") }
        if !a.forwardTo.isEmpty { return .unsupportedAction("forward") }
        if !a.forwardAsAttachmentTo.isEmpty { return .unsupportedAction("forward as attachment") }
        if !a.redirectTo.isEmpty { return .unsupportedAction("redirect") }
        if a.moveToFolder == nil && a.delete != true && a.markAsRead != true && a.assignCategories.isEmpty { return .noSupportedAction }
        return nil
    }

    static func unsupportedCondition(_ c: RuleConditions) -> String? {
        if !c.bodyContains.isEmpty { return "body contains" }        // bodies aren't all cached
        if !c.headerContains.isEmpty { return "header contains" }    // headers aren't synced
        if c.isMeetingRequest != nil { return "is a meeting request" }
        if c.withinSizeRange != nil { return "size" }                // size isn't synced
        return nil
    }

    static func isEmpty(_ c: RuleConditions) -> Bool { c == RuleConditions() }

    /// Graph `messageRulePredicates`: every set predicate must hold (AND); inside one list any value may match (OR).
    /// UNVERIFIED on a tenant: `sentToAddresses` read as To + Cc.
    public static func matches(_ c: RuleConditions, _ m: MailMessage, me: Set<String>) -> Bool {
        let from = m.from?.address.lowercased() ?? ""
        if !c.fromAddresses.isEmpty, !c.fromAddresses.contains(where: { $0.address.lowercased() == from }) { return false }
        let to = Set(m.toRecipients.map { $0.address.lowercased() }), cc = Set(m.ccRecipients.map { $0.address.lowercased() })
        if !c.sentToAddresses.isEmpty, !c.sentToAddresses.contains(where: { to.contains($0.address.lowercased()) || cc.contains($0.address.lowercased()) }) { return false }
        let subj = m.subject.lowercased()
        if !c.subjectContains.isEmpty, !c.subjectContains.contains(where: { !$0.isEmpty && subj.contains($0.lowercased()) }) { return false }
        let senderText = (from + " " + (m.from?.name ?? "")).lowercased()
        if !c.senderContains.isEmpty, !c.senderContains.contains(where: { !$0.isEmpty && senderText.contains($0.lowercased()) }) { return false }
        if let i = c.importance, m.importance != i { return false }
        if let a = c.hasAttachments, m.hasAttachments != a { return false }
        if let b = c.sentToMe, b != !to.isDisjoint(with: me) { return false }
        if let b = c.sentCcMe, b != !cc.isDisjoint(with: me) { return false }
        if let b = c.sentOnlyToMe, b != (!to.isEmpty && to.isSubset(of: me) && cc.isEmpty) { return false }
        return true
    }

    public struct RuleOutcome: Sendable, Hashable {
        public var name: String
        public var matched: Int
        public var skipped: SkipReason?
    }

    public struct Plan: Sendable {
        /// Category / read changes (run first).
        public var stateSteps: [BulkStep] = []
        /// At most one move / delete per message (run after the state steps: ids change on move).
        public var moveSteps: [BulkStep] = []
        public var outcomes: [RuleOutcome] = []
        /// Messages not evaluated (private / unknown label: subject and people withheld).
        public var withheld = 0
        public var examined = 0
        /// Distinct messages that would change.
        public var affected: Int { Set((stateSteps + moveSteps).map(\.messageId)).count }
        public var isEmpty: Bool { stateSteps.isEmpty && moveSteps.isEmpty }
    }

    /// Plan the replay of `rules` (server order) over cached `messages` of one folder. `withheld` decides which
    /// messages can't be evaluated (fail closed: their details are redacted). `deletedFolderId` = Deleted Items.
    public static func plan(rules: [MailRule], messages: [MailMessage], me: Set<String>,
                            withheld: (MailMessage) -> Bool, deletedFolderId: String?) -> Plan {
        var plan = Plan()
        let me = Set(me.map { $0.lowercased() })
        let ordered = rules.sorted { $0.sequence < $1.sequence }
        // Which rules can run at all, in order; a skipped stop-rule ends the usable prefix.
        var usable: [MailRule] = []
        var cut: String?
        for r in ordered {
            if let c = cut { plan.outcomes.append(.init(name: r.displayName, matched: 0, skipped: .afterUnsupportedStop(c))); continue }
            if let why = unsupported(r) {
                plan.outcomes.append(.init(name: r.displayName, matched: 0, skipped: why))
                if why != .disabled, r.actions.stopProcessingRules == true { cut = r.displayName }
                continue
            }
            usable.append(r)
            plan.outcomes.append(.init(name: r.displayName, matched: 0, skipped: nil))
        }
        func bump(_ name: String) { if let i = plan.outcomes.firstIndex(where: { $0.name == name && $0.skipped == nil }) { plan.outcomes[i].matched += 1 } }
        for m in messages {
            if withheld(m) { plan.withheld += 1; continue }
            plan.examined += 1
            var cats = m.categories, read = m.isRead, terminal: MailAction?
            for r in usable {
                guard matches(r.conditions, m, me: me) else { continue }
                if let e = r.exceptions, !isEmpty(e), matches(e, m, me: me) { continue }
                bump(r.displayName)
                let a = r.actions
                for c in a.assignCategories where !cats.contains(where: { $0.caseInsensitiveCompare(c) == .orderedSame }) { cats.append(c) }
                if a.markAsRead == true { read = true }
                if terminal == nil {
                    if a.delete == true { if m.folderId != deletedFolderId { terminal = .delete } }
                    else if let f = a.moveToFolder, f != m.folderId { terminal = .move(toFolderId: f) }
                }
                if a.stopProcessingRules == true { break }
            }
            if cats != m.categories { plan.stateSteps.append(BulkStep(messageId: m.id, action: .categorize(cats))) }   // merged, never replaced
            if read != m.isRead { plan.stateSteps.append(BulkStep(messageId: m.id, action: .markRead(read))) }
            if let terminal { plan.moveSteps.append(BulkStep(messageId: m.id, action: terminal)) }
        }
        return plan
    }
}

// MARK: - Feed / Paper Trail

public enum MailKind: String, Sendable, Hashable { case feed, paperTrail }

public enum MailKindClassifier {
    static let receiptWords = ["receipt", "invoice", "your order", "order confirmation", "order #", "has shipped", "shipping confirmation",
                               "delivery", "payment received", "payment confirmation", "booking confirmation", "reservation",
                               "verification code", "security code", "password reset", "reset your password", "sign-in", "new login",
                               "statement", "quittung", "rechnung", "bestellung", "bestellbestätigung", "zahlung", "lieferung",
                               "buchungsbestätigung", "facture", "reçu", "commande", "fattura", "ricevuta", "ordine"]
    static let receiptLocals = ["billing", "receipts", "receipt", "invoice", "invoices", "orders", "order", "shipping", "noreply",
                                "no-reply", "donotreply", "do-not-reply", "notifications", "notification", "alerts", "security", "account", "accounts"]
    static let feedWords = ["newsletter", "digest", "weekly", "unsubscribe", "abmelden", "view in browser", "im browser ansehen",
                            "se désabonner", "annulla iscrizione"]
    static let feedLocals = ["newsletter", "newsletters", "news", "digest", "marketing", "info", "hello", "updates", "community", "team"]

    /// Headers already known for the message (`List-Id`, `List-Unsubscribe`, `Precedence`, `Auto-Submitted`, fetched
    /// by `ListHeaderPrefetcher`); nil = not fetched yet (then the synced fields decide).
    public static func classify(_ m: MailMessage, headers: [MessageHeader]? = nil) -> MailKind? {
        if let h = headers {
            func has(_ n: String) -> Bool { h.contains { $0.name.caseInsensitiveCompare(n) == .orderedSame } }
            let prec = h.first { $0.name.caseInsensitiveCompare("Precedence") == .orderedSame }?.value.lowercased() ?? ""
            if has("List-Id") || has("List-Unsubscribe") || prec == "bulk" || prec == "list" {
                return isReceipt(m) ? .paperTrail : .feed
            }
            // RFC 3834: anything but "no" is machine-generated (notifications, receipts, alerts).
            let auto = h.first { $0.name.caseInsensitiveCompare("Auto-Submitted") == .orderedSame }?.value.lowercased() ?? "no"
            if !auto.hasPrefix("no") { return .paperTrail }
        }
        if m.isDraft { return nil }
        if isReceipt(m) { return .paperTrail }
        switch ChannelClassifier.classify(m) {
        case .bulk: return .feed
        case .notification, .automated: return .paperTrail
        default: break
        }
        let local = localPart(m)
        let text = (m.subject + " " + (m.preview ?? "")).lowercased()
        if feedLocals.contains(local) || feedWords.contains(where: { text.contains($0) }) { return .feed }
        return nil
    }

    static func localPart(_ m: MailMessage) -> String { (m.from?.address ?? "").lowercased().split(separator: "@").first.map(String.init) ?? "" }

    static func isReceipt(_ m: MailMessage) -> Bool {
        let subj = m.subject.lowercased()
        let auto = receiptLocals.contains(localPart(m)) || localPart(m).hasPrefix("noreply") || localPart(m).hasPrefix("no-reply")
        return receiptWords.contains { subj.contains($0) } && (auto || m.toRecipients.count <= 1)
    }
}

// MARK: - Screener

public enum ScreenerDecision: String, Codable, Sendable, Hashable { case allow, block }

public enum Screener {
    public enum Verdict: Sendable, Hashable { case known, allowed, blocked, firstTime }
    /// `known` = lower-cased addresses you've written to (Sent Items recipients) + own addresses.
    public static func verdict(sender: String?, known: Set<String>, decisions: [String: ScreenerDecision]) -> Verdict {
        guard let s = sender?.lowercased(), !s.isEmpty else { return .known }   // no sender → never screened
        switch decisions[s] { case .allow?: return .allowed; case .block?: return .blocked; case nil: break }
        return known.contains(s) ? .known : .firstTime
    }
    /// Screened out of the inbox listing (the message stays in the server Inbox).
    public static func screened(_ v: Verdict) -> Bool { v == .firstTime || v == .blocked }
}

// MARK: - Pins + bundles

public struct Org02Bundle: Sendable, Hashable {
    public var key: String
    public var title: String
    public var count: Int
    public var unread: Int
    public var expanded: Bool
    /// True on the bundle's first (head) row only.
    public var isHead: Bool
}

public enum BundleKey: String, Codable, Sendable, Hashable, CaseIterable { case off, sender, list }

public enum Org02Arrange {
    /// Bundle key for a message: sender address, or (for `.list`) the List-Id when fetched, else the sender's domain.
    public static func bundleKey(_ m: MailMessage, by: BundleKey, listIds: [String: String] = [:]) -> String? {
        let a = (m.from?.address ?? "").lowercased()
        guard !a.isEmpty else { return nil }
        switch by {
        case .off: return nil
        case .sender: return "s:" + a
        case .list:
            if let l = listIds[m.id] { return "l:" + l.lowercased() }
            return a.split(separator: "@").last.map { "d:" + $0 }
        }
    }

    /// Pinned items first (in list order), then the rest; with bundling on, rows sharing a key (≥ 2 rows) fold into
    /// one bundle at the position of its newest row: collapsed → the head only, expanded → head + members.
    /// `isPinned` / `key` are in-memory lookups (this runs inside `visibleRows`). `redacted` rows never bundle (their
    /// sender is withheld). Pinned rows never bundle.
    public static func arrange<R>(_ rows: [R], message: (R) -> MailMessage, isPinned: (R) -> Bool, redacted: (R) -> Bool,
                                  key: (MailMessage) -> String?, expanded: Set<String>,
                                  title: (MailMessage) -> String) -> [(row: R, pinned: Bool, bundle: Org02Bundle?)] {
        var pinned: [(R, Bool, Org02Bundle?)] = [], rest: [R] = []
        for r in rows { if isPinned(r) { pinned.append((r, true, nil)) } else { rest.append(r) } }
        var groups: [String: [Int]] = [:]
        var keys: [String?] = []
        for (i, r) in rest.enumerated() {
            let k = redacted(r) ? nil : key(message(r))
            keys.append(k)
            if let k { groups[k, default: []].append(i) }
        }
        var out = pinned
        var emitted = Set<String>()
        for (i, r) in rest.enumerated() {
            guard let k = keys[i], let members = groups[k], members.count >= 2 else { out.append((r, false, nil)); continue }
            guard emitted.insert(k).inserted else { continue }
            let msgs = members.map { message(rest[$0]) }
            let open = expanded.contains(k)
            let b = Org02Bundle(key: k, title: title(msgs[0]), count: msgs.count, unread: msgs.filter { !$0.isRead }.count, expanded: open, isHead: true)
            out.append((rest[members[0]], false, b))
            if open {
                var mb = b; mb.isHead = false
                for j in members.dropFirst() { out.append((rest[j], false, mb)) }
            }
        }
        return out
    }
}

// MARK: - Search folders

public struct SearchFolderSpec: Codable, Sendable, Hashable, Identifiable {
    public var id: String?
    public var displayName: String
    public var sourceFolderIds: [String]
    public var includeNestedFolders: Bool
    public var filterQuery: String
    public var mailbox: String
    public var unreadCount: Int
    public var totalCount: Int
    public init(id: String? = nil, displayName: String, sourceFolderIds: [String], includeNestedFolders: Bool = true,
                filterQuery: String, mailbox: String = "me", unreadCount: Int = 0, totalCount: Int = 0) {
        self.id = id; self.displayName = displayName; self.sourceFolderIds = sourceFolderIds
        self.includeNestedFolders = includeNestedFolders; self.filterQuery = filterQuery; self.mailbox = mailbox
        self.unreadCount = unreadCount; self.totalCount = totalCount
    }

    /// Graph body for POST `/mailFolders/searchfolders/childFolders` and PATCH `/mailFolders/{id}`.
    public var json: [String: Any] {
        ["@odata.type": "microsoft.graph.mailSearchFolder", "displayName": displayName,
         "includeNestedFolders": includeNestedFolders, "sourceFolderIds": sourceFolderIds, "filterQuery": filterQuery]
    }
}

/// Which entries of `/mailFolders/searchfolders/childFolders` the sidebar lists. Outlook shows only the user's own
/// search folders; Exchange, OWA and Outlook keep their system ones under the same parent (SearchFoldersView), and
/// listing those verbatim gives rows like "OwaFV15.1AllFocusedAAMkAD…" or "{GUID}". Structural rules first (hidden,
/// not a mailSearchFolder, empty / control-character name, brace GUID); the few name rules are UNVERIFIED on a
/// tenant (names seen from Exchange's own search folders), kept short so a user's folder is never hidden by guesswork.
public enum SearchFolderVisibility {
    /// Exact system names (case-insensitive). UNVERIFIED.
    static let systemNames: Set<String> = ["allitems", "allcontacts", "allcategorizeditems", "allpersonmetadata",
                                           "alltodotasks", "reminders", "to-do search", "tracked mail processing"]
    /// System name prefixes (case-sensitive). UNVERIFIED: OWA's Focused / Other view caches.
    static let systemPrefixes = ["OwaFV"]

    public static func isUserFolder(displayName: String?, isHidden: Bool?, odataType: String?) -> Bool {
        if isHidden == true { return false }
        if let t = odataType, t.trimmingCharacters(in: CharacterSet(charactersIn: "#")).lowercased() != "microsoft.graph.mailsearchfolder" { return false }
        let name = (displayName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return false }
        if name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || $0 == "\u{FFFD}" }) { return false }
        if isBraceGUID(name) { return false }
        if systemNames.contains(name.lowercased()) { return false }
        if systemPrefixes.contains(where: { name.hasPrefix($0) }) { return false }
        return true
    }

    static func isBraceGUID(_ s: String) -> Bool {
        guard s.hasPrefix("{"), s.hasSuffix("}") else { return false }
        return UUID(uuidString: String(s.dropFirst().dropLast())) != nil
    }
}

/// The simple criteria the editor offers, compiled to an OData `filterQuery` (ANDed).
public struct SearchFolderCriteria: Codable, Sendable, Hashable {
    public var subjectContains = ""
    public var fromAddress = ""
    public var unreadOnly = false
    public var flaggedOnly = false
    public var hasAttachments = false
    public var importantOnly = false
    public init(subjectContains: String = "", fromAddress: String = "", unreadOnly: Bool = false, flaggedOnly: Bool = false,
                hasAttachments: Bool = false, importantOnly: Bool = false) {
        self.subjectContains = subjectContains; self.fromAddress = fromAddress; self.unreadOnly = unreadOnly
        self.flaggedOnly = flaggedOnly; self.hasAttachments = hasAttachments; self.importantOnly = importantOnly
    }
    static func lit(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
    /// nil when nothing is set (Graph needs a filter).
    public var filterQuery: String? {
        var parts: [String] = []
        let s = subjectContains.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty { parts.append("contains(subject, \(Self.lit(s)))") }
        let f = fromAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if !f.isEmpty { parts.append("from/emailAddress/address eq \(Self.lit(f))") }
        if unreadOnly { parts.append("isRead eq false") }
        if flaggedOnly { parts.append("flag/flagStatus eq 'flagged'") }
        if hasAttachments { parts.append("hasAttachments eq true") }
        if importantOnly { parts.append("importance eq 'high'") }
        return parts.isEmpty ? nil : parts.joined(separator: " and ")
    }
    /// Client-side check of the same criteria (fixtures).
    public func matches(_ m: MailMessage) -> Bool {
        let s = subjectContains.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !s.isEmpty, !m.subject.lowercased().contains(s) { return false }
        let f = fromAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !f.isEmpty, m.from?.address.lowercased() != f { return false }
        if unreadOnly, m.isRead { return false }
        if flaggedOnly, m.flag.status != .flagged { return false }
        if hasAttachments, !m.hasAttachments { return false }
        if importantOnly, m.importance != .high { return false }
        return true
    }
}

/// Outlook search folders. Graph: list `GET /mailFolders/searchfolders/childFolders`, create `POST` there,
/// edit `PATCH /mailFolders/{id}`, delete `DELETE /mailFolders/{id}`, messages `GET /mailFolders/{id}/messages`
/// (the ordinary folder page). Mail.ReadWrite. Exchange deletes search folders unused for 45 days.
public protocol MailSearchFolderService: Sendable {
    func searchFolders(mailbox: String) async throws -> [SearchFolderSpec]
    func saveSearchFolder(_ spec: SearchFolderSpec) async throws -> SearchFolderSpec
    func deleteSearchFolder(id: String, mailbox: String) async throws
    /// Newest first, label + private flag as on any folder page.
    func searchFolderMessages(id: String, mailbox: String, top: Int) async throws -> [MailMessage]
}
