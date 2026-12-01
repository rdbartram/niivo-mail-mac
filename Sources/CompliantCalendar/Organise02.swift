import SwiftUI
import MailCore
import AccountSessions

// ORG02 (app side): search folders, Run rules now, pin to top, Screener, Feed / Paper Trail, bundles, private notes.
// Decisions live in MailCore/Organise02.swift + MailStore+Org02.swift (CoreSelfTest/Organise02Tests.swift).
// Views: Organise02Views.swift. Hooks in shared files are one line each, marked `// ORG02`.
// Store and network work runs in detached tasks; the list path (`visibleRows`) only reads the in-memory sets here.

@MainActor @Observable final class Organise02 {
    static let shared = Organise02()

    // MARK: Preferences (no content: UserDefaults)

    var screenerOn: Bool = UserDefaults.standard.bool(forKey: "mail.org02.screener") {
        didSet { UserDefaults.standard.set(screenerOn, forKey: "mail.org02.screener"); bump() }
    }
    var hideFeed: Bool = UserDefaults.standard.bool(forKey: "mail.org02.hideFeed") {
        didSet { UserDefaults.standard.set(hideFeed, forKey: "mail.org02.hideFeed"); bump() }
    }
    var hidePaperTrail: Bool = UserDefaults.standard.bool(forKey: "mail.org02.hidePaper") {
        didSet { UserDefaults.standard.set(hidePaperTrail, forKey: "mail.org02.hidePaper"); bump() }
    }
    var bundleBy: BundleKey = BundleKey(rawValue: UserDefaults.standard.string(forKey: "mail.org02.bundles") ?? "") ?? .off {
        didSet { UserDefaults.standard.set(bundleBy.rawValue, forKey: "mail.org02.bundles"); expandedBundles = [] }
    }
    /// Private notes join the local search only when this is on (default off).
    var searchNotes: Bool = UserDefaults.standard.bool(forKey: "mail.org02.searchNotes") {
        didSet { UserDefaults.standard.set(searchNotes, forKey: "mail.org02.searchNotes") }
    }
    var expandedBundles: Set<String> = []

    // MARK: State (memory; rebuilt from the sealed store on attach)

    private(set) var pins: [String: MailPin] = [:]
    private(set) var pinnedConversations: Set<String> = []
    /// Pinned headers of the open folder (older ones aren't in the loaded page).
    private(set) var pinnedHeaders: [MailMessage] = []
    private(set) var noteIds: Set<String> = []
    private(set) var screenedIds: Set<String> = []
    private(set) var blockedIds: Set<String> = []
    private(set) var feedIds: Set<String> = []
    private(set) var paperIds: Set<String> = []
    private(set) var searchFolders: [SearchFolderSpec] = []
    private(set) var searchFolderError: String?
    private(set) var version = 0

    // Sheets
    var editingSearchFolder: SearchFolderEditorState?
    var runRules: RunRulesState?
    var editingNote: NoteEditorState?
    /// The open reader message's note (memory; the reader bar shows it).
    private(set) var readerNote: (id: String, text: String)?

    /// The focused session's search-folder service (SessionBinder, `.searchFolders`): no stored copy, so it can't
    /// outlive a switch / lock / sign-out (MULTI-ACCOUNT-PLAN hubs-follow-session).
    var searchService: MailSearchFolderService? { SessionBinder.shared.value(.searchFolders) }
    /// `Org02ListCache` owner for this attach (the session binding's key); a write for another owner is dropped.
    @ObservationIgnored private var cacheOwner: String?
    /// Bumped on detach: a search-folder list still loading for the previous session is dropped (ACCOUNTS: switch).
    @ObservationIgnored private var searchFolderGen = 0
    @ObservationIgnored private weak var mail: MailModel?
    @ObservationIgnored private var store: MailStore?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var listHeaderTask: Task<Void, Never>?
    /// Message id → List-Id (fetched list headers, Inbox), for "By List" bundles.
    @ObservationIgnored private var listIds: [String: String] = [:]
    @ObservationIgnored private var pinTask: Task<Void, Never>?
    @ObservationIgnored private var kindMemo: [String: MailKind?] = [:]
    @ObservationIgnored private var known: Set<String> = []
    @ObservationIgnored private var decisions: [String: ScreenerDecision] = [:]

