import Foundation
import CryptoKit
import CalendarCore
import MailCore
import TrustCore
import AccountSessions

// MULTI-ACCOUNT-PLAN step 3: concurrent sessions. Several accounts' sessions are open and syncing at once; one has focus
// and drives AppModel / MailModel (the UI models). The others run headless: their own calendar store + engine (which
// keeps their label tree current for their own engine), mail store + engine, notifier and a background loop (delta,
// snooze wake-ups, outbox flush). Focus changes move only the UI; no session ends, suspends or resyncs.
// The pure parts (hub, routing, open order, staggered opener) live in AccountSessions and are self-tested.

extension AppModel {
    // MARK: Wiring

    /// Every session, at open: where its mail events go, what it does with them in the background, its notifier's title.
    func wireBackground(_ s: AccountSession) {
        let id = s.accountId
        s.route = { [weak self] in
            guard let self else { return .dropped }
            return self.sessions.route(from: id, attached: self.mail.session?.accountId)
        }
        s.onBackgroundMail = { [weak self, weak s] change in
            guard let self, let s else { return }
            self.handleBackgroundMail(change, session: s)
        }
        s.notifier.accountTitle = { [weak self] in
            guard let self, self.accounts.accounts.count > 1 else { return nil }
            return self.accounts.registry.account(id)?.title
        }
    }

    /// A mail event of a non-focused session: notifications (its own notifier, its own policy), its sign-in state.
    private func handleBackgroundMail(_ change: MailChange, session s: AccountSession) {
        switch change {
        case .messages, .folders:
            if let src = notifierSource(s) { s.notifier.handle(change, source: src) }
            if AllInboxesModel.shared.isActive(mail) { AllInboxesModel.shared.reload() }   // MULTI-ACCOUNT step 4
            SidebarAccountsModel.shared.refresh()   // step 6: its sidebar group's folders / unread
        case .status(let st):
            s.lifecycle.statusChanged(st)   // LIFECYCLE-HOOK: this account's CAE silent retry
            SidebarAccountsModel.shared.refresh()
        default:
            break   // sends of a background account (scheduled sends) go out silently; its Sent folder shows them
        }
    }

    func notifierSource(_ s: AccountSession) -> MailNotifier.Source? {
        guard let store = s.mailStore else { return nil }
        let engine = s.compliance
        return MailNotifier.Source(store: store, settings: s.mailSettings ?? ((try? store.settings()) ?? nil) ?? MailSettings(),
                                   mailboxes: s.mailMailboxes, sync: s.mailSync,
                                   policy: { m, mb in MailContentPolicy.policy(for: m, mailbox: mb, engine: engine) }, mail: nil)
    }

    // MARK: Focus

    /// Focus an open session: the UI models let go of the previous account (its session keeps running headless) and
    /// bind to this one. Nothing ends, suspends or resyncs. No-op when `id` isn't open or already focused.
    func focusAccount(_ id: String) async {
        guard let s = sessions.session(id) else { return }
        if s === session { await adoptFocus(s); return }   // focused but not bound (after a wipe notice / failed switch)
        guard await releaseFocusedUI(.focus) else { return }
        guard sessions.focus(id) else { return }   // → driveSessions: the previous one's background loop starts
        await adoptFocus(s)
    }

    /// Every open session's engine has its driver (`SessionHub.driver`): the focused one is the UI models', every other
    /// open, unlocked one runs its background loop (opened headless first when its mail never started). Runs on every
    /// focus change (installed in `wireSessionHubs`).
    func driveSessions() {
        SidebarAccountsModel.shared.refresh()   // step 6: the focused group changed
        for s in sessions.sessions {
            switch sessions.driver(of: s.accountId) {
            case .backgroundLoop: if s.backgroundLoop == nil { goBackground(s) }
            case .uiModel, .none: break
            }
        }
    }

