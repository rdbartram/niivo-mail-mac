import Foundation
import CryptoKit
import TrustCore

// MULTI-ACCOUNT-PLAN §8 T3 (step 3): per-tenant signed policy load, wrong-key rejection → strict default, per-tenant
// anti-rollback, home tenant pinned to the legacy loader, window capture / copy-out strictest-wins, row / AI not merged.

@MainActor func runTenantPolicyTests() async {
    section("Accounts 0.3: per-tenant trust policy (T3)")
    let tA = "aaaaaaaa-0000-4000-8000-00000000000a", tB = "bbbbbbbb-0000-4000-8000-00000000000b"
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let now: TrustNow = { t0.addingTimeInterval(3600) }
    let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
    let keyA = Curve25519.Signing.PrivateKey(), keyB = Curve25519.Signing.PrivateKey(), keyLegacy = Curve25519.Signing.PrivateKey()
    func pin(_ k: Curve25519.Signing.PrivateKey, _ id: String = "k1") -> String { "\(id):" + k.publicKey.rawRepresentation.base64EncodedString() }
    func doc(_ k: Curve25519.Signing.PrivateKey, tenant: String?, version: Int, keyId: String = "k1",
             _ edit: (inout TrustPolicyOverlay) -> Void) -> (Data, Data) {
        var o = TrustPolicyOverlay(); edit(&o)
        let j = try! enc.encode(SignedTenantPolicy(keyId: keyId, tenantId: tenant, version: version, issuedAt: t0,
                                                   expiresAt: t0.addingTimeInterval(30 * 86400), policy: o))
        return (j, try! k.signature(for: j))
    }
    func tmp() -> URL {
        let u = FileManager.default.temporaryDirectory.appending(path: "t3-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    func write(_ d: (Data, Data), tenant: String, to dir: URL) {
        try? d.0.write(to: dir.appending(path: TenantPolicySource.fileName(forTenant: tenant)))
        try? d.1.write(to: dir.appending(path: TenantPolicySource.signatureFileName(forTenant: tenant)))
    }
    func applied(_ l: LoadedPolicy) -> Bool { l.sources.contains { $0.source == .tenantSigned && $0.applied } }
    let keysPrefs = StaticManagedPreferences(values: [TenantPolicySource.tenantPinnedKeysKey: [tA: [pin(keyA)], tB: [pin(keyB)]]],
                                             forced: [TenantPolicySource.tenantPinnedKeysKey])
    let strict = TrustPolicy.byodDefault

    // Per-tenant load: A's file and B's file, each with its own keys; neither affects the other.
    do {
        let dir = tmp(), st = InMemoryTrustStore()
        write(doc(keyA, tenant: tA, version: 3) { $0.allowScreenCapture = false; $0.aiAccess = .off }, tenant: tA, to: dir)
        write(doc(keyB, tenant: tB, version: 1) { $0.allowCopyOut = false }, tenant: tB, to: dir)
        let (a, oa) = TenantPolicySource.load(forTenant: tA, homeTenant: nil, prefs: keysPrefs, directory: dir, store: st, now: now)
        let (b, ob) = TenantPolicySource.load(forTenant: tB.uppercased(), homeTenant: nil, prefs: keysPrefs, directory: dir, store: st, now: now)
        check(applied(a) && oa == "tenant:file" && !a.policy.allowScreenCapture && a.policy.aiAccess == .off && a.policy.allowCopyOut,
              "T3: tenant A gets A's signed file")
        check(applied(b) && ob == "tenant:file" && !b.policy.allowCopyOut && b.policy.allowScreenCapture
              && b.policy.aiAccess == strict.aiAccess, "T3: tenant B gets B's file (case-insensitive id), none of A's")
        check(TenantPolicySource.fileName(forTenant: "{\(tA.uppercased())}") == "trust-policy.\(tA).json",
              "T3: file name keyed by the normalised tenant id")

        // Managed-prefs dict keyed by tenant wins over the file.
        let (j, s) = doc(keyA, tenant: tA, version: 4) { $0.allowPrint = false }
        var v = keysPrefs.values
        v[TenantPolicySource.tenantDocumentsKey] = [tA: ["document": String(decoding: j, as: UTF8.self), "signature": s.base64EncodedString()]]
        let mp = StaticManagedPreferences(values: v, forced: keysPrefs.forced)
        let (m, om) = TenantPolicySource.load(forTenant: tA, homeTenant: nil, prefs: mp, directory: dir, store: InMemoryTrustStore(), now: now)
        check(applied(m) && om == "tenant:managedPreferences" && !m.policy.allowPrint && m.policy.allowScreenCapture,
              "T3: managed-prefs dict keyed by tenant is used before the file pair")
        try? FileManager.default.removeItem(at: dir)
    }

    // Wrong key → rejected → strict default (never looser). Includes: B's file signed with A's key, A's (validly signed)
    // document replayed as B's, B's file signed with the device-wide legacy key, unforced per-tenant keys.
    do {
        let dir = tmp()
        let relax: (inout TrustPolicyOverlay) -> Void = { $0.offlineGraceDays = 60; $0.allowOfflineBodiesForLabelled = true; $0.allowScreenCapture = false }
        func loadB(_ prefs: ManagedPreferencesReading) -> (LoadedPolicy, String) {
            TenantPolicySource.load(forTenant: tB, homeTenant: tA, prefs: prefs, directory: dir, store: InMemoryTrustStore(), now: now)
        }
        write(doc(keyA, tenant: tB, version: 2, relax), tenant: tB, to: dir)
        let (w, ow) = loadB(keysPrefs)
        check(!applied(w) && ow == "tenant:file" && w.policy == strict
              && w.sources.contains { $0.notes.contains("rejected:badSignature") }, "T3: B's file signed with A's key → rejected, strict default")
        write(doc(keyB, tenant: tA, version: 2, relax), tenant: tB, to: dir)
        let (r, _) = loadB(keysPrefs)
        check(!applied(r) && r.policy == strict && r.sources.contains { $0.notes.contains("rejected:wrongTenant") },
              "T3: a document naming another tenant can't be used as B's")
        write(doc(keyB, tenant: nil, version: 2, relax), tenant: tB, to: dir)
        check(!applied(loadB(keysPrefs).0), "T3: a keyed document without a tenant id is rejected")
        write(doc(keyLegacy, tenant: tB, version: 2, relax), tenant: tB, to: dir)
        let legacyKeys = StaticManagedPreferences(values: [TenantPolicySource.pinnedKeysKey: [pin(keyLegacy)],
                                                           TenantPolicySource.tenantPinnedKeysKey: [tB: [pin(keyB)]]],
                                                  forced: [TenantPolicySource.pinnedKeysKey, TenantPolicySource.tenantPinnedKeysKey])
        check(!applied(loadB(legacyKeys).0) && loadB(legacyKeys).0.policy == strict,
              "T3: the device-wide legacy key never verifies a non-home tenant's document")
        write(doc(keyB, tenant: tB, version: 2, relax), tenant: tB, to: dir)
        let unforced = StaticManagedPreferences(values: [TenantPolicySource.tenantPinnedKeysKey: [tB: [pin(keyB)]]])
        check(!applied(loadB(unforced).0) && loadB(unforced).0.policy == strict, "T3: unforced per-tenant keys are ignored")
        let good = loadB(keysPrefs).0
        check(applied(good) && good.policy.offlineGraceDays == strict.offlineGraceDays && !good.policy.allowOfflineBodiesForLabelled
              && !good.policy.allowScreenCapture, "T3: a valid tenant document still only tightens")
        try? FileManager.default.removeItem(at: dir)
    }

    // Per-tenant anti-rollback: A at v5 doesn't block B at v2; A's rollback to v4 is rejected; a rejected doc doesn't bump.
    do {
        let dir = tmp(), st = InMemoryTrustStore()
        write(doc(keyA, tenant: tA, version: 5) { $0.allowPrint = false }, tenant: tA, to: dir)
        write(doc(keyB, tenant: tB, version: 2) { $0.allowPrint = false }, tenant: tB, to: dir)
        func load(_ t: String) -> LoadedPolicy {
            TenantPolicySource.load(forTenant: t, homeTenant: nil, prefs: keysPrefs, directory: dir, store: st, now: now).loaded
        }
        check(applied(load(tA)) && applied(load(tB)), "T3: A v5 and B v2 both apply (counters are per tenant)")
        check(st.data(forKey: TenantPolicySource.maxVersionKey(forTenant: tA)) == Data("5".utf8)
              && st.data(forKey: TenantPolicySource.maxVersionKey(forTenant: tB)) == Data("2".utf8),
              "T3: anti-rollback counter stored per tenant")
        write(doc(keyA, tenant: tA, version: 4) { $0.allowPrint = false }, tenant: tA, to: dir)
        let rb = load(tA)
        check(!applied(rb) && rb.policy == strict && rb.sources.contains { $0.notes.contains("rejected:rollback:4<5") },
              "T3: A's rollback to v4 rejected → strict default")
        check(applied(load(tB)), "T3: A's rollback doesn't affect B")
        write(doc(keyA, tenant: tB, version: 9) { _ in }, tenant: tB, to: dir)
        _ = load(tB)
        check(st.data(forKey: TenantPolicySource.maxVersionKey(forTenant: tB)) == Data("2".utf8),
              "T3: a rejected document never bumps the counter")
        try? FileManager.default.removeItem(at: dir)
    }

    // No file: strict default. Forced device MDM keys don't relax another tenant (nor switch it to managed defaults).
    do {
        let mdm = StaticManagedPreferences(values: ["profile": "managed", "offlineGraceDays": 60, "allowScreenCapture": false,
                                                    "appLockRequireBiometric": false],
                                           forced: ["profile", "offlineGraceDays", "allowScreenCapture", "appLockRequireBiometric"])
        let (n, on) = TenantPolicySource.load(forTenant: tB, homeTenant: tA, prefs: StaticManagedPreferences(), directory: tmp(),
                                              store: InMemoryTrustStore(), now: now)
        check(n.policy == strict && on == "default", "T3: tenant without a file → shipped strict default")
        let (f, _) = TenantPolicySource.load(forTenant: tB, homeTenant: tA, prefs: mdm, directory: nil, store: InMemoryTrustStore(), now: now)
        var expect = strict; expect.allowScreenCapture = false
        check(f.policy == expect, "T3: forced device MDM keys only tighten a non-home tenant (profile stays BYOD)")
        let (h, _) = TenantPolicySource.load(forTenant: tA, homeTenant: tA, prefs: mdm, directory: nil, store: InMemoryTrustStore(), now: now)
        check(h.policy.profile == .managed && h.policy.offlineGraceDays == 60, "T3: the home tenant keeps the device MDM relaxations")
        let (u, ou) = TenantPolicySource.load(forTenant: nil, homeTenant: tA, prefs: mdm, directory: nil, store: InMemoryTrustStore(), now: now)
        check(u.policy == expect && ou == "default", "T3: no tenant → strict default")
    }

    // Home tenant pinned: same result as the legacy loader on identical inputs (file pair, managed-prefs document,
    // forced MDM relax, no document), and the legacy anti-rollback counter is shared (no migration).
    do {
        let (lj, ls) = doc(keyLegacy, tenant: tA, version: 5) { $0.allowCopyOut = false; $0.cacheWindowMaxDays = 30 }
        let legacyPin: [String: Any] = [TenantPolicySource.pinnedKeysKey: [pin(keyLegacy)], TenantPolicySource.tenantKey: tA]
        let forcedKeys: Set<String> = [TenantPolicySource.pinnedKeysKey, TenantPolicySource.tenantKey]
        var mdmVals = legacyPin; mdmVals["profile"] = "managed"; mdmVals["offlineGraceDays"] = 30
        var docVals = legacyPin
        docVals[TenantPolicySource.documentKey] = String(decoding: lj, as: UTF8.self)
        docVals[TenantPolicySource.signatureKey] = ls.base64EncodedString()
        let fileDir = tmp()
        try? lj.write(to: fileDir.appending(path: TenantPolicySource.fileName))
        try? ls.write(to: fileDir.appending(path: TenantPolicySource.signatureFileName))
        let cases: [(String, ManagedPreferencesReading, URL?)] = [
            ("file pair", StaticManagedPreferences(values: legacyPin, forced: forcedKeys), fileDir),
            ("managed-prefs document", StaticManagedPreferences(values: docVals, forced: forcedKeys), nil),
            ("forced MDM relax", StaticManagedPreferences(values: mdmVals, forced: forcedKeys.union(["profile", "offlineGraceDays"])), fileDir),
            ("no document", StaticManagedPreferences(), tmp()),
        ]
        for (name, prefs, dir) in cases {
            let (old, oo) = TenantPolicySource.load(prefs: prefs, directory: dir, store: InMemoryTrustStore(), now: now)
            let (new, on) = TenantPolicySource.load(forTenant: tA.uppercased(), homeTenant: tA, prefs: prefs, directory: dir,
                                                    store: InMemoryTrustStore(), now: now)
            check(old.policy == new.policy && oo == on && old.sources == new.sources, "T3: home tenant = legacy loader (\(name))")
        }
        // Shared counter: v5 via the legacy API, then v4 via forTenant: home → rollback.
        let st = InMemoryTrustStore()
        _ = TenantPolicySource.load(prefs: StaticManagedPreferences(values: docVals, forced: forcedKeys), directory: nil, store: st, now: now)
        let (lj4, ls4) = doc(keyLegacy, tenant: tA, version: 4) { $0.allowCopyOut = false }
        var v4 = legacyPin
        v4[TenantPolicySource.documentKey] = String(decoding: lj4, as: UTF8.self); v4[TenantPolicySource.signatureKey] = ls4.base64EncodedString()
        let (r4, _) = TenantPolicySource.load(forTenant: tA, homeTenant: tA, prefs: StaticManagedPreferences(values: v4, forced: forcedKeys),
                                              directory: nil, store: st, now: now)
        check(!applied(r4) && r4.sources.contains { $0.notes.contains("rejected:rollback:4<5") },
              "T3: home tenant shares the legacy anti-rollback counter (no migration)")
        // The legacy document doesn't apply to another tenant.
        let (other, _) = TenantPolicySource.load(forTenant: tB, homeTenant: tA, prefs: StaticManagedPreferences(values: docVals, forced: forcedKeys),
                                                 directory: fileDir, store: InMemoryTrustStore(), now: now)
        check(other.policy == strict && !applied(other), "T3: the legacy single document never applies to another tenant")
        // A keyed home document can use the legacy pinned key; rejected keyed home doc → defaults + prefs.
        let hk = tmp()
        write(doc(keyLegacy, tenant: tA, version: 6) { $0.allowPrint = false }, tenant: tA, to: hk)
        let (hkl, hko) = TenantPolicySource.load(forTenant: tA, homeTenant: tA, prefs: StaticManagedPreferences(values: legacyPin, forced: forcedKeys),
                                                 directory: hk, store: InMemoryTrustStore(), now: now)
        check(applied(hkl) && hko == "tenant:file" && !hkl.policy.allowPrint, "T3: the home tenant's keyed file verifies with the legacy key")
        write(doc(keyB, tenant: tA, version: 6) { $0.allowPrint = false }, tenant: tA, to: hk)
        try? lj.write(to: hk.appending(path: TenantPolicySource.fileName))
        try? ls.write(to: hk.appending(path: TenantPolicySource.signatureFileName))
        let lp = StaticManagedPreferences(values: legacyPin, forced: forcedKeys)
        let (legacyOnly, _) = TenantPolicySource.load(prefs: lp, directory: hk, store: InMemoryTrustStore(), now: now)
        let (hbad, hbo) = TenantPolicySource.load(forTenant: tA, homeTenant: tA, prefs: lp, directory: hk, store: InMemoryTrustStore(), now: now)
        check(applied(hbad) && hbo == "file" && hbad.policy == legacyOnly.policy && !hbad.policy.allowCopyOut,
              "T3: a rejected keyed home document → the legacy document stays in force")
        // Garbage keyed file (lone .json, no .sig) next to a legacy document in managed prefs.
        let junk = tmp()
        try? Data("{}".utf8).write(to: junk.appending(path: TenantPolicySource.fileName(forTenant: tA)))
        let dp = StaticManagedPreferences(values: docVals, forced: forcedKeys)
        let (jl, jo) = TenantPolicySource.load(forTenant: tA, homeTenant: tA, prefs: dp, directory: junk, store: InMemoryTrustStore(), now: now)
        check(applied(jl) && jo == "managedPreferences" && !jl.policy.allowCopyOut && jl.policy.cacheWindowMaxDays == 30,
              "T3: a junk keyed file can't switch off the MDM-delivered legacy document")
        try? FileManager.default.removeItem(at: junk)
        for d in [fileDir, hk] { try? FileManager.default.removeItem(at: d) }
    }

    // Home-tenant resolution: forced → persisted → earliest account → opening session; persisted once.
    do {
        func res(_ f: String?, _ p: String?, _ a: [String?], _ o: String?) -> (String?, Bool) {
            let r = TenantPolicySource.resolveHomeTenant(forcedTenant: f, persisted: p, accountTenantsByAge: a, opening: o)
            return (r.tenant, r.final)
        }
        check(res("{\(tA.uppercased())}", tB, [tB, tA], tB) == (tA, true), "T3 home: a forced tenantPolicyTenantId of a known account wins")
        check(res(tB, nil, [tA], tA) == (tA, true), "T3 home: a forced tenant no account has (guest) doesn't take the home away")
        check(res(nil, tA, [tB], tB) == (tA, true), "T3 home: the persisted home tenant wins over the registry")
        check(res(nil, nil, [nil, tA, tB], tB) == (tA, true), "T3 home: the earliest-added account's tenant")
        check(res("", nil, [], tA) == (tA, false), "T3 home: registry not readable yet → the opening account, provisional")
        let st = InMemoryTrustStore()
        let pre = TenantPolicySource.homeTenant(prefs: StaticManagedPreferences(), store: st, accountTenantsByAge: [], opening: tB)
        check(pre.tenant == tB && !pre.final && st.data(forKey: TenantPolicySource.homeTenantStoreKey) == nil,
              "T3 home: a provisional answer isn't persisted")
        let first = TenantPolicySource.homeTenant(prefs: StaticManagedPreferences(), store: st, accountTenantsByAge: [tA, tB], opening: tB)
        let later = TenantPolicySource.homeTenant(prefs: StaticManagedPreferences(), store: st, accountTenantsByAge: [tB], opening: tB)
        check(first.tenant == tA && later.tenant == tA, "T3 home: resolved from the registry once and persisted (later changes don't move it)")
        let forcedSt = InMemoryTrustStore()
        _ = TenantPolicySource.homeTenant(prefs: StaticManagedPreferences(values: [TenantPolicySource.tenantKey: tB], forced: [TenantPolicySource.tenantKey]),
                                          store: forcedSt, accountTenantsByAge: [tB], opening: tB)
        check(forcedSt.data(forKey: TenantPolicySource.homeTenantStoreKey) == nil, "T3 home: a forced tenant isn't persisted")
    }

    // TenantPolicies lookup + window-level merge (A4) strictest-wins; row-level and AI never merged (A1/A3/A5).
    do {
        var loose = strict; loose.aiAccess = .followLabels
        var tight = strict; tight.allowScreenCapture = false; tight.allowCopyOut = false; tight.aiAccess = .off
        var homeDev = strict; homeDev.allowPrint = false
        var pols = TenantPolicies(device: homeDev, homeTenant: tA)
        check(pols.policy(forTenant: tA) == homeDev, "T3: home tenant not loaded yet → the device policy")
        check(pols.policy(forTenant: tB) == strict && pols.policy(forTenant: nil) == strict, "T3: other tenant not loaded → strict default")
        pols.set(TenantPolicyLoad(tenantId: tA.uppercased(), loaded: LoadedPolicy(policy: loose, sources: []), origin: "none"))
        pols.set(TenantPolicyLoad(tenantId: tB, loaded: LoadedPolicy(policy: tight, sources: []), origin: "tenant:file"))
        check(pols.policy(forTenant: tA) == loose && pols.policy(forTenant: "{\(tB.uppercased())}") == tight, "T3: policies keyed by tenant")

        let w = pols.windowControls(openTenants: [tA, tB])
        check(w == WindowTrustControls(allowScreenCapture: false, allowCopyOut: false), "T3/T4: window capture + copy-out strictest across open sessions")
        check(pols.windowControls(openTenants: [tA]) == WindowTrustControls(loose), "T3: one open session → its own controls")
        check(pols.windowControls(openTenants: []) == WindowTrustControls(homeDev), "T3: no session → device policy")
        var capOnly = strict; capOnly.allowScreenCapture = false
        check(WindowTrustControls.strictest([capOnly, loose], fallback: strict) == WindowTrustControls(allowScreenCapture: false, allowCopyOut: true),
              "T3: capture and copy-out merge independently")

        let idA = "oid-1.\(tA)", idB = "oid-2.\(tB)"
        let acct = pols.accountPolicies(tenantOf: [idA: tA, idB: tB])
        check(acct.aiAccess(for: idA) == .followLabels && acct.aiAccess(for: idB) == .off,
              "T3/T4: AI tier stays per account although the window merge is strict")
        check(!acct.rowShielded(account: idA) && acct.rowShielded(account: idB),
              "T3/T4: row shielding stays per account (A's rows not shielded by B)")
        check(acct.policy(for: idA) == loose && acct.policy(for: "unknown") == strict, "T3: account → own tenant policy; unknown → strict")
    }

    // 0.3 security review: the device document can't be dodged by moving the home pointer (tenant not MDM-forced).
    do {
        section("Accounts 0.3: device-document floor + app lock across tenants (security review)")
        let (lj, ls) = doc(keyLegacy, tenant: tA, version: 7) {
            $0.allowCopyOut = false; $0.cacheWindowMaxDays = 30; $0.wipeGroupId = "11111111-1111-4111-8111-111111111111"
            $0.appLockIdleMinutes = 2
        }
        let dir = tmp()
        try? lj.write(to: dir.appending(path: TenantPolicySource.fileName))
        try? ls.write(to: dir.appending(path: TenantPolicySource.signatureFileName))
        // Keys forced, tenant NOT forced, plus forced device relaxations the floor must not carry over.
        let unbound = StaticManagedPreferences(values: [TenantPolicySource.pinnedKeysKey: [pin(keyLegacy)], "profile": "managed",
                                                        "offlineGraceDays": 60],
                                               forced: [TenantPolicySource.pinnedKeysKey, "profile", "offlineGraceDays"])
        // The user pointed home at their personal tenant B: work tenant A is now "another tenant".
        let st = InMemoryTrustStore()
        let (w, wo) = TenantPolicySource.load(forTenant: tA, homeTenant: tB, prefs: unbound, directory: dir, store: st, now: now)
        check(applied(w) && wo == "default+device", "floor: a non-home tenant gets the device document (origin \(wo))")
        check(!w.policy.allowCopyOut && w.policy.cacheWindowMaxDays == 30 && w.policy.appLock.idleMinutes == 2,
              "floor: the device document's restrictions hold on the work tenant after the home pointer moved")
        check(w.policy.profile == .byod && w.policy.offlineGraceDays == strict.offlineGraceDays,
              "floor: never the device's MDM relaxations (profile stays BYOD, grace not relaxed)")
        check(w.policy.wipeGroupId == nil, "floor: the device document's wipe group stays off another tenant")
        check(st.data(forKey: "trust.policy.maxVersion") == nil, "floor: the legacy anti-rollback counter is only read")
        // A non-home tenant whose own keyed document is rejected falls back to strict default + the floor.
        let bad = tmp()
        try? lj.write(to: bad.appending(path: TenantPolicySource.fileName)); try? ls.write(to: bad.appending(path: TenantPolicySource.signatureFileName))
        write(doc(keyB, tenant: tA, version: 1) { $0.allowPrint = false }, tenant: tA, to: bad)   // signed by a key nobody pinned for A
        let (r, ro) = TenantPolicySource.load(forTenant: tA, homeTenant: tB, prefs: unbound, directory: bad, store: InMemoryTrustStore(), now: now)
        check(ro == "tenant:file+device" && !r.policy.allowCopyOut && r.policy.allowPrint,
              "floor: rejected keyed document → strict default + device document (origin \(ro))")
        // Anti-rollback still applies to the floor.
        let rb = InMemoryTrustStore(); rb.set(Data("9".utf8), forKey: "trust.policy.maxVersion")
        let (old, oo) = TenantPolicySource.load(forTenant: tA, homeTenant: tB, prefs: unbound, directory: dir, store: rb, now: now)
        check(old.policy == strict && oo == "default", "floor: a rolled-back device document isn't used as a floor")
        // MDM forces the tenant and it is home: another tenant is genuinely another tenant, no floor (unchanged design).
        let bound = StaticManagedPreferences(values: [TenantPolicySource.pinnedKeysKey: [pin(keyLegacy)], TenantPolicySource.tenantKey: tA],
                                             forced: [TenantPolicySource.pinnedKeysKey, TenantPolicySource.tenantKey])
        let (b, bo) = TenantPolicySource.load(forTenant: tB, homeTenant: tA, prefs: bound, directory: dir, store: InMemoryTrustStore(), now: now)
        check(b.policy == strict && bo == "default", "floor: none when the home tenant is the MDM-forced one")
        // Forced tenant that isn't home (guest account, or home pinned elsewhere): the floor applies.
        let (g, go) = TenantPolicySource.load(forTenant: tA, homeTenant: tB, prefs: bound, directory: dir, store: InMemoryTrustStore(), now: now)
        check(go == "default+device" && !g.policy.allowCopyOut, "floor: applies when the forced tenant isn't the home tenant")
        // No device document at all: strict default, as before.
        let (n, no) = TenantPolicySource.load(forTenant: tA, homeTenant: tB, prefs: unbound, directory: tmp(), store: InMemoryTrustStore(), now: now)
        check(n.policy == strict && no == "default", "floor: no device document → strict default")
    }

    // App lock: strictest across the device load and every loaded tenant.
    do {
        let off = AppLockPolicy(requireBiometric: false, idleMinutes: 0)
        check(AppLockPolicy.strictest([off, off]) == off, "app lock: nobody requires it → device value")
        check(AppLockPolicy.strictest([off, .init(requireBiometric: true, idleMinutes: 10)]) == .init(requireBiometric: true, idleMinutes: 10),
              "app lock: one tenant requiring it turns it on")
        check(AppLockPolicy.strictest([.init(requireBiometric: true, idleMinutes: 0), .init(requireBiometric: true, idleMinutes: 15),
                                       .init(requireBiometric: false, idleMinutes: 1)]) == .init(requireBiometric: true, idleMinutes: 15),
              "app lock: shortest positive idle among the tenants that require the lock (0 is the loosest)")
        var dev = strict; dev.appLock = off
        var tight = strict; tight.appLock = .init(requireBiometric: true, idleMinutes: 3)
        var p = TenantPolicies(device: dev, homeTenant: tA)
        check(p.appLock == off, "app lock: device only before any tenant loads")
        p.set(TenantPolicyLoad(tenantId: tB, loaded: LoadedPolicy(policy: tight, sources: []), origin: "tenant:file"))
        check(p.appLock == tight.appLock, "app lock: another tenant's stricter lock applies app-wide")

        struct Yes: LocalAuthenticating { func authenticate(reason: String) async -> Bool { true } }
        let l = AppLock(policy: off, authenticator: Yes())
        l.adopt(.init(requireBiometric: false, idleMinutes: 0))
        check(!l.isLocked, "adopt: same policy → nothing happens")
        l.adopt(.init(requireBiometric: true, idleMinutes: 5))
        check(l.isLocked && l.policy.requireBiometric, "adopt: a tenant turning the lock on locks the app now")
        _ = await l.unlock()
        l.adopt(.init(requireBiometric: true, idleMinutes: 2))
        check(!l.isLocked && l.policy.idleMinutes == 2, "adopt: a shorter idle timeout applies without a fresh unlock")
    }
}
