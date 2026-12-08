import SwiftUI
import AppKit
import AccountSessions
import CalendarCore
import MailCore
import TrustCore

// MULTI-ACCOUNT-PLAN step 4: All Inboxes across accounts + all-accounts search. The decisions live in MailCore
// (AllAccounts.swift) and AccountSessions (`SessionHub.rowSession`), driven by CoreSelfTest (Accounts04Tests.swift).
//
// Rule (ACCOUNTS.md A1–A3): every row, reader, action and policy check resolves through the ROW's account — its session,
// store, sync engine, label engine and `effectivePolicy(forAccount:)` — never through focus. The focused MailModel's
// reader / ReaderContent / MessageWindows are not used for these rows: they read the focused account's stores
// (protected bodies, inline images, previews). The surface here shows what the row's own session can show safely and
// hands off to that account ("Open in account") for everything else.

@MainActor @Observable final class AllInboxesModel {
    static let shared = AllInboxesModel()
    @ObservationIgnored weak var app: AppModel?

    private(set) var rows: [AccountTagged<MailMessage>] = []
    /// All-accounts search hits (nil = no search).
    private(set) var searchHits: [AccountTagged<MailMessage>]?
    private(set) var policies: [UnifiedRowKey: ContentPolicy] = [:]
    private(set) var mailboxes: [UnifiedRowKey: String] = [:]
    private(set) var reachedEnd = false
    private(set) var searching = false
    var selected: UnifiedRowKey? {
        didSet { if oldValue != selected { Task { await loadReader() } } }
    }
    private(set) var reader: ReaderState?
    @ObservationIgnored private var searchResults: [(accountId: String, result: MailBoxResult)] = []
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    func isActive(_ mail: MailModel) -> Bool {
        if case .allAccounts? = mail.virtualFolder { return true }
        return false
    }

    // MARK: Sessions (the row's own, never focus)

    private var hub: SessionHub<AccountSession>? { app?.sessions }
    private var available: Set<String> { Set(hub?.availableForMixedViews ?? []) }

    private func sources() -> [UnifiedInbox.AccountSource] {
        guard let app, let hub else { return [] }
        return hub.availableForMixedViews.compactMap { id in
            guard let s = hub.rowSession(id), let st = s.mailStore else { return nil }
            let mbs = s === app.mail.session ? app.mail.mailboxes : s.mailMailboxes
            return UnifiedInbox.AccountSource(accountId: id, store: st, folderIds: UnifiedInbox.inboxes(store: st, mailboxes: mbs))
        }
    }

    /// Each available account's own sync engine.
    func engines() -> [String: MailSync] {
        guard let hub else { return [:] }
        var out: [String: MailSync] = [:]
        for id in hub.availableForMixedViews { if let s = hub.rowSession(id)?.mailSync { out[id] = s } }
        return out
    }

    /// What the list shows: only accounts that are open and unlocked right now.
    var visible: [AccountTagged<MailMessage>] { UnifiedRows.visible(searchHits ?? rows, available: available) }
    /// A4: the accounts this surface puts in the window (window capture / copy-out strictest across them).
    /// Every account the list can show, not only the loaded rows' (a row further down must not leave its account out).
    var shownAccounts: [String] { hub?.availableForMixedViews ?? [] }

    /// Content shown by this surface, for the window's capture shield (each row's own policy, merged only here, at
    /// window level — A4).
    var screenPolicy: ContentPolicy {
        var p = visible.prefix(80).reduce(ContentPolicy.open) { $0.merged(with: policies[$1.key] ?? MailContentPolicy.failClosed(for: $1.value)) }
        if let r = reader { p = p.merged(with: r.policy) }
        return p
    }

    private func recomputePolicies(_ list: [AccountTagged<MailMessage>]) {
        guard let hub else { return }
        var mbs: [UnifiedRowKey: String] = [:]
        for r in list { mbs[r.key] = hub.rowSession(r.accountId)?.mailStore?.mailbox(forFolder: r.value.folderId) ?? "me" }
        mailboxes.merge(mbs) { _, n in n }
        let pols = UnifiedRows.policies(list, mailbox: { mbs[$0] ?? "me" }, engine: { hub.rowSession($0)?.compliance })
        policies.merge(pols) { _, n in n }
    }

