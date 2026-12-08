import SwiftUI
import AppKit
import CalendarCore
import TrustCore
import AccountSessions

/// App-wide BYOD trust state: effective policy (managed prefs → tenant file → defaults), posture, app lock and the
/// (fixture-only) wipe simulation. Views read this; nothing here touches mail or calendar content.
@MainActor @Observable
final class TrustModel {
    /// What the wiped screen says. `account` = the wiped account's title (live), `next` = another signed-in account the
    /// user can continue with (its data was not touched).
    struct WipeNotice: Equatable {
        var reason: String
        var at: Date
        var account: String? = nil
        var simulated = false
        var nextAccountId: String? = nil
        var nextAccountTitle: String? = nil
    }
    enum WipeState: Equatable { case none, wiped(WipeNotice) }

    /// The legacy single-document load (managed prefs → trust-policy.json → defaults): the home tenant's policy and the
    /// policy with no session (sign-in screen, fixtures). Drives the app lock, which stays global.
    private(set) var loaded: LoadedPolicy?
    /// MULTI-ACCOUNT-PLAN step 3: the effective policies keyed by tenant (TrustCore/TenantPolicies.swift). Loaded at
    /// session open (`preparePolicy`) and on reload, never in a getter.
    private(set) var policies = TenantPolicies()
    /// The focused session's tenant and the tenants of the accounts *visible* in a window (A4: the focused account plus
    /// any standalone reader / composer window's account; installed by AppModel, reads the observable hub).
    @ObservationIgnored var sessionTenants: () -> (focused: String??, open: [String?]) = { (nil, []) }
    /// Tenants of the registered accounts, oldest first (home-tenant resolution; installed by AppModel).
    @ObservationIgnored var accountTenantsByAge: () -> [String?] = { [] }
    /// The focused session's tenant policy (A2: one account's content follows its own policy); no session → the
    /// device (legacy) policy, as before step 3.
    var policy: TrustPolicy {
        if case .some(let t) = sessionTenants().focused { return policies.policy(forTenant: t) }
        return loaded?.policy ?? .byodDefault
    }
    /// One account's policy (enforcement, per-account surfaces): its tenant's, never another account's.
    func policy(forAccount id: String) -> TrustPolicy { policies.policy(forTenant: Account.tenant(fromHomeAccountId: id)) }
    private(set) var posture: PostureReport?
    private(set) var postureDecision: PostureDecision = .allow
    private(set) var postureChecking = false
    private(set) var lastRefresh: Date?
    /// Mirrors `AppLock.state` (AppLock isn't observable).
    /// Locked until `start` has read the policy, so nothing renders before the lock decision.
    private(set) var lockState: AppLockState = .locked(.launch)
    private(set) var unlockFailed = false
    private(set) var wipe: WipeState = .none
    private(set) var started = false
    /// TRUST-WIRING: the focused account's session is locked by the enforcer (grant revoked, unconfirmed revocation,
    /// offline grace exceeded, tombstone awaiting sign-in). Content hidden until a fresh token clears it. Step 3: the
    /// locks are per account (`SessionHub.locks`); a locked background account is suspended, the others keep running.
    var sessionLock: String? { sessionLockOf(focusedAccount()) }
    /// Installed by AppModel: the hub's per-account lock and the focused account.
    @ObservationIgnored var sessionLockOf: (String?) -> String? = { _ in nil }
    @ObservationIgnored var focusedAccount: () -> String? = { nil }

    /// Trust state on disk (grace clocks, strikes, policy anti-rollback), outside every wiped location.
    static var trustDir: URL { AppConfig.supportDir.appending(path: "trust", directoryHint: .isDirectory) }
    /// Per-account session state; replaced in `start` with the file-backed store (fixtures keep it in memory).
    private(set) var enforcer = SessionEnforcer(store: InMemoryTrustStore())
    private var stateStore: TrustStateStore = InMemoryTrustStore()
    let wipeLayout = AccountWipeLayout(supportDirectory: AppConfig.supportDir,
                                       tombstoneDirectory: TrustModel.trustDir.appending(path: "tombstones", directoryHint: .isDirectory))
    /// Where the signed tenant policy came from ("managedPreferences", "file", "none").
    private(set) var policyOrigin = "none"
    /// Called every 60 s (AppModel: grace, wipe-group cadence, revocation second strike).
    var onEnforcementTick: (() async -> Void)?
    private var enforcementTimer: Timer?

