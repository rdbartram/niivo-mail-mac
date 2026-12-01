import Foundation
import CryptoKit
import AccountSessions
import CalendarCore
import MailCore
import TrustCore

// MULTI-ACCOUNT-PLAN step 3: concurrent sessions. T8 (wipe isolation on a temp dir), T10 (`SessionSyncPlan.order` +
// the staggered opener), and the behaviour of the hub the app runs: two sessions syncing at once with stub mail
// services, focus switches, revocation / claims on one, lock / unlock, sign-out of one, per-item policy, notification
// payloads, lastFocusedId. Everything here drives the AccountSessions / MailCore / TrustCore code the app calls.

/// A headless session as the app runs it: its own in-memory mail store + engine (stub service), its own label engine.
/// Events go through `SessionHub.route` exactly like `AccountSession.deliverMail`.
@MainActor final class S3Session: HubSession {
    enum Report { case success, failure(AuthFailure, AuthPath) }
    let state: AccountSessionState
    var reportSink: ((Report) -> Void)?
    var suspended = 0
    var endedWith: SessionEndReason?
    var store: MailStore?
    var sync: MailSync?
    let compliance = CachedLabelPolicyEngine()
    var route: (() -> SessionRoute)?
    var focusedSink: ((String, MailChange) -> Void)?
    var background: [MailChange] = []
    init(_ id: String) { state = AccountSessionState(accountId: id) }

    func start(seed: UInt64) {
        let svc = FixtureMailService(seed: seed)
        guard let st = try? MailStore(url: nil, key: SymmetricKey(size: .bits256)) else { return }
        store = st
        let id = state.accountId
        sync = MailSync(service: svc, store: st, compliance: compliance, mailboxes: ["me"], settings: MailSettings(), pageSize: 100) { [weak self] change in
            Task { @MainActor in self?.deliver(change, id: id) }
        }
    }
    func deliver(_ change: MailChange, id: String) {
        switch route?() ?? .dropped {
        case .focused: focusedSink?(id, change)
        case .background: background.append(change)
        case .dropped: break
        }
    }
    func suspend() { suspended += 1; sync = nil; store = nil }
    func end(_ reason: SessionEndReason) { endedWith = reason; sync = nil; store = nil }
}

/// The focused UI model's stand-in: what it shows is only what reached it while focused, tagged with the sender.
@MainActor final class S3FocusedModel {
    var attached: String?
    var received: [(account: String, change: MailChange)] = []
    var shownIds: Set<String> = []
}