    // MARK: Paging (local caches only; each account's own sync keeps its inbox fresh)

    func reload() {
        let n = max(MailPaging.pageSize, rows.count)
        rows = UnifiedInbox.page(accounts: sources(), before: nil, limit: n)
        reachedEnd = rows.count < n
        policies = [:]; mailboxes = [:]
        recomputePolicies(rows)
        if let h = searchHits { recomputePolicies(h) }
        if let k = selected, !visible.contains(where: { $0.key == k }) { selected = nil }
    }

    func loadMore() {
        guard !reachedEnd, searchHits == nil, let last = rows.last else { return }
        let page = UnifiedInbox.page(accounts: sources(), before: AccountCursor(last), limit: MailPaging.pageSize)
        rows = UnifiedRows.mergePage(rows, page)
        recomputePolicies(page)
        if page.count < MailPaging.pageSize { reachedEnd = true }
    }

    /// Lock / sign-out / wipe / removal of one account (its session suspends or ends): its rows, policies, reader and
    /// marks leave memory now, not just the screen.
    func purge(_ accountId: String) {
        UnifiedRows.purge(&rows, accounts: [accountId])
        if searchHits != nil { UnifiedRows.purge(&searchHits!, accounts: [accountId]) }
        searchResults.removeAll { $0.accountId == accountId }
        policies = policies.filter { $0.key.accountId != accountId }
        mailboxes = mailboxes.filter { $0.key.accountId != accountId }
        MailChrome.shared.marked = MailChrome.shared.marked.filter { UnifiedRowKey(token: $0)?.accountId != accountId }
        if selected?.accountId == accountId { selected = nil }
        if reader?.accountId == accountId { reader = nil }
    }

    func reset() {
        searchTask?.cancel()
        rows = []; searchHits = nil; searchResults = []; policies = [:]; mailboxes = [:]; selected = nil; reader = nil
        reachedEnd = false; searching = false
    }

    // MARK: Reader (the row's session: its store, its engine, its policy)

    private func loadReader() async {
        guard let key = selected, let s = hub?.rowSession(key.accountId), let store = s.mailStore, let sync = s.mailSync,
              let header = try? store.message(id: key.messageId, includeBody: false) else { reader = nil; return }
        let engine = s.compliance
        let mb = store.mailbox(forFolder: header.folderId)
        let p = MailContentPolicy.policy(for: header, mailbox: mb, engine: engine)
        reader = ReaderState(accountId: key.accountId, header: header, mailbox: mb, policy: p, loading: true, thread: [header])
        // Fail closed, as MailModel.loadReader: no body for private-redacted, encrypted or unknown-label mail.
        var canShow = !p.redactDetails && !p.bodyIsProtected
        if case .unknown = p.labelState { canShow = false }
        guard canShow else { reader?.loading = false; return }
        do {
            let full = try await sync.fetchBody(id: key.messageId)
            guard selected == key, hub?.rowSession(key.accountId) === s else { return }
            let fp = ProtectedContentCoordinator.detectingRPMSG(MailContentPolicy.policy(for: full, mailbox: mb, engine: engine), attachments: full.attachments)
            reader?.policy = fp
            reader?.header.adoptLabel(of: full)
            reader?.header.isPrivate = full.isPrivate
            if !full.attachments.isEmpty { reader?.header.attachments = full.attachments }
            var show = !fp.redactDetails && !fp.bodyIsProtected
            if case .unknown = fp.labelState { show = false }
            guard show else { reader?.loading = false; return }
            reader?.body = full.body
            reader?.bodyIsHTML = full.bodyIsHTML
            reader?.loading = false
        } catch {
            guard selected == key else { return }
            reader?.loading = false
            reader?.error = (error as? MailServiceError) == .offline ? L("Offline — the body isn't cached on this Mac yet.") : L("Couldn't load the message body.")
        }
    }