    private var lock: AppLock?
    /// Live mode only: the SE-backed cache keys. Set by AppModel once an account is known.
    var keyring: CacheKeyring?
    /// Fired on every transition to locked / unlocked (AppModel closes and reopens its file-backed stores).
    var onLocked: (() -> Void)?
    var onUnlocked: (() async -> Void)?
    private var timer: Timer?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    var isLocked: Bool { if case .locked = lockState { true } else { false } }
    var isWiped: Bool { wipe != .none }
    var isBlocked: Bool { if case .block = postureDecision { true } else { false } }
    /// Content must not be on screen: locked or wiped. Posture `.block` is shown as a banner in this pass (so a
    /// failing probe on a dev Mac can't take the calendar down); enforcing it as a gate is a one-line change here.
    var hidesContent: Bool { isLocked || isWiped || sessionLock != nil }

    /// Window-level capture / copy-out (A4): the only strictest-wins combination, across the policies of the accounts
    /// *visible* in a window (`VisibleAccounts`). Posture `.restrict` applies on top.
    var windowControls: WindowTrustControls {
        let s = sessionTenants()
        var ps = s.open.map { policies.policy(forTenant: $0) }
        if ps.isEmpty { ps = [policy] }
        if case .restrict = postureDecision { ps = ps.map { $0.restrictedForPosture() } }
        return WindowTrustControls.strictest(ps, fallback: policy)
    }

    /// Screen capture is a TrustPolicy control on top of per-label rules (window-level: strictest open session).
    var blocksScreenCapture: Bool { !windowControls.allowScreenCapture }
    /// Copy-out of a window-level selection that can span sessions (multi-select copy / drag-out).
    var windowAllowsCopyOut: Bool { windowControls.allowCopyOut }

    /// Step 3 (A1/A2): the policy for an item owned by `account` (row, reader, draft, event) — that account's tenant
    /// policy, never the focused account's when they differ. nil = no owner (fixtures / the focused surface). Posture
    /// `.restrict` tightens it (TrustPolicy.restrictedForPosture). The one helper every per-item call site goes through.
    func effectivePolicy(forAccount account: String?) -> TrustPolicy {
        let restrict: Bool = { if case .restrict = postureDecision { true } else { false } }()
        guard focusedAccount() != nil || account != nil else {
            return restrict ? policy.restrictedForPosture() : policy
        }
        return ItemPolicy.effective(forAccount: account, focused: focusedAccount(), policies: policies,
                                    fallback: loaded?.policy ?? .byodDefault, restrictForPosture: restrict)
    }

    func start(fixtures: Bool) {
        guard !started else { return }
        started = true
        if !fixtures {
            // Fail closed: a store that can't be created stays in memory, so no recorded refresh → locked until one.
            stateStore = (try? FileTrustStore(directory: Self.trustDir.appending(path: "state", directoryHint: .isDirectory)))
                ?? InMemoryTrustStore()
            enforcer = SessionEnforcer(store: stateStore)
        }
        reloadPolicy()
        // One app-wide lock, strictest across the device load and every loaded tenant (`TenantPolicies.appLock`);
        // tenants loaded later tighten it through `applyAppLock`.
        var lockPolicy = policies.appLock
        // Fixture demo aid only (synthetic data): skip the launch lock for screenshots/automation.
        if fixtures, ProcessInfo.processInfo.environment["CC_DEMO_NO_LOCK"] == "1" { lockPolicy.requireBiometric = false; demoNoLock = true }
        let l = AppLock(policy: lockPolicy, authenticator: LocalAuthenticationAuthenticator())
        l.onChange = { [weak self] s in
            guard let self else { return }
            self.lockState = s
            if case .locked = s {
                self.keyring?.lock()   // drop keys from memory
                self.onLocked?()
            } else {
                Task { await self.onUnlocked?() }
            }
        }
        // Unwrap the cache keys with the context AppLock just authenticated, before the UI unlocks: one prompt.
        l.unlockHook = { [weak self] ctx in await self?.keyring?.unlock(with: ctx) ?? true }
        lock = l
        lockState = l.state
        installMonitors()
        Task { await checkPosture() }
    }

