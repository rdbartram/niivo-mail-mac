import Foundation
import CalendarCore
import MailCore
import OfficeTools
import TrustCore
import AccountSessions

// MULTI-ACCOUNT-PLAN §8 tests for 0.3 accounts. Step 1: T1 (label tenant without globals).

@MainActor func runAccounts03Tests() async {
    section("Accounts 0.3: label tenant without globals (T1)")
    let tA = "aaaaaaaa-0000-4000-8000-00000000000a", tB = "bbbbbbbb-0000-4000-8000-00000000000b"
    let guid = "c0ffee00-0000-4000-8000-0000000000f1"
    func hdr(_ id: String, site: String?) -> String {
        "MSIP_Label_\(id)_Enabled=true" + (site.map { "; MSIP_Label_\(id)_SiteId=\($0)" } ?? "")
    }
    let hdrA = hdr(guid, site: tA)
    let known = SensitivityLabel(id: guid, name: "T1 Confidential", priority: 1)
    let engKnows = CachedLabelPolicyEngine(labels: [known], synced: true)
    let engEmpty = CachedLabelPolicyEngine(labels: FixtureCalendarService.labels, synced: true)
    func state(_ r: LabelReading, _ eng: CachedLabelPolicyEngine) -> ContentPolicy.LabelState {
        eng.policy(labelId: r.labelId, isPrivate: false, access: .own).labelState
    }

    // LabelScope construction: nil / empty / blank → .none; braces and case normalised.
    check(LabelScope(nil) == .none && LabelScope("") == .none && LabelScope(" ") == .none, "T1: missing tenant → .none")
    check(LabelScope("{\(tA.uppercased())}") == .tenant(tA), "T1: tenant normalised")

    // Same label GUID, tenant A vs tenant B.
    let inA = MIPMetadata.read(hdrA, scope: .tenant(tA)), inB = MIPMetadata.read(hdrA, scope: .tenant(tB))
    check(inA.labelId == guid && inA.origin == .home, "T1: A's label read under A is A's own")
    check(inB.labelId == nil && inB.origin == .foreign, "T1: the same GUID read under B is foreign to B")
    if case .labeled(let l) = state(inA, engKnows) { check(l.id == guid, "T1: under A it resolves to A's label") }
    else { check(false, "T1: under A it resolves to A's label") }
    // Both tenants labelled the message: each scope picks its own.
    let gB = "c0ffee00-0000-4000-8000-0000000000b2"
    let both = hdr(guid, site: tA) + "; " + hdr(gB, site: tB)
    check(MIPMetadata.read(both, scope: .tenant(tA)).labelId == guid && MIPMetadata.read(both, scope: .tenant(tB)).labelId == gB,
          "T1: a message labelled by A and B reads A's label under A, B's under B")
    let byAccount = MIPMetadata.read(hdrA, scope: LabelScope(account: Account(id: "oid.\(tB)", tenantId: tB, username: "b@b.test")))
    check(byAccount.origin == .foreign, "T1: LabelScope(account:) uses that account's own tenant")

    // Fail direction: tenant missing / unknown → unknown label (restricted), never unlabelled.
    for (scope, what) in [(LabelScope.none, ".none"), (LabelScope(nil), "nil"), (LabelScope(""), "empty")] {
        let r = MIPMetadata.read(hdrA, scope: scope)
        check(r.labelId == guid && r.origin == .tenantUnknown, "T1: \(what) tenant keeps the label (tenantUnknown)")
        if case .unknown(let id) = state(r, engEmpty) { check(id == guid, "T1: \(what) tenant → unknown label in the policy") }
        else { check(false, "T1: \(what) tenant → unknown label in the policy, never unlabelled") }
        check(state(MIPMetadata.read(hdr(guid, site: nil), scope: scope), engEmpty) != .unlabeled,
              "T1: \(what) tenant, label without SiteId → not unlabelled")
    }

    // Regression for the removed default. Step 2 deleted the process-wide `MIPMetadata.homeTenantId` (it was write-only
    // since step 1), so no parser can read a global tenant: none exists in the sources, and nothing a read under A's
    // scope does leaks into a later read. Read A's label under A first (any hidden state would now say A), then B's.
    let hdrB = hdr(guid, site: tB)
    let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let parserFiles = ["CalendarCore/GraphCalendarService.swift", "CalendarCore/LabelProvenance.swift", "MailCore/GraphMailService.swift",
                       "CompliantCalendar/AppModel.swift", "CompliantCalendar/PurviewLabelPolicy.swift", "OfficeTools/Backend.swift"]
    let texts = parserFiles.map { (try? String(contentsOf: src.appendingPathComponent($0), encoding: .utf8)) ?? "" }
    check(texts.allSatisfy { !$0.isEmpty && !$0.contains("homeTenantId") && !$0.contains("_homeTenant") },
          "T1: the process-wide MIPMetadata.homeTenantId is gone (no global for any parser to fall back to)")
    check(texts.prefix(2).allSatisfy { !$0.contains("static var ") && !$0.contains("nonisolated(unsafe) static")
                                       && !$0.contains("nonisolated(unsafe) private static") },
          "T1: the label parsers (MIPMetadata, LabelProvenance) hold no mutable static state at all")
    _ = MIPMetadata.read(hdrA, scope: .tenant(tA))
    check(MIPMetadata.read(hdrB, scope: .none).origin == .tenantUnknown, "T1: .none after a read under A: no fallback to A")
    check(MIPMetadata.read(hdrB, scope: .tenant(tB)).origin == .home, "T1: B's scope reads B's label as B's right after a read under A")
    GraphStub.handler = { _ in
        (200, #"{"id":"m1","subject":"s","receivedDateTime":"2026-11-20T08:00:00Z","parentFolderId":"inbox","conversationId":"c1","singleValueExtendedProperties":[{"id":"String {00020386-0000-0000-C000-000000000046} Name msip_labels","value":"\#(hdrB)"}]}"#)
    }
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [GraphStub.self]
    let svcNone = GraphMailService(token: { "t" }, session: URLSession(configuration: cfg), labelScope: .none)
    let mNone = try? await svcNone.message(id: "m1", mailbox: "me")
    check(mNone?.labelId == guid && mNone?.labelOrigin == .tenantUnknown,
          "T1: a service without a tenant reads B's label as unknown-tenant, not as A's foreign (unlabelled)")
    GraphStub.handler = nil

    // OfficeMCP: the tenant comes from the access token's tid; unreadable → .none.
    let dir = FileManager.default.temporaryDirectory.appending(path: "t1-\(UUID().uuidString)", directoryHint: .isDirectory)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let payload = Data(#"{"tid":"\#(tA.uppercased())"}"#.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    let tokenFile = dir.appending(path: "token").path
    try? "eyJhbGciOiJub25lIn0.\(payload).sig\n".write(toFile: tokenFile, atomically: true, encoding: .utf8)
    check(Backend.labelScope(tokenFile: tokenFile) == .tenant(tA), "T1: OfficeMCP resolves the tenant from the token")
    check(Backend.labelScope(tokenFile: dir.appending(path: "missing").path) == .none, "T1: OfficeMCP without a token → .none")

    // Fixture path: sample data carries label ids directly (no tenant parse); they must still resolve as labels,
    // not turn into unknown ("Protected message"). The one deliberate orphan id is the only unknown.
    let fx = FixtureMailService()
    var labelled = 0, unknown: [String] = []
    for mb in FixtureMailService.mailboxes {
        for f in (try? await fx.folders(mailbox: mb)) ?? [] {
            for m in (try? await fx.page(folder: f, before: nil, top: 10_000)) ?? [] where m.labelId != nil {
                labelled += 1
                if case .unknown(let id) = engEmpty.policy(labelId: m.labelId, isPrivate: false, access: .own).labelState {
                    unknown.append(id)
                }
            }
        }
    }
    check(labelled > 0 && Set(unknown) == [FixtureCalendarService.orphanLabelId.lowercased()],
          "T1: fixture labels resolve (\(labelled) labelled, unknown only the deliberate orphan: \(Set(unknown)))")
}

// MARK: - Step 2: AccountSession + SessionHub

/// Stand-in for the app's `AccountSession` (CoreSelfTest can't link the app): the real `AccountSessionState` and
/// `SessionHub`, with the app-only parts (Auth, stores) replaced by counters.
@MainActor final class S2Session: HubSession {
    enum Report { case success, failure(AuthFailure, AuthPath) }
    let state: AccountSessionState
    var reportSink: ((Report) -> Void)?
    var suspended = 0
    var endedWith: SessionEndReason?
    var content: [String] = ["decrypted"]   // what the app's suspend / end drop
    init(_ id: String) { state = AccountSessionState(accountId: id) }
    func suspend() { suspended += 1; content = [] }
    func end(_ reason: SessionEndReason) { endedWith = reason; content = [] }
    func emit(_ r: Report) { reportSink?(r) }
}

private func s2SourcesRoot() -> URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent() }
private func s2Source(_ path: String) -> String {
    (try? String(contentsOf: s2SourcesRoot().appendingPathComponent(path), encoding: .utf8)) ?? ""
}
/// The body of `func <name>` in an app source file (up to the next line starting a declaration at the same indent).
private func s2Body(_ path: String, _ signature: String) -> String {
    let src = s2Source(path)
    guard let r = src.range(of: signature) else { return "" }
    let rest = src[r.lowerBound...]
    let lines = rest.split(separator: "\n", omittingEmptySubsequences: false)
    var out: [Substring] = [lines.first ?? ""]
    for l in lines.dropFirst() {
        if l.hasPrefix("    func ") || l.hasPrefix("    private func ") || l.hasPrefix("    @discardableResult")
            || l.hasPrefix("    // MARK") || l.hasPrefix("    /// ") { break }
        out.append(l)
    }
    return out.joined(separator: "\n")
}

@MainActor func runAccounts03SessionTests() async {
    let tA = "aaaaaaaa-0000-4000-8000-00000000000a", tB = "bbbbbbbb-0000-4000-8000-00000000000b"
    let idA = "0a0a0a0a-1111-4000-8000-000000000001.\(tA)", idB = "0b0b0b0b-2222-4000-8000-000000000002.\(tB)"
    let tenant = tA, client = "client-1"

    // Owner report 2026-12-01: an added account had no visible way to open it in the niivo skin.
    section("Accounts 0.3: an added account can be opened (sidebar picker, View → Account, Settings)")
    let views = s2Source("CompliantCalendar/AccountsViews.swift")
    check(s2Source("CompliantCalendar/MailShell.swift").contains("SidebarAccountsModel.shared.layout(app)")
          && s2Source("CompliantCalendar/MailViews.swift").contains("SidebarAccountsModel.shared.layout(app)"),
          "both sidebars carry an account switcher")
    check(s2Source("CompliantCalendar/CompliantCalendarApp.swift").contains("AccountViewCommands(model: model)"),
          "View → Account lists the accounts whatever state Mail is in")
    check(s2Body("CompliantCalendar/AccountsViews.swift", "struct AccountPickerItems").contains("acc.switchTo(account.id, app: app)")
          && s2Body("CompliantCalendar/AccountsModel.swift", "func switchTo(").contains("app.switchAccount(to: id)"),
          "picking an account runs the existing switch path")
    check(s2Body("CompliantCalendar/AccountsModel.swift", "func switchTo(").contains("focusRevision += 1")
          && s2Source("CompliantCalendar/AccountsModel.swift").contains("_ = focusRevision; return Auth.activeAccountId"),
          "the focused checkmark is observed (UserDefaults alone isn't)")
    check(views.contains("acc.unreadable || !acc.loaded"), "Add Account waits for the registry (an add before load wouldn't be saved)")

    // MARK: 1. Switch A → B leaves nothing of A
    section("Accounts 0.3 step 2: account switch A → B leaves nothing of A")
    do {
        final class Count: @unchecked Sendable { var n = 0 }
        let hub = SessionHub<S2Session>()
        let a = S2Session(idA)
        hub.open(a)
        let aReauth = Count()
        a.state.claims.install(reauth: { _ in aReauth.n += 1 }, unresolved: nil)
        // A's episode: claims "c" re-acquired silently for A's calendar set; A's mail set still pending.
        let c = #"{"access_token":{"nbf":{"essential":true,"value":"1700000000"}}}"#
        let ok = await a.state.claims.challenge(c)
        a.state.claims.resolved(c, scopeKey: "\(idA)|calendar")
        check(ok && a.state.claims.claimsToApply(scopeKey: "\(idA)|mail") == c && a.state.labelScope == .tenant(tA)
              && a.state.purviewTenant == tA && hub.focused?.state.purviewTenant == tA,
              "A live: A's label scope, A's Purview tenant, A's resolved episode with a pending scope set")
        let b = S2Session(idB)
        hub.open(b)   // step 3: B opens and takes focus; A stays open (concurrent sessions)
        check(hub.sessions.count == 2 && hub.focused === b && a.endedWith == nil && a.state.ended == nil
              && a.state.purviewTenant == tA,
              "step 3: after focusing B both sessions are open; A keeps running with its own tenant")
        hub.end(idA, reason: .signOut)   // A signed out: from here on nothing of A is reachable
        let bReauth = Count()
        b.state.claims.install(reauth: { _ in bReauth.n += 1 }, unresolved: nil)
        check(hub.sessions.count == 1 && hub.focused === b && a.endedWith == .signOut && a.state.ended == .signOut,
              "A signed out: only B is open and keeps focus; A ended (.signOut)")
        check(b.state.labelScope == .tenant(tB) && b.state.labelScope != a.state.labelScope, "label scope: B's own tenant, nothing of A")
        check(hub.focused?.state.purviewTenant == tB && a.state.purviewTenant == nil,
              "Purview tenant: B's SiteId for B's outgoing labels; A's session no longer yields A's")
        check(b.state.claims !== a.state.claims, "claims episode: B has its own, not A's")
        check(b.state.claims.claimsToApply(scopeKey: "\(idB)|calendar") == nil && b.state.claims.claimsToApply(scopeKey: "\(idB)|mail") == nil
              && b.state.claims.currentClaims == nil,
              "scope-set bookkeeping: B's token requests carry no claims of A's episode")
        check(a.state.claims.claimsToApply(scopeKey: "\(idA)|mail") == nil && a.state.claims.currentClaims == nil,
              "A's episode ended with its session: its pending scope set no longer gets claims")
        let bOK = await b.state.claims.challenge(c)
        check(bOK && bReauth.n == 1 && aReauth.n == 1,
              "resolved window: the same claims on B run B's own silent attempt (A's 10-min window doesn't answer for B)")
        let lateA = await a.state.claims.challenge(c)
        check(!lateA && aReauth.n == 1, "a late challenge on A's ended episode fails closed (no re-auth of a closed session)")
        a.state.claims.resolved(c, scopeKey: "\(idA)|mail")   // A's in-flight token call returning after the switch
        a.state.claims.install(reauth: { _ in aReauth.n += 1 }, unresolved: nil)
        check(a.state.claims.currentClaims == nil && a.state.claims.claimsToApply(scopeKey: "\(idA)|calendar") == nil,
              "A's ended episode stays ended: a late resolved / install brings nothing back")
        // B never goes live (no cached MSAL account / wiped): the switch ended A first, so nothing stamps A's tenant.
        let hub2 = SessionHub<S2Session>()
        hub2.open(S2Session(idA))
        hub2.endAll(reason: .switchAccount)
        check(hub2.focused == nil && hub2.focused?.state.purviewTenant == nil, "B never goes live: no session, no Purview tenant (not A's)")
        // App: the stamp tenant is read from the focused session (no stored copy), the switch ends A before B's Auth,
        // and re-runs goLive for B.
        let purview = s2Source("CompliantCalendar/PurviewLabelPolicy.swift")
        check(purview.contains("var accountTenant: String? { sessions?.focused?.purviewTenant }")
              && !purview.contains("var accountTenant: String?\n"),
              "app: PurviewPolicy.accountTenant is the focused session's, never stored")
        let sw = s2Body("CompliantCalendar/AppModel.swift", "func switchAccount(")
        let relAt = sw.range(of: "await releaseFocusedUI(.switchAccount)")?.lowerBound, authAt = sw.range(of: "try Auth(config:")?.lowerBound
        check(relAt != nil && authAt != nil && relAt! < authAt! && sw.contains("await goLive(session, config: config)")
              && sw.contains("if sessions.isOpen(id) { await focusAccount(id); return }"),
              "app (step 3): switchAccount releases A's UI before B's Auth exists, focuses an open session, else opens B and runs goLive")
        check(s2Source("CompliantCalendar/AccountSession.swift").contains("auth.claims = st.claims"),
              "app: the session's episode is the one its Auth applies to token requests")
    }

    // MARK: 2. Episodes are per account
    section("Accounts 0.3 step 2: claims episodes are per account")
    do {
        final class Count: @unchecked Sendable { var n = 0 }
        let c = #"{"access_token":{"acrs":{"essential":true,"value":"c1"}}}"#
        let a = AccountSessionState(accountId: idA), b = AccountSessionState(accountId: idB)
        check(a.claims !== b.claims, "two accounts → two episodes")
        let na = Count(), nb = Count()
        a.claims.install(reauth: { _ in na.n += 1 }, unresolved: nil)
        b.claims.install(reauth: { _ in nb.n += 1; throw NSError(domain: "t", code: 1) }, unresolved: nil)
        let okA = await a.claims.challenge(c)
        check(okA && na.n == 1 && b.claims.currentClaims == nil && b.claims.claimsToApply(scopeKey: "\(idB)|calendar") == nil,
              "A's success with claims c doesn't resolve B's (identical claims string)")
        let okB = await b.claims.challenge(c)
        check(!okB && nb.n == 1, "B with the same claims runs its own attempt (and here fails on its own)")
        let againA = await a.claims.challenge(c)
        check(againA && na.n == 1, "B's failure doesn't block A: A's resolved episode still answers")
        // The other direction: A fails, B succeeds.
        let a2 = AccountSessionState(accountId: idA), b2 = AccountSessionState(accountId: idB)
        let n2 = Count()
        var aUnresolved = 0
        a2.claims.install(reauth: { _ in throw NSError(domain: "t", code: 1) }, unresolved: { _ in })
        b2.claims.install(reauth: { _ in n2.n += 1 }, unresolved: nil)
        let f = await a2.claims.challenge(c)
        if !f { aUnresolved += 1 }
        let okB2 = await b2.claims.challenge(c)
        check(aUnresolved == 1 && okB2 && n2.n == 1, "A's failure doesn't block B: B's own silent attempt succeeds")
        let cec = s2Source("CalendarCore/ClaimsEpisode.swift")
        check(!cec.contains("static let shared") && !cec.contains("static var shared"), "no process-wide ClaimsEpisode.shared")
    }

    // MARK: 3. Lock / sign-out / wipe fail closed
    section("Accounts 0.3 step 2: lock, sign-out and wipe still fail closed")
    do {
        let hub = SessionHub<S2Session>()
        let a = S2Session(idA)
        hub.open(a)
        hub.suspendAll()
        check(a.suspended == 1 && a.content.isEmpty && hub.focused === a && a.state.ended == nil,
              "lock suspends the session (content dropped), it stays open and focused for unlock")
        for (reason, label) in [(SessionEndReason.signOut, "sign-out"), (.wipe, "wipe")] {
            let s = S2Session(idA)
            hub.open(s)
            hub.end(idA, reason: reason)
            check(s.endedWith == reason && s.state.ended == reason && hub.focused == nil && hub.sessions.isEmpty
                  && s.state.purviewTenant == nil,
                  "\(label) ends the session: dropped from the hub, no focus, no Purview tenant left")
        }
        // Every trigger resets every focused-only hub that holds decrypted content.
        let needed: Set<SessionTeardownStep> = [.storyHub, .contextPanel, .contextPanelLoads, .promises, .knowledge]
        for t in SessionTeardownTrigger.allCases {
            check(needed.isSubset(of: Set(SessionTeardown.steps(for: t))) && SessionTeardown.steps(for: t).count == SessionTeardownStep.allCases.count,
                  "teardown on \(t.rawValue) resets StoryHub, ContextPanelHub + its loads, PromisesModel, KnowledgeHub")
        }
        // The app runs those steps (exhaustive switch, compile-enforced) on every path that ends or suspends content.
        let app = "CompliantCalendar/AppModel.swift"
        let drop = s2Body(app, "func dropSessionContent(")
        check(drop.contains("StoryHub.shared.close()") && drop.contains("ContextPanelHub.shared.reset()")
              && drop.contains("ContextPanelHub.shared.loads.reset()") && drop.contains("promises.reset()")
              && drop.contains("KnowledgeHub.shared.reset()") && !drop.contains("default:"),
              "AppModel.dropSessionContent maps every step to its hub reset (no default case)")
        for (fn, trig) in [("func suspendForLock(", ".lock"), ("func signOut(", ".signOut"),
                           ("func tearDownSessionForWipe(", ".wipe")] {
            check(s2Body(app, fn).contains("dropSessionContent(\(trig))"), "\(fn)…) runs the session teardown (\(trig))")
        }
        check(s2Body(app, "func signOut(").contains("sessions.end(") && s2Body(app, "func tearDownSessionForWipe(").contains("sessions.end(")
              && s2Body("CompliantCalendar/AccountSessionsLive.swift", "    func releaseFocusedUI(").contains("dropSessionContent(trigger)")
              && s2Body(app, "func suspendForLock(").contains("sessions.suspendAll()"),
              "sign-out / wipe end the session in the hub; a focus change drops the UI teardown; lock suspends every session")
        // A context-panel load that finishes after the lock is dropped, never cached or shown.
        let loads = ContextPanelLoads()
        let late = ContextPanelLoaded(recipients: [], people: [], promises: [], promiseSources: [:])
        let pending = Task { @MainActor in
            await loads.parts("k", load: { try? await Task.sleep(for: .milliseconds(40)); return late })
        }
        try? await Task.sleep(for: .milliseconds(5))
        loads.reset()   // lock (ContextPanelHub.reset → loads.reset, and the explicit .contextPanelLoads step)
        let got = await pending.value
        check(got == nil && !loads.isFresh("k"), "a context-panel load finishing after the lock is dropped (not returned, not cached)")
    }

    // MARK: 4. The enforcer receives every session's reports; a revocation ends the session
    section("Accounts 0.3 step 2: session reports reach the enforcer; revocation ends the session")
    do {
        let enforcer = SessionEnforcer(store: InMemoryTrustStore(), now: { Date() })
        let hub = SessionHub<S2Session>()
        var received: [String] = []
        // Mirrors AppModel: sessions.onReport → handleSession (record) → enforce (evaluate → SessionEffect → wipe ends it).
        hub.onReport = { id, r in
            received.append(id)
            switch r {
            case .success: enforcer.recordSuccess(account: id, tenantId: tenant, clientId: client)
            case .failure(let f, let p): _ = enforcer.recordFailure(f, path: p, account: id, tenantId: tenant, clientId: client)
            }
            let action = enforcer.evaluate(account: id, policy: .byodDefault, tombstoned: false).action
            if case .wipe(let ids, _) = SessionEffect.of(action, account: id, active: hub.focusedId == id, known: enforcer.knownAccounts) {
                for w in ids { hub.end(w, reason: .wipe) }
            }
        }
        let a = S2Session(idA)
        hub.open(a)
        a.emit(.success)
        let b = S2Session(idB)
        hub.open(b)   // step 3: B focused, A stays open
        b.emit(.success)
        hub.end(idA, reason: .switchAccount)
        a.emit(.success)   // a late result from A's auth still reaches the enforcer
        check(received == [idA, idB, idA] && Set(enforcer.knownAccounts).isSuperset(of: [idA, idB]),
              "every session's reports reach the enforcer, a late one from an ended session too")
        // B is revoked (interactive "not assigned" on a tenant + client seen before → wipe at once).
        b.emit(.failure(AuthFailure(oauthError: "invalid_grant", aadstsCodes: [50105], httpStatus: 400), .interactive))
        check(b.endedWith == .wipe && b.state.ended == .wipe && hub.focused == nil && hub.sessions.isEmpty,
              "a revocation reported through the session's sink ends that session (.wipe)")
        check(a.endedWith == .switchAccount, "A ended with the switch, not with B's wipe")
        // The mapping the app's enforce() uses.
        check(SessionEffect.of(.lock("x"), account: idA, active: true, known: []) == .lock("x")
              && SessionEffect.of(.lock("x"), account: idA, active: false, known: []) == .none
              && SessionEffect.of(.reauthPrompt("mfa"), account: idA, active: true, known: []) == .prompt
              && SessionEffect.of(.none, account: idA, active: true, known: []) == .unlock
              && SessionEffect.of(.wipe(scope: .account(idB), reason: "r"), account: idB, active: false, known: []) == .wipe([idB], reason: "r")
              && SessionEffect.of(.wipe(scope: .device, reason: "r"), account: idA, active: true, known: [idB]) == .wipe([idA, idB].sorted(), reason: "r"),
              "SessionEffect: lock / prompt only for the active account, wipe for any, device = every known account")
        // App wiring: the Auth's onSession goes through the session into the hub, and the hub into handleSession.
        let sess = s2Source("CompliantCalendar/AccountSession.swift"), appM = s2Source("CompliantCalendar/AppModel.swift")
        check(sess.contains("auth.onSession = {") && sess.contains("sink?(ev)")
              && appM.contains("sessions.onReport = { [weak self] id, ev in self?.handleSession(ev"),
              "app: Auth.onSession → AccountSession → SessionHub.onReport → handleSession (the trust wiring)")
        check(s2Body("CompliantCalendar/TrustWiring.swift", "func enforce(account").contains("SessionEffect.of("),
              "app: enforce() acts on SessionEffect.of")
    }

    // MARK: 5. Nothing persisted is renamed
    section("Accounts 0.3 step 2: persisted names unchanged (0.2.0 users keep cache and sign-in)")
    do {
        let id = "0a0a0a0a-1111-4000-8000-000000000001.\(tA)"
        check(AccountStoreNaming.safeName(id) == id, "safe name of a home-account id is the id itself")
        check(AccountStoreNaming.safeName("a b/c+d@e") == "a_b_c_d_e", "safe name replaces everything outside [A-Za-z0-9.-]")
        check(AccountStoreNaming.calendarFile(id) == "0a0a0a0a-1111-4000-8000-000000000001.aaaaaaaa-0000-4000-8000-00000000000a.sqlite"
              && AccountStoreNaming.mailFile(id) == "0a0a0a0a-1111-4000-8000-000000000001.aaaaaaaa-0000-4000-8000-00000000000a-mail.sqlite",
              "store files: <id>.sqlite and <id>-mail.sqlite")
        check(AccountStoreNaming.registryFile == "accounts.sealed" && AccountStoreNaming.registryKeyOwner == "accounts-registry",
              "registry: accounts.sealed, key owner accounts-registry")
        check(KeychainCacheKey.service == "ai.niivo.mail.cachekey", "legacy Keychain cache-key service")
        check(VaultPurpose.allCases.map(\.rawValue) == ["calendar-cache", "mail-cache", "mail-index", "audit", "account-registry"],
              "vault purposes")
        check(AccountWipeLayout.vaultSlots(account: "x@y.z") == ["x_y.z/calendar-cache", "x_y.z/mail-cache", "x_y.z/mail-index",
                                                                 "x_y.z/audit", "x_y.z/account-registry"],
              "vault slots: <safe>/<purpose>")
        let root = URL(fileURLWithPath: "/tmp/s2-pin")
        check(AccountWipeLayout(supportDirectory: root, tombstoneDirectory: root.appending(path: "t")).tombstoneURL(account: "x@y.z").lastPathComponent
              == "x_y.z.json", "tombstone file: <safe>.json")
        let base = InMemoryTrustStore()
        AccountScopedTrustStore(base: base, account: "x@y.z").set(Data([1]), forKey: "k")
        check(base.data(forKey: "acct.x_y.z.k") == Data([1]), "trust state keys: acct.<safe>.<key>")
        // App-only names, by source (CoreSelfTest can't link the app).
        let auth = s2Source("CompliantCalendar/Auth.swift"), ring = s2Source("CompliantCalendar/CacheKeyring.swift")
        let life = s2Source("CompliantCalendar/AppLifecycle.swift"), app = s2Source("CompliantCalendar/AppModel.swift")
        let mail = s2Source("CompliantCalendar/MailModel.swift")
        check(auth.contains(#"forKey: "accounts.activeId""#) && auth.contains(#"forKey: "auth.caeCP1""#)
              && life.contains(#"forKey: "mail.startedBefore""#), "UserDefaults: accounts.activeId, auth.caeCP1, mail.startedBefore")
        check(auth.contains(#"redirectUri: "msauth.\(AppConfig.bundleId)://auth""#)
              && auth.contains(#"\(team).com.microsoft.identity.universalstorage""#)
              && auth.contains("if let sharedApp { return sharedApp }"),
              "MSAL: one shared application, same redirect URI and cache keychain group")
        check(ring.contains(#"service: "ai.niivo.mail.vault-fallback", account: "vault-key""#)
              && ring.contains(#""\(safeName(account))/\(p.rawValue)""#) && ring.contains("AccountStoreNaming.safeName(account)"),
              "vault fallback Keychain item and keyring slot format")
        check(auth.contains(#".appending(path: "CompliantCalendar", directoryHint: .isDirectory)"#)
              && ring.contains(#"AppConfig.supportDir.appending(path: "vault", directoryHint: .isDirectory)"#),
              "directories: Application Support/CompliantCalendar and its vault/")
        check(app.contains("AccountStoreNaming.calendarFile(account)") && mail.contains("AccountStoreNaming.mailFile(account)")
              && !app.contains(#"-mail.sqlite""#) && !mail.contains(#").sqlite""#),
              "the app opens its stores through AccountStoreNaming (pinned above)")
    }
}

// MARK: - Hubs follow the focused session (sign-out / wipe / switch)

/// Stand-in for an app Auth: only the tenant it was built for matters here.
private final class HubStubAuth { let tenant: String; init(_ t: String) { tenant = t } }
/// A service "built from" an Auth and a label scope (what every app hub's Graph service captures).
private struct HubStubService: Equatable { let tenant: String; let scope: LabelScope }

@MainActor func runAccounts03HubTests() async {
    let tA = "aaaaaaaa-0000-4000-8000-00000000000a", tB = "bbbbbbbb-0000-4000-8000-00000000000b"
    let idA = "0a0a0a0a-1111-4000-8000-000000000001.\(tA)", idB = "0b0b0b0b-2222-4000-8000-000000000002.\(tB)"
    let authA = HubStubAuth(tA), authB = HubStubAuth(tB)
    func make(_ s: S2Session, _ auth: HubStubAuth) -> (SessionBoundHubID) -> Any? {
        { _ in HubStubService(tenant: auth.tenant, scope: s.state.labelScope) }
    }
    func held(_ b: SessionBinder) -> [SessionBoundHubID: HubStubService] {
        var out: [SessionBoundHubID: HubStubService] = [:]
        for id in SessionBoundHubID.allCases { if let v = b.value(id, as: HubStubService.self) { out[id] = v } }
        return out
    }
    let all = SessionBoundHubID.allCases
    check(Set(all.map(\.rawValue)) == ["people", "tasks", "presence", "drive", "compose", "findTime", "groupFiles", "searchFolders",
                                       "groups", "mailboxDirectory"],
          "hubs: People, Tasks, Presence, Drive, Compose, FindTime, group files, search folders, Groups, mailbox directory")

    // MARK: 1. Switch A → B
    section("Accounts 0.3 hubs: after a switch A → B no hub holds a service of A's Auth or label scope")
    do {
        let binder = SessionBinder(), hub = SessionHub<S2Session>()
        hub.binder = binder
        var detaches = 0, focus: [String?] = []
        binder.onDetach = { detaches += 1 }
        hub.onFocusChange = { focus.append($0?.state.accountId) }
        let a = S2Session(idA)
        hub.open(a)
        check(held(binder).isEmpty && binder.current == nil, "a freshly opened session has no hubs until it is live")
        let bA = hub.bindHubs(to: a, make: make(a, authA))
        check(bA?.accountId == idA && held(binder).count == all.count
              && held(binder).values.allSatisfy { $0 == HubStubService(tenant: tA, scope: .tenant(tA)) },
              "A live: every hub holds a service built from A's Auth and label scope")
        check(hub.bindHubs(to: a, make: { _ in HubStubService(tenant: "other", scope: .none) }) == bA
              && held(binder).values.allSatisfy { $0.tenant == tA }, "binding A again is a no-op (same binding, same services)")
        let b = S2Session(idB)
        hub.open(b)   // focus A → B (step 3: A stays open), B not yet live
        check(held(binder).isEmpty && binder.current == nil && a.state.ended == nil,
              "focus change: every hub is empty before B is live (detached inside SessionHub.open, synchronously); A keeps running")
        check(focus.last == .some(idB) && detaches >= 2,
              "the focus change is published (MailModel detaches) and the hubs' UI state is dropped")
        check(hub.bindHubs(to: a, make: make(a, authA)) == nil && held(binder).isEmpty,
              "A, open but not focused, can't take the hubs back")
        let bB = hub.bindHubs(to: b, make: make(b, authB))
        let now = held(binder)
        check(bB?.accountId == idB && now.count == all.count
              && now.values.allSatisfy { $0 == HubStubService(tenant: tB, scope: .tenant(tB)) },
              "B live: every hub holds B's service, built from B's Auth and label scope")
        check(!now.values.contains { $0.tenant == tA || $0.scope == .tenant(tA) }, "no hub holds anything built from A's Auth or scope")
        // A late write from A's binding (a consent probe or a load that finished after the switch) is dropped.
        check(!binder.set(.mailboxDirectory, HubStubService(tenant: tA, scope: .tenant(tA)), for: bA!)
              && binder.value(.mailboxDirectory, as: HubStubService.self)?.tenant == tB && !binder.isCurrent(bA),
              "a late write for A's binding is dropped; A's binding is never current again")
        check(binder.binding(of: .people) == bB && bB!.key != bA!.key, "B's binding owns the hubs (cache owner key differs from A's)")
    }

    // MARK: 2. B never goes live
    section("Accounts 0.3 hubs: if B never goes live, the hubs are empty (never A's)")
    do {
        let binder = SessionBinder(), hub = SessionHub<S2Session>()
        hub.binder = binder
        let a = S2Session(idA)
        hub.open(a)
        let bA = hub.bindHubs(to: a, make: make(a, authA))
        let b = S2Session(idB)
        hub.open(b)   // B's probe / enforce then locks or wipes it: no bindHubs
        check(held(binder).isEmpty && binder.current == nil, "B opened but not live: no hub holds a service")
        hub.end(idB, reason: .wipe)   // B wiped at enforce
        check(held(binder).isEmpty && hub.focused === a, "B wiped before going live: still empty, focus back on A (not yet rebound)")
        check(hub.bindHubs(to: b, make: make(b, authB)) == nil && !binder.set(.people, HubStubService(tenant: tA, scope: .tenant(tA)), for: bA!),
              "an ended B can't bind, and A's old binding can't write either")
        // Switch to an account that isn't signed in (Auth has no account → no session opened at all).
        let hub2 = SessionHub<S2Session>(), binder2 = SessionBinder()
        hub2.binder = binder2
        let a2 = S2Session(idA)
        hub2.open(a2); hub2.bindHubs(to: a2, make: make(a2, authA))
        hub2.endAll(reason: .switchAccount)
        check(held(binder2).isEmpty && hub2.focused == nil, "switch to an account needing sign-in: endAll leaves every hub empty")
        // A non-focused open session can't bind (only the focused one is live in step 2).
        let hub3 = SessionHub<S2Session>(), binder3 = SessionBinder()
        hub3.binder = binder3
        let x = S2Session(idA)
        hub3.open(x)
        let y = S2Session(idB)
        hub3.open(y)
        check(hub3.bindHubs(to: x, make: make(x, authA)) == nil, "only the focused, open session binds")
        let nobinder = SessionHub<S2Session>()
        let z = S2Session(idA); nobinder.open(z)
        check(nobinder.bindHubs(to: z, make: make(z, authA)) == nil, "no binder installed: nothing binds (fail closed)")
    }

    // MARK: 3. Account-keyed caches
    section("Accounts 0.3 hubs: account-keyed caches are empty or keyed after a switch")
    do {
        let binder = SessionBinder(), hub = SessionHub<S2Session>()
        hub.binder = binder
        let cache = Org02ListCache()
        let a = S2Session(idA)
        hub.open(a)
        let bA = hub.bindHubs(to: a, make: make(a, authA))!
        cache.bind(owner: bA.key)
        let row = MailMessage(id: "m-a", folderId: "inbox", conversationId: "c-a", subject: "A's mail", from: nil, received: Date())
        check(cache.set(.screener(mailbox: "me"), [row], owner: bA.key) && cache.setTitle("A folder", for: "sf-a", owner: bA.key)
              && cache.rows(.screener(mailbox: "me")).count == 1, "A's rows are cached under A's binding")
        let b = S2Session(idB)
        hub.open(b)
        let bB = hub.bindHubs(to: b, make: make(b, authB))!
        cache.bind(owner: bB.key)   // Organise02.attach for B
        check(cache.rows(.screener(mailbox: "me")).isEmpty && cache.title(for: "sf-a") == nil, "B's owner starts empty: none of A's rows or titles")
        check(!cache.set(.feed(mailbox: "me"), [row], owner: bA.key) && cache.rows(.feed(mailbox: "me")).isEmpty
              && !cache.setTitle("A folder", for: "sf-a", owner: bA.key),
              "a refresh computed for A that lands after the switch is dropped")
        cache.reset()
        check(cache.owner == nil && !cache.set(.feed(mailbox: "me"), [row], owner: nil) && !cache.set(.feed(mailbox: "me"), [row], owner: bB.key),
              "reset (teardown): no owner, every write dropped until the next attach")
        // Every trigger clears every cache step; the app maps each one (exhaustive, no default).
        let caches: Set<SessionTeardownStep> = [.avatars, .conversation, .meetingBrief, .listLabelRanks, .org02Lists, .readerExtras, .today,
                                                .messageWindows, .calendarExtras, .rsvp, .inlineEventEdit, .triageTrainer]
        for t in SessionTeardownTrigger.allCases {
            check(caches.isSubset(of: Set(SessionTeardown.steps(for: t))), "teardown on \(t.rawValue) clears every account-keyed cache")
        }
        let drop = s2Body("CompliantCalendar/AppModel.swift", "func dropSessionContent(")
        check(["AvatarCache.shared.reset()", "HoverCardModel.shared.shown = nil", "ConversationHub.shared.reset()",
               "MeetingBriefModel.shared.close()", "ListLabelRanks.shared.reset()", "Org02ListCache.shared.reset()",
               "ReaderExtras.dropAll()", "TodayModel.shared.reset()", "MessageWindows.shared.readers = [:]",
               "SearchReaderState.shared.opened = nil", "CalendarExtras.shared.reset()", "RSVPState.shared.reset()",
               "InlineEventEdit.shared.cancel()", "TriageTrainer.shared.reset()"].allSatisfy(drop.contains) && !drop.contains("default:"),
              "AppModel.dropSessionContent clears AvatarCache, hover card, ConversationHub, MeetingBrief, ListLabelRanks, Org02 lists, reader extras, Today")
        let org = s2Source("CompliantCalendar/Organise02.swift")
        check(org.contains("Org02ListCache.shared.bind(owner: cacheOwner)") && !org.contains("r.screenerRows)\n")
              && org.contains("owner: owner)") && org.contains("guard gen == searchFolderGen else { return }   // detached meanwhile"),
              "Organise02 writes its list cache under its own binding; a late search-folder load is dropped")
        let av = s2Source("CompliantCalendar/MailAvatars.swift"), ppl = s2Source("CompliantCalendar/PeopleHub.swift")
        check(av.contains("guard !stale() else { return }") && ppl.contains("guard SessionBinder.shared.isCurrent(bound) else { return }   // a lookup of the previous session")
              && ppl.contains("guard SessionBinder.shared.isCurrent(bound) else { return nil }   // previous session's photo"),
              "avatar / photo / presence lookups finishing after a switch never land in the cache")
    }

    // MARK: 3b. The typed read-through with the app's real value shapes
    section("Accounts 0.3 hubs: the binder hands back the app's real value shapes")
    do {
        struct Wrapped<S> { let service: S; var grant: (() async throws -> Void)? }   // shape of the app's HubService<S>
        let binder = SessionBinder(), hub = SessionHub<S2Session>()
        hub.binder = binder
        let a = S2Session(idA)
        hub.open(a)
        let token: GraphHTTP.TokenProvider = { "tok-\(tA)" }
        let mailSvc = GraphMailService(token: { "tok" }, labelScope: a.state.labelScope)
        let fixtureList = ["x"]
        let b = hub.bindHubs(to: a) { id in
            switch id {
            case .groupFiles: return token
            case .searchFolders: return mailSvc as MailSearchFolderService
            case .people: return Wrapped<any MailSearchFolderService>(service: mailSvc, grant: { })
            case .compose: return fixtureList as [String]
            default: return nil
            }
        }
        let t = binder.value(.groupFiles, as: GraphHTTP.TokenProvider.self)
        let got = await (try? t?()) ?? nil
        check(got == "tok-\(tA)", "a token-provider closure round-trips (GroupManage.filesToken shape)")
        let sf = binder.value(.searchFolders, as: (any MailSearchFolderService).self)
        check(sf != nil && (sf as? ListHeaderSource) != nil && (sf as? GraphMailService) === mailSvc,
              "a GraphMailService stored as MailSearchFolderService reads back as one (and as ListHeaderSource)")
        let w = binder.value(.people, as: Wrapped<any MailSearchFolderService>.self)
        check(w != nil && w?.grant != nil, "a generic wrapper over an existential round-trips (HubService<S> shape)")
        check(binder.value(.people, as: Wrapped<GraphMailService>.self) == nil && binder.value(.compose, as: [String].self) == ["x"],
              "a mismatched type reads nil (the app's builders annotate the exact type each hub reads)")
        hub.end(idA, reason: .switchAccount)
        check(binder.value(.groupFiles, as: GraphHTTP.TokenProvider.self) == nil && b != nil, "and all of it is gone after the switch")
        // The app builds each hub with the exact type its read-through asks for.
        let sess = s2Source("CompliantCalendar/AccountSession.swift")
        let pairs = [("HubService<PeopleService>(service:", "value(.people, as: HubService<PeopleService>.self)"),
                     ("HubService<TodoService>(service:", "value(.tasks, as: HubService<TodoService>.self)"),
                     ("HubService<DriveService>(", "value(.drive, as: HubService<DriveService>.self)"),
                     ("as ComposeService", "var service: ComposeService? { SessionBinder.shared.value(.compose) }"),
                     ("as MailSearchFolderService", "var searchService: MailSearchFolderService? { SessionBinder.shared.value(.searchFolders) }"),
                     ("let t: GraphHTTP.TokenProvider =", "var filesToken: GraphHTTP.TokenProvider? { SessionBinder.shared.value(.groupFiles) }")]
        let hubsSrc = ["PeopleHub.swift", "DrivePicker.swift", "ComposerAssist.swift", "Organise02.swift", "GroupManage.swift"]
            .map { s2Source("CompliantCalendar/\($0)") }.joined()
        check(pairs.allSatisfy { sess.contains($0.0) && hubsSrc.contains($0.1) }, "app: each builder's type matches its hub's read-through")
    }

    // MARK: 4. Lock / sign-out / wipe fail closed
    section("Accounts 0.3 hubs: lock, sign-out and wipe leave the hubs empty")
    do {
        let binder = SessionBinder(), hub = SessionHub<S2Session>()
        hub.binder = binder
        let a = S2Session(idA)
        hub.open(a)
        let b1 = hub.bindHubs(to: a, make: make(a, authA))
        hub.suspendAll(); binder.detach()   // AppModel.suspendForLock: session suspended, hubs detached
        check(held(binder).isEmpty && hub.focused === a, "lock: no hub keeps a service; the session stays focused")
        let b2 = hub.bindHubs(to: a, make: make(a, authA))   // unlock → openLiveStore → bindSessionHubs
        check(b2 != nil && b2 != b1 && held(binder).count == all.count && !binder.isCurrent(b1),
              "unlock rebinds with a new binding (a load started before the lock can't land)")
        for reason in [SessionEndReason.signOut, .wipe, .removed] {
            hub.end(idA, reason: reason)
            check(held(binder).isEmpty && binder.current == nil, "\(reason.rawValue): every hub empty")
            let s = S2Session(idA); hub.open(s); hub.bindHubs(to: s, make: make(s, authA))
        }
        // App: every hub reads its service through the binder (no stored copy) and the one path builds them.
        let src = { (f: String) in s2Source("CompliantCalendar/\(f)") }
        let reads: [(String, String)] = [
            ("PeopleHub.swift", "var service: PeopleService? { SessionBinder.shared.value(.people"),
            ("PeopleHub.swift", "var service: TodoService? { SessionBinder.shared.value(.tasks"),
            ("PeopleHub.swift", "private var cache: PresenceCache? { SessionBinder.shared.value(.presence"),
            ("DrivePicker.swift", "var service: DriveService? { SessionBinder.shared.value(.drive"),
            ("ComposerAssist.swift", "var service: ComposeService? { SessionBinder.shared.value(.compose) }"),
            ("FindTime.swift", "var client: FindMeetingTimesClient? { SessionBinder.shared.value(.findTime) }"),
            ("GroupManage.swift", "var filesToken: GraphHTTP.TokenProvider? { SessionBinder.shared.value(.groupFiles) }"),
            ("Organise02.swift", "var searchService: MailSearchFolderService? { SessionBinder.shared.value(.searchFolders) }"),
            ("GroupsModel.swift", "private var service: GroupsService? { SessionBinder.shared.value(.groups"),
            ("MailboxManager.swift", "private var directory: MailboxDirectory? { SessionBinder.shared.value(.mailboxDirectory"),
        ]
        for (f, line) in reads { check(src(f).contains(line), "\(f): \(line.prefix(48))… reads through SessionBinder") }
        let stored = ["@ObservationIgnored private(set) var service:", "@ObservationIgnored var client:", "@ObservationIgnored var filesToken",
                      "@ObservationIgnored var searchService", "@ObservationIgnored private var cache: PresenceCache?",
                      "@ObservationIgnored private var directory:", "@ObservationIgnored private var service: GroupsService?"]
        let hubFiles = ["PeopleHub.swift", "DrivePicker.swift", "ComposerAssist.swift", "FindTime.swift", "GroupManage.swift",
                        "Organise02.swift", "GroupsModel.swift", "MailboxManager.swift"]
        check(hubFiles.allSatisfy { f in stored.allSatisfy { !src(f).contains($0) } }, "no hub keeps a stored service")
        let all = hubFiles.map(src).joined() + src("AppModel.swift") + src("MailModel.swift") + src("ComposerAssistModel.swift")
        check(!all.contains("configurePeopleLive") && !all.contains("configureLiveExtras") && !all.contains("configureComposeLive")
              && !all.contains("PeopleHubAccount") && !all.contains("Organise02.shared.searchService ="),
              "no ad-hoc configure path is left (one rebind path)")
        let sess = src("AccountSession.swift")
        let live = s2Body("CompliantCalendar/AccountSession.swift", "    private static func liveHub(")
        check(sess.contains("sessions.binder = SessionBinder.shared") && sess.contains("sessions.onFocusChange = { [weak self] _ in\n            self?.mail.detachSession()")
              && sess.contains("sessions.bindHubs(to: session, make:") && live.contains("let auth = session.auth, claims = session.claims, scope = session.labelScope")
              && !live.contains("self.auth") && !live.contains("auth.claims"),
              "app: the binder is the SessionHub's; live services come from the focused session's Auth, episode and scope only")
        let detach = s2Body("CompliantCalendar/AccountSession.swift", "    func detachSessionHubs(")
        check(detach.contains("PeopleHub.shared.detach()") && detach.contains("PresenceHub.shared.detach()") && !detach.contains("default:"),
              "app: detachSessionHubs is exhaustive over the hub ids")
        let app = "CompliantCalendar/AppModel.swift"
        check(s2Body(app, "func suspendForLock(").contains("SessionBinder.shared.detach()")
              && s2Body(app, "private func openLiveStore(").contains("bindSessionHubs()")
              && s2Body(app, "private func openLiveStore(").contains("guard self.session === session, session.state.ended == nil else { return }"),
              "app: lock detaches; the session binds only once its store opened (and only if it's still the focused one)")
        let start = s2Body(app, "func startMailIfNeeded(")
        check(start.contains("guard self.session === session, session.state.ended == nil else { return }")
              && start.contains("guard mail.attach(session: session) else { return }"),
              "app: a switch during Mail's start can't re-attach the previous session")
        let mail = src("MailModel.swift")
        check(mail.contains("    private(set) var session: AccountSession?") && !mail.contains("weak var session: AccountSession?")
              && s2Body("CompliantCalendar/MailModel.swift", "func detachSession(").contains("sessionlessSync = nil; sessionlessStore = nil")
              && s2Body("CompliantCalendar/MailModel.swift", "func startLive(").components(separatedBy: "guard stillAttached(session)").count >= 4,
              "MailModel: the session is observed and detached explicitly; startLive re-checks it after every await")
        check(mail.contains("Task { @MainActor in owner?.deliverMail(change) }")
              && s2Body("CompliantCalendar/MailModel.swift", "func deliver(").contains("guard session === from, from.state.ended == nil else { return }"),
              "MailModel (step 3): a live engine reports through its session; an event of another session never lands here")
        check(start.contains("guard bindSessionHubs() != nil else { return }"), "app: Mail starts only with its session's hubs bound")
    }
}