    private func bump() { version &+= 1; kindMemo = [:]; mail?.reloadList() }

    var account: String { mail?.ai.app?.auth?.accountKey ?? "default" }
    /// Trust says hide content (locked / restricted): nothing from here is shown.
    private var hidden: Bool { mail?.ai.app?.trust.hidesContent ?? true }

    // MARK: Lifecycle

    func attach(_ mail: MailModel, store: MailStore) {
        self.mail = mail; self.store = store
        cacheOwner = SessionBinder.shared.current?.key   // nil (detached): every list write is dropped (fail closed)
        Org02ListCache.shared.bind(owner: cacheOwner)
        Task.detached(priority: .utility) { [store] in
            let p = store.pins(), n = store.noteIds()
            await MainActor.run { [weak self] in
                guard let self, self.store === store else { return }
                self.pins = p; self.pinnedConversations = Set(p.values.map { $0.folderId + "|" + $0.conversationId }); self.noteIds = n
            }
        }
        scheduleRefresh(delay: 1)
        Task { await loadSearchFolders() }
        startListHeaders(store: store)
    }

    func detach() {
        refreshTask?.cancel(); pinTask?.cancel(); listHeaderTask?.cancel(); listHeaderTask = nil; listIds = [:]
        mail = nil; store = nil; cacheOwner = nil; searchFolderGen += 1
        pins = [:]; pinnedConversations = []; pinnedHeaders = []; noteIds = []; readerNote = nil
        screenedIds = []; blockedIds = []; feedIds = []; paperIds = []; searchFolders = []; searchFolderError = nil
        kindMemo = [:]; known = []; decisions = [:]; expandedBundles = []
        editingSearchFolder = nil; runRules = nil; editingNote = nil
        Org02ListCache.shared.reset()
    }

    // MARK: List path (called from MailModel.visibleRows: in-memory only)

    /// Inbox listing: drop screened / opted-out Feed / Paper Trail rows (they stay in the server Inbox).
    func filterInbox(_ msgs: [MailMessage], mail: MailModel) -> [MailMessage] {
        guard mail.isInbox, mail.searchResults == nil, screenerOn || hideFeed || hidePaperTrail else { return msgs }
        return msgs.filter { m in
            if screenerOn, screenedIds.contains(m.id) || blockedIds.contains(m.id) { return false }
            if hideFeed, feedIds.contains(m.id) { return false }
            if hidePaperTrail, paperIds.contains(m.id) { return false }
            return true
        }
    }

    /// A message, or (thread rows) any pinned member of its conversation in the same folder.
    func isPinned(_ m: MailMessage) -> Bool { pins[m.id] != nil || (!m.conversationId.isEmpty && pinnedConversations.contains(m.folderId + "|" + m.conversationId)) }

    /// Pins first, then bundles. Pinned headers missing from the loaded page are injected for real folders.
    func arrange(_ rows: [MailRow], mail: MailModel) -> [MailRow] {
        guard !pins.isEmpty || bundleBy != .off else { return rows }
        guard mail.searchResults == nil else { return rows }
        var rows = rows
        if !pinnedHeaders.isEmpty, let fid = mail.selectedFolderId, VirtualFolder(id: fid) == nil {
            let have = Set(rows.map { $0.message.id }), convs = Set(rows.map { $0.message.conversationId })
            for m in pinnedHeaders where m.folderId == fid && !have.contains(m.id) && !(mail.groupConversations && convs.contains(m.conversationId)) {
                let mb = mail.store?.mailbox(forFolder: m.folderId) ?? "me"
                rows.insert(MailRow(message: m, mailbox: mb, count: 1, policy: mail.policy(for: m, mailbox: mb)), at: 0)
            }
        }
        let by = bundleBy
        let out = Org02Arrange.arrange(rows, message: { $0.message }, isPinned: { self.isPinned($0.message) },
                                       redacted: { $0.policy.redactDetails }, key: { [listIds] in Org02Arrange.bundleKey($0, by: by, listIds: listIds) },
                                       expanded: expandedBundles,
                                       title: { m in by == .sender ? (m.from?.display ?? "") : (m.from?.address.split(separator: "@").last.map(String.init) ?? "") })
        return out.map { e in var r = e.row; r.org02 = MailRowOrg02(pinned: e.pinned, bundle: e.bundle); return r }
    }