    func reloadPolicy() {
        // TRUST-WIRING: managed preferences + the signed tenant document (managed prefs, or trust-policy.json + .sig next
        // to config.json), keys pinned only by a forced managed preference. The document can only tighten.
        let prefs = CFManagedPreferences(bundleId: AppConfig.bundleId)
        let (new, origin) = TenantPolicySource.load(prefs: prefs, directory: AppConfig.supportDir, store: stateStore)
        policyOrigin = origin
        let changed = loaded.map { $0.policy != new.policy } ?? false
        loaded = new
        var next = TenantPolicies(device: new.policy, homeTenant: policies.homeTenant)
        for t in policies.byTenant.keys { next.set(loadTenant(t, home: next.homeTenant, prefs: prefs)) }
        policies = next
        lastRefresh = .now
        if !demoNoLock, changed || lock?.policy != policies.appLock { lock?.policyChanged(policies.appLock) }
    }

    private var demoNoLock = false

    /// A tenant loaded at session open can only tighten the app lock. Applied on the next main-actor turn, so a lock it
    /// causes runs `onLocked` after `openSession` has finished, the same as any other lock of an open session.
    private func applyAppLock() {
        guard !demoNoLock, let lock, lock.policy != policies.appLock else { return }
        Task { @MainActor [weak self] in
            guard let self, let lock = self.lock else { return }
            lock.adopt(self.policies.appLock)
        }
    }

    /// Step 3: loads (or reloads) one tenant's policy before its session opens. The home tenant is resolved and
    /// persisted on the first call (TenantPolicySource.homeTenant).
    func preparePolicy(forTenant tenant: String?) {
        guard let t = TenantPolicySource.normalizedTenant(tenant) else { return }
        let prefs = CFManagedPreferences(bundleId: AppConfig.bundleId)
        resolveHomeTenant(opening: t, prefs: prefs)
        policies.set(loadTenant(t, home: policies.homeTenant, prefs: prefs))
        applyAppLock()
    }

    /// Re-resolves a provisional home tenant (decided from the opening session before the registry was readable) once
    /// the registry has loaded; a change reloads the cached tenants. No-op once final.
    func resolveHomeTenantIfNeeded() {
        guard !homeFinal, !policies.byTenant.isEmpty else { return }
        resolveHomeTenant(opening: policies.homeTenant, prefs: CFManagedPreferences(bundleId: AppConfig.bundleId))
    }

    private var homeFinal = false
    private func resolveHomeTenant(opening: String?, prefs: ManagedPreferencesReading) {
        guard !homeFinal else { return }
        let r = TenantPolicySource.homeTenant(prefs: prefs, store: stateStore, accountTenantsByAge: accountTenantsByAge(),
                                              opening: opening)
        homeFinal = r.final
        guard r.tenant != policies.homeTenant else { return }
        policies.homeTenant = r.tenant
        for k in policies.byTenant.keys { policies.set(loadTenant(k, home: r.tenant, prefs: prefs)) }
        applyAppLock()
    }

    /// One account's policy for enforcement: loads its tenant first if no session of it opened this run (inactive-
    /// account probes, the launch probe). Not for getters.
    func loadedPolicy(forAccount id: String) -> TrustPolicy {
        let t = Account.tenant(fromHomeAccountId: id)
        if policies.load(forTenant: t) == nil { preparePolicy(forTenant: t) }
        return policy(forAccount: id)
    }

