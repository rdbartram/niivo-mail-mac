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

    // Regression for the removed default: the process-wide value no longer reaches any parser. Set it to A, then read
    // B's label with explicit scopes — never interpreted against A.
    let saved = MIPMetadata.homeTenantId
    MIPMetadata.homeTenantId = tA
    let hdrB = hdr(guid, site: tB)
    check(MIPMetadata.read(hdrB, scope: .none).origin == .tenantUnknown, "T1: .none ignores the global (no fallback to A)")
    check(MIPMetadata.read(hdrB, scope: .tenant(tB)).origin == .home, "T1: B's scope reads B's label as B's while the global says A")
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
    MIPMetadata.homeTenantId = saved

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
    init(_ id: String, claims: ClaimsEpisode) { state = AccountSessionState(accountId: id, claims: claims) }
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

    // MARK: 3. Lock / sign-out / wipe fail closed
    section("Accounts 0.3 step 2: lock, sign-out and wipe still fail closed")
    do {
        let hub = SessionHub<S2Session>()
        let a = S2Session(idA, claims: ClaimsEpisode())
        hub.open(a)
        hub.suspendAll()
        check(a.suspended == 1 && a.content.isEmpty && hub.focused === a && a.state.ended == nil,
              "lock suspends the session (content dropped), it stays open and focused for unlock")
        for (reason, label) in [(SessionEndReason.signOut, "sign-out"), (.wipe, "wipe")] {
            let s = S2Session(idA, claims: ClaimsEpisode())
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
                           ("func tearDownSessionForWipe(", ".wipe"), ("func switchAccount(", ".switchAccount")] {
            check(s2Body(app, fn).contains("dropSessionContent(\(trig))"), "\(fn)…) runs the session teardown (\(trig))")
        }
        check(s2Body(app, "func signOut(").contains("sessions.end(") && s2Body(app, "func tearDownSessionForWipe(").contains("sessions.end(")
              && s2Body(app, "func switchAccount(").contains("sessions.endAll(reason: .switchAccount)")
              && s2Body(app, "func suspendForLock(").contains("session?.suspend()"),
              "sign-out / wipe / switch end the session in the hub; lock suspends it")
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
        let a = S2Session(idA, claims: ClaimsEpisode())
        hub.open(a)
        a.emit(.success)
        let b = S2Session(idB, claims: ClaimsEpisode())
        hub.open(b)   // switch: A ends, B focused
        b.emit(.success)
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
        check(app.contains("AccountStoreNaming.calendarFile(account)") && mail.contains("AccountStoreNaming.mailFile(account)")
              && !app.contains(#"-mail.sqlite""#) && !mail.contains(#").sqlite""#),
              "the app opens its stores through AccountStoreNaming (pinned above)")
    }
}
