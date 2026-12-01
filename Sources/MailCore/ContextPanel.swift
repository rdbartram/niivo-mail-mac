import Foundation
import CalendarCore

// CONTEXT PANEL (0.3, docs/CONTEXT-PANEL-PLAN.md): the passive panel beside the reader / composer. Pure part: the
// per-row display rule, the builder that turns already-loaded local data into a snapshot of gated strings, and the
// layout decisions. No model call, nothing new goes to AI, memory only. The app side is ContextPanelViews.swift.

// MARK: - Rule

/// What the panel may show of one message.
public enum ContextRowDisplay: Sendable, Hashable {
    public enum Reason: String, Sendable, Hashable {
        /// The user's own private message: date only, no sender.
        case privateMessage
        /// Label id the synced policy doesn't know.
        case unknownLabel
        /// Watermark or capture protection (decided 2026-11-30): metadata only, no sender.
        case captureProtected
        /// Encrypted / no EXTRACT: sender + "Protected message".
        case encrypted
    }
    /// Sender + subject (+ label glyph), never a snippet.
    case full
    case metadata(Reason)
    /// Not shown, not counted.
    case hidden

    public var isHidden: Bool { self == .hidden }
    public var isFull: Bool { self == .full }
    /// Only the encrypted class keeps the sender on a metadata row.
    public var showsSender: Bool {
        switch self { case .full, .metadata(.encrypted): true; default: false }
    }
}

public enum ContextPanelRules {
    /// Strictest first: a message that is both encrypted and watermarked / capture-protected lands on the no-sender
    /// row (`.captureProtected`). `redactDetails` → hidden; own private → date only.
    public static func display(_ p: ContentPolicy, isPrivate: Bool) -> ContextRowDisplay {
        if p.redactDetails { return .hidden }
        if isPrivate { return .metadata(.privateMessage) }
        if case .unknown = p.labelState { return .metadata(.unknownLabel) }
        if p.watermark != nil || p.preventScreenCapture { return .metadata(.captureProtected) }
        if p.bodyIsProtected || !p.aiMayReadContent { return .metadata(.encrypted) }
        return .full
    }
}

// MARK: - Input

/// One message the panel may draw from, with its policy resolved by the caller (MailContentPolicy).
public struct ContextItem: Sendable {
    public var message: MailMessage
    public var mailbox: String
    public var policy: ContentPolicy
    public init(message: MailMessage, mailbox: String, policy: ContentPolicy) {
        self.message = message; self.mailbox = mailbox; self.policy = policy
    }
    public var display: ContextRowDisplay { ContextPanelRules.display(policy, isPrivate: message.isPrivate) }
}

public enum ContextPanelMode: String, Sendable, Hashable {
    /// The open message.
    case reader
    /// Reply / forward: the original is the seed.
    case composerReply
    /// New mail: no seed; Related = recent conversations with the first To person.
    case composerNew
}

/// Why Related is empty, when that isn't simply "nothing related".
public enum ContextRelatedNote: String, Sendable, Hashable {
    /// The seed itself is shown as metadata only: no topic to relate.
    case seedProtected
    /// The story index hasn't reached this message yet.
    case notIndexed
    /// On-device AI is off by organisation policy: no topic links (people, promises, files still work).
    case storiesOff
}

public struct ContextPersonInput: Sendable {
    public var address: EmailAddress
    /// From `PeopleHistory.compute(visible:)` with the panel rule (hidden mail left out); nil = not computed.
    public var history: PeopleHistory?
    public init(address: EmailAddress, history: PeopleHistory?) { self.address = address; self.history = history }
}

public struct ContextPanelInput: Sendable {
    public var mode: ContextPanelMode
    /// Reader: the open message. Composer reply: the original. Composer new: nil.
    public var seed: ContextItem?
    /// Composer new: the recipient tokens (≤ 4 used).
    public var recipients: [EmailAddress]
    /// Related members from `StoryEngine.related()` (seed excluded), best first; or, for a new mail, recent mail with
    /// the first To person.
    public var related: [ContextItem]
    /// `StorySnapshot.size` (1 + related conversations found), 0 when unknown.
    public var relatedSize: Int
    public var relatedNote: ContextRelatedNote?
    public var people: [ContextPersonInput]
    /// Open promises (PromisesModel.open), filtered here.
    public var promises: [Promise]
    /// Source message id → its policy-resolved item (absent = not on this Mac → hidden).
    public var promiseSources: [String: ContextItem]
    /// Own addresses (signed-in user, identities, opened mailboxes): never listed as people.
    public var ownAddresses: Set<String>
    public var internalDomains: Set<String>
    public var now: Date

