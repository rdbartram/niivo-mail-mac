import SwiftUI
import AppKit
import UserNotifications
import CalendarCore
import MailCore
import AccountSessions

/// Desktop notifications for new mail (opt-in) and the Dock badge. Fed by MailModel's sync changes; text always comes
/// from `MailNotificationText` (policy first), bursts become one summary, the initial sync and backfill never notify
/// (`MailArrivalTracker`). Only the account and message id go into the notification payload. Clicks arrive via
/// AlertCenter (the one UNUserNotificationCenter delegate).
///
/// MULTI-ACCOUNT-PLAN step 3: one notifier per account session (`AccountSession.notifier`), fed by that account's mail
/// engine whether or not it has focus; every notification carries its account (identifier, payload, subtitle) and is
/// redacted by that account's own label engine and policy (A3). Counts are summed across accounts (`MailBadge`).
/// `shared` is the focused session's (fixtures / no session: a sessionless one).
@MainActor @Observable
final class MailNotifier {
    static let sessionless = MailNotifier(accountId: nil)
    /// The focused session's notifier (the Settings section and VIP lookup act on it).
    static var shared: MailNotifier { AppLifecycle.shared.model?.session?.notifier ?? sessionless }

    /// What a notifier reads of its account: the focused MailModel, or a headless session.
    struct Source {
        var store: MailStore
        var settings: MailSettings
        var mailboxes: [String]
        var sync: MailSync?
        var policy: (MailMessage, String) -> ContentPolicy
        /// TODAY-HOOK: the triage engine (focused MailModel only; a background account notifies without it).
        weak var mail: MailModel?
    }

    let accountId: String?
    @ObservationIgnored private var tracker = MailArrivalTracker()
    @ObservationIgnored private var armed = false
    @ObservationIgnored private var recentSingles: [Date] = []
    @ObservationIgnored private var posted: [String] = []
    @ObservationIgnored private var badgeTask: Task<Void, Never>?
    @ObservationIgnored private var source: Source?
    /// LIFECYCLE-HOOK: this account's unread Inbox count (summed into `MailBadge` for the Dock + menu bar).
    private(set) var unreadCount = 0
    /// Account name shown as the notification subtitle once more than one account is signed in (installed by AppModel).
    @ObservationIgnored var accountTitle: (() -> String?)?

    init(accountId: String?) { self.accountId = accountId }
    /// LIFECYCLE-HOOK: the organisation feature's VIP list (VIPStore conforms to `MailVIPLookup`). nil -> the
    /// "VIPs only" filter is off and its switch is hidden.
    @ObservationIgnored var vipLookup: MailVIPLookup?

    /// LIFECYCLE-HOOK: actions on a single new-mail notification. Archive / Mark as Read run in the background (and
    /// need the Mac unlocked); Reply opens the app and the composer. Nothing is ever sent from the notification.
    static let messageCategory = "mail-message"
    static var categories: [UNNotificationCategory] {
        [UNNotificationCategory(identifier: messageCategory, actions: [
            UNNotificationAction(identifier: "mail.archive", title: L("Archive"), options: [.authenticationRequired]),
            UNNotificationAction(identifier: "mail.markRead", title: L("Mark as Read"), options: [.authenticationRequired]),
            UNNotificationAction(identifier: "mail.reply", title: L("Reply"), options: [.foreground, .authenticationRequired]),
        ], intentIdentifiers: [], options: [])]
    }

    /// Same guard as the calendar's AlertCenter: system notifications need a real bundle; screenshot runs skip them.
    static var systemEnabled: Bool {
        ProcessInfo.processInfo.environment["CC_DEMO_ALLOW_CAPTURE"] != "1" && Bundle.main.bundleIdentifier != nil
    }

    func settings(_ mail: MailModel) -> MailNotificationSettings { mail.settings.notifications ?? MailNotificationSettings() }
    private func settings(_ src: Source) -> MailNotificationSettings { src.settings.notifications ?? MailNotificationSettings() }
    /// The mailboxes whose Inbox counts towards an account's badge (and its sidebar header, step 6).
    static func badgeMailboxes(_ s: MailSettings) -> [String] { (s.notifications ?? MailNotificationSettings()).mailboxes.sorted() }

    static func source(_ mail: MailModel) -> Source? {
        guard let store = mail.store else { return nil }
        return Source(store: store, settings: mail.settings, mailboxes: mail.mailboxes, sync: mail.sync,
                      policy: { [engine = mail.compliance] m, mb in MailContentPolicy.policy(for: m, mailbox: mb, engine: engine) }, mail: mail)
    }

