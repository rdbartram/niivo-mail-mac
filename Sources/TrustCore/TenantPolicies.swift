import Foundation

// MARK: - Per-tenant signed policy (MULTI-ACCOUNT-PLAN step 3, docs/ACCOUNTS.md A1–A4)
//
// Owner decision 2026-12-01: one signed policy document per tenant, in the same signed format as the single device
// document (`SignedTenantPolicy`), keyed by tenant id. Delivery, per tenant `<tid>` (lowercased):
// 1. **Managed preferences:** `tenantPolicyDocuments` = { "<tid>": { "document": …, "signature": … } } (same value
//    types as `tenantPolicyDocument` / `tenantPolicySignature`).
// 2. **A file pair next to config.json:** `trust-policy.<tid>.json` + `trust-policy.<tid>.json.sig`.
// Keys: only a **forced** `tenantPolicyPinnedKeysByTenant` = { "<tid>": ["keyId:base64"] }. A keyed document is always
// bound to its tenant (the document's `tenantId` must be `<tid>`), so tenant A's file can't be replayed as tenant B's,
// and the device-wide `tenantPolicyPinnedKeys` never verifies another tenant's document. Anti-rollback is per tenant.
//
// The **home tenant** keeps today's behaviour byte for byte: without a keyed document of its own it runs the legacy
// single-document loader (`TenantPolicySource.load(prefs:directory:store:now:)`, same store key), so existing installs
// need no migration. Its keyed document, if any, may also be verified with the legacy pinned keys, and shares the
// legacy anti-rollback counter (same tenant).
//
// **Other tenants** never inherit the device's MDM relaxations: forced managed preferences are read as tighten-only
// (a forced `profile = managed` doesn't switch them to the managed defaults). A tenant without a document — or whose
// document is rejected — gets the shipped strict default (`TrustPolicy.byodDefault`, tightened by prefs), never
// something looser.
//
// **Device-document floor (0.3 security review).** Unless MDM forces `tenantPolicyTenantId` and that tenant is the
// home tenant, which tenant is "home" comes from a user-writable record or from the first account added, so it can be
// pointed at a personal account. A tenant without an applied document of its own therefore also gets the device
// (legacy) document as a floor: tighten-only, never the device's relaxations, and with its own wipe group (a group id
// from another tenant means nothing there). Moving the home pointer can't take the device document off a tenant.

extension TenantPolicySource {
    public static let tenantDocumentsKey = "tenantPolicyDocuments"
    public static let tenantPinnedKeysKey = "tenantPolicyPinnedKeysByTenant"
    /// The resolved home tenant, persisted on first resolution (trust state store, outside every wiped location).
    public static let homeTenantStoreKey = "trust.policy.homeTenant"

    /// Lowercased, braces and whitespace stripped. nil / empty → nil.
    public static func normalizedTenant(_ t: String?) -> String? {
        guard let t = t?.trimmingCharacters(in: CharacterSet(charactersIn: "{} \t\n")).lowercased(), !t.isEmpty else { return nil }
        return t
    }

    /// File/key-safe tenant (same character rule as `TrustAccountNaming`).
    static func safeTenant(_ t: String) -> String { TrustAccountNaming.safeName(normalizedTenant(t) ?? t) }

    public static func fileName(forTenant t: String) -> String { "trust-policy.\(safeTenant(t)).json" }
    public static func signatureFileName(forTenant t: String) -> String { fileName(forTenant: t) + ".sig" }
    /// Anti-rollback counter of one tenant's keyed document. The home tenant uses the legacy `maxVersionKey`.
    public static func maxVersionKey(forTenant t: String) -> String { "\(maxVersionKey).\(safeTenant(t))" }

    // MARK: Home tenant

    /// Which tenant the legacy single document belongs to. Pure, so the self-test pins the rule:
    /// 1. a forced `tenantPolicyTenantId`, if an account (or the opening session) actually has that tenant — a guest
    ///    account's own tenant differs, and today the document applies to the signed-in account whatever its tenant;
    /// 2. the home tenant persisted on an earlier launch;
    /// 3. the earliest-added account's tenant (an existing install's only / migrated account);
    /// 4. the tenant of the session being opened (registry not readable yet: provisional, never persisted).
    /// The configured tenant (config.json) is not used for the same guest reason.
    /// `final` = the answer won't change once the registry loads (persist it).
    public static func resolveHomeTenant(forcedTenant: String?, persisted: String?, accountTenantsByAge: [String?],
                                         opening: String?) -> (tenant: String?, final: Bool) {
        let known = accountTenantsByAge.compactMap(normalizedTenant) + [normalizedTenant(opening)].compactMap { $0 }
        if let f = normalizedTenant(forcedTenant), known.contains(f) { return (f, true) }
        if let p = normalizedTenant(persisted) { return (p, true) }
        if let first = accountTenantsByAge.lazy.compactMap(normalizedTenant).first { return (first, true) }
        return (normalizedTenant(opening), false)
    }

