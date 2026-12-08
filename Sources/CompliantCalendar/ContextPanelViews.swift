import SwiftUI
import CalendarCore
import MailCore

// CONTEXT PANEL (0.3, docs/CONTEXT-PANEL-PLAN.md): a passive column beside the reader / inline composer, built only
// from local sealed indexes (StoryHub's one related() snapshot, PeopleHistory, the promises ledger, cached attachment
// metadata). No model call; nothing new goes to AI. Every row passes ContextPanelRules (MailCore/ContextPanel.swift);
// the snapshot holds gated strings only. Wired in by `// CONTEXT-HOOK` lines: MailShell / MailViews (column),
// MailWindows (classic sheet, pop-out hint), MailModel (screenPolicy), StoryViews (shared snapshot, reset),
// PromisesViews / KnowledgeViews (reset), menu + Settings (toggle). No @State: state lives in `ContextPanelHub`.

@MainActor @Observable
final class ContextPanelHub {
    static let shared = ContextPanelHub()

    /// The snapshot on screen (nil while the first one loads).
    private(set) var current: ContextPanelSnapshot?
    private(set) var currentKey = ""
    /// Mounted panels (pane / classic detail / sheet / rail overlay). screenPolicy only counts the panel while one is.
    var mounted = 0
    var visible: Bool { mounted > 0 }
    /// Skeleton only after 300 ms of loading.
    private(set) var showSkeleton = false
    /// Collapsed sections (memory only).
    var collapsed: Set<String> = []
    /// "Show all N" for Related (memory only, per seed key).
    var showAllFor: String?
    /// Rail (narrow reader) expanded as an overlay.
    var railExpanded = false
    /// Promise id → the ledger row, for Done (never put in the snapshot).
    @ObservationIgnored private var promiseRows: [String: Promise] = [:]
    /// The expensive loads (PeopleHistory, promises, attachment metadata), keyed without the StoryHub generation or the
    /// label policy: a tick or a label sync only re-gates (MailCore `ContextPanelLoads`, plan §4).
    @ObservationIgnored let loads = ContextPanelLoads()
    @ObservationIgnored private var people: [String: (PeopleHistory, Date)] = [:]
    static let peopleTTL: TimeInterval = 300

    /// Lock / sign-out / wipe (StoryHub.close, PromisesModel.reset, KnowledgeHub.reset): everything decrypted goes.
    func reset() {
        current = nil; currentKey = ""; showSkeleton = false; showAllFor = nil; railExpanded = false
        promiseRows = [:]; people = [:]; loads.reset()
    }

    /// MailModel.screenPolicy: what the visible panel shows (a property of the snapshot on screen, never stale).
    var screenPolicy: ContentPolicy { visible ? (current?.policy ?? .open) : .open }

    /// RelatedStrip hides when the panel lists Related for this message.
    func isShowingRelated(for id: String) -> Bool {
        visible && A11yPrefs.shared.prefs.contextPanel && current?.mode == .reader && currentKey.hasPrefix("reader|" + id + "|")
    }

    func promise(_ id: String) -> Promise? { promiseRows[id] }

    // MARK: Seed

    struct Seed: Sendable {
        var mode: ContextPanelMode
        var message: MailMessage?
        var mailbox: String
        var recipients: [EmailAddress]
        /// The expensive load's key (`ContextPanelKeys.load`).
        var key: String
        /// Re-gate only (`ContextPanelKeys.gate`): StoryHub generation, the seed's label, the label policy.
        var gate: String
        /// `.task(id:)`: either change refreshes; only `key` can start the expensive load.
        var taskId: String { key + "#" + gate }
    }

