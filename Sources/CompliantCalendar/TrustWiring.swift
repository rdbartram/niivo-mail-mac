import Foundation
import CalendarCore
import TrustCore
import MailCore
import AccountSessions
@preconcurrency import MSAL

// TRUST-WIRING: the app side of revocation / offline grace / wipe group / per-account wipe. All decisions are made by
// TrustCore (`SessionEnforcer`, `TrustEnforcement`, `AccountWipeLayout`, self-tested in CoreSelfTest); this file only
// feeds it MSAL/Graph results and carries out the returned action. Live mode only: fixtures never reach it.

// MARK: - MSAL error → TrustCore AuthFailure

extension AuthFailure {
    /// `AuthFailure(error:)` scans every string for AADSTS codes; this adds the fields from MSAL's own userInfo
    /// constants (MSALError.h: MSALOAuthErrorKey, MSALOAuthSubErrorKey, MSALHTTPResponseCodeKey, MSALSTSErrorCodesKey),
    /// so classification doesn't depend on guessed key strings. MSAL's interaction-required code (-50002) without an
    /// OAuth error becomes "interaction_required" (a prompt, never transient).
    init(msal error: Error) {
        self.init(error: error)
        let ns = error as NSError
        let info = ns.userInfo
        if let o = info[MSALOAuthErrorKey] as? String { oauthError = o }
        if let s = info[MSALOAuthSubErrorKey] as? String { subError = s }
        if let n = info[MSALHTTPResponseCodeKey] as? NSNumber { httpStatus = n.intValue }
        else if let t = info[MSALHTTPResponseCodeKey] as? String, let n = Int(t) { httpStatus = n }
        if let codes = info[MSALSTSErrorCodesKey] as? [Any] {
            for c in codes {
                if let n = (c as? NSNumber)?.intValue ?? (c as? String).flatMap({ Int($0) }), !aadstsCodes.contains(n) {
                    aadstsCodes.append(n)
                }
            }
        }
        if ns.domain == MSALErrorDomain, ns.code == -50002, oauthError == nil { oauthError = "interaction_required" }
        // MSAL replayed a cached server error (throttling cache) instead of asking Entra again: not an independent
        // signal, so it can't be a second revocation strike. Treated as transient.
        if (info[MSALThrottlingCacheHitKey] as? NSNumber)?.boolValue == true || (info[MSALThrottlingCacheHitKey] as? Bool) == true {
            aadstsCodes = []; oauthError = nil; subError = nil; httpStatus = nil; isNetworkError = true
        }
    }

    /// The user closed the sign-in sheet (MSALErrorUserCanceled): not a session signal.
    static func isUserCancel(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == MSALErrorDomain && ns.code == -50005
    }
}

// MARK: - AppModel: feed + act

extension AppModel {
    /// Live (or between live sessions). `.loading` with an Auth = the launch probe, before any store opens.
    private var enforcing: Bool { mode == .live || mode == .needsSignIn || (mode == .loading && auth != nil) }

    /// Interactive sign-in failed for an account MSAL can name: that result is authoritative (disabled / deleted /
    /// unassigned on a tenant + client seen before → that account's data is wiped; 50173 only locks).
    func recordInteractiveSignInFailure(_ error: Error) {
        let ns = error as NSError
        guard !AuthFailure.isUserCancel(error), let id = ns.userInfo[MSALHomeAccountIdKey] as? String,
              let tenant = Account.tenant(fromHomeAccountId: id) else { return }
        sessionClientId = AppConfig.load().clientId ?? ""
        trust.enforcer.recordFailure(AuthFailure(msal: error), path: .interactive, account: id, tenantId: tenant,
                                     clientId: sessionClientId)
        enforce(account: id)
    }

    /// Every Auth that can refresh tokens reports here. Session Auths report through their `AccountSession` and
    /// `sessions.onReport` (AppModel.start); this direct wiring is for the Auths that aren't a session: the launch probe
    /// before the session opens, the inactive-account probes and the re-add check.
    func wireSession(_ auth: Auth) {
        auth.onSession = { [weak self, weak auth] ev in
            guard let self, let auth else { return }
            self.handleSession(ev, tenant: auth.tenantId)
        }
    }