    /// Hands a row to its own account: focus moves there and the message opens in that account's folder.
    func openInAccount(_ key: UnifiedRowKey) {
        guard let app, let s = hub?.rowSession(key.accountId), let header = try? s.mailStore?.message(id: key.messageId, includeBody: false) else { return }
        Task { @MainActor in
            await app.focusAccount(key.accountId)
            guard app.sessions.focusedId == key.accountId else { return }   // refused (a draft couldn't be saved)
            app.mail.selectedFolderId = header.folderId
            app.mail.selectedMessageId = header.id
        }
    }

    // MARK: Selection + commands

    var targets: [UnifiedRowKey] {
        BulkSelection.targets(marked: MailChrome.shared.marked, selected: selected?.token, visible: visible.map(\.key.token))
            .compactMap(UnifiedRowKey.init(token:))
    }

    func click(_ key: UnifiedRowKey) {
        let chrome = MailChrome.shared
        let f = NSEvent.modifierFlags
        let t = key.token
        if f.contains(.command) {
            if chrome.marked.isEmpty, let cur = selected { chrome.marked = [cur.token] }
            if chrome.marked.contains(t) { chrome.marked.remove(t) } else { chrome.marked.insert(t) }
            chrome.anchor = t
        } else if f.contains(.shift), let a = chrome.anchor ?? selected?.token {
            let ids = visible.map(\.key.token)
            if let i = ids.firstIndex(of: a), let j = ids.firstIndex(of: t) { chrome.marked = Set(ids[min(i, j)...max(i, j)]) }
        } else {
            chrome.marked = []; chrome.anchor = t
        }
        selected = key
    }

    func move(_ d: Int) {
        let v = visible
        guard !v.isEmpty else { return }
        guard let k = selected, let i = v.firstIndex(where: { $0.key == k }) else { selected = (d > 0 ? v.first : v.last)?.key; return }
        let j = min(max(i + d, 0), v.count - 1)
        selected = v[j].key
        if j >= v.count - MailPaging.prefetchDistance { loadMore() }
    }

    /// Commands while All Inboxes is shown. Returns false for the ones MailModel handles itself (no row involved).
    func run(_ cmd: MailCommand, mail: MailModel) -> Bool {
        switch cmd {
        case .next: move(1)
        case .previous: move(-1)
        case .open: if let k = selected { openInAccount(k) } else { selected = visible.first?.key }
        case .archive: apply(.archive, mail: mail)
        case .delete: apply(.delete, mail: mail)
        case .toggleRead:
            let ms = rows(targets).map(\.message)
            apply(.markRead(BulkPlanner.shouldMarkRead(ms)), mail: mail)
        case .flag:
            let ms = rows(targets).map(\.message)
            apply(.flag(BulkPlanner.shouldFlag(ms)), mail: mail)
        case .reply, .replyAll, .forward:   // MULTI-ACCOUNT step 5: in the row's account, From defaults to it
            if let k = selected {
                let kind: MailDraft.Kind = cmd == .reply ? .reply : cmd == .replyAll ? .replyAll : .forward
                mail.reply(kind, to: k.messageId, inAccount: k.accountId)
            }
        case .snooze, .categorize:
            if selected != nil { mail.toast(MailToast(text: L("Open the message in its account to do this"), symbol: "person.crop.circle")) }
        case .toggleConversations: break   // no conversation grouping across accounts
        default: return false
        }
        return true
    }

    private func rows(_ keys: [UnifiedRowKey]) -> [(key: UnifiedRowKey, message: MailMessage, mailbox: String)] {
        let byKey = Dictionary(visible.map { ($0.key, $0.value) }, uniquingKeysWith: { a, _ in a })
        return keys.compactMap { k in byKey[k].map { (k, $0, mailboxes[k] ?? "me") } }
    }