    /// What the panel is about right now in the main window (nil = nothing to show).
    static func seed(mail: MailModel, brand: Bool) -> Seed? {
        let story = StoryHub.shared
        let open = mail.ai.promises.open.count
        let labels = mail.compliance.allLabels(), synced = mail.compliance.isPolicySynced
        if let c = mail.composer, !brand || ComposeHost.shared.placement == .inline {   // classic: the composer sheet
            let recips = Array((c.to + c.cc).prefix(ContextPanelBuilder.maxPeopleComposer))
            if let o = c.original {
                let mb = mail.store?.mailbox(forFolder: o.folderId) ?? "me"
                return Seed(mode: .composerReply, message: o, mailbox: mb, recipients: recips,
                            key: ContextPanelKeys.load(mode: .composerReply, id: o.id, recipients: recips, openPromises: open),
                            gate: ContextPanelKeys.gate(generation: story.generation, relatedLoadedAt: story.loadedAt[o.id],
                                                        seedLabel: o.labelId, labels: labels, policySynced: synced))
            }
            return Seed(mode: .composerNew, message: nil, mailbox: "me", recipients: recips,
                        key: ContextPanelKeys.load(mode: .composerNew, id: c.id.uuidString, recipients: recips, openPromises: open),
                        gate: ContextPanelKeys.gate(generation: story.generation, relatedLoadedAt: nil, seedLabel: nil,
                                                    labels: labels, policySynced: synced))
        }
        if mail.groups.isActive { return nil }
        guard let r = mail.reader else { return nil }
        return Seed(mode: .reader, message: r.header, mailbox: r.mailbox, recipients: [],
                    key: ContextPanelKeys.load(mode: .reader, id: r.header.id, recipients: [], openPromises: open),
                    gate: ContextPanelKeys.gate(generation: story.generation, relatedLoadedAt: story.loadedAt[r.header.id],
                                                seedLabel: r.header.labelId, labels: labels, policySynced: synced))
    }

    // MARK: Load

    /// `.task(id: seed.taskId)` target. A new seed settles first (250 ms reader, 500 ms composer: J/K and recipient edits
    /// cancel before work), then runs the one off-main load. A StoryHub generation tick or a label sync for the seed on
    /// screen skips both: it re-reads StoryHub's in-memory related snapshot and re-gates every row (policy resolved now,
    /// headers re-read by id), so a member relabelled since the load is downgraded and the merged policy follows.
    /// Only runs while the panel is mounted (visible).
    func load(_ seed: Seed, mail: MailModel) async {
        if seed.key != currentKey || !loads.isFresh(seed.key) {
            let settle: Duration = seed.mode == .reader ? .milliseconds(250) : .milliseconds(500)
            try? await Task.sleep(for: settle)
            guard !Task.isCancelled else { return }
        }
        guard let store = mail.store, !(mail.ai.app?.trust.hidesContent ?? false) else { return }
        let engine = mail.compliance
        // Seed policy resolved now, before any reuse: locked → nothing computed.
        if let m = seed.message, mail.policy(for: m, mailbox: seed.mailbox).redactDetails {
            promiseRows = [:]; publish(.locked(seed.mode), key: seed.key)
            return
        }
        let skeleton = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { self?.showSkeleton = true }
        }
        defer { skeleton.cancel(); showSkeleton = false }
        let t0 = Date()

        guard let parts = await loads.parts(seed.key, load: { [weak self] in
            await self?.fullLoad(seed, mail: mail, store: store, engine: engine)
        }) else { return }
        guard !Task.isCancelled, mail.store === store else { return }

        // Related: StoryHub's one related() snapshot (never a second call; composer modes have no strip to load it).
        let story = StoryHub.shared
        var related: [ContextSource] = [], size = 0
        var note: ContextRelatedNote?
        if let m = seed.message {
            await story.ensureRelated(m.id)
            guard !Task.isCancelled else { return }
            if let s = story.related[m.id] { related = s.members.map { ContextSource(message: $0.message, mailbox: $0.mailbox) }; size = s.size }
            if !story.storiesAllowed { note = .storiesOff }
            else if story.notIndexed.contains(m.id) { note = .notIndexed }
        }
        let mode = seed.mode, seedSource = seed.message.map { ContextSource(message: $0, mailbox: seed.mailbox) }
        // Re-gate off-main: a few header reads by id + the pure builder.
        let snap = await Task.detached(priority: .userInitiated) {
            let input = parts.input(mode: mode, seed: seedSource, related: related, relatedSize: size, relatedNote: note,
                                    fresh: { (try? store.message(id: $0, includeBody: false)) ?? nil },
                                    policy: { MailContentPolicy.policy(for: $0, mailbox: $1, engine: engine) })
            return ContextPanelBuilder.build(input)
        }.value
        // Locked / signed out while it ran: drop it.
        guard !Task.isCancelled, mail.store === store else { return }
        promiseRows = Dictionary(parts.promises.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        publish(snap, key: seed.key)
        FileHandle.standardError.write(Data((snap.logLine(ms: Int(Date().timeIntervalSince(t0) * 1000)) + "\n").utf8))
    }