    /// The UI models drop everything of the focused account (drafts saved first, with its own engine); its session goes
    /// on in the background (`driveSessions`, once focus moved). Returns false — and changes nothing — when an open
    /// draft couldn't be saved (the switch is refused, nothing is lost).
    @discardableResult
    func releaseFocusedUI(_ trigger: SessionTeardownTrigger) async -> Bool {
        guard await mail.saveDraftsForFocus() else {
            mail.toast(MailToast(text: L("A draft couldn't be saved, so the account wasn't switched. Save or discard it first."),
                                 symbol: "exclamationmark.triangle", isError: true))
            return false
        }
        mail.releaseForFocus()
        resetProtectedContent(); protectedContent = nil
        PurviewPolicy.shared.reset()   // composer label states + the previous tenant's label policy settings
        OverlayCalendarsModel.shared.clear()
        calendars = []; weekEvents = []; searchResults = []; selectedEventId = nil
        showEditor = false; removal = nil; calendarReady = false
        dropSessionContent(trigger)
        SessionBinder.shared.detach()
        return true
    }

    /// `s` has focus (focus change, or the focused session ended and focus moved): bind the UI models to it.
    func adoptFocus(_ s: AccountSession) async {
        guard session === s, s.state.ended == nil else { return }
        auth = s.auth
        Auth.activeAccountId = s.accountId
        accounts.noteFocused(s.accountId)
        sessionClientId = AppConfig.load().clientId ?? ""
        mode = .live
        guard !trust.hidesContent else { return }   // locked / wipe notice: unlock or "Continue" rebinds (focusAccount)
        s.backgroundLoop?.cancel(); s.backgroundLoop = nil   // the UI models' timers take over
        if s.calendarStore != nil {
            makeProtectedContent(auth: s.auth, config: AppConfig.load())
            reload()
            calendarReady = true
            bindSessionHubs()
            if section == .mail || AppLifecycle.shared.startsMailInBackground { await startMailIfNeeded() }
            Task { await self.syncNow() }
        } else {
            await goLiveFocused(s)
            await syncNow()
            calendarReady = store != nil
            if section == .mail || AppLifecycle.shared.startsMailInBackground { await startMailIfNeeded() }
        }
    }

    /// A session that lost focus keeps running: its engine reports to its background handler, its loop starts; a
    /// session whose mail never started opens headless.
    func goBackground(_ s: AccountSession) {
        guard session !== s, s.state.ended == nil, sessions.lockReason(s.accountId) == nil else { return }
        if s.mailSync != nil {
            if let src = notifierSource(s) { s.notifier.arm(src) }
            startBackgroundLoop(s)
        } else {
            Task { await self.openHeadless(s) }
        }
    }

    // MARK: Staggered open (launch / unlock)

    /// The other signed-in accounts open one by one after the focused one (plan §6, `SessionSyncPlan.order`): already
    /// open sessions reopen their stores; registered accounts with a cached MSAL account get a session. Tombstoned and
    /// session-locked accounts are skipped. A lock cancels the run.
    func openBackgroundSessions() async {
        guard mode == .live, !trust.isLocked, !trust.isWiped else { return }
        let ids = accounts.accounts.map(\.id) + sessions.openIds.filter { id in !accounts.accounts.contains { $0.id == id } }
        let excluded = Set(ids.filter { trust.wipeLayout.isTombstoned(account: $0) || sessions.lockReason($0) != nil })
        let order = SessionSyncPlan.order(accounts: ids, focused: session?.accountId, excluded: excluded)
            .filter { $0 != session?.accountId }
        await backgroundOpener.run(order) { [weak self] id in
            guard let self, self.mode == .live, !self.trust.isLocked else { return false }
            if let s = self.sessions.session(id) {
                // As for the focused session: a bounded refresh + the account's own decision before its data opens.
                await self.probe(s.auth)
                self.enforce(account: id)
                guard s.state.ended == nil, self.sessions.lockReason(id) == nil else { return false }
                return await self.openHeadless(s)
            }
            guard let s = await self.openSessionInBackground(id) else { return false }
            return await self.openHeadless(s)
        }
    }

