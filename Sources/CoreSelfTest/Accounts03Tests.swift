import Foundation
import CalendarCore
import MailCore
import OfficeTools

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