    /// One action over the selection: split per account, each part through that account's own engine; one toast,
    /// one ⌘Z entry on the mail undo stack.
    func apply(_ op: BulkOp, mail: MailModel) {
        let ts = rows(targets)
        guard !ts.isEmpty, let hub else { return }
        let plan = CrossAccountBulk.plan(op, targets: ts) { acc, w, mb in
            ((try? hub.rowSession(acc)?.mailStore?.folder(wellKnown: w, mailbox: mb)) ?? nil)?.id
        }
        guard plan.count > 0 else {
            if plan.skipped > 0 { mail.toast(MailToast(text: L("This mailbox has no Archive folder"), symbol: "archivebox", isError: true)) }
            return
        }
        if plan.removesFromList {
            let gone = plan.keys
            if let sel = selected, gone.contains(sel) {
                let v = visible
                if let i = v.firstIndex(where: { $0.key == sel }) {
                    selected = v[i...].first { !gone.contains($0.key) }?.key ?? v[..<i].last { !gone.contains($0.key) }?.key
                }
            }
            rows.removeAll { gone.contains($0.key) }
            searchHits?.removeAll { gone.contains($0.key) }
        }
        MailChrome.shared.marked = []
        var label = plan.count == 1 ? TriageUndo.describe(plan.parts[0].steps[0].action) : BulkPlanner.describe(op, count: plan.count)
        if plan.skipped > 0 { label += " " + L("(%lld skipped)", plan.skipped) }
        mail.pushUndo(MailModel.UndoEntry(steps: [], text: label, crossAccount: plan.undo))
        mail.toast(MailToast(text: label, symbol: "checkmark", action: .undoTriage))
        let parts = plan.parts, engines = engines()
        Task { @MainActor in
            let r = await CrossAccountBulk.apply(parts, engines: engines)
            if r.failed > 0 { mail.toast(MailToast(text: L("Couldn't apply %1$lld of %2$lld changes", r.failed, r.done + r.failed), symbol: "exclamationmark.triangle", isError: true)) }
            if self.isActive(mail) { self.reload() }
        }
    }

    // MARK: Search across accounts (each account's own index; nothing remembered in any account's store)

    func search(_ raw: String, submitted: Bool, mail: MailModel) {
        searchTask?.cancel()
        let box = SearchBoxState.shared
        box.key = .allAccounts
        let q = raw.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { searchHits = nil; searchResults = []; searching = false; return }
        searching = true
        let stores = sources().map { (id: $0.accountId, store: $0.store) }
        guard let hub else { return }
        let mbs = Dictionary(stores.map { ($0.id, hub.rowSession($0.id).map { $0 === mail.session ? mail.mailboxes : $0.mailMailboxes } ?? ["me"]) },
                             uniquingKeysWith: { a, _ in a })
        searchTask = Task { @MainActor in
            if !submitted { try? await Task.sleep(for: .milliseconds(120)) }
            guard !Task.isCancelled else { return }
            var out: [(accountId: String, result: MailBoxResult)] = []
            for s in stores {
                let req = MailSearchBox.Request(text: raw, scope: .allMailboxes, mailbox: "me", folderId: nil,
                                                allMailboxes: mbs[s.id] ?? ["me"], typing: !submitted)
                let st = s.store
                let r = await Task.detached(priority: .userInitiated) { MailSearchBox.local(req, store: st) }.value
                out.append((s.id, r))
            }
            guard !Task.isCancelled, box.key.accepts(.allAccounts), self.isActive(mail) else { return }
            self.searchResults = out.filter { self.available.contains($0.accountId) }
            self.applySearchOrder()
            self.searching = false
        }
    }

    func applySearchOrder() {
        guard !searchResults.isEmpty else { return }
        let hits = UnifiedSearch.merge(searchResults, sort: SearchBoxState.shared.sort, limit: 200)
        searchHits = hits
        recomputePolicies(hits)
        if selected == nil || !hits.contains(where: { $0.key == selected }) { selected = hits.first?.key }
    }
}