    func toggleBundle(_ key: String) { if expandedBundles.contains(key) { expandedBundles.remove(key) } else { expandedBundles.insert(key) } }

    // MARK: Refresh (off-main)

    func scheduleRefresh(delay: Double = 2) {
        guard let store, let mail else { return }
        refreshTask?.cancel()
        let me = Set(([mail.me?.address ?? ""] + mail.settings.identities.map(\.address)).map { $0.lowercased() }).subtracting([""])
        let account = account
        let folderId = mail.selectedFolderId
        let policy: @Sendable (MailMessage) -> Bool = { [compliance = mail.compliance] m in
            MailContentPolicy.policy(for: m, mailbox: "me", engine: compliance).redactDetails
        }
        refreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            let r = await Task.detached(priority: .utility) {
                Organise02.compute(store: store, me: me, account: account, redacted: policy, pinnedFolder: folderId)
            }.value
            guard let self, self.store === store, !Task.isCancelled else { return }
            let changed = r.screened != self.screenedIds || r.blocked != self.blockedIds || r.feed != self.feedIds
                || r.paper != self.paperIds || r.pinned.map(\.id) != self.pinnedHeaders.map(\.id)
            self.known = r.known; self.decisions = r.decisions
            self.screenedIds = r.screened; self.blockedIds = r.blocked; self.feedIds = r.feed; self.paperIds = r.paper
            self.pinnedHeaders = r.pinned
            let listChanged = r.listIds != self.listIds
            self.listIds = r.listIds
            let owner = self.cacheOwner
            Org02ListCache.shared.set(.screener(mailbox: "me"), r.screenerRows, owner: owner)
            Org02ListCache.shared.set(.feed(mailbox: "me"), r.feedRows, owner: owner)
            Org02ListCache.shared.set(.paperTrail(mailbox: "me"), r.paperRows, owner: owner)
            self.version &+= 1
            // Only on change: reloadList schedules the next refresh (no loop).
            if changed || (listChanged && self.bundleBy == .list), let id = mail.selectedFolderId, id == folderId || FilterList(id: id) != nil { mail.reloadList() }
        }
    }

    struct Computed: Sendable {
        var known: Set<String> = [], decisions: [String: ScreenerDecision] = [:]
        var screened: Set<String> = [], blocked: Set<String> = [], feed: Set<String> = [], paper: Set<String> = []
        var screenerRows: [MailMessage] = [], feedRows: [MailMessage] = [], paperRows: [MailMessage] = []
        var pinned: [MailMessage] = []
        var listIds: [String: String] = [:]
    }

    /// Bounded: newest 2,000 Sent Items headers (who you've written to), newest 1,000 Inbox headers ("me" mailbox).
    nonisolated static func compute(store: MailStore, me: Set<String>, account: String, redacted: (MailMessage) -> Bool,
                                    pinnedFolder: String?) -> Computed {
        var c = Computed()
        if let fid = pinnedFolder, VirtualFolder(id: fid) == nil { c.pinned = store.pinnedMessages(folderId: fid) }
        guard let inbox = (try? store.folder(wellKnown: .inbox, mailbox: "me")) ?? nil else { return c }
        var known = me
        if let sent = (try? store.folder(wellKnown: .sentitems, mailbox: "me")) ?? nil {
            for m in (try? store.messages(folderId: sent.id, limit: 2_000)) ?? [] {
                for a in m.toRecipients + m.ccRecipients { known.insert(a.address.lowercased()) }
            }
        }
        let rows = (try? store.messages(folderId: inbox.id, limit: 1_000)) ?? []
        let headers = store.listHeaders(ids: rows.map(\.id))   // fetched by ListHeaderPrefetcher; missing = not yet
        var decisions: [String: ScreenerDecision] = [:]
        for a in Set(rows.compactMap { $0.from?.address.lowercased() }) {
            if let d = store.screenerDecision(a, account: account) { decisions[a] = d }
        }
        for m in rows {
            if redacted(m) { continue }   // fail closed: private / unknown-label mail stays in the inbox, never classified
            switch Screener.verdict(sender: m.from?.address, known: known, decisions: decisions) {
            case .firstTime: c.screened.insert(m.id); c.screenerRows.append(m)
            case .blocked: c.blocked.insert(m.id); c.screenerRows.append(m)
            default: break
            }
            if let l = headers[m.id].flatMap(ListHeaders.listId) { c.listIds[m.id] = l }
            switch MailKindClassifier.classify(m, headers: headers[m.id]) {
            case .feed?: c.feed.insert(m.id); c.feedRows.append(m)
            case .paperTrail?: c.paper.insert(m.id); c.paperRows.append(m)
            case nil: break
            }
        }
        c.known = known; c.decisions = decisions
        return c
    }

    // MARK: List headers (Feed / Paper Trail / Bundles)

    /// Live accounts only (the fixture search-folder service isn't a `ListHeaderSource`). Off-main, one batch at a
    /// time, yields to the reader, stops while the mailbox is throttled; trust is re-read every pass.
    private func startListHeaders(store: MailStore) {
        listHeaderTask?.cancel(); listHeaderTask = nil
        guard let source = searchService as? ListHeaderSource else { return }
        let fetcher = ListHeaderPrefetcher(store: store, source: source)
        listHeaderTask = Task.detached(priority: .background) { [weak self] in
            try? await Task.sleep(for: .seconds(20))   // after the first sync pass settles
            while !Task.isCancelled {
                guard let input = await MainActor.run(body: { [weak self] () -> [String: Date]?? in
                    guard let self, let mail = self.mail, self.store === store else { return nil }
                    if self.hidden || AppLifecycle.shared.mailNeedsSignIn { return .some(nil) }
                    return .some(mail.status.throttledUntil)
                }) else { return }
                var worked = false
                if let throttled = input {
                    let r = await fetcher.pass(throttledUntil: throttled)
                    worked = r.stored > 0
                    if worked { await MainActor.run { [weak self] in self?.scheduleRefresh(delay: 0.5) } }
                }
                try? await Task.sleep(for: worked ? .seconds(60) : .seconds(300))
            }
        }
    }

    // MARK: Screener

    func decide(_ address: String, _ d: ScreenerDecision?) {
        guard let store else { return }
        let account = account, a = address.lowercased()
        Task.detached(priority: .userInitiated) { store.setScreenerDecision(a, d, account: account) }
        decisions[a] = d
        mail?.toast(MailToast(text: d == .allow ? L("Allowed %@", address) : d == .block ? L("Blocked %@ (only hidden on this Mac)", address) : L("Screener decision cleared"),
                              symbol: d == .block ? "hand.raised" : "checkmark"))
        scheduleRefresh(delay: 0.2)
    }

    // MARK: Pins

    func togglePin(_ row: MailRow) {
        guard let store else { return }
        let on = !isPinned(row.message)
        let ids: [String]
        if on { ids = [row.message.id] }
        else { ids = pins.filter { $0.key == row.message.id || $0.value.conversationId == row.message.conversationId }.map(\.key) }
        if on { pins[row.message.id] = MailPin(conversationId: row.message.conversationId, folderId: row.message.folderId) }
        else { for id in ids { pins.removeValue(forKey: id) } }
        pinnedConversations = Set(pins.values.map { $0.folderId + "|" + $0.conversationId })
        pinTask = Task.detached(priority: .userInitiated) {
            for id in ids { _ = try? store.setPinned(messageId: id, on) }
            let fresh = store.pins()
            await MainActor.run { [weak self] in
                guard let self, self.store === store else { return }
                self.pins = fresh; self.pinnedConversations = Set(fresh.values.map { $0.folderId + "|" + $0.conversationId })
            }
        }
        mail?.toast(MailToast(text: on ? L("Pinned to top") : L("Unpinned"), symbol: on ? "pin" : "pin.slash"))
    }

    // MARK: Notes

    func openNote(_ row: MailRow) {
        guard let store, !hidden else { return }
        let id = row.message.id
        Task.detached(priority: .userInitiated) {
            let n = store.note(messageId: id)
            await MainActor.run { [weak self] in
                self?.editingNote = NoteEditorState(messageId: id, subject: row.policy.redactDetails ? L("Private message") : row.message.subject,
                                                    text: n?.text ?? "", existed: n != nil)
            }
        }
    }

    func loadReaderNote(_ id: String) async {
        readerNote = nil
        guard noteIds.contains(id), let store, !hidden else { return }
        let t = await Task.detached(priority: .userInitiated) { store.note(messageId: id)?.text }.value
        if let t, self.store === store { readerNote = (id, t) }
    }

    func saveNote(_ s: NoteEditorState) {
        guard let store else { return }
        let id = s.messageId, text = s.text
        editingNote = nil
        Task.detached(priority: .userInitiated) {
            let ok = (try? store.setNote(messageId: id, text: text)) ?? false
            let ids = store.noteIds()
            await MainActor.run { [weak self] in
                guard let self, self.store === store else { return }
                self.noteIds = ids
                if self.readerNote?.id == id { self.readerNote = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : (id, text) }
                if !ok { self.mail?.toast(MailToast(text: L("Couldn't save the note (message no longer cached)"), symbol: "exclamationmark.triangle", isError: true)) }
            }
        }
    }

    /// Ids whose private note matches (only when "Search private notes" is on).
    func noteHits(_ q: String) async -> [String] {
        guard searchNotes, let store, !hidden else { return [] }
        return await Task.detached(priority: .userInitiated) { store.noteMatches(q) }.value
    }

    /// Search: messages whose private note matches join the local hits (appended; only with "Search Private Notes").
    func mergeNoteHits(_ r: MailBoxResult, query: String, store: MailStore) async -> MailBoxResult {
        guard searchNotes, !hidden, self.store === store else { return r }
        let have = Set(r.ranked.map(\.id))
        let extra = await Task.detached(priority: .userInitiated) { () -> [MailMessage] in
            store.noteMatches(query).filter { !have.contains($0) }.compactMap { (try? store.message(id: $0, includeBody: false)) ?? nil }
        }.value
        guard !extra.isEmpty else { return r }
        var out = r
        out.ranked += extra
        out.newest = (out.newest + extra).sorted { ($0.received, $0.id) > ($1.received, $1.id) }
        out.total += extra.count
        return out
    }

    // MARK: Search folders

    func loadSearchFolders() async {
        guard let svc = searchService else { return }
        let gen = searchFolderGen
        do {
            let list = try await svc.searchFolders(mailbox: "me")
            guard gen == searchFolderGen else { return }   // detached (lock / switch) meanwhile: not this account's list
            for f in list { if let id = f.id { Org02ListCache.shared.setTitle(f.displayName, for: id, owner: cacheOwner) } }
            searchFolders = list.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            searchFolderError = nil
        } catch {
            guard gen == searchFolderGen else { return }
            searchFolderError = (error as? MailServiceError) == .forbidden ? L("Search folders need Mail.ReadWrite") : L("Couldn't load search folders")
        }
    }

    func open(searchFolder f: SearchFolderSpec) {
        guard let id = f.id, let mail else { return }
        let list = Org02List.searchFolder(id: id, mailbox: f.mailbox)
        mail.openVirtual(.list(.org02(list)))
        Task { await refreshSearchFolder(f) }
    }

    func refreshSearchFolder(_ f: SearchFolderSpec) async {
        guard let id = f.id, let svc = searchService, let mail else { return }
        let gen = searchFolderGen, owner = cacheOwner
        do {
            // The folder message path (`GET /mailFolders/{id}/messages`, label + private flag). Rows stay in memory under
            // their real folder id; nothing is cached under the search folder's id.
            let msgs = try await svc.searchFolderMessages(id: id, mailbox: f.mailbox, top: 200)
            guard gen == searchFolderGen else { return }   // detached meanwhile: not this account's rows
            Org02ListCache.shared.set(.searchFolder(id: id, mailbox: f.mailbox), msgs.filter { $0.folderId != id }, owner: owner)
            if mail.selectedFolderId == VirtualFolder.list(.org02(.searchFolder(id: id, mailbox: f.mailbox))).id { mail.reloadList() }
        } catch {
            guard gen == searchFolderGen else { return }
            mail.toast(MailToast(text: L("Couldn't load «%@»", f.displayName), symbol: "exclamationmark.triangle", isError: true))
        }
    }

    func save(_ s: SearchFolderEditorState) async -> Bool {
        guard let svc = searchService else { return false }
        guard let q = s.query else { s.error = L("Choose at least one condition"); return false }
        guard !s.sources.isEmpty else { s.error = L("Choose at least one folder to search"); return false }
        let spec = SearchFolderSpec(id: s.id, displayName: s.name, sourceFolderIds: Array(s.sources), includeNestedFolders: s.nested,
                                    filterQuery: q, mailbox: "me")
        do { _ = try await svc.saveSearchFolder(spec) } catch {
            s.error = (error as? MailFolderError) == .invalidName ? L("Enter a name") : L("Couldn't save the search folder")
            return false
        }
        editingSearchFolder = nil
        await loadSearchFolders()
        return true
    }

    func delete(searchFolder f: SearchFolderSpec) async {
        guard let id = f.id, let svc = searchService else { return }
        do {
            try await svc.deleteSearchFolder(id: id, mailbox: f.mailbox)
            if mail?.selectedFolderId == VirtualFolder.list(.org02(.searchFolder(id: id, mailbox: f.mailbox))).id { mail?.selectedFolderId = nil }
            await loadSearchFolders()
            mail?.toast(MailToast(text: L("Deleted search folder «%@» (the messages stay where they are)", f.displayName), symbol: "trash"))
        } catch {
            mail?.toast(MailToast(text: L("Couldn't delete «%@»", f.displayName), symbol: "exclamationmark.triangle", isError: true))
        }
    }

    // MARK: Run rules now

    func startRunRules(folderId: String) {
        guard let mail, let store, let f = mail.folder(id: folderId) else { return }
        guard f.mailbox == "me" else { mail.toast(MailToast(text: L("Rules run on your own mailbox only"), symbol: "exclamationmark.triangle", isError: true)); return }
        let state = RunRulesState(folderId: folderId, folderName: f.displayName)
        runRules = state
        let compliance = mail.compliance
        let me = Set(([mail.me?.address ?? ""] + mail.settings.identities.filter { $0.mailbox == "me" }.map(\.address)).map { $0.lowercased() }).subtracting([""])
        Task { @MainActor in
            await mail.loadRules()
            let rules = mail.rules
            let (plan, before) = await Task.detached(priority: .userInitiated) { () -> (RuleReplay.Plan, [String: MailMessage]) in
                let msgs = (try? store.messages(folderId: folderId, limit: 5_000)) ?? []
                let deleted = ((try? store.folder(wellKnown: .deleteditems, mailbox: "me")) ?? nil)?.id
                let p = RuleReplay.plan(rules: rules, messages: msgs, me: me, withheld: { m in
                    MailContentPolicy.policy(for: m, mailbox: "me", engine: compliance).redactDetails
                }, deletedFolderId: deleted)
                let touched = Set((p.stateSteps + p.moveSteps).map(\.messageId))
                return (p, Dictionary(msgs.filter { touched.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
            }.value
            state.plan = plan; state.before = before; state.loading = false
        }
    }

    /// Applies exactly the planned steps: state changes first, then the one move / delete per message (ids change on
    /// move). Through MailSync's outbox, so one ⌘Z undoes it and server id remaps are followed.
    func confirmRunRules(_ s: RunRulesState) {
        guard let mail, let sync = mail.sync, let plan = s.plan, !plan.isEmpty else { runRules = nil; return }
        runRules = nil
        var inverses: [BulkStep] = [], moveBacks: [BulkStep] = []
        let before = s.before
        for st in plan.stateSteps { if let b = before[st.messageId], let inv = TriageUndo.inverse(of: st.action, before: b) { inverses.append(BulkStep(messageId: st.messageId, action: inv)) } }
        for st in plan.moveSteps { if let b = before[st.messageId], let inv = TriageUndo.inverse(of: st.action, before: b) { moveBacks.append(BulkStep(messageId: st.messageId, action: inv)) } }
        let gone = Set(plan.moveSteps.map(\.messageId))
        if let sel = mail.selectedMessageId, gone.contains(sel) { mail.selectedMessageId = nil }
        mail.dropRows(gone)
        let label = L("Ran rules on %1$@: %2$@", s.folderName, L("%lld messages", plan.affected))
        mail.pushUndo(MailModel.UndoEntry(steps: QuickStepPlanner.undoOrder(state: inverses, moves: moveBacks), text: label))
        mail.toast(MailToast(text: label, symbol: "checkmark", action: .undoTriage))
        Task { @MainActor in
            let a = await sync.apply(plan.stateSteps)
            let b = await sync.apply(plan.moveSteps)
            let failed = a.failed + b.failed
            if failed > 0 { mail.toast(MailToast(text: L("Couldn't apply %1$lld of %2$lld changes", failed, plan.stateSteps.count + plan.moveSteps.count), symbol: "exclamationmark.triangle", isError: true)) }
            mail.reloadList()
        }
    }
}

/// ORG02: list decorations carried on `MailRow` (pin marker, bundle header).
struct MailRowOrg02: Equatable {
    var pinned = false
    var bundle: Org02Bundle?
}

@MainActor @Observable final class SearchFolderEditorState: Identifiable {
    let id: String?
    var name: String
    var criteria: SearchFolderCriteria
    /// A saved filter the simple editor can't show (edited as text).
    var advanced: String?
    var sources: Set<String>
    var nested: Bool
    var error: String?
    var saving = false
    init(_ f: SearchFolderSpec? = nil, defaultSource: String?) {
        id = f?.id; name = f?.displayName ?? ""
        let parsed = f.flatMap { SearchFolderCriteriaParser.parse($0.filterQuery) }
        criteria = parsed ?? SearchFolderCriteria()
        advanced = f != nil && parsed == nil ? f?.filterQuery : nil
        sources = Set(f?.sourceFolderIds ?? (defaultSource.map { [$0] } ?? []))
        nested = f?.includeNestedFolders ?? true
    }
    var query: String? {
        if let a = advanced?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty { return a }
        return criteria.filterQuery
    }
}

@MainActor @Observable final class RunRulesState: Identifiable {
    let id = UUID()
    let folderId: String
    let folderName: String
    var loading = true
    var plan: RuleReplay.Plan?
    var before: [String: MailMessage] = [:]
    init(folderId: String, folderName: String) { self.folderId = folderId; self.folderName = folderName }
}

@MainActor @Observable final class NoteEditorState: Identifiable {
    nonisolated let id: String
    let messageId: String
    let subject: String
    var text: String
    let existed: Bool
    init(messageId: String, subject: String, text: String, existed: Bool) {
        self.id = messageId; self.messageId = messageId; self.subject = subject; self.text = text; self.existed = existed
    }
}