@MainActor func runAccounts03ConcurrentTests() async {
    let tA = "aaaaaaaa-0000-4000-8000-00000000000a", tB = "bbbbbbbb-0000-4000-8000-00000000000b"
    let idA = "0a0a0a0a-1111-4000-8000-000000000001.\(tA)", idB = "0b0b0b0b-2222-4000-8000-000000000002.\(tB)"
    let idC = "0c0c0c0c-3333-4000-8000-000000000003.\(tA)"

    func wire(_ hub: SessionHub<S3Session>, _ s: S3Session, _ model: S3FocusedModel) {
        let id = s.state.accountId
        s.route = { [weak hub, weak model] in hub?.route(from: id, attached: model?.attached) ?? .dropped }
        s.focusedSink = { [weak model] acct, change in   // no filter here: `hub.route` alone decides
            guard let model else { return }
            model.received.append((acct, change))
            if case .messages(let ids) = change { model.shownIds.formUnion(ids) }
        }
    }
    func waitEvents() async { for _ in 0..<20 { await Task.yield() }; try? await Task.sleep(for: .milliseconds(30)) }

    // MARK: T10
    section("Accounts 0.3 step 3 T10: SessionSyncPlan.order + staggered open (focused first, one by one)")
    do {
        check(SessionSyncPlan.order(accounts: [idA, idB, idC], focused: idB) == [idB, idA, idC],
              "focused first, then the registry order")
        check(SessionSyncPlan.order(accounts: [idA, idB, idC], focused: idB, excluded: [idC]) == [idB, idA],
              "tombstoned / session-locked accounts are skipped")
        check(SessionSyncPlan.order(accounts: [idA, idB], focused: idB, excluded: [idB]) == [idA],
              "a locked focused account doesn't hold the others back")
        check(SessionSyncPlan.order(accounts: [idA, idB], focused: nil) == [idA, idB] && SessionSyncPlan.order(accounts: [], focused: nil).isEmpty,
              "no focus: registry order; nothing registered: nothing")
        let opener = StaggeredOpener()
        var log: [String] = []
        var inFlight = 0, maxInFlight = 0
        let opened = await opener.run([idB, idA, idC]) { id in
            inFlight += 1; maxInFlight = max(maxInFlight, inFlight)
            log.append("start \(id.prefix(4))")
            try? await Task.sleep(for: .milliseconds(5))
            log.append("end \(id.prefix(4))")
            inFlight -= 1
            return id != idC
        }
        check(opened == [idB, idA] && maxInFlight == 1
              && log == ["start 0b0b", "end 0b0b", "start 0a0a", "end 0a0a", "start 0c0c", "end 0c0c"],
              "the opener runs one session at a time, in order (focused first); a failed open is reported, not retried")
        // Lock during the run: the remaining sessions don't open.
        let opener2 = StaggeredOpener()
        var started: [String] = []
        let run = Task { @MainActor in
            await opener2.run([idA, idB, idC]) { id in
                started.append(id)
                if id == idA { opener2.cancel() }   // the app lock fires while A opens
                return true
            }
        }
        let got = await run.value
        check(started == [idA] && got == [idA] && !opener2.running, "a lock (cancel) stops the remaining opens")
    }

    // MARK: Two sessions sync concurrently; isolation both ways
    section("Accounts 0.3 step 3: two sessions sync concurrently; A's data never shows under B and vice versa")
    let hub = SessionHub<S3Session>()
    let model = S3FocusedModel()
    let a = S3Session(idA), b = S3Session(idB)
    do {
        hub.focusPreference = { [idA, idB] }
        hub.open(a); wire(hub, a, model); model.attached = idA
        hub.open(b, focus: false); wire(hub, b, model)
        check(hub.sessions.count == 2 && hub.focusedId == idA && a.state.ended == nil && b.state.ended == nil,
              "B opens in the background: A keeps focus, both open")
        a.start(seed: 0xA); b.start(seed: 0xB)
        async let pa: Void = a.sync!.syncNow()
        async let pb: Void = b.sync!.syncNow()
        _ = await (pa, pb)
        await waitEvents()
        let aIds = Set(((try? a.store?.messages(folderId: (a.store?.folder(wellKnown: .inbox, mailbox: "me"))?.id ?? "", limit: 500)) ?? []).map(\.id))
        let bCount = ((try? b.store?.messages(folderId: (b.store?.folder(wellKnown: .inbox, mailbox: "me"))?.id ?? "", limit: 500)) ?? []).count
        check(!aIds.isEmpty && bCount > 0, "both sessions synced their own store at the same time")
        check(!model.received.isEmpty && model.received.allSatisfy { $0.account == idA },
              "the focused model (A) received only A's events")
        check(!b.background.isEmpty && a.background.isEmpty, "B's events went to B's background handler, none to A's")
        check(!model.shownIds.isEmpty && model.shownIds.allSatisfy { (try? a.store?.message(id: $0, includeBody: false)) != nil },
              "everything the focused model shows is in A's store")

        // Focus B: A keeps syncing, now in the background; the model shows only B from here on.
        model.attached = nil
        check(hub.focus(idB) && hub.focusedId == idB && a.state.ended == nil && a.suspended == 0 && b.suspended == 0,
              "focus A → B ends and suspends nothing")
        model.attached = idB; model.received = []; model.shownIds = []
        let aBg = a.background.count
        async let qa: Void = a.sync!.syncNow()
        async let qb: Void = b.sync!.syncNow()
        _ = await (qa, qb)
        try? await a.sync?.perform(.markRead(true), on: aIds.first ?? "")
        await waitEvents()
        check(a.background.count > aBg, "after the focus switch A keeps syncing (its events reach its background handler)")
        check(model.received.allSatisfy { $0.account == idB }, "B's focused model received nothing of A")
        check(hub.driver(of: idA) == .backgroundLoop && hub.driver(of: idB) == .uiModel,
              "after the focus switch A's engine is driven by its background loop, B's by the UI model (AppModel.driveSessions)")
        hub.lock(idA, reason: "x")
        check(hub.driver(of: idA) == .none, "a session-locked account has no driver (its loop stops)")
        hub.unlock(idA)
        check(hub.route(from: idA, attached: idB) == .background(idA) && hub.route(from: idB, attached: idB) == .focused
              && hub.route(from: idB, attached: idA) == .background(idB),
              "routing: the focused model gets only the session it is attached to")
    }

    // MARK: Revocation / claims on B leave A live and focused
    section("Accounts 0.3 step 3: a revocation or claims challenge on B leaves A live and focused")
    do {
        let h = SessionHub<S3Session>(), m = S3FocusedModel()
        let a2 = S3Session(idA), b2 = S3Session(idB)
        h.open(a2); wire(h, a2, m); m.attached = idA
        h.open(b2, focus: false); wire(h, b2, m)
        final class N: @unchecked Sendable { var a = 0, b = 0 }
        let n = N()
        a2.state.claims.install(reauth: { _ in n.a += 1 }, unresolved: nil)
        b2.state.claims.install(reauth: { _ in n.b += 1; throw NSError(domain: "t", code: 1) }, unresolved: { _ in })
        let c = #"{"access_token":{"nbf":{"essential":true,"value":"1700000000"}}}"#
        let okB = await b2.state.claims.challenge(c)
        check(!okB && n.b == 1 && n.a == 0 && a2.state.claims.currentClaims == nil && h.focusedId == idA,
              "B's claims challenge fails on B's own episode; A's episode untouched, A focused")
        // The app's enforce: every open session is active (step 3); B's lock suspends B only.
        let enforcer = SessionEnforcer(store: InMemoryTrustStore(), now: { Date() })
        h.onReport = { id, r in
            switch r {
            case .success: enforcer.recordSuccess(account: id, tenantId: Account.tenant(fromHomeAccountId: id) ?? "", clientId: "c")
            case .failure(let f, let p): _ = enforcer.recordFailure(f, path: p, account: id, tenantId: Account.tenant(fromHomeAccountId: id) ?? "", clientId: "c")
            }
            let act = enforcer.evaluate(account: id, policy: .byodDefault, tombstoned: false).action
            switch SessionEffect.of(act, account: id, active: h.isOpen(id), known: enforcer.knownAccounts) {
            case .wipe(let ids, _): for w in ids { h.end(w, reason: .wipe) }
            case .lock(let r): h.lock(id, reason: r)
            case .unlock: h.unlock(id)
            default: break
            }
        }
        a2.reportSink?(.success); b2.reportSink?(.success)
        h.lock(idB, reason: "reauth:grantRevoked")
        check(b2.suspended == 1 && a2.suspended == 0 && h.lockReason(idB) != nil && h.lockReason(idA) == nil
              && h.route(from: idB, attached: idA) == .dropped && h.route(from: idA, attached: idA) == .focused,
              "B's session lock suspends B only (its events dropped); A stays live and focused")
        check(SessionEffect.of(.lock("x"), account: idB, active: h.isOpen(idB), known: []) == .lock("x"),
              "step 3: a background open session is 'active' for the enforcer (its lock applies to it)")
        b2.reportSink?(.failure(AuthFailure(oauthError: "invalid_grant", aadstsCodes: [50105], httpStatus: 400), .interactive))
        check(b2.endedWith == .wipe && a2.state.ended == nil && h.focusedId == idA && h.sessions.count == 1,
              "B revoked (wipe): B's session ends; A stays open and focused")
    }

    // MARK: Lock / unlock
    section("Accounts 0.3 step 3: lock suspends every session; unlock opens the focused one first, then the others")
    do {
        let h = SessionHub<S3Session>()
        let x = S3Session(idA), y = S3Session(idB), z = S3Session(idC)
        h.open(x); h.open(y, focus: false); h.open(z, focus: false)
        h.focus(idB)
        h.suspendAll()
        check(x.suspended == 1 && y.suspended == 1 && z.suspended == 1 && h.sessions.allSatisfy { $0.state.ended == nil }
              && h.focusedId == idB, "the app lock suspends all three; none ends; focus stays on B")
        let order = SessionSyncPlan.order(accounts: [idA, idB, idC], focused: h.focusedId)
        var reopened: [String] = []
        _ = await StaggeredOpener().run(order) { id in reopened.append(id); h.session(id)?.start(seed: 1); return true }
        check(reopened == [idB, idA, idC] && h.sessions.allSatisfy { $0.sync != nil }, "unlock: B (focused) first, then A, then C")
    }

    // MARK: Sign-out of B ends only B; focus moves deterministically
    section("Accounts 0.3 step 3: sign-out of one account ends only its session")
    do {
        let h = SessionHub<S3Session>(), binder = SessionBinder()
        h.binder = binder
        var focusChanges: [String?] = []
        h.onFocusChange = { focusChanges.append($0?.state.accountId) }
        let x = S3Session(idA), y = S3Session(idB), z = S3Session(idC)
        h.focusPreference = { [idC, idA, idB] }
        h.open(x); h.open(y, focus: false); h.open(z, focus: false)
        focusChanges = []
        h.end(idB, reason: .signOut)
        check(y.endedWith == .signOut && x.state.ended == nil && z.state.ended == nil && h.focusedId == idA && focusChanges.isEmpty,
              "signing out B (background) ends only B; focus and the others unchanged, no focus change published")
        h.lock(idC, reason: "offlineGraceExceeded")
        h.end(idA, reason: .signOut)
        check(h.focusedId == idC && focusChanges == [idC], "the focused A signs out: focus moves to the next open one (preference order)")
        let h2 = SessionHub<S3Session>()
        let p = S3Session(idA), q = S3Session(idB), r = S3Session(idC)
        h2.open(p); h2.open(q, focus: false); h2.open(r, focus: false)
        h2.lock(idB, reason: "x")
        h2.end(idA, reason: .signOut)
        check(h2.focusedId == idC, "focus skips a session-locked account when an unlocked one is open")
        check(h2.open(S3Session(idC)) == () && h2.sessions.count == 2 && r.endedWith == .switchAccount,
              "re-opening an open id replaces only that instance")
    }

    // MARK: Per-item policy
    section("Accounts 0.3 step 3: per-item policy resolves to the owning account (A1/A2)")
    do {
        var strict = TrustPolicy.byodDefault; strict.allowCopyOut = false; strict.allowScreenCapture = false
        var loose = TrustPolicy.byodDefault; loose.allowCopyOut = true; loose.allowScreenCapture = true
        var pols = TenantPolicies(device: loose, homeTenant: tB, strictDefault: strict)
        pols.set(TenantPolicyLoad(tenantId: tA, loaded: LoadedPolicy(policy: strict, sources: []), origin: "test"))
        pols.set(TenantPolicyLoad(tenantId: tB, loaded: LoadedPolicy(policy: loose, sources: []), origin: "test"))
        let itemB = ItemPolicy.effective(forAccount: idB, focused: idA, policies: pols, fallback: loose, restrictForPosture: false)
        let itemA = ItemPolicy.effective(forAccount: idA, focused: idB, policies: pols, fallback: loose, restrictForPosture: false)
        check(itemB.allowCopyOut && itemB.allowScreenCapture, "B's item with A focused: B's (loose) policy, not A's")
        check(!itemA.allowCopyOut && !itemA.allowScreenCapture, "A's item with B focused: A's (strict) policy, not B's")
        check(ItemPolicy.effective(forAccount: nil, focused: idB, policies: pols, fallback: strict, restrictForPosture: false).allowCopyOut
              && !ItemPolicy.effective(forAccount: nil, focused: nil, policies: pols, fallback: strict, restrictForPosture: false).allowCopyOut,
              "no owner: the focused account's; no focus: the device fallback")
        check(!ItemPolicy.effective(forAccount: idB, focused: idB, policies: pols, fallback: loose, restrictForPosture: true).allowCopyOut,
              "posture restrict tightens the owner's policy")
        // A4 window sharing: strictest only across the accounts visible in the window.
        let visOnlyB = VisibleAccounts.of(focused: idB, windows: [nil, idB])
        let visAB = VisibleAccounts.of(focused: idB, windows: [idA])
        let ctl: ([String]) -> WindowTrustControls = { ids in
            WindowTrustControls.strictest(ids.map { pols.policy(forTenant: Account.tenant(fromHomeAccountId: $0)) }, fallback: loose)
        }
        check(visOnlyB == [idB] && ctl(visOnlyB).allowScreenCapture, "only B visible: B's capture setting (A open in the background doesn't count)")
        check(visAB == [idB, idA] && !ctl(visAB).allowScreenCapture && !ctl(visAB).allowCopyOut,
              "A's window visible next to B: the window takes the stricter value (A4)")
    }

    // MARK: Notifications
    section("Accounts 0.3 step 3: notifications carry their account; counts are summed")
    do {
        let ia = AccountNotificationPayload.identifier(account: idA, messageId: "m1")
        let ib = AccountNotificationPayload.identifier(account: idB, messageId: "m1")
        check(ia != ib && ia.hasPrefix(AccountNotificationPayload.prefix(account: idA)) && !ib.hasPrefix(AccountNotificationPayload.prefix(account: idA)),
              "the same message id in two accounts: two notifications, each under its account")
        let info = AccountNotificationPayload.info(account: idB, messageId: "m1")
        let any: [AnyHashable: Any] = Dictionary(uniqueKeysWithValues: info.map { (AnyHashable($0.key), $0.value as Any) })
        check(AccountNotificationPayload.account(from: any) == idB && info[AccountNotificationPayload.messageKey] == "m1",
              "the payload names the account (a click / action opens B's session, not the focused one)")
        check(AccountNotificationPayload.identifier(account: nil, messageId: "m1") == "mail:m1", "fixtures keep the 0.2 identifier")
        check(AccountBadge.total([idA: 3, idB: 4, "x": -1]) == 7, "Dock / menu-bar count: the sum over accounts")
    }

    // MARK: lastFocusedId
    section("Accounts 0.3 step 3: AccountRegistry.lastFocusedId (sealed, optional)")
    do {
        let cipher = AESGCMCipher(key: SymmetricKey(size: .bits256))
        var r = AccountRegistry()
        r.add(Account(id: idA, tenantId: tA, username: "a@a")); r.add(Account(id: idB, tenantId: tB, username: "b@b"))
        check(r.lastFocusedId == nil && r.launchFocusId == idA, "no focus recorded: launch focus = default")
        r.noteFocused(idB); r.noteFocused("unknown")
        let back = try? AccountRegistry.open(r.sealed(with: cipher), with: cipher)
        check(back?.lastFocusedId == idB && back?.launchFocusId == idB, "lastFocusedId round-trips through the sealed file and wins at launch")
        let legacy = #"{"accounts":[],"version":1}"#.data(using: .utf8)!
        let old = try? AccountRegistry.open(cipher.seal(legacy), with: cipher)
        check(old != nil && old?.lastFocusedId == nil, "a registry sealed before step 3 decodes (no key) unchanged")
        r.remove(idB)
        check(r.lastFocusedId == nil && r.launchFocusId == idA, "removing the last-focused account clears it")
    }

    // MARK: T8 wipe isolation
    section("Accounts 0.3 step 3 T8: wiping A on a temp dir leaves B's files and session")
    do {
        let root = FileManager.default.temporaryDirectory.appending(path: "t8-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let tomb = root.appending(path: "trust/tombstones", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for id in [idA, idB] {
            for f in AccountStoreNaming.files(id) {
                let u = root.appending(path: f)
                try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? Data("x".utf8).write(to: u)
                try? Data("w".utf8).write(to: URL(fileURLWithPath: u.path + "-wal"))
            }
        }
        let layout = AccountWipeLayout(supportDirectory: root, tombstoneDirectory: tomb)
        let h = SessionHub<S3Session>()
        let sa = S3Session(idA), sb = S3Session(idB)
        h.open(sa); h.open(sb, focus: false)
        h.end(idA, reason: .wipe)   // the app ends A's session first (plan §5), then runs A's executor
        let report = try? layout.executor(account: idA, storeFileNames: AccountStoreNaming.files(idA), vault: nil).wipe(reason: "t8")
        let fm = FileManager.default
        let aGone = AccountStoreNaming.files(idA).allSatisfy { !fm.fileExists(atPath: root.appending(path: $0).path) && !fm.fileExists(atPath: root.appending(path: $0).path + "-wal") }
        let bKept = AccountStoreNaming.files(idB).allSatisfy { fm.fileExists(atPath: root.appending(path: $0).path) && fm.fileExists(atPath: root.appending(path: $0).path + "-wal") }
        check(report != nil && aGone && bKept, "A's store files (+ sidecars) are gone; B's are untouched")
        check(layout.isTombstoned(account: idA) && !layout.isTombstoned(account: idB), "only A is tombstoned")
        check(sa.endedWith == .wipe && sb.state.ended == nil && h.focusedId == idB && h.sessions.count == 1,
              "A's session ended (.wipe); B's session stays open and takes focus")
        check(!root.path.hasPrefix(NSHomeDirectory() + "/Library"), "T8 ran on a temp dir, never the app's support folder")
    }
}