// MARK: - Views

/// The All Inboxes list (both skins): rows of every account, each with its account's colour bar.
struct AllInboxesListView: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let model = AllInboxesModel.shared
        let rows = model.visible
        VStack(spacing: 0) {
            if rows.isEmpty {
                Text(model.searching ? L("Searching…") : (model.searchHits != nil ? L("No results in any account") : L("No messages in any inbox")))
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { _ in
                    List {
                        ForEach(Array(rows.enumerated()), id: \.element.key) { i, r in
                            AllInboxesRow(row: r, policy: model.policies[r.key] ?? MailContentPolicy.failClosed(for: r.value),
                                          selected: model.selected == r.key || MailChrome.shared.marked.contains(r.key.token))
                                .contentShape(Rectangle())
                                .onTapGesture(count: 2) { model.openInAccount(r.key) }
                                .onTapGesture { model.click(r.key) }
                                .onAppear { if i >= rows.count - MailPaging.prefetchDistance { model.loadMore() } }
                                .contextMenu {
                                    Button(L("Open in Its Account")) { model.openInAccount(r.key) }
                                    Button(L("Archive")) { model.selected = r.key; _ = model.run(.archive, mail: app.mail) }
                                    Button(L("Delete")) { model.selected = r.key; _ = model.run(.delete, mail: app.mail) }
                                }
                        }
                    }
                    .listStyle(.plain)
                }
            }
        }
        .task(id: app.sessions.availableForMixedViews) {
            model.app = app
            if app.accounts.accounts.count < 2 { leave(); return }
            model.reload()
        }
        .onChange(of: app.accounts.accounts.count) { _, n in if n < 2 { leave() } }
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.upArrow) { model.move(-1); return .handled }
        .onKeyPress(.downArrow) { model.move(1); return .handled }
        .onKeyPress(.return) { if let k = model.selected { model.openInAccount(k) }; return .handled }
    }
}

extension AllInboxesListView {
    /// One account left (or arriving here with one): All Inboxes goes; that account's Inbox opens.
    private func leave() { app.mail.selectedFolderId = (try? app.mail.store?.folder(wellKnown: .inbox, mailbox: "me"))?.id }
}