    /// End of MailModel.afterOpen: the first pass is done, so everything now in the store is "seen".
    func arm(_ mail: MailModel) { if let s = Self.source(mail) { arm(s) } }

    /// The first pass of this account is done (focused MailModel or headless open): everything in the store is "seen".
    /// Re-arming on a focus change keeps the watermark (no flood, nothing lost).
    func arm(_ src: Source) {
        let wasArmed = armed
        source = src
        AttachmentController.shared.start()   // sweeps leftover temp files from a previous run
        let store = src.store
        guard !wasArmed else { updateBadge(); return }
        tracker = MailArrivalTracker()
        let now = Date()
        for mb in src.mailboxes {
            guard let inbox = try? store.folder(wellKnown: .inbox, mailbox: mb) else { continue }   // seeded on first sighting
            tracker.seed(mailbox: mb, newest: (try? store.messages(folderId: inbox.id, limit: 1))?.first?.received, now: now)
        }
        // LIFECYCLE-HOOK: extra notifying folders keep their own watermark (key "mailbox<US>folder").
        for fid in settings(src).folderIds {
            guard let f = (try? store.folder(id: fid)) ?? nil else { continue }
            tracker.seed(mailbox: Self.folderKey(f.mailbox, fid), newest: (try? store.messages(folderId: fid, limit: 1))?.first?.received, now: now)
        }
        armed = true
        AppLifecycle.shared.noteMailStarted()   // LIFECYCLE-HOOK: from now on mail starts in the background
        updateBadge()
    }

    func handle(_ change: MailChange, mail: MailModel) {
        guard let s = Self.source(mail) else { return }
        handle(change, source: s)
    }

    func handle(_ change: MailChange, source src: Source) {
        source = src
        switch change {
        case .messages(let ids):
            if armed { evaluate(ids, src: src) }
            scheduleBadge()
        case .folders: scheduleBadge()
        default: break
        }
    }