    /// The expensive part, once per `seed.key` (ContextPanelLoads dedupes and caches it): PeopleHistory for ≤ 4 people,
    /// the promise filter and source headers, recent mail for a new mail. No policy is kept from here.
    private func fullLoad(_ seed: Seed, mail: MailModel, store: MailStore, engine: CachedLabelPolicyEngine) async -> ContextPanelLoaded? {
        let open = mail.ai.promises.open
        let own = Set(([mail.me?.address ?? ""] + mail.settings.identities.map(\.address) + mail.mailboxes.filter { $0 != "me" })
            .map { $0.lowercased() }).subtracting([""])
        let internalDomains = Set(mail.settings.internalDomains)
        // People to look up: reader → sender + To/Cc, composer → tokens (own addresses never).
        var addrs: [EmailAddress] = seed.recipients
        if seed.mode == .reader, let m = seed.message { addrs = [m.from].compactMap { $0 } + m.toRecipients + m.ccRecipients }
        var seen = Set<String>()
        addrs = addrs.filter { let k = $0.address.lowercased(); return !k.isEmpty && !own.contains(k) && seen.insert(k).inserted }
        addrs = Array(addrs.prefix(ContextPanelBuilder.maxPeopleReader))
        let now = Date()
        let cachedPeople = people.filter { now.timeIntervalSince($0.value.1) < Self.peopleTTL }.mapValues(\.0)
        let mode = seed.mode, mailbox = seed.mailbox, conv = seed.message?.conversationId
        let t0 = Date()

        let (loaded, histories) = await Task.detached(priority: .utility) { () -> (ContextPanelLoaded, [String: PeopleHistory]) in
            func rule(_ m: MailMessage) -> ContextRowDisplay {
                ContextPanelRules.display(MailContentPolicy.policy(for: m, mailbox: store.mailbox(forFolder: m.folderId), engine: engine), isPrivate: m.isPrivate)
            }
            // Counts only from messages the panel rule doesn't hide; recipients only where the row is full.
            let visible: (MailMessage) -> Bool = { !rule($0).isHidden }
            let recipients: (MailMessage) -> [EmailAddress] = { m in rule(m).isFull ? m.toRecipients + m.ccRecipients : [] }
            var hist: [String: PeopleHistory] = [:]
            for a in addrs {
                let k = a.address.lowercased()
                if let h = cachedPeople[k] { hist[k] = h; continue }
                let c = PeopleHistory.candidates(store: store, mailbox: mailbox, address: k, sentScan: 500, recipients: recipients)
                hist[k] = PeopleHistory.compute(address: k, received: c.received, sent: c.sent, internalDomains: internalDomains, visible: visible)
            }
            var recent: [ContextSource]?
            if mode == .composerNew {
                recent = []
                if let first = addrs.first, let h = hist[first.address.lowercased()] {
                    var convs = Set<String>()
                    recent = h.recent.map(\.message).filter { convs.insert($0.conversationId).inserted }
                        .map { ContextSource(message: $0, mailbox: store.mailbox(forFolder: $0.folderId)) }
                }
            }
            // Promise sources: only those the builder may pick (this conversation or a panel person).
            let peopleSet = Set(addrs.map { $0.address.lowercased() })
            let candidates = open.filter {
                ($0.conversationId == conv && conv != nil) || ($0.counterpartAddress.map { peopleSet.contains($0.lowercased()) } ?? false)
            }
            var sources: [String: ContextSource] = [:]
            for p in candidates where sources[p.sourceMessageId] == nil {
                if let m = (try? store.message(id: p.sourceMessageId, includeBody: false)) ?? nil {
                    sources[m.id] = ContextSource(message: m, mailbox: store.mailbox(forFolder: m.folderId))
                }
            }
            let loaded = ContextPanelLoaded(recipients: addrs,
                                            people: addrs.map { ContextPersonInput(address: $0, history: hist[$0.address.lowercased()]) },
                                            promises: candidates, promiseSources: sources, recent: recent,
                                            ownAddresses: own, internalDomains: internalDomains)
            return (loaded, hist)
        }.value
        PerfLog.log("context.build", since: t0)
        // Locked / signed out while it ran: keep nothing.
        guard mail.store === store else { return nil }
        for (k, h) in histories where cachedPeople[k] == nil { people[k] = (h, Date()) }
        if people.count > 200 { people = [:] }
        return loaded
    }