    /// A session for a registered account that isn't open yet (launch): its own Auth, probe and enforcement first.
    private func openSessionInBackground(_ id: String) async -> AccountSession? {
        let config = AppConfig.load()
        guard config.isConfigured, let a = try? Auth(config: config, accountId: id), a.account != nil,
              !trust.wipeLayout.isTombstoned(account: id) else { return nil }
        guard let s = openSession(a, focus: false) else { return nil }
        await probe(a)
        enforce(account: id)
        return s.state.ended == nil && sessions.lockReason(id) == nil ? s : nil
    }

    /// Opens a non-focused session's stores and engines (calendar first: its labels reach its own engine before mail
    /// writes), runs one pass, arms its notifier and starts its loop. Returns false when it can't run now.
    @discardableResult
    func openHeadless(_ s: AccountSession) async -> Bool {
        let id = s.accountId
        func runnable() -> Bool {
            mode == .live && s !== session && s.state.ended == nil && sessions.lockReason(id) == nil
                && !trust.isLocked && !trust.isWiped && !trust.wipeLayout.isTombstoned(account: id)
        }
        guard runnable(), !s.headlessOpening else { return false }
        s.headlessOpening = true
        defer { s.headlessOpening = false; SidebarAccountsModel.shared.refresh() }   // step 6: its group now has folders
        guard let keyring = trust.keyring, await keyring.unlock(with: nil), runnable() else { return false }
        let config = AppConfig.load(), auth = s.auth
        let maxDays = trust.policy(forAccount: id).cacheWindowMaxDays   // this account's own policy (A1)
        // Calendar: the account's label tree (its engine), events cached for when it gets focus.
        if s.calendarStore == nil {
            do {
                let svc = s.calendarService ?? GraphCalendarService(
                    token: { try await auth.token() },
                    delegatedMailboxes: auth.ownsConfiguredMailboxes ? config.delegatedMailboxes ?? [] : [],
                    scopedToken: { scope in try await auth.token(for: scope) },
                    labelScope: s.labelScope, claims: s.claims)
                let (key, fresh) = try keyring.calendarKey(account: id)
                let url = AppConfig.supportDir.appending(path: AccountStoreNaming.calendarFile(id))   // unchanged name (A8)
                if fresh { CacheKeyring.discardStaleCache(at: url) }
                let store = try LocalStore(url: url, cipher: AESGCMCipher(key: key))
                svc.setSources(store.calendarSources())
                s.calendarService = svc
                s.calendarStore = store
                s.calendarSync = makeCalendarEngine(service: svc, store: store, owner: s)
            } catch { return false }
        }
        await s.calendarSync?.syncNow()   // label definitions for this account's engine before its mail writes
        guard runnable() else { return false }
        if s.mailSync == nil {
            let throttle = ThrottleMonitor()
            let svc = GraphMailService(token: { try await auth.mailToken() }, throttle: throttle, labelScope: s.labelScope)
            guard let meAddr = try? await svc.me(), runnable() else { return false }
            let shared = auth.ownsConfiguredMailboxes ? config.sharedMailboxes ?? [] : []
            let delegated = auth.ownsConfiguredMailboxes ? config.delegatedMailboxes ?? [] : []
            do {
                let k = try keyring.mailKeys(account: id)
                let url = AppConfig.supportDir.appending(path: AccountStoreNaming.mailFile(id))   // unchanged name (A8)
                if k.fresh { CacheKeyring.discardStaleCache(at: url) }
                let store = try MailStore(url: url, cipher: AESGCMCipher(key: k.cache), indexKey: k.index)
                var st = (try? store.settings()) ?? MailSettings()
                if st.identities.isEmpty {
                    st.identities = [SendIdentity(address: meAddr.address, name: meAddr.name)]
                        + shared.map { SendIdentity(address: $0, name: MailboxDisplay.title($0), mailbox: $0, mode: .sendAs) }
                        + delegated.map { SendIdentity(address: $0, name: MailboxDisplay.title($0), mailbox: $0, mode: .sendOnBehalf) }
                }
                if st.internalDomains.isEmpty { st.internalDomains = [RecipientCheck.domain(of: meAddr.address)] }
                st.defaultWindow = MailModel.window(st.defaultWindow, cappedAt: maxDays)
                st.sharedDefaultWindow = MailModel.window(st.sharedDefaultWindow, cappedAt: maxDays)
                st.windows = st.windows.mapValues { MailModel.window($0, cappedAt: maxDays) }
                let configured = shared + delegated
                let mailboxes = MailboxList.compose(configured: configured, settings: st)
                guard runnable() else { return false }
                s.mailStore = store
                s.mailSync = MailSync(service: svc, store: store, compliance: s.compliance, mailboxes: mailboxes, settings: st,
                                      throttle: throttle, pageSize: 100) { [weak s] change in
                    Task { @MainActor in s?.deliverMail(change) }
                }
                s.mailService = svc; s.mailThrottle = throttle; s.mailMe = meAddr
                s.mailConfigured = configured; s.mailMailboxes = mailboxes; s.mailSettings = st
            } catch { return false }
        }
        guard let sync = s.mailSync, runnable() else { return false }
        await sync.syncNow()   // first pass: everything now in the store is "seen" (no notification flood)
        guard runnable() else { return false }
        if let src = notifierSource(s) { s.notifier.arm(src) }
        startBackgroundLoop(s)
        return true
    }