    /// Lock / wipe / sign-out: forget everything, clear the badge and the notifications we posted.
    func reset() {
        armed = false
        source = nil
        tracker = MailArrivalTracker()
        recentSingles = []
        badgeTask?.cancel(); badgeTask = nil
        unreadCount = 0
        MailBadge.shared.set(accountId, count: 0, dock: false)
        if Self.systemEnabled, !posted.isEmpty {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: posted)
        }
        posted = []
    }

    /// Settings changed: re-seed (no flood of what arrived while it was off), ask for permission, refresh the badge.
    func settingsChanged(_ s: MailNotificationSettings) {
        guard var src = source else { return }
        src.settings.notifications = s
        if s.enabled, Self.systemEnabled {
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { ok, _ in
                FileHandle.standardError.write(Data("[MailNotify] authorisation: \(ok)\n".utf8))
            }
        }
        if armed { armed = false; arm(src) }
        updateBadge(s)
    }

    // MARK: Arrivals

    static func folderKey(_ mailbox: String, _ folderId: String) -> String { "\(mailbox)\u{1F}\(folderId)" }

    private func evaluate(_ ids: [String], src: Source) {
        let s = settings(src)
        guard s.enabled else { return }
        let store = src.store
        var inbox: [String: Bool] = [:]
        // Tracker key: the mailbox for its Inbox, "mailbox<US>folder" for an extra folder (own watermark).
        var cands: [(message: MailMessage, mailbox: String)] = []
        var realMailbox: [String: String] = [:]
        for id in ids.prefix(1_000) {
            guard let m = try? store.message(id: id, includeBody: false), !m.isDraft else { continue }
            let mb = store.mailbox(forFolder: m.folderId)
            guard s.mailboxes.contains(mb) else { continue }
            let isInbox = inbox[m.folderId] ?? (((try? store.folder(id: m.folderId)) ?? nil)?.wellKnown == .inbox)
            inbox[m.folderId] = isInbox
            if isInbox { cands.append((m, mb)); realMailbox[mb] = mb }
            else if s.folderIds.contains(m.folderId) {   // LIFECYCLE-HOOK: per-folder notifications
                let k = Self.folderKey(mb, m.folderId); cands.append((m, k)); realMailbox[k] = mb
            }
        }
        // Every arrival advances the watermark (also ones already read elsewhere, so marking them unread later
        // doesn't look new); only the ones the filters want (MailNotificationFilter) are announced.
        let new = tracker.arrivals(cands, now: Date()).compactMap { c -> (message: MailMessage, mailbox: String)? in
            let mb = realMailbox[c.mailbox] ?? c.mailbox
            return MailNotificationFilter.shouldNotify(c.message, mailbox: mb, isInbox: inbox[c.message.folderId] ?? false,
                                                       settings: s, vip: vipLookup) ? (c.message, mb) : nil
        }
        guard !new.isEmpty, Self.systemEnabled else { return }
        // TODAY-HOOK: calm notifications. The triage engine is refreshed first, so the new conversation has a state.
        if s.needsYouOnly, let mail = src.mail, mail.ai.usesConversationTriage, let engine = mail.ai.inbox.engine {
            let vip = vipLookup
            Task { @MainActor [weak self, weak mail] in
                let cids = new.map(\.message.conversationId)
                let ds = await Task.detached(priority: .userInitiated) { () -> [String: TriageDecision] in
                    engine.refresh()
                    var out: [String: TriageDecision] = [:]
                    for c in cids { if let d = engine.decision(for: c) { out[c] = d } }
                    // The triage loop may have taken the dirty set first: one more look a moment later.
                    if Set(cids).count > out.count {
                        try? await Task.sleep(for: .seconds(3))
                        engine.refresh()
                        for c in cids where out[c] == nil { if let d = engine.decision(for: c) { out[c] = d } }
                    }
                    return out
                }.value
                guard let self, mail != nil else { return }
                let keep = new.filter { c in
                    let fromVIP = vip.map { v in [c.message.from?.address, c.message.sender?.address].compactMap { $0?.lowercased() }.contains { v.contains($0) } } ?? false
                    return TodayNotificationFilter.allows(decision: ds[c.message.conversationId], fromVIP: fromVIP, triageActive: true)
                }
                FileHandle.standardError.write(Data("[MailNotify] needsYouOnly arrivals=\(new.count) kept=\(keep.count)\n".utf8))
                if !keep.isEmpty { self.post(keep, src: src) }
            }
            return
        }
        post(new, src: src)
    }

    /// This account's session is locked (app lock, or its own session lock): nothing from the message.
    private var locked: Bool {
        guard let m = AppLifecycle.shared.model else { return false }
        return m.trust.isLocked || m.trust.isWiped || m.sessions.lockReason(accountId) != nil
            || (accountId == nil && m.trust.hidesContent)
    }

    private func post(_ new: [(message: MailMessage, mailbox: String)], src: Source) {
        let now = Date()
        recentSingles.removeAll { now.timeIntervalSince($0) >= MailNotificationPlanner.window }
        let title: (String) -> String? = { $0 == "me" ? nil : MailboxDisplay.title($0) }
        let s = settings(src)   // PLATFORM02-HOOK: sounds
        let account = accountId
        let vip = vipLookup
        let isVIP: (MailMessage) -> Bool = { m in
            vip.map { v in [m.from?.address, m.sender?.address].compactMap { $0?.lowercased() }.contains { v.contains($0) } } ?? false
        }
        switch MailNotificationPlanner.plan(newCount: new.count, recent: recentSingles, now: now) {
        case .none: return
        case .singles:
            let items = new.sorted { $0.message.received < $1.message.received }
            recentSingles.append(contentsOf: items.map { _ in now })
            let sync = src.sync, policy = src.policy
            // LIFECYCLE-HOOK: locked -> nothing from the message, no body fetch, no actions.
            if locked {
                for (m, mb) in items {
                    deliver(MailNotificationText.locked(mailboxTitle: title(mb)),
                            id: AccountNotificationPayload.identifier(account: account, messageId: m.id),
                            info: AccountNotificationPayload.info(account: account, messageId: m.id),
                            sound: MailNotificationSounds.sound(settings: s, folderId: m.folderId, fromVIP: false, context: .locked))
                }
                return
            }
            Task { @MainActor [weak self] in
                for (m, mb) in items {
                    guard let self, !self.locked, self.source != nil else { return }
                    var h = m
                    var confirmed = false
                    // Re-read label + private flag from the full message (as the reader does) before any detail shows;
                    // labelled-looking headers skip the call, they are generic anyway.
                    if !MailNotificationText.isRestricted(m, policy: policy(m, mb)),
                       let full = try? await sync?.fetchBody(id: m.id) {
                        h.adoptLabel(of: full); h.isPrivate = full.isPrivate
                        confirmed = true
                    }
                    let t = MailNotificationText.compose(h, policy: policy(h, mb), mailboxTitle: title(mb), confirmed: confirmed)
                    let snd = MailNotificationSounds.sound(settings: s, folderId: m.folderId, fromVIP: !t.restricted && isVIP(h),
                                                           context: t.restricted ? .restricted : .single)
                    self.deliver(t, id: AccountNotificationPayload.identifier(account: account, messageId: m.id),
                                 info: AccountNotificationPayload.info(account: account, messageId: m.id),
                                 category: Self.messageCategory, sound: snd)
                }
            }
        case .summary(let n):
            let t = MailNotificationText.summary(count: n, mailboxTitles: new.compactMap { title($0.mailbox) })
            let folder = new.first.flatMap { try? src.store.folder(wellKnown: .inbox, mailbox: $0.mailbox) }?.id
            var info = folder.map { ["mailFolderId": $0] } ?? [:]
            if let account { info[AccountNotificationPayload.accountKey] = account }
            deliver(t, id: "mail-summary:\(UUID().uuidString)", info: info,
                    sound: MailNotificationSounds.summarySound(settings: s, folderIds: new.map(\.message.folderId)))
        }
    }

    private func deliver(_ t: MailNotificationText.Text, id: String, info: [String: String], category: String? = nil,
                         sound: MailNotificationSound = .standard) {
        let c = UNMutableNotificationContent()
        if let category { c.categoryIdentifier = category }   // LIFECYCLE-HOOK: singles only; summaries have no actions
        c.title = t.title
        // Step 3: the account name as subtitle (plan §3 "Colour"), once more than one account is signed in (step 6: T11).
        let sub = MailNotificationText.withAccount(t, accountTitle: accountTitle?()).subtitle
        if !sub.isEmpty { c.subtitle = sub }
        c.body = t.body
        // PLATFORM02-HOOK: only through the notification itself, so Focus decides (no own playback, no time-sensitive level).
        switch sound {
        case .none: c.sound = nil
        case .standard: c.sound = .default
        default: c.sound = sound.systemName.map { UNNotificationSound(named: UNNotificationSoundName($0)) } ?? .default
        }
        c.userInfo = info
        c.threadIdentifier = (t.restricted ? "mail-restricted" : "mail") + (accountId.map { "." + AccountStoreNaming.safeName($0) } ?? "")
        posted.append(id)
        if posted.count > 200 { posted.removeFirst(posted.count - 200) }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil)) { err in
            if let err { FileHandle.standardError.write(Data("[MailNotify] failed: \(err.localizedDescription)\n".utf8)) }
        }
    }

    /// Click on a mail notification (from AlertCenter).
    static func open(messageId: String?, folderId: String?, account: String?, app: AppModel?) async {
        guard let app else { return }
        // Step 3: a notification of a non-focused account focuses that account first (its own session, its policy).
        if let account, account != app.session?.accountId, app.sessions.isOpen(account) { await app.focusAccount(account) }
        // LIFECYCLE-HOOK: ensureMainWindow recreates the main window when it was closed (menu bar mode).
        if let messageId { app.openMailMessage(messageId, raise: false); AppLifecycle.shared.ensureMainWindow(); return }
        if let folderId {
            if app.section != .mail { app.section = .mail }
            app.mail.selectedFolderId = folderId
            AppLifecycle.shared.ensureMainWindow()
        }
    }

    /// LIFECYCLE-HOOK: a notification action (from AlertCenter). Nothing while locked / wiped.
    static func perform(action: String, messageId: String, account: String?, app: AppModel?) async {
        guard let app, !app.trust.isLocked, !app.trust.isWiped, app.sessions.lockReason(account) == nil else { return }
        // Step 3: Archive / Mark as Read on a non-focused account act in that account's own engine; Reply focuses it.
        if let account, account != app.session?.accountId, let s = app.sessions.session(account) {
            if action == "mail.reply" { await app.focusAccount(account) }
            else {
                guard let store = s.mailStore, let sync = s.mailSync,
                      let m = try? store.message(id: messageId, includeBody: false) else { return }
                switch action {
                case "mail.archive":
                    let mb = store.mailbox(forFolder: m.folderId)
                    guard let arch = try? store.folder(wellKnown: .archive, mailbox: mb), arch.id != m.folderId else { return }
                    try? await sync.perform(.move(toFolderId: arch.id), on: messageId)
                case "mail.markRead":
                    if !m.isRead { try? await sync.perform(.markRead(true), on: messageId) }
                default: break
                }
                s.notifier.scheduleBadge()
                return
            }
        }
        let mail = app.mail
        guard mail.started, let store = mail.store, let m = try? store.message(id: messageId, includeBody: false) else {
            if action == "mail.reply" { AppLifecycle.shared.ensureMainWindow() }
            return
        }
        switch action {
        case "mail.archive":
            let mb = store.mailbox(forFolder: m.folderId)
            guard let arch = try? store.folder(wellKnown: .archive, mailbox: mb), arch.id != m.folderId else { return }
            mail.triage(.move(toFolderId: arch.id), id: messageId, text: L("Archived"))
        case "mail.markRead":
            if !m.isRead { mail.triage(.markRead(true), id: messageId) }
        case "mail.reply":
            app.openMailMessage(messageId, raise: false)
            AppLifecycle.shared.ensureMainWindow()
            if mail.composer == nil { mail.reply(.reply, to: messageId) }   // rights-gated; never replaces an open draft
            else { mail.toast(MailToast(text: L("Close the open message to reply"), symbol: "arrowshape.turn.up.left")) }
        default: break
        }
        MailNotifier.shared.scheduleBadge()
    }

    // MARK: Dock badge

    func scheduleBadge() {
        guard badgeTask == nil else { return }
        badgeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            self?.badgeTask = nil
            self?.updateBadge()
        }
    }

    private func updateBadge(_ override: MailNotificationSettings? = nil) {
        guard let src = source else { unreadCount = 0; MailBadge.shared.set(accountId, count: 0, dock: false); return }
        let s = override ?? settings(src)
        guard s.dockBadge || s.menuBarCount else { unreadCount = 0; MailBadge.shared.set(accountId, count: 0, dock: false); return }
        let n = SidebarAccountGroups.inboxUnread(store: src.store, mailboxes: s.mailboxes.sorted())   // = the sidebar header (step 6)
        if unreadCount != n { unreadCount = n }
        MailBadge.shared.set(accountId, count: n, dock: s.dockBadge)   // LIFECYCLE-HOOK: summed across accounts
    }
}