    public init(mode: ContextPanelMode, seed: ContextItem?, recipients: [EmailAddress] = [], related: [ContextItem] = [],
                relatedSize: Int = 0, relatedNote: ContextRelatedNote? = nil, people: [ContextPersonInput] = [],
                promises: [Promise] = [], promiseSources: [String: ContextItem] = [:], ownAddresses: Set<String> = [],
                internalDomains: Set<String> = [], now: Date = Date()) {
        self.mode = mode; self.seed = seed; self.recipients = recipients; self.related = related; self.relatedSize = relatedSize
        self.relatedNote = relatedNote; self.people = people; self.promises = promises; self.promiseSources = promiseSources
        self.ownAddresses = Set(ownAddresses.map { $0.lowercased() }); self.internalDomains = internalDomains; self.now = now
    }
}

// MARK: - Snapshot (already-gated strings only: no MailMessage, Promise or PeopleHistory)

public struct ContextRelatedRow: Sendable, Hashable, Identifiable {
    public var id: String { messageId }
    public var messageId: String
    public var mailbox: String
    public var date: Date
    public var display: ContextRowDisplay
    /// nil unless `display.showsSender`.
    public var sender: String?
    /// nil unless `display == .full`.
    public var subject: String?
    /// The row carries a sensitivity label (glyph only).
    public var labelled: Bool
}

public struct ContextPersonRow: Sendable, Hashable, Identifiable {
    public var id: String { address }
    public var address: String
    public var name: String
    public var isInternal: Bool
    public var company: String?
    public var lastContact: Date?
    public var waitingOnYou: Int
    public var waitingOnThem: Int
}

public struct ContextPromiseRow: Sendable, Hashable, Identifiable {
    public var id: String
    public var kind: PromiseKind
    /// nil unless the source row is `full` now.
    public var text: String?
    public var counterpart: String?
    public var due: Date?
    public var dueAt: Date?
    public var overdue: Bool
    public var sourceMessageId: String
    public var conversationId: String
}

public struct ContextFileRow: Sendable, Hashable, Identifiable {
    public var id: String { sourceMessageId + "|" + name + "|\(size)" }
    public var name: String
    public var size: Int
    public var contentType: String
    public var sourceMessageId: String
}

public enum ContextPanelState: String, Sendable, Hashable {
    /// Seed `redactDetails`: nothing computed.
    case locked
    case ready
}

public struct ContextPanelSnapshot: Sendable, Hashable {
    public var state: ContextPanelState
    public var mode: ContextPanelMode
    public var related: [ContextRelatedRow] = []
    /// Non-hidden related conversations known (for "Show all N"); ≥ `related.count`.
    public var relatedTotal: Int = 0
    public var relatedNote: ContextRelatedNote?
    public var people: [ContextPersonRow] = []
    public var promises: [ContextPromiseRow] = []
    public var files: [ContextFileRow] = []
    /// Messages left out by the rule (not shown, not counted anywhere).
    public var hiddenCount: Int = 0
    /// Merge of everything the panel shows (seed included; hidden rows contribute nothing). Fed into
    /// MailModel.screenPolicy and the panel's own capture shield.
    public var policy: ContentPolicy = .open

    public static func locked(_ mode: ContextPanelMode) -> ContextPanelSnapshot { ContextPanelSnapshot(state: .locked, mode: mode) }

    public var isEmpty: Bool { related.isEmpty && people.isEmpty && promises.isEmpty && files.isEmpty }
    /// Counts only, for the `[Context]` log line.
    public func logLine(ms: Int) -> String {
        "[Context] related=\(related.count) people=\(people.count) promises=\(promises.count) files=\(files.count) hidden=\(hiddenCount) ms=\(ms)"
    }
}

// MARK: - Builder

public enum ContextPanelBuilder {
    /// Rows shown before "Show all N".
    public static let maxRelated = 5
    public static let maxRecentNew = 3
    /// Rows held in the snapshot (StoryHub fetches 8): "Show all" lists these; the policy covers all of them.
    public static let maxRelatedHeld = 8
    public static let maxPeopleReader = 4      // sender + 3 To/Cc
    public static let maxPeopleComposer = 4
    public static let maxPromises = 5
    public static let maxFiles = 6