    /// MULTI-ACCOUNT-PLAN step 3: TrustModel reads the open sessions' tenants from the hub (window capture / copy-out
    /// strictest across them, A4) and the registry's tenants for the home-tenant rule (TenantPolicySource.homeTenant).
    func wireTenantPolicies() {
        SidebarAccountsModel.shared.app = self   // MULTI-ACCOUNT step 6: sidebar account groups
        AllInboxesModel.shared.app = self   // MULTI-ACCOUNT step 4: rows resolve their own session through the hub
        // MULTI-ACCOUNT step 5: composers resolve their account (and the forward gate its policies) through these.
        mail.hub = sessions
        mail.accountOf = { [weak self] id in self?.accounts.accounts.first { $0.id == id } }
        mail.accountOrder = { [weak self] in self?.accounts.accounts ?? [] }
        mail.defaultAccountId = { [weak self] in self?.accounts.registry.defaultAccountId }
        mail.forwardPolicyOf = { [weak self] id in
            guard let self, self.accounts.accounts.contains(where: { $0.id == id }) else { return nil }
            let p = self.trust.effectivePolicy(forAccount: id)
            return ForwardPolicy(allowCopyOut: p.allowCopyOut, allowAttachmentsDownload: p.allowAttachmentsDownload)
        }
        trust.sessionTenants = { [weak self] in
            guard let self else { return (nil, []) }
            let focused: String?? = self.sessions.focused.map { $0.state.tenantId }
            // A4: the accounts visible in a window — the focused one plus any standalone reader / composer window's.
            let visible = VisibleAccounts.of(focused: self.sessions.focusedId,
                                             windows: MessageWindows.shared.readers.values.map(\.accountId)
                                                 + self.mail.windowComposers.map(\.accountId)
                                                 // step 5: every open draft's account and its original's account
                                                 + self.mail.openComposers.flatMap { [$0.accountId, $0.sourceAccountId] }
                                                 // MULTI-ACCOUNT step 4: All Inboxes puts every listed account's rows in the main window.
                                                 + (AllInboxesModel.shared.isActive(self.mail) ? AllInboxesModel.shared.shownAccounts : [])
                                                 // MULTI-ACCOUNT step 6: expanded sidebar groups show other accounts' folders and counts.
                                                 + SidebarAccountsModel.shared.visibleAccounts(self))
            return (focused, visible.filter { self.sessions.isOpen($0) }.map { Account.tenant(fromHomeAccountId: $0) })
        }
        trust.sessionLockOf = { [weak self] id in self?.sessions.lockReason(id) }
        trust.focusedAccount = { [weak self] in self?.sessions.focusedId }
        trust.accountTenantsByAge = { [weak self] in
            (self?.accounts.accounts ?? []).sorted { $0.addedAt < $1.addedAt }.map(\.tenantId)
        }
    }

    func handleSession(_ ev: Auth.SessionEvent, tenant: String?) {
        guard enforcing, let tenant, !sessionClientId.isEmpty else { return }
        switch ev {
        case .success(let a):
            trust.enforcer.recordSuccess(account: a, tenantId: tenant, clientId: sessionClientId)
            // Successes arrive with every Graph request: only re-evaluate when something is pending, or once a minute
            // (per account: one account's traffic doesn't postpone another's evaluation).
            let due = lastEnforcedByAccount[a].map { Date().timeIntervalSince($0) > 60 } ?? true
            if sessions.lockReason(a) != nil || due { enforce(account: a) }
        case .failure(let a, let error, let path):
            let c = trust.enforcer.recordFailure(AuthFailure(msal: error), path: path, account: a, tenantId: tenant,
                                                 clientId: sessionClientId)
            FileHandle.standardError.write(Data("[Trust] session \(path == .interactive ? "interactive" : "silent") → \(c)\n".utf8))
            enforce(account: a)
        case .mailToken:
            break   // the account's sign-in-again state (SessionLifecycle), not an enforcer signal
        }
    }

    /// Evaluates one account and carries out the action. Inactive accounts can only be wiped (their lock / prompt
    /// applies when they become active).
    func enforce(account a: String) {
        guard enforcing else { return }
        lastEnforced = Date(); lastEnforcedByAccount[a] = Date()
        // Step 3: the account's own tenant policy (A1), not the focused one.
        let (_, action) = trust.enforcer.evaluate(account: a, policy: trust.loadedPolicy(forAccount: a),
                                                  tombstoned: trust.wipeLayout.isTombstoned(account: a))
        // Step 3: every open session is "active" (focused or not): its lock / prompt applies to it alone.
        let active = sessions.isOpen(a) || (a == auth?.account?.homeAccountId?.identifier && session == nil)
        // AccountSessions `SessionEffect`: the one mapping the self-test also runs against the real enforcer.
        switch SessionEffect.of(action, account: a, active: active, known: trust.enforcer.knownAccounts) {
        case .wipe(let ids, let reason):
            for id in ids { wipeAccount(id, reason: reason) }   // an open session of `id` ends (.wipe) in the teardown
        case .lock(let reason):
            enterSessionLock(a, reason)
        case .prompt:
            leaveSessionLock(a); sessions.session(a)?.lifecycle.sessionNeedsInteraction()
        case .unlock:
            leaveSessionLock(a)
        case .none:
            break
        }
    }