    /// Resolves the home tenant and persists a final, non-forced answer (only the first one is ever written).
    public static func homeTenant(prefs: ManagedPreferencesReading, store: TrustStateStore,
                                  accountTenantsByAge: [String?], opening: String?) -> (tenant: String?, final: Bool) {
        let forced = prefs.isForced(key: tenantKey) ? prefs.value(forKey: tenantKey) as? String : nil
        let persisted = store.data(forKey: homeTenantStoreKey).map { String(decoding: $0, as: UTF8.self) }
        let r = resolveHomeTenant(forcedTenant: forced, persisted: persisted, accountTenantsByAge: accountTenantsByAge,
                                  opening: opening)
        if let home = r.tenant, r.final, home != normalizedTenant(forced), normalizedTenant(persisted) == nil {
            store.set(Data(home.utf8), forKey: homeTenantStoreKey)
        }
        return r
    }

    // MARK: Keyed material

    /// The keyed document of one tenant (managed prefs first, then the file pair), or nil when there is none.
    public static func read(forTenant tenant: String, isHome: Bool, prefs: ManagedPreferencesReading,
                            directory: URL?) -> Material? {
        guard let tid = normalizedTenant(tenant) else { return nil }
        var keys: [String] = []
        if prefs.isForced(key: tenantPinnedKeysKey), let byTenant = prefs.value(forKey: tenantPinnedKeysKey) as? [String: Any] {
            keys = byTenant.first { normalizedTenant($0.key) == tid }.flatMap { $0.value as? [String] } ?? []
        }
        if isHome, prefs.isForced(key: pinnedKeysKey) { keys += prefs.value(forKey: pinnedKeysKey) as? [String] ?? [] }
        // Always bound to the tenant: a document that doesn't name `tid` is rejected (`wrongTenant`).
        let pinned = PinnedPolicyKeys(config: keys, tenantId: tid)
        if let docs = prefs.value(forKey: tenantDocumentsKey) as? [String: Any],
           let entry = docs.first(where: { normalizedTenant($0.key) == tid })?.value as? [String: Any] {
            let j = bytes(entry["document"], jsonText: true), s = bytes(entry["signature"], jsonText: false)
            if j != nil || s != nil { return Material(json: j, signature: s, origin: "managedPreferences", pinned: pinned) }
        }
        if let dir = directory {
            let fj = try? Data(contentsOf: dir.appending(path: fileName(forTenant: tid)))
            let fs = try? Data(contentsOf: dir.appending(path: signatureFileName(forTenant: tid)))
            if fj != nil || fs != nil { return Material(json: fj, signature: fs, origin: "file", pinned: pinned) }
        }
        return nil
    }