    private func loadTenant(_ t: String, home: String?, prefs: ManagedPreferencesReading) -> TenantPolicyLoad {
        let (l, origin) = TenantPolicySource.load(forTenant: t, homeTenant: home, prefs: prefs,
                                                  directory: AppConfig.supportDir, store: stateStore)
        return TenantPolicyLoad(tenantId: t, loaded: l, origin: origin)
    }

    func checkPosture() async {
        postureChecking = true
        defer { postureChecking = false }
        // Probes shell out (fdesetup, csrutil, codesign…) with timeouts: keep them off the main thread.
        let report = await Task.detached(priority: .utility) { PostureChecker.report(SystemPostureProbes()) }.value
        posture = report
        postureDecision = PostureChecker.decide(report, policy: policy)
        // Content-free diagnostic: why capture / AI might be clamped on this Mac.
        FileHandle.standardError.write(Data("[Trust] profile=\(policy.profile) posture=\(postureDecision) capture=\(effectivePolicy(forAccount: nil).allowScreenCapture) ai=\(effectivePolicy(forAccount: nil).aiAccess)\n".utf8))
        lastRefresh = .now
    }

    // MARK: Lock

    func lockNow() { lock?.lockNow() }

    /// Keys for opening a file-backed store. Locked → false (open after unlock). Unlocked but keys not yet unwrapped (app
    /// lock disabled by policy, or the keyring arrived after the unlock) → one prompt of its own.
    func ensureKeys() async -> Bool {
        guard !hidesContent, let keyring else { return false }
        return await keyring.unlock(with: nil)
    }

    func unlock() async {
        unlockFailed = false
        let ok = await lock?.unlock() ?? true
        unlockFailed = !ok
    }

    private func installMonitors() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { [weak self] e in
            MainActor.assumeIsolated { self?.lock?.noteActivity() }
            return e
        }
        // Sleep notifications are posted on NSWorkspace's own centre, not NotificationCenter.default.
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.lock?.systemWillSleep() }
            })
        }
        timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.lock?.tick() }
        }
        enforcementTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; Task { await self.onEnforcementTick?() } }
        }
    }

    // MARK: Live wipe (TRUST-WIRING)

    /// The executor for ONE account: its calendar + mail stores (+ sidecars), its vault slots, its legacy plain-key
    /// Keychain items, its MSAL account (`extra`) and the shared MIP licence cache (re-fetchable; may hold its
    /// licences). Other accounts' files, slots, the vault key and the account registry are untouched.
    func accountWipeExecutor(_ id: String, extra: [CryptoShredding]) throws -> DefaultWipeExecutor {
        try wipeLayout.executor(
            account: id, storeFileNames: AccountStoreNaming.files(id),
            cacheDirectories: [AppConfig.supportDir.appending(path: "mip", directoryHint: .isDirectory)],
            keychainItems: [id, id + ".mail"].map {
                KeychainItemRef(service: KeychainCacheKey.service, account: $0, accessGroup: KeychainCacheKey.accessGroup)
            },
            vault: keyring?.vault, extraShredders: extra)
    }

    func showWipe(_ n: WipeNotice) { wipe = .wiped(n) }   // the wiped session ended (its lock went with it)
    func dismissWipeNotice() { wipe = .none }

    // MARK: Remote wipe (simulation, fixtures only)

    /// Runs the real decision path (`SessionHealth.decide` with a revoked session) and executes it with an in-memory
    /// executor that only wipes the in-memory fixture stores. Never constructs `DefaultWipeExecutor`.
    func simulateRemoteWipe(executor: InMemoryWipeExecutor) {
        let decision = SessionHealth.decide(policy: policy, lastError: .revoked(.userNotAssigned), wipeGroupMembers: nil,
                                            grace: .ok(offlineSeconds: 0), posture: postureDecision, tombstoned: executor.tombstone != nil)
        guard case .wipe(let reason) = decision else { return }
        _ = try? executor.wipe(reason: reason)
        wipe = .wiped(WipeNotice(reason: reason, at: executor.tombstone?.wipedAt ?? .now, simulated: true))
    }

    func resetWipeSimulation(executor: InMemoryWipeExecutor) {
        _ = executor.clearTombstone(freshSignInSucceeded: true, serverConfirmedNotRevoked: true)
        wipe = .none
    }

    // MARK: Display

    static func describe(_ r: ProbeResult) -> (text: String, ok: Bool?) {
        switch r {
        case .yes: (L("On"), true)
        case .no: (L("Off"), false)
        case .unverified(let why): (L("Couldn't verify (%@)", why), nil)
        }
    }

    static func describe(_ s: CodeSignatureState) -> (text: String, ok: Bool?) {
        switch s {
        case .notarized: (L("Notarised"), true)
        case .signedNotNotarized: (L("Signed, not notarised"), nil)
        case .adhoc: (L("Ad-hoc (development build)"), nil)
        case .unsigned: (L("Unsigned"), nil)
        case .invalid: (L("Invalid signature"), false)
        case .unverified(let why): (L("Couldn't verify (%@)", why), nil)
        }
    }

    static func reasonText(_ code: String) -> String {
        switch code {
        case "osBelowMinimum": return L("macOS is older than your organisation requires")
        case "fileVaultOff": return L("FileVault is off")
        case "sipOff": return L("System Integrity Protection is off")
        case "screenLockOff": return L("Screen lock isn't required")
        case "codeSignatureInvalid": return L("This app's signature is invalid")
        case "notNotarized": return L("This build isn't notarised")
        case "noSecureEnclave": return L("No Secure Enclave: cache keys are protected by the Keychain only")
        default:
            if code.hasPrefix("fileVaultUnverified") { return L("FileVault state couldn't be verified") }
            if code.hasPrefix("sipUnverified") { return L("SIP state couldn't be verified") }
            if code.hasPrefix("screenLockUnverified") { return L("Screen lock state couldn't be verified") }
            if code.hasPrefix("secureEnclaveUnverified") { return L("Secure Enclave state couldn't be verified") }
            return code
        }
    }

    var postureReasons: [String] {
        switch postureDecision {
        case .allow: []
        case .restrict(let r), .block(let r): r.map(Self.reasonText)
        }
    }
}