    /// Step 3: one account's session locks. The focused one hides the UI (as before); a background one is suspended
    /// (stores, engines, loop and decrypted rights go). Every other session keeps running.
    private func enterSessionLock(_ a: String, _ reason: String) {
        guard sessions.isOpen(a), sessions.lockReason(a) != reason else { return }
        let focused = a == sessions.focusedId
        let wasHidden = trust.hidesContent
        sessions.lock(a, reason: reason)   // suspends that session
        FileHandle.standardError.write(Data("[Trust] session locked (\(focused ? "focused" : "background")): \(reason)\n".utf8))
        if focused, !wasHidden { suspendFocusedForSessionLock() }
        // Keys leave memory only when no other session runs on them (other accounts' stores stay open).
        if !sessions.openIds.contains(where: { sessions.lockReason($0) == nil }) { trust.keyring?.lock() }
    }

    private func leaveSessionLock(_ a: String) {
        guard sessions.unlock(a) else { return }
        FileHandle.standardError.write(Data("[Trust] session unlocked\n".utf8))
        if a == sessions.focusedId {
            if !trust.hidesContent { Task { await self.resumeAfterUnlock() } }
        } else if let s = sessions.session(a) {
            Task { await self.openHeadless(s) }
        }
    }

    // MARK: Probes