    /// One tenant's effective policy.
    /// - Home tenant, no keyed document: the legacy single-document load, unchanged (`origin` "managedPreferences",
    ///   "file" or "none").
    /// - Keyed document: verified against that tenant's pinned keys with that tenant's anti-rollback counter
    ///   (`origin` "tenant:managedPreferences" / "tenant:file"). Rejected → home: the legacy load; other tenant: the
    ///   strict default, as for no document.
    /// - Other tenant, no keyed document: the shipped strict default, prefs tighten-only (`origin` "default").
    public static func load(forTenant tenant: String?, homeTenant: String?, prefs: ManagedPreferencesReading,
                            directory: URL?, store: TrustStateStore,
                            now: @escaping TrustNow = { Date() }) -> (loaded: LoadedPolicy, origin: String) {
        let tid = normalizedTenant(tenant)
        let isHome = tid != nil && tid == normalizedTenant(homeTenant)
        let m = tid.flatMap { read(forTenant: $0, isHome: isHome, prefs: prefs, directory: directory) }
        if isHome, m == nil { return load(prefs: prefs, directory: directory, store: store, now: now) }
        // Only the home tenant sees the device's forced managed preferences as forced (may relax, may set the profile).
        let effectivePrefs: ManagedPreferencesReading = isHome ? prefs : TightenOnlyPreferences(base: prefs)
        guard let m, let tid else {
            let loaded = PolicyLoader(prefs: effectivePrefs, pinnedKeys: PinnedPolicyKeys(keys: [:]), now: now)
                .load(tenantJSON: nil, tenantSignature: nil)
            return withDeviceFloor(loaded, origin: "default", homeTenant: homeTenant, prefs: prefs, directory: directory,
                                   store: store, now: now)
        }
        let vKey = isHome ? maxVersionKey : maxVersionKey(forTenant: tid)
        let minVersion = store.data(forKey: vKey).flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        let loaded = PolicyLoader(prefs: effectivePrefs, pinnedKeys: m.pinned, now: now, minimumTenantVersion: minVersion)
            .load(tenantJSON: m.json, tenantSignature: m.signature)
        let applied = loaded.sources.contains { $0.source == .tenantSigned && $0.applied }
        // Home: an incomplete or rejected keyed document never switches off the legacy document (the support directory
        // is user-writable; an MDM-delivered legacy document must stay in force).
        if isHome, !applied { return load(prefs: prefs, directory: directory, store: store, now: now) }
        if applied, loaded.policy.version > minVersion {
            store.set(Data(String(loaded.policy.version).utf8), forKey: vKey)
        }
        if !applied {   // other tenant, its document rejected: strict default + the device-document floor
            return withDeviceFloor(loaded, origin: "tenant:" + m.origin, homeTenant: homeTenant, prefs: prefs,
                                   directory: directory, store: store, now: now)
        }
        return (loaded, "tenant:" + m.origin)
    }

    /// The device-document floor of a non-home tenant without an applied document of its own (see the header).
    /// `base` is that tenant's strict-default load; the result is `base` tightened by the verified device document
    /// (origin + "+device"), or `base` unchanged when the home tenant is the MDM-forced one or there is no valid
    /// device document. Reads the legacy anti-rollback counter, never writes it (only the home load advances it).
    static func withDeviceFloor(_ base: LoadedPolicy, origin: String, homeTenant: String?, prefs: ManagedPreferencesReading,
                                directory: URL?, store: TrustStateStore, now: @escaping TrustNow) -> (loaded: LoadedPolicy, origin: String) {
        let forced = prefs.isForced(key: tenantKey) ? normalizedTenant(prefs.value(forKey: tenantKey) as? String) : nil
        if let forced, forced == normalizedTenant(homeTenant) { return (base, origin) }
        let legacy = read(prefs: prefs, directory: directory)   // real prefs: the pinned keys are forced ones
        guard legacy.json != nil || legacy.signature != nil else { return (base, origin) }
        let minVersion = store.data(forKey: maxVersionKey).flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
        var floored = PolicyLoader(prefs: TightenOnlyPreferences(base: prefs), pinnedKeys: legacy.pinned, now: now,
                                   minimumTenantVersion: minVersion)
            .load(tenantJSON: legacy.json, tenantSignature: legacy.signature)
        guard floored.sources.contains(where: { $0.source == .tenantSigned && $0.applied }) else { return (base, origin) }
        floored.policy.wipeGroupId = base.policy.wipeGroupId
        floored.policy.wipeGroupCheckMinutes = base.policy.wipeGroupCheckMinutes
        return (floored, origin + "+device")
    }
}

extension AppLockPolicy {
    /// One app lock for the whole app, strictest across the device load and every loaded tenant (0.3 security
    /// review): any policy that requires the lock turns it on, and the idle timeout is the shortest positive one among
    /// the policies that require it (0 = lock only on launch / sleep / policy change, the loosest). No policy requires
    /// the lock → the first one (the device load) unchanged.
    public static func strictest(_ ps: [AppLockPolicy]) -> AppLockPolicy {
        let req = ps.filter(\.requireBiometric)
        guard !req.isEmpty else { return ps.first ?? AppLockPolicy(requireBiometric: false, idleMinutes: 0) }
        return AppLockPolicy(requireBiometric: true, idleMinutes: req.map(\.idleMinutes).filter { $0 > 0 }.min() ?? 0)
    }
}