/// Fixture-only wipe executor: the "wiped locations" are closures over in-memory stores. Keeps a tombstone in memory.
/// Mirrors the `WipeExecutor` contract (tombstone first → delete → mark completed) but can't formally conform:
/// `TrustCore.WipeReport` has no public initialiser (API change requested in the report).
final class InMemoryWipeExecutor: @unchecked Sendable {
    struct Report: Equatable { var removedStores: Int; var failures: [String] }
    private let lock = NSLock()
    private var _tombstone: WipeTombstone?
    private let targets: [@Sendable () throws -> Void]

    init(targets: [@Sendable () throws -> Void]) { self.targets = targets }

    var tombstone: WipeTombstone? { lock.withLock { _tombstone } }
    var canServeData: Bool { tombstone == nil }

    @discardableResult func wipe(reason: String) throws -> Report {
        lock.withLock { _tombstone = WipeTombstone(reason: reason, wipedAt: Date(), completed: false) }
        var removed = 0
        var failures: [String] = []
        for (i, t) in targets.enumerated() {
            do { try t(); removed += 1 } catch { failures.append("store:\(i)") }
        }
        lock.withLock { _tombstone?.completed = failures.isEmpty }
        return Report(removedStores: removed, failures: failures)
    }

    @discardableResult func resumeIfNeeded() throws -> Report? {
        guard let t = tombstone, !t.completed else { return nil }
        return try wipe(reason: t.reason)
    }

    @discardableResult func clearTombstone(freshSignInSucceeded: Bool, serverConfirmedNotRevoked: Bool) -> Bool {
        lock.withLock {
            guard freshSignInSucceeded, serverConfirmedNotRevoked, _tombstone?.completed == true else { return false }
            _tombstone = nil
            return true
        }
    }
}