    private func publish(_ s: ContextPanelSnapshot, key: String) {
        current = s; currentKey = key
    }
}

// MARK: - Column

/// The reader (or inline composer) with the context panel beside it. `host` decides whether it may show at all.
struct ContextPanelSplit<Content: View>: View {
    @Environment(AppModel.self) private var app
    var host: ContextPanelHost
    @ViewBuilder var content: () -> Content

    var body: some View {
        let prefs = A11yPrefs.shared.prefs
        let chrome = MailChrome.shared
        let hub = ContextPanelHub.shared
        GeometryReader { geo in
            let width = Double(geo.size.width)
            let on = ContextPanelLayout.shows(host: host, enabled: prefs.contextPanel, pane: prefs.pane, width: width)
                && ContextPanelHub.seed(mail: app.mail, brand: app.theme.brand) != nil && !app.trust.hidesContent
            let collapsed = on && ContextPanelLayout.collapsed(totalWidth: width, panelWidth: Double(chrome.contextWidth))
            HStack(spacing: 0) {
                content().frame(maxWidth: .infinity, maxHeight: .infinity)
                if on && collapsed {
                    ContextRail()
                } else if on {
                    if app.theme.brand {
                        NSplitHandle(onDrag: { chrome.resize(\.contextWidth, by: -$0, min: CGFloat(ContextPanelLayout.minWidth), max: CGFloat(ContextPanelLayout.maxWidth)) },
                                     onEnd: chrome.endResize)
                    } else { Divider() }
                    ContextPanel().frame(width: chrome.contextWidth)
                }
            }
            .overlay(alignment: .trailing) {
                if on && collapsed && hub.railExpanded {
                    ContextPanel().frame(width: chrome.contextWidth).shadow(radius: 8)
                        .padding(.trailing, CGFloat(ContextPanelLayout.railWidth))
                }
            }
        }
        .modifier(ClassicContextToolbar(enabled: !app.theme.brand && host == .classicDetail))
    }
}

private struct ClassicContextToolbar: ViewModifier {
    var enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.toolbar { ToolbarItem(placement: .primaryAction) { ContextPanelToggle() } }
        } else { content }
    }
}

/// Narrow reader: a 28 pt rail that expands the panel as an overlay.
private struct ContextRail: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let hub = ContextPanelHub.shared
        VStack {
            Button { hub.railExpanded.toggle() } label: {
                NSymbol("sidebar.right", size: 12, label: L("Context panel"))
            }
            .buttonStyle(.borderless).padding(.top, 10)
            .help(L("Context panel"))
            Spacer()
        }
        .frame(width: CGFloat(ContextPanelLayout.railWidth))
        .frame(maxHeight: .infinity)
        .background(app.theme.brand ? AnyShapeStyle(app.skin.ground) : AnyShapeStyle(.background))
        .overlay(alignment: .leading) { Rectangle().fill(Color.secondary.opacity(0.2)).frame(width: 1) }
    }
}

// MARK: - Panel