/// Managed preferences as seen by a non-home tenant: nothing is forced, so every value can only tighten and the
/// profile can't switch to the managed defaults. The pinned-key and document keys aren't policy keys and are ignored
/// by `PolicyLoader` either way.
public struct TightenOnlyPreferences: ManagedPreferencesReading {
    public let base: ManagedPreferencesReading
    public init(base: ManagedPreferencesReading) { self.base = base }
    public func value(forKey key: String) -> Any? { base.value(forKey: key) }
    public func isForced(key: String) -> Bool { false }
}

// MARK: - Policies keyed by tenant

/// One tenant's loaded policy and where it came from.
public struct TenantPolicyLoad: Sendable {
    public var tenantId: String
    public var loaded: LoadedPolicy
    public var origin: String
    public var policy: TrustPolicy { loaded.policy }
    public init(tenantId: String, loaded: LoadedPolicy, origin: String) {
        self.tenantId = tenantId; self.loaded = loaded; self.origin = origin
    }
}

/// The effective policies keyed by tenant (`TrustModel.policies`). Lookup only: loading happens in
/// `TenantPolicySource.load(forTenant:…)` at session open and on reload, never in a getter.
public struct TenantPolicies: Sendable {
    public private(set) var byTenant: [String: TenantPolicyLoad] = [:]
    /// The legacy single-document load: the home tenant's policy until its own load is cached, and the policy with
    /// no session (sign-in screen, fixtures).
    public var device: TrustPolicy
    public var homeTenant: String?
    /// A tenant that isn't loaded yet (and isn't home): the shipped strict default, never something looser.
    public var strictDefault: TrustPolicy

    public init(device: TrustPolicy = .byodDefault, homeTenant: String? = nil, strictDefault: TrustPolicy = .byodDefault) {
        self.device = device; self.homeTenant = TenantPolicySource.normalizedTenant(homeTenant); self.strictDefault = strictDefault
    }

    public mutating func set(_ l: TenantPolicyLoad) {
        guard let t = TenantPolicySource.normalizedTenant(l.tenantId) else { return }
        byTenant[t] = l
    }
    public mutating func removeAll() { byTenant = [:] }

    public func load(forTenant t: String?) -> TenantPolicyLoad? { TenantPolicySource.normalizedTenant(t).flatMap { byTenant[$0] } }

    public func policy(forTenant t: String?) -> TrustPolicy {
        let tid = TenantPolicySource.normalizedTenant(t)
        if let tid, let l = byTenant[tid] { return l.policy }
        if let tid, tid == homeTenant { return device }
        return strictDefault
    }

    /// The app lock: strictest across the device load and every loaded tenant (the lock is app-wide).
    public var appLock: AppLockPolicy {
        AppLockPolicy.strictest([device.appLock] + byTenant.keys.sorted().compactMap { byTenant[$0]?.policy.appLock })
    }

    /// Per account (A1): each account id → its own tenant's policy. Never merged.
    public func accountPolicies(tenantOf accounts: [String: String?]) -> AccountPolicies {
        AccountPolicies(accounts.mapValues { policy(forTenant: $0) }, fallback: strictDefault)
    }
}

// MARK: - Window-level controls (A4)

/// The only cross-account combination: settings a window can hold just one value for. Deliberately two Bools and not a
/// `TrustPolicy`, so row-level, AI, offline or label rules can't be merged across accounts by construction.
public struct WindowTrustControls: Sendable, Equatable {
    public var allowScreenCapture: Bool
    public var allowCopyOut: Bool
    public init(allowScreenCapture: Bool, allowCopyOut: Bool) {
        self.allowScreenCapture = allowScreenCapture; self.allowCopyOut = allowCopyOut
    }
    public init(_ p: TrustPolicy) { self.init(allowScreenCapture: p.allowScreenCapture, allowCopyOut: p.allowCopyOut) }

    /// Strictest wins across the open sessions' policies. No session → `fallback` (the device policy).
    public static func strictest(_ policies: [TrustPolicy], fallback: TrustPolicy) -> WindowTrustControls {
        guard !policies.isEmpty else { return WindowTrustControls(fallback) }
        return WindowTrustControls(allowScreenCapture: policies.allSatisfy(\.allowScreenCapture),
                                   allowCopyOut: policies.allSatisfy(\.allowCopyOut))
    }
}

extension TenantPolicies {
    /// Window capture / copy-out across the tenants of the open sessions (strictest wins; A4).
    public func windowControls(openTenants: [String?]) -> WindowTrustControls {
        WindowTrustControls.strictest(openTenants.map { policy(forTenant: $0) }, fallback: device)
    }
}