    public static func build(_ input: ContextPanelInput, calendar: Calendar = .current) -> ContextPanelSnapshot {
        if let s = input.seed, s.policy.redactDetails { return .locked(input.mode) }
        var snap = ContextPanelSnapshot(state: .ready, mode: input.mode)
        var policy = ContentPolicy.open
        var fullItems: [ContextItem] = []
        let seedDisplay = input.seed?.display
        if let s = input.seed {
            policy = policy.merged(with: s.policy)
            if s.display.isFull { fullItems.append(s) }
        }

        // 1. Related.
        if let d = seedDisplay, !d.isFull {
            snap.relatedNote = .seedProtected
            snap.hiddenCount += input.related.filter(\.display.isHidden).count
        } else {
            var seenConv = Set<String>()
            if let s = input.seed { seenConv.insert(s.message.conversationId) }
            var shown = 0
            for item in input.related {
                guard seenConv.insert(item.message.conversationId).inserted else { continue }
                let d = item.display
                if d.isHidden { snap.hiddenCount += 1; continue }
                shown += 1
                guard snap.related.count < maxRelatedHeld else { continue }
                let m = item.message
                snap.related.append(ContextRelatedRow(
                    messageId: m.id, mailbox: item.mailbox, date: m.received, display: d,
                    sender: d.showsSender ? m.from?.display : nil,
                    subject: d.isFull ? m.subject : nil,
                    labelled: !(m.labelId ?? "").isEmpty))
                policy = policy.merged(with: item.policy)
                if d.isFull { fullItems.append(item) }
            }
            // Only what was fetched and passed the rule: `relatedSize` may include hidden members (never counted).
            snap.relatedTotal = shown
            if snap.related.isEmpty { snap.relatedNote = input.relatedNote }
        }

        // 2. People: reader = sender + To/Cc of the seed; composer = the tokens. Listed only when a non-hidden message
        // names them: the (non-hidden) seed, or visible history.
        var candidates: [EmailAddress] = []
        var namedBySeed = Set<String>()
        if input.mode == .reader, let s = input.seed {
            let m = s.message
            let addrs = [m.from].compactMap { $0 } + m.toRecipients + m.ccRecipients
            namedBySeed = Set(addrs.map { $0.address.lowercased() })
            candidates = addrs
        } else {
            candidates = input.recipients
            if let s = input.seed {
                let m = s.message
                namedBySeed = Set(([m.from].compactMap { $0 } + m.toRecipients + m.ccRecipients).map { $0.address.lowercased() })
            }
        }
        let cap = input.mode == .reader ? maxPeopleReader : maxPeopleComposer
        let histories = Dictionary(input.people.map { ($0.address.address.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        var seenPeople = Set<String>()
        for a in candidates {
            let key = a.address.lowercased()
            guard !key.isEmpty, !input.ownAddresses.contains(key), seenPeople.insert(key).inserted else { continue }
            let h = histories[key]?.history
            let visibleCount = (h?.receivedCount ?? 0) + (h?.sentCount ?? 0)
            guard namedBySeed.contains(key) || visibleCount > 0 else { continue }
            let name = a.name.isEmpty ? (histories[key]?.address.name ?? "") : a.name
            snap.people.append(ContextPersonRow(
                address: key, name: name.isEmpty ? a.address : name,
                isInternal: PeopleHistory.isInternal(key, internalDomains: input.internalDomains),
                company: MailDomains.companyKey(for: key),
                lastContact: h?.lastContact, waitingOnYou: h?.awaitingMe.count ?? 0, waitingOnThem: h?.awaitingThem.count ?? 0))
            if snap.people.count >= cap { break }
        }

        // 3. Open asks & promises: the conversation's, then open ones whose counterpart is a panel person.
        let conv = input.seed?.message.conversationId
        let panelPeople = Set(snap.people.map(\.address))
        let picked = input.promises.filter { $0.state == .open }.filter {
            ($0.conversationId == conv && conv != nil) || ($0.counterpartAddress.map { panelPeople.contains($0.lowercased()) } ?? false)
        }
        .sorted { a, b in
            let ac = a.conversationId == conv, bc = b.conversationId == conv
            if ac != bc { return ac }
            return (a.due ?? .distantFuture, a.createdAt) < (b.due ?? .distantFuture, b.createdAt)
        }
        var seenPromise = Set<String>()
        for p in picked where seenPromise.insert(p.id).inserted {
            guard let src = input.promiseSources[p.sourceMessageId] else { snap.hiddenCount += 1; continue }
            let d = src.display
            if d.isHidden { snap.hiddenCount += 1; continue }
            guard snap.promises.count < maxPromises else { continue }
            snap.promises.append(ContextPromiseRow(
                id: p.id, kind: p.kind, text: d.isFull ? p.text : nil, counterpart: d.isFull ? p.counterpart : nil,
                due: p.due, dueAt: p.dueAt, overdue: p.isOverdue(now: input.now, calendar: calendar),
                sourceMessageId: p.sourceMessageId, conversationId: p.conversationId))
            policy = policy.merged(with: src.policy)
        }

        // 4. Files: names from full rows the panel already holds; no inline parts; de-duplicated by name + size.
        var seenFiles = Set<String>()
        outer: for item in fullItems {
            for a in item.message.attachments where !a.isInline {
                guard seenFiles.insert(a.name.lowercased() + "|\(a.size)").inserted else { continue }
                snap.files.append(ContextFileRow(name: a.name, size: a.size, contentType: a.contentType, sourceMessageId: item.message.id))
                if snap.files.count >= maxFiles { break outer }
            }
        }

        snap.policy = policy
        return snap
    }
}

// MARK: - Refresh: expensive load vs. cheap re-gate (plan §4)

/// A message as found, before any policy is resolved.
public struct ContextSource: Sendable {
    public var message: MailMessage
    public var mailbox: String
    public init(message: MailMessage, mailbox: String) { self.message = message; self.mailbox = mailbox }
}

/// What the expensive off-main load found (PeopleHistory, promise candidates and their source messages, recent mail
/// for a new mail). It holds no policy and no gated string: every refresh, cached or not, goes through `input(…)`, which
/// re-reads each message and resolves its policy now, then `ContextPanelBuilder.build`. A label or policy change
/// therefore never needs this load again, and a cached copy can never carry a stale gate.
public struct ContextPanelLoaded: Sendable {
    /// Reader: sender + To/Cc; composer: the tokens (own addresses removed, ≤ 4).
    public var recipients: [EmailAddress]
    public var people: [ContextPersonInput]
    /// Open promises the builder may pick (this conversation or a panel person).
    public var promises: [Promise]
    /// Source message id → the message as loaded.
    public var promiseSources: [String: ContextSource]
    /// Composer new: recent mail with the first To person (stands in for Related). nil in the other modes.
    public var recent: [ContextSource]?
    public var ownAddresses: Set<String>
    public var internalDomains: Set<String>

    public init(recipients: [EmailAddress], people: [ContextPersonInput], promises: [Promise] = [],
                promiseSources: [String: ContextSource] = [:], recent: [ContextSource]? = nil,
                ownAddresses: Set<String> = [], internalDomains: Set<String> = []) {
        self.recipients = recipients; self.people = people; self.promises = promises; self.promiseSources = promiseSources
        self.recent = recent; self.ownAddresses = ownAddresses; self.internalDomains = internalDomains
    }

    /// The cheap path, run on every refresh. `related` = StoryHub's in-memory snapshot as it is now; `fresh` re-reads the
    /// header of each related / promise-source / recent message by id (a relabel since the load shows up; not the seed); `policy` resolves against the label policy as it is now.
    public func input(mode: ContextPanelMode, seed: ContextSource?, related: [ContextSource], relatedSize: Int,
                      relatedNote: ContextRelatedNote?, fresh: (String) -> MailMessage?,
                      policy: (MailMessage, String) -> ContentPolicy, now: Date = Date()) -> ContextPanelInput {
        func item(_ s: ContextSource) -> ContextItem {
            let m = fresh(s.message.id) ?? s.message
            return ContextItem(message: m, mailbox: s.mailbox, policy: policy(m, s.mailbox))
        }
        let rel = mode == .composerNew ? (recent ?? []) : related
        // The seed is used as given (the reader header / composer original): its label is in the gate key and the lock
        // check, so the row must be built from that same copy, never a store copy that may lag behind it.
        let seedItem = seed.map { ContextItem(message: $0.message, mailbox: $0.mailbox, policy: policy($0.message, $0.mailbox)) }
        return ContextPanelInput(mode: mode, seed: seedItem, recipients: recipients, related: rel.map(item),
                                 relatedSize: relatedSize, relatedNote: relatedNote, people: people, promises: promises,
                                 promiseSources: promiseSources.mapValues(item), ownAddresses: ownAddresses,
                                 internalDomains: internalDomains, now: now)
    }
}

public enum ContextPanelKeys {
    /// What the expensive load depends on: the seed, the recipients, the open promises. Never a StoryHub generation or a
    /// label policy fingerprint (those only re-gate). Keeps the `"reader|<id>|"` prefix (`isShowingRelated`).
    public static func load(mode: ContextPanelMode, id: String, recipients: [EmailAddress], openPromises: Int) -> String {
        let rh = recipients.map { $0.address.lowercased() }.joined(separator: ",")
        let tag = switch mode { case .reader: "reader"; case .composerReply: "reply"; case .composerNew: "new" }
        return "\(tag)|\(id)|\(rh.hashValue)|p\(openPromises)"
    }

    /// What a cheap re-gate depends on: StoryHub's generation and this message's related() run, the seed's label, and
    /// the label policy itself (every field of every label, so a label gaining a watermark counts, not just a new label).
    public static func gate(generation: Int, relatedLoadedAt: Int?, seedLabel: String?, labels: [SensitivityLabel],
                            policySynced: Bool) -> String {
        "g\(generation)|r\(relatedLoadedAt ?? -1)|\(seedLabel ?? "")|\(labels.hashValue)|\(policySynced)"
    }
}

/// Holds the expensive loads (LRU, TTL) keyed by `ContextPanelKeys.load`. A refresh with a known key reuses the parts;
/// a refresh while the same load is still running joins it instead of starting a second one. Memory only.
@MainActor
public final class ContextPanelLoads {
    public static let cacheSize = 40
    /// Parts expire, so new mail with a panel person shows up without a restart.
    public static let ttl: TimeInterval = 60

    /// Expensive loads started (tests, `[Context]` diagnostics).
    public private(set) var started = 0
    private var cache: [String: (ContextPanelLoaded, Date)] = [:]
    private var order: [String] = []
    private var inFlight: [String: Task<ContextPanelLoaded?, Never>] = [:]
    /// Bumped by `reset()`: a load that finishes afterwards is dropped, never cached or returned.
    private var epoch = 0

    public init() {}

    /// Lock / sign-out / wipe.
    public func reset() { cache = [:]; order = []; inFlight = [:]; epoch &+= 1 }

    public func isFresh(_ key: String, now: Date = Date()) -> Bool {
        cache[key].map { now.timeIntervalSince($0.1) < Self.ttl } ?? false
    }

    /// The parts for `key`: cached, joined in flight, or `load` runs once (unstructured, so a cancelled caller, e.g. a
    /// `.task(id:)` restarted by a generation tick, still lets it finish and cache). `load` returns nil to keep nothing.
    public func parts(_ key: String, now: Date = Date(),
                      load: @escaping @Sendable @MainActor () async -> ContextPanelLoaded?) async -> ContextPanelLoaded? {
        if let (l, at) = cache[key], now.timeIntervalSince(at) < Self.ttl {
            order.removeAll { $0 == key }; order.append(key)
            return l
        }
        let e = epoch
        if let t = inFlight[key] {
            let l = await t.value
            return epoch == e ? l : nil
        }
        started += 1
        let t = Task { @MainActor in await load() }
        inFlight[key] = t
        let l = await t.value
        guard epoch == e else { return nil }
        inFlight[key] = nil
        if let l {
            cache[key] = (l, Date()); order.removeAll { $0 == key }; order.append(key)
            while order.count > Self.cacheSize { cache.removeValue(forKey: order.removeFirst()) }
        }
        return l
    }
}

// MARK: - Layout

/// Where a mail surface lives. The panel shows only in the main window's reading pane / classic detail and the
/// main window's composers.
public enum ContextPanelHost: String, Sendable, CaseIterable {
    case pane, classicDetail, composerInline, composerSheet, messageWindow, composerWindow, deskCompact, emlViewer
}

public enum ContextPanelLayout {
    public static let defaultWidth: Double = 280
    public static let minWidth: Double = 240
    public static let maxWidth: Double = 380
    public static let railWidth: Double = 28
    /// Narrower readers collapse the panel to a rail (expands as an overlay).
    public static let minReaderWidth: Double = 520
    /// The classic composer sheet gets the column only from this width.
    public static let minSheetWidth: Double = 860

    public static func clampWidth(_ w: Double) -> Double { min(maxWidth, max(minWidth, w.isFinite ? w : defaultWidth)) }

    /// `width` = the space the host has for reader + panel (only the composer sheet needs it).
    public static func shows(host: ContextPanelHost, enabled: Bool, pane: ReadingPanePosition, width: Double? = nil) -> Bool {
        guard enabled else { return false }
        switch host {
        case .pane, .classicDetail, .composerInline: return pane != .off
        case .composerSheet: return (width ?? 0) >= minSheetWidth
        case .messageWindow, .composerWindow, .deskCompact, .emlViewer: return false
        }
    }

    /// Rail instead of the column when the reader would get narrower than `minReaderWidth`.
    public static func collapsed(totalWidth: Double, panelWidth: Double) -> Bool {
        totalWidth - clampWidth(panelWidth) < minReaderWidth
    }
}