struct AllInboxesRow: View {
    @Environment(AppModel.self) private var app
    var row: AccountTagged<MailMessage>
    var policy: ContentPolicy
    var selected: Bool
    var body: some View {
        let m = row.value
        let account = app.accounts.registry.account(row.accountId)
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5).fill(Color(nsColor: (account?.colour ?? .teal).color)).frame(width: 3)
                .accessibilityLabel(L("Account: %@", account?.title ?? ""))
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    if !m.isRead { Circle().fill(Color.accentColor).frame(width: 7, height: 7).accessibilityLabel(L("Unread")) }
                    Text(policy.redactDetails ? L("Private") : (m.from?.name.isEmpty == false ? m.from!.name : (m.from?.address ?? "")))
                        .font(.callout.weight(m.isRead ? .regular : .semibold)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(A11yPrefs.shared.regional.dateTime(m.received)).font(.caption).foregroundStyle(.secondary)
                }
                Text(policy.redactDetails ? L("Private message") : (m.subject.isEmpty ? L("(no subject)") : m.subject))
                    .font(.callout).lineLimit(1)
                HStack(spacing: 5) {
                    if let account { AccountDot(colour: account.colour, size: 7) }
                    Text(account?.title ?? "").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    if let l = policy.label { Text(l.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                }
            }
        }
        .padding(.vertical, 4).padding(.horizontal, 6)
        // A3: a row of an account whose policy blocks capture is shielded per row; other accounts' rows aren't.
        .captureShield(!app.trust.effectivePolicy(forAccount: row.accountId).allowScreenCapture) { $0.environment(app).skinned(app.skin) }
        .background(selected ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// Reader for an All Inboxes row: the row's own session, policy and trust policy (A2). Protected, private-redacted and
/// unknown-label bodies are not decrypted here (the protected-content path is the focused account's): they open in
/// their account.
struct AllInboxesReaderView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let model = AllInboxesModel.shared
        if let r = model.reader, let key = model.selected, r.accountId == key.accountId {
            let p = r.policy
            let trust = app.trust.effectivePolicy(forAccount: key.accountId)
            let allowCopy = p.allowCopy && trust.allowCopyOut
            let account = app.accounts.registry.account(key.accountId)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        if let account { AccountDot(colour: account.colour, size: 9) }
                        Text(account?.title ?? "").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button(L("Open in Its Account")) { model.openInAccount(key) }
                        // MULTI-ACCOUNT step 5: in the row's account (its rights, its session; From defaults to it).
                        Button { _ = model.run(.reply, mail: app.mail) } label: { Image(systemName: "arrowshape.turn.up.left") }.help(L("Reply")).accessibilityLabel(L("Reply"))
                        Button { _ = model.run(.replyAll, mail: app.mail) } label: { Image(systemName: "arrowshape.turn.up.left.2") }.help(L("Reply All")).accessibilityLabel(L("Reply All"))
                        Button { _ = model.run(.forward, mail: app.mail) } label: { Image(systemName: "arrowshape.turn.up.right") }.help(L("Forward")).accessibilityLabel(L("Forward"))
                        Button { _ = model.run(.archive, mail: app.mail) } label: { Image(systemName: "archivebox") }.help(L("Archive")).accessibilityLabel(L("Archive"))
                        Button { _ = model.run(.delete, mail: app.mail) } label: { Image(systemName: "trash") }.help(L("Delete")).accessibilityLabel(L("Delete"))
                    }
                    Text(p.redactDetails ? L("Private message") : (r.header.subject.isEmpty ? L("(no subject)") : r.header.subject))
                        .font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    HStack {
                        Text(p.redactDetails ? L("Private") : (r.header.from.map { $0.name.isEmpty ? $0.address : $0.name } ?? ""))
                        Spacer()
                        if let l = p.label { Text(l.name).font(.caption).foregroundStyle(.secondary) }
                        Text(A11yPrefs.shared.regional.dateTime(r.header.received)).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(16)
                .modifier(Selectable(enabled: allowCopy))
                Divider()
                body(r, p: p, allowCopy: allowCopy, trust: trust, key: key)
                if let f = p.footerMarking { FooterMarking(text: f) }
            }
            .overlay { if let w = p.watermark { Watermark(text: w) } }
            // Per region, as ReaderView: the row's label, or its own account's trust policy (A2 / A3).
            .captureShield(p.preventScreenCapture || !trust.allowScreenCapture) { $0.environment(app).skinned(app.skin) }
        } else {
            Text(L("Select a message")).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func body(_ r: ReaderState, p: ContentPolicy, allowCopy: Bool, trust: TrustPolicy, key: UnifiedRowKey) -> some View {
        let unknown: Bool = { if case .unknown = p.labelState { true } else { false } }()
        if p.redactDetails || p.bodyIsProtected || unknown {
            VStack(spacing: 10) {
                Notice(icon: "lock", text: L("Open this message in its account to read it."))
                Button(L("Open in Its Account")) { AllInboxesModel.shared.openInAccount(key) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if r.loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let err = r.error {
            Notice(icon: "wifi.exclamationmark", text: err).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let b = r.body {
            // No remote content, no inline images (those stores follow focus): the sanitised body only.
            let html = r.bodyIsHTML ? HTMLSanitizer.sanitize(b, allowRemote: false).html : MailHTML.fromPlainText(b)
            MailWebView(html: MailHTML.document(html, noSelect: !allowCopy, original: false, dark: scheme == .dark, brand: app.theme.brand),
                        allowRemote: false, allowCopy: allowCopy,
                        allowPrint: p.allowPrint && trust.allowPrint, allowExport: p.allowExport && trust.allowCopyOut,
                        onKey: { _ in false })
        } else {
            Spacer()
        }
    }
}