    /// The calendar engine of a session (focused or headless). Its status reaches the UI only while its session has
    /// focus; its re-auth is always its own account's (claims: the session's episode; plain 401: the session's Auth).
    func makeCalendarEngine(service: CalendarService, store: LocalStore, owner s: AccountSession) -> SyncEngine {
        let episode = s.claims, auth = s.auth
        return SyncEngine(service: service, store: store, compliance: s.compliance, onChange: { [weak self, weak s] st in
            Task { @MainActor in
                guard let self, let s, self.session === s else { return }
                self.calendarStatusChanged(st)
            }
        }, reauthenticate: { @MainActor (claims: String?) async throws -> Void in
            if let claims {
                guard await episode.challenge(claims) else {
                    throw NSError(domain: "Auth", code: 4, userInfo: [NSLocalizedDescriptionKey: L("Sign-in required")])
                }
            } else {
                try await auth.reauthenticateCalendar(claims: nil, interactive: false)
            }
        })
    }

    /// Delta / snooze / outbox for a session without focus (the focused one runs MailModel's timers instead).
    func startBackgroundLoop(_ s: AccountSession) {
        s.backgroundLoop?.cancel()
        s.backgroundLoop = Task { @MainActor [weak s] in
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled, let s, s.state.ended == nil, s.lifecycle.mail == nil, let sync = s.mailSync else { return }
                ticks += 1
                let signIn = s.lifecycle.mailTokenNeedsInteraction || s.mailStatus.health().needsSignIn
                let work = signIn ? (ticks % 10 == 0 ? .full : .none)
                    : BackgroundSyncCadence.work(tick: ticks, windowsVisible: false, throttledUntil: s.mailStatus.throttledUntil["me"])
                if work == .full { await sync.syncNow(); await s.calendarSync?.syncNow() }
                else if work == .quick { await sync.quickInbox() }
                if ticks % 2 == 0, !signIn { await sync.wakeSnoozed(); await sync.flush() }   // scheduled sends keep going out
                s.notifier.scheduleBadge()
            }
        }
    }

    // MARK: Ending / locking one session

    /// Removes a non-focused account's session (Settings → Remove, its wipe): stops its engines, ends it; the focused
    /// account and every other session keep running.
    func endBackgroundSession(_ id: String, reason: SessionEndReason) {
        guard session?.accountId != id else { return }
        sessions.end(id, reason: reason)
        MailBadge.shared.drop(id)
    }
}