/// Dock badge + menu-bar count across every signed-in account (plan §4: counts summed, `AccountBadge.total`).
@MainActor @Observable
final class MailBadge {
    static let shared = MailBadge()
    private(set) var counts: [String: Int] = [:]
    @ObservationIgnored private var dock: [String: Bool] = [:]
    var total: Int { AccountBadge.total(counts) }

    func set(_ account: String?, count: Int, dock d: Bool) {
        let k = account ?? "sessionless"
        if counts[k] != count { counts[k] = count }
        dock[k] = d
        let n = AccountBadge.total(counts.filter { dock[$0.key] == true })
        NSApp?.dockTile.badgeLabel = n > 0 ? (n > 9_999 ? "9999+" : "\(n)") : nil
    }
    /// An account's session ended: its count leaves the sum.
    func drop(_ account: String) { counts[account] = nil; dock[account] = nil; set(nil, count: counts["sessionless"] ?? 0, dock: dock["sessionless"] ?? false) }
}

/// Mail Settings → Notifications.
struct MailNotificationSettingsSection: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let mail = app.mail
        let s = MailNotifier.shared.settings(mail)
        Section(L("Notifications")) {
            Toggle(L("Notify me about new mail in the Inbox"), isOn: bind(\.enabled))
            if s.enabled {
                Toggle(L("Focused Inbox only"), isOn: bind(\.focusedOnly))
                if mail.ai.usesConversationTriage {   // TODAY-HOOK: calm notifications
                    Toggle(L("Notify only for Needs you"), isOn: bind(\.needsYouOnly))
                        .help(L("Only new mail that needs your answer (medium confidence or better), or from VIPs"))
                }
                if MailNotifier.shared.vipLookup != nil {   // LIFECYCLE-HOOK
                    Toggle(L("Only from VIPs"), isOn: bind(\.vipOnly))
                }
            }
            ForEach(mail.mailboxes, id: \.self) { mb in
                Toggle(isOn: Binding(get: { s.mailboxes.contains(mb) }, set: { on in
                    var n = s
                    if on { n.mailboxes.insert(mb) } else { n.mailboxes.remove(mb) }
                    save(n)
                })) {
                    HStack { MailboxBadge(mailbox: mb, size: 18); Text(MailboxDisplay.title(mb)) }
                }
                .disabled(!s.enabled && !s.dockBadge && !s.menuBarCount)
                if s.enabled, s.mailboxes.contains(mb) { MailboxNotificationRulePicker(mailbox: mb) }   // LIFECYCLE-HOOK
            }
            if s.enabled { NotificationFolderPicker() }   // LIFECYCLE-HOOK
            if s.enabled { NotificationSoundSettings() }   // PLATFORM02-HOOK
            Toggle(L("Show the unread Inbox count on the Dock icon"), isOn: bind(\.dockBadge))
            Toggle(L("Show the unread Inbox count in the menu bar"), isOn: bind(\.menuBarCount))   // LIFECYCLE-HOOK
            Text(L("Labelled, private and encrypted mail shows only \u{201C}New confidential message\u{201D}, without sender or subject. ")
                 + L("Mail that arrives in a burst is summarised. Nothing is shown for the first sync or older mail. ")
                 + L("Archive, Mark as Read and Reply work from the notification; Reply opens the composer and never sends."))
                .font(.caption).foregroundStyle(.secondary)
            if !MailNotifier.systemEnabled {
                Text(L("System notifications need the signed app bundle; this build can't post them.")).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func bind(_ k: WritableKeyPath<MailNotificationSettings, Bool>) -> Binding<Bool> {
        let mail = app.mail
        return Binding(get: { MailNotifier.shared.settings(mail)[keyPath: k] },
                       set: { v in var n = MailNotifier.shared.settings(mail); n[keyPath: k] = v; save(n) })
    }

    private func save(_ n: MailNotificationSettings) {
        let mail = app.mail
        Task {
            await mail.update { $0.notifications = n }
            MailNotifier.shared.settingsChanged(n)
        }
    }
}

/// PLATFORM02-HOOK: sound per notifying folder and for VIPs. Played by macOS with the notification (Focus applies).
struct NotificationSoundSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let mail = app.mail
        let s = MailNotifier.shared.settings(mail)
        // In-memory folder lists only (no store reads in the view).
        let inboxes = s.mailboxes.sorted().compactMap { mb in (mail.folders[mb] ?? []).first { $0.wellKnown == .inbox } }
        let extra = s.mailboxes.sorted().flatMap { mb in (mail.folders[mb] ?? []).filter { s.folderIds.contains($0.id) } }
        picker(L("Sound"), get: { s.sound }, set: { v in save { $0.sound = v } })
        if MailNotifier.shared.vipLookup != nil {
            optionalPicker(L("Sound for VIPs"), get: { s.vipSound }, set: { v in save { $0.vipSound = v } })
        }
        ForEach(inboxes + extra) { f in
            optionalPicker(f.mailbox == "me" ? L("Sound for %@", f.displayName) : L("Sound for %1$@ — %2$@", f.displayName, MailboxDisplay.title(f.mailbox)),
                           get: { s.folderSounds[f.id] }, set: { v in save { $0.folderSounds[f.id] = v } })
                .padding(.leading, 12)
        }
        Text(L("Sounds play with the notification, so Focus and the macOS notification settings for niivo mail decide whether you hear them. A silenced folder stays silent; the VIP sound is never used for labelled, private or locked notifications."))
            .font(.caption).foregroundStyle(.secondary)
    }

    private func picker(_ title: String, get: @escaping () -> MailNotificationSound,
                        set: @escaping (MailNotificationSound) -> Void) -> some View {
        Picker(title, selection: Binding(get: get, set: set)) {
            ForEach(MailNotificationSound.allCases) { Text($0.title).tag($0) }
        }
    }

    private func optionalPicker(_ title: String, get: @escaping () -> MailNotificationSound?,
                                set: @escaping (MailNotificationSound?) -> Void) -> some View {
        Picker(title, selection: Binding(get: get, set: set)) {
            Text(L("Same as above")).tag(MailNotificationSound?.none)
            ForEach(MailNotificationSound.allCases) { Text($0.title).tag(Optional($0)) }
        }
    }

    private func save(_ change: @escaping (inout MailNotificationSettings) -> Void) {
        let mail = app.mail
        var n = MailNotifier.shared.settings(mail)
        change(&n)
        let final = n
        Task {
            await mail.update { $0.notifications = final }
            MailNotifier.shared.settingsChanged(final)
        }
    }
}