struct ContextPanel: View {
    @Environment(AppModel.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let hub = ContextPanelHub.shared
        let seed = ContextPanelHub.seed(mail: app.mail, brand: app.theme.brand)
        // Keep the previous snapshot of the same kind while the next one settles (no flicker on J/K).
        let snap = hub.current?.mode == seed?.mode ? hub.current : nil
        // A real container (never a conditional Group): `.task(id:)` must fire even when the panel is empty.
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let snap {
                        if snap.state == .locked {
                            note(L("Context is hidden for this message."))
                        } else {
                            related(snap)
                            people(snap)
                            promises(snap)
                            files(snap)
                        }
                    } else if hub.showSkeleton {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.top, 20)
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            footer
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(app.theme.brand ? AnyShapeStyle(app.skin.card) : AnyShapeStyle(.background))
        .captureShield((snap?.policy ?? .open).preventScreenCapture) { $0.environment(app).skinned(app.skin) }
        .task(id: seed?.taskId ?? "") { if let seed { await hub.load(seed, mail: app.mail) } }
        .onAppear { hub.mounted += 1 }
        .onDisappear { hub.mounted = max(0, hub.mounted - 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Context panel"))
    }

    private var header: some View {
        HStack {
            Text(app.skin.caps(L("Context")))
                .font(app.theme.brand ? app.skin.mono(NV.Size.labelSm, .medium) : .caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            ContextPanelToggle(compact: true)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var footer: some View {
        Text(L("Worked out on this Mac. Nothing is sent to AI."))
            .font(.caption2).foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func section<C: View>(_ id: String, _ title: String, @ViewBuilder content: () -> C) -> some View {
        let hub = ContextPanelHub.shared
        let open = !hub.collapsed.contains(id)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if open { hub.collapsed.insert(id) } else { hub.collapsed.remove(id) }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.system(size: 8, weight: .semibold))
                    Text(app.skin.caps(title)).font(app.theme.brand ? app.skin.mono(NV.Size.labelSm, .medium) : .caption.weight(.semibold))
                }
                .foregroundStyle(.secondary).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(.isHeader)
            if open { content() }
        }
    }

    private func note(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // 1. Related threads.
    @ViewBuilder private func related(_ s: ContextPanelSnapshot) -> some View {
        let hub = ContextPanelHub.shared
        section("related", L("Related threads")) {
            if s.related.isEmpty {
                switch s.relatedNote {
                case .seedProtected?: note(L("Related threads aren't worked out for protected messages."))
                case .notIndexed?: note(L("Not indexed yet. Related threads appear once this Mac has linked this message."))
                case .storiesOff?: note(L("Related threads are off for your organisation."))
                case nil:
                    if s.mode == .composerNew { note(L("No recent conversations with this person.")) } else { note(L("No related threads.")) }
                }
            } else {
                let all = hub.showAllFor == hub.currentKey
                let limit = s.mode == .composerNew ? ContextPanelBuilder.maxRecentNew : ContextPanelBuilder.maxRelated
                ForEach(all ? s.related : Array(s.related.prefix(limit))) { r in relatedRow(r) }
                if !all && s.relatedTotal > limit {
                    Button(L("Show all %lld", s.relatedTotal)) { hub.showAllFor = hub.currentKey }
                        .buttonStyle(.borderless).font(.caption)
                }
            }
        }
    }

    private func relatedRow(_ r: ContextRelatedRow) -> some View {
        let title: String
        switch r.display {
        case .full: title = (r.subject ?? "").isEmpty ? L("(no subject)") : (r.subject ?? "")
        case .metadata(.privateMessage): title = L("Private message")
        default: title = L("Protected message")
        }
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                if r.labelled { Image(systemName: r.display.isFull ? "tag" : "lock").font(.system(size: 9)).foregroundStyle(.secondary) }
                Text(r.sender ?? "").font(.caption.weight(.medium)).lineLimit(1)
                Spacer(minLength: 4)
                Text(MessageRowView.time(r.date)).font(.caption2).foregroundStyle(.secondary)
            }
            HStack(spacing: 4) {
                Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                if r.mailbox != "me" {
                    Text(MailboxDisplay.title(r.mailbox)).font(.caption2).padding(.horizontal, 4).background(.quaternary, in: Capsule())
                }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        // Through the reader (its gate decides what shows). `reveal` switches folder / clears a search when the
        // message isn't in the current list; setting `selectedMessageId` alone did nothing for those rows.
        .onTapGesture { app.openMailMessage(r.messageId, raise: false) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { openWindow(id: "message", value: r.messageId) })
        .help(L("Open · double-click for a window"))
        .accessibilityAddTraits(.isButton)
    }

    // 2. People. The whole row (name, waiting lines) opens the person's People page (contact card before Mail has
    // started), the same route as clicking a sender. That page lists who owes whom and the loops with them.
    @ViewBuilder private func people(_ s: ContextPanelSnapshot) -> some View {
        section("people", L("People")) {
            if s.people.isEmpty { note(L("No one to show.")) }
            ForEach(s.people) { p in
                let who = EmailAddress(name: p.name, address: p.address)
                Button { PersonOpen.open(who, app: app, openWindow: openWindow) } label: {
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            PresenceDot(address: p.address)
                            Text(p.name).font(.caption.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                                .senderHoverCard(who)
                            Spacer(minLength: 4)
                            Text(p.isInternal ? L("Internal") : L("External")).font(.caption2).foregroundStyle(.secondary)
                        }
                        if let c = p.company { Text(c).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                        if let d = p.lastContact { Text(L("Last contact %@", MessageRowView.time(d))).font(.caption2).foregroundStyle(.secondary) }
                        if p.waitingOnYou > 0 { Text(L("Waiting on you · %lld", p.waitingOnYou)).font(.caption2).foregroundStyle(.orange) }
                        if p.waitingOnThem > 0 { Text(L("Waiting on them · %lld", p.waitingOnThem)).font(.caption2).foregroundStyle(.secondary) }
                    }
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Show person"))
            }
        }
    }

    // 3. Open asks & promises.
    @ViewBuilder private func promises(_ s: ContextPanelSnapshot) -> some View {
        let hub = ContextPanelHub.shared
        section("promises", L("Open asks & promises")) {
            if s.promises.isEmpty { note(L("No open asks or promises.")) }
            ForEach(s.promises) { p in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(p.kind == .promised ? L("You promised") : L("Asked of you")).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        if let due = p.dueAt ?? p.due {
                            Text(L("Due %@", MessageRowView.time(due))).font(.caption2.weight(p.overdue ? .semibold : .regular))
                                .foregroundStyle(p.overdue ? Color.red : Color.secondary)
                        }
                    }
                    if let t = p.text { Text(t).font(.caption).lineLimit(2) }
                    HStack {
                        Spacer()
                        Button(L("Done")) { if let row = hub.promise(p.id) { app.mail.ai.promises.done(row) } }
                            .buttonStyle(.borderless).font(.caption2)
                    }
                }
                .padding(.vertical, 2)
                .contentShape(Rectangle())
                .onTapGesture { app.openMailMessage(p.sourceMessageId, raise: false) }
                .help(L("Open the message"))
                .accessibilityAddTraits(.isButton)
            }
        }
    }

    // 4. Files (names only; no download / attach in v1).
    @ViewBuilder private func files(_ s: ContextPanelSnapshot) -> some View {
        section("files", L("Files")) {
            if s.files.isEmpty { note(L("No files.")) }
            ForEach(s.files) { f in
                HStack(spacing: 4) {
                    Image(systemName: "doc").font(.system(size: 9)).foregroundStyle(.secondary)
                    Text(f.name).font(.caption).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file)).font(.caption2).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
                .onTapGesture { app.openMailMessage(f.sourceMessageId, raise: false) }
                .help(L("Open the message"))
                .accessibilityAddTraits(.isButton)
            }
        }
    }
}

// MARK: - Toggle

/// View ▸ Show / Hide Context Panel (⌥⌘I), the reader capsule, the classic toolbar and the panel header.
struct ContextPanelToggle: View {
    var compact = false
    var body: some View {
        let a = A11yPrefs.shared
        let on = a.prefs.contextPanel
        Button { a.prefs.contextPanel.toggle() } label: {
            if compact { Image(systemName: "sidebar.right").font(.system(size: 11)) }
            else { Label(on ? L("Hide Context Panel") : L("Show Context Panel"), systemImage: "sidebar.right") }
        }
        .buttonStyle(.borderless)
        .help(on ? L("Hide Context Panel") : L("Show Context Panel"))
        .accessibilityLabel(on ? L("Hide Context Panel") : L("Show Context Panel"))
    }
}

/// The View menu item.
struct ContextPanelMenuItem: View {
    var body: some View {
        let a = A11yPrefs.shared
        Button(a.prefs.contextPanel ? L("Hide Context Panel") : L("Show Context Panel")) { a.prefs.contextPanel.toggle() }
            .keyboardShortcut("i", modifiers: [.command, .option])
    }
}

/// Pop-out composers: no panel, a hint instead.
struct ContextPanelWindowHint: View {
    var body: some View {
        if A11yPrefs.shared.prefs.contextPanel {
            Image(systemName: "sidebar.right").font(.system(size: 11)).foregroundStyle(.tertiary)
                .help(L("Context shows in the main window only."))
                .accessibilityLabel(L("Context shows in the main window only."))
        }
    }
}