    /// One silent calendar-token refresh, bounded so an unreachable network doesn't hold up launch. The result reaches
    /// the enforcer through `onSession` (a late result is still recorded).
    func probe(_ auth: Auth, timeout: Duration = .seconds(10)) async {
        final class Once: @unchecked Sendable {
            private let lock = NSLock(); private var done = false
            func fire(_ c: CheckedContinuation<Void, Never>) {
                let first = lock.withLock { () -> Bool in defer { done = true }; return !done }
                if first { c.resume() }
            }
        }
        let once = Once()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            Task { @MainActor in _ = try? await auth.token(); once.fire(c) }
            Task { try? await Task.sleep(for: timeout); once.fire(c) }
        }
    }

    /// Every other cached MSAL account refreshes silently, so its own grace clock (and any revocation of it) is known
    /// without opening its data. Then every known account is evaluated: past its offline deadline → wiped.
    func probeInactiveAccounts() async {
        guard mode == .live || mode == .needsSignIn, let auth else { return }
        lastInactiveProbe = Date()
        let config = AppConfig.load()
        let active = auth.account?.homeAccountId?.identifier
        // Step 3: accounts with an open session report through it (no second Auth for them).
        let others = auth.cachedAccounts().compactMap { $0.homeAccountId?.identifier }
            .filter { $0 != active && !sessions.isOpen($0) }
        for id in others {
            guard let other = try? Auth(config: config, accountId: id), other.account != nil else { continue }
            wireSession(other)
            await probe(other)
        }
        for id in Set(trust.enforcer.knownAccounts + others) where id != active && !sessions.isOpen(id) { enforce(account: id) }
    }

    /// TrustModel's 60 s tick: second-strike / reconnect probe while session-locked, wipe-group cadence, grace.
    func enforcementTick() async {
        guard mode == .live, !enforcementTickInFlight else { return }
        enforcementTickInFlight = true
        defer { enforcementTickInFlight = false }
        // Step 3: every open session (each with its own Auth and its own tenant policy), focused first.
        let open = sessions.sessions.sorted { a, _ in a === session }
        for s in open where s.state.ended == nil {
            let a = s.accountId, auth = s.auth
            if let l = sessions.lockReason(a), l != "wipedAwaitingSignIn" { await probe(auth) }
            if trust.enforcer.isWipeGroupCheckDue(account: a, policy: trust.loadedPolicy(forAccount: a)) { _ = await checkWipeGroup(auth) }
            enforce(account: a)
        }
        if lastInactiveProbe.map({ Date().timeIntervalSince($0) > 6 * 3600 }) ?? true { await probeInactiveAccounts() }
    }

    // MARK: Wipe group

    /// Only what checkMemberGroups needs (delegated GroupMember.Read.All, admin consent), so a tenant that hasn't
    /// consented the Groups section's conversation scope still gets its wipe-group check.
    static let wipeGroupScopes = ["https://graph.microsoft.com/GroupMember.Read.All"]

    /// `POST /me/checkMemberGroups`. Any failure is "no decision" (never a wipe, never a session signal), logged.
    /// Returns the ids Graph returned.
    @discardableResult
    func checkWipeGroup(_ auth: Auth) async -> [String]? {
        guard let a = auth.account?.homeAccountId?.identifier, let gid = trust.loadedPolicy(forAccount: a).wipeGroupId,
              !gid.isEmpty else { return nil }
        var returned: [String]?
        do {
            let tok = try await auth.silentToken(scopes: Self.wipeGroupScopes)
            var req = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me/checkMemberGroups")!)
            req.httpMethod = "POST"
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = WipeGroupCheck.requestBody(wipeGroupId: gid)
            let (d, r) = try await URLSession.shared.data(for: req)
            if (r as? HTTPURLResponse)?.statusCode == 200 { returned = WipeGroupCheck.memberGroupIds(fromResponse: d) }
        } catch { returned = nil }
        if returned == nil {
            FileHandle.standardError.write(Data("[Trust] wipe-group check failed (no decision; needs GroupMember.Read.All consent?)\n".utf8))
        }
        trust.enforcer.recordWipeGroupCheck(account: a, returned: returned)
        return returned
    }

    // MARK: Tombstones

    /// At launch, before any store opens: finish interrupted wipes (accounts found from the tombstone file names; the
    /// registry is still sealed).
    func resumePendingWipes() {
        for safe in trust.wipeLayout.tombstonedAccounts {
            guard let ex = try? trust.accountWipeExecutor(safe, extra: [msalRemover(safeName: safe)]),
                  ex.tombstone?.completed == false else { continue }
            _ = try? ex.resumeIfNeeded()
        }
    }

    /// After an interactive sign-in of an account with a tombstone: clear it only when the server confirms the user is
    /// not revoked (a fresh Graph call succeeds and, if the policy sets one, the wipe-group check is negative).
    func confirmAccessAfterSignIn(_ auth: Auth) async -> Bool {
        guard let a = auth.account?.homeAccountId?.identifier, trust.wipeLayout.isTombstoned(account: a) else { return true }
        var graphOK = false
        if let tok = try? await auth.token() {
            var req = URLRequest(url: URL(string: "https://graph.microsoft.com/v1.0/me?$select=id")!)
            req.setValue("Bearer \(tok)", forHTTPHeaderField: "Authorization")
            if let (_, r) = try? await URLSession.shared.data(for: req) { graphOK = (r as? HTTPURLResponse)?.statusCode == 200 }
        }
        var groupOK = true
        if let gid = trust.loadedPolicy(forAccount: a).wipeGroupId, !gid.isEmpty {
            let m = await checkWipeGroup(auth)
            groupOK = m != nil && !WipeGroupCheck.shouldWipe(wipeGroupId: gid, returned: m)
        }
        guard graphOK, groupOK, let ex = try? trust.accountWipeExecutor(a, extra: [msalRemover(account: a)]) else { return false }
        if ex.tombstone?.completed == false { _ = try? ex.resumeIfNeeded() }   // never clear an unfinished wipe
        let cleared = ex.clearTombstone(freshSignInSucceeded: true, serverConfirmedNotRevoked: true)
        if cleared { FileHandle.standardError.write(Data("[Trust] tombstone cleared after sign-in\n".utf8)); enforce(account: a) }
        return cleared
    }

    /// "Sign in again" on the session-lock screen: interactive reauthentication, then (tombstone) confirmation.
    func signInAgainForSession() async {
        await AppLifecycle.shared.reauthenticate(interactive: true)
        guard let auth, let a = auth.account?.homeAccountId?.identifier else { return }
        if trust.wipeLayout.isTombstoned(account: a) { _ = await confirmAccessAfterSignIn(auth) }
        enforce(account: a)
    }

    // MARK: Wipe

    private func msalRemover(account id: String) -> CryptoShredding {
        ClosureShredder { [weak self] in
            MainActor.assumeIsolated {
                let a = self?.auth ?? (try? Auth(config: AppConfig.load()))
                a?.removeCached(accountId: id)
            }
        }
    }

    private func msalRemover(safeName: String) -> CryptoShredding {
        ClosureShredder { [weak self] in
            MainActor.assumeIsolated {
                guard let a = self?.auth ?? (try? Auth(config: AppConfig.load())) else { return }
                for c in a.cachedAccounts() {
                    if let id = c.homeAccountId?.identifier, AccountStoreNaming.safeName(id) == safeName { a.removeCached(accountId: id) }
                }
            }
        }
    }

    /// Per-account wipe. The active account's live session is torn down first; another account's data, keys and
    /// MSAL account stay. Tombstone first (inside the executor), so a crash mid-way resumes at the next launch.
    func wipeAccount(_ id: String, reason: String) {
        guard !wipingAccounts.contains(id) else { return }
        wipingAccounts.insert(id)
        defer { wipingAccounts.remove(id) }
        // Step 3: "active" = the focused account. A background open session ends on its own (the others keep running).
        let isActive = id == sessions.focusedId || (session == nil && (id == auth?.account?.homeAccountId?.identifier
                                                                       || (id == Auth.activeAccountId && auth?.account == nil)))
        if !isActive, sessions.isOpen(id) { endBackgroundSession(id, reason: .wipe) }
        let title = accounts.registry.account(id)?.title ?? (isActive ? auth?.username : nil)
        FileHandle.standardError.write(Data("[Trust] wipe (\(isActive ? "active" : "inactive") account): \(reason)\n".utf8))
        if isActive { tearDownSessionForWipe() }
        do {
            let r = try trust.accountWipeExecutor(id, extra: [msalRemover(account: id)]).wipe(reason: reason)
            FileHandle.standardError.write(Data("[Trust] wipe done: paths=\(r.removedPaths) keychain=\(r.removedKeychainItems) shredded=\(r.shreddedVaults) failures=\(r.failures.count)\n".utf8))
        } catch {
            FileHandle.standardError.write(Data("[Trust] wipe: tombstone write failed (data deleted anyway)\n".utf8))
        }
        trust.keyring?.forget(account: id)
        trust.enforcer.forget(account: id)
        accounts.forget(id)   // registry entry; if the registry is still sealed, `load` drops it later
        if isActive {
            finishWipedSession()
            let next = session.flatMap { accounts.registry.account($0.accountId) }
                ?? accounts.accounts.first { $0.id != id && !trust.wipeLayout.isTombstoned(account: $0.id) }
            trust.showWipe(.init(reason: reason, at: Date(), account: title, nextAccountId: next?.id, nextAccountTitle: next?.title))
        } else if mail.started {
            mail.toast(MailToast(text: L("Your organisation removed %@'s data from this Mac", title ?? L("another account")), symbol: "trash.slash"))
        }
    }

    /// Wiped screen → the sign-in screen (or the other account the user picked).
    func continueAfterWipe(with next: String?) async {
        trust.dismissWipeNotice()
        if let next { await switchAccount(to: next) }
    }
}

extension TrustModel {
    static func wipeReasonText(_ code: String, policy: TrustPolicy) -> String {
        switch code {
        case "userDisabled": L("Your account was disabled by your organisation.")
        case "userNotFound", "userDeleted": L("Your account no longer exists in your organisation.")
        case "appNotFound": L("Your organisation removed niivo mail from its directory.")
        case "userNotAssigned": L("Your account is no longer assigned to niivo mail.")
        case "wipeGroupMember": L("Your organisation asked for its data to be removed from this Mac.")
        case "offlineTooLong": L("niivo mail couldn't confirm your access for longer than your organisation allows (%lld days).", policy.offlineWipeDays)
        default: code
        }
    }

    static func sessionLockText(_ code: String, policy: TrustPolicy) -> String {
        switch code {
        case "reauth:grantRevoked": L("Your sign-in was revoked, for example after a password change. Sign in again to continue.")
        case "reauth:revocationUnconfirmed": L("Your organisation may have revoked your access. Sign in again to continue.")
        case "offlineGraceExceeded": L("niivo mail hasn't been able to confirm your access for more than %lld days. Connect to the internet and sign in again.", policy.offlineGraceDays)
        case "wipedAwaitingSignIn": L("This account's data was removed from this Mac. Sign in again so your organisation can confirm your access.")
        default: L("Sign in again to continue.")
        }
    }
}
