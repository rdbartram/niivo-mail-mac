import Foundation
import CalendarCore
import MailCore

/// 0.4 labels (Graph only): label-list paging, clearing a removed label on a reopened draft / edited meeting,
/// the event editor's label rules, and Microsoft order regardless of Graph response order.
@MainActor
func runLabelGraphTests() async {
    section("Labels: nextLink paging, label removal, meeting label rules, response-order independence")
    LabelStampGuard.resetForSession()
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [GraphStub.self]
    let calSvc = GraphCalendarService(token: { "t" }, session: URLSession(configuration: cfg), labelScope: .none, claims: ClaimsEpisode())
    let listPath = "/beta/me/security/informationProtection/sensitivityLabels"
    let listURL = "https://graph.microsoft.com/beta/me/security/informationProtection/sensitivityLabels"
    let pid = "b0000000-0000-4000-8000-000000000001"
    func lbl(_ id: String, _ name: String, _ rank: Int, parent: String? = nil, parentRank: Int? = nil) -> String {
        let p = parent.map { p in
            #","parent":{"id":"\#(p)","name":"Confidential","isActive":false,"isAppliable":false\#(parentRank.map { ",\"sensitivity\":\($0)" } ?? "")}"#
        } ?? ""
        return #"{"id":"\#(id)","name":"\#(name)","sensitivity":\#(rank),"isActive":true,"hasProtection":false\#(p)}"#
    }
    let pub = lbl("c0000000-0000-4000-8000-000000000001", "Public", 0)
    let gen = lbl("c0000000-0000-4000-8000-000000000002", "General", 1)
    let cAll = lbl("c0000000-0000-4000-8000-000000000003", "All employees", 3, parent: pid, parentRank: 2)
    let cSpec = lbl("c0000000-0000-4000-8000-000000000004", "Specific people", 4, parent: pid, parentRank: 2)
    let high = lbl("c0000000-0000-4000-8000-000000000005", "Highly confidential", 5)

    // 1. Paging: three pages, mapped once (the parent nested on page 2 and 3 is one header).
    GraphStub.log = []
    GraphStub.handler = { req in
        let q = req.url!.query ?? ""
        guard req.url!.path == listPath else { return (404, "{}") }
        if q.contains("skiptoken=p2") { return (200, #"{"value":[\#(cAll)],"@odata.nextLink":"\#(listURL)?$skiptoken=p3"}"#) }
        if q.contains("skiptoken=p3") { return (200, #"{"value":[\#(cSpec),\#(high)]}"#) }
        return (200, #"{"value":[\#(pub),\#(gen)],"@odata.nextLink":"\#(listURL)?$skiptoken=p2"}"#)
    }
    do {
        let labels = try await calSvc.sensitivityLabels()
        let tree = LabelTree(labels)
        check(GraphStub.log.filter { $0.contains(listPath) }.count == 3, "label list follows @odata.nextLink (3 pages)")
        check(tree.appliable.map(\.name) == ["Public", "General", "All employees", "Specific people", "Highly confidential"],
              "labels from all pages, Microsoft order (\(tree.appliable.map(\.name)))")
        check(tree.isHeader(pid) && labels.filter { $0.id == pid }.count == 1, "a parent nested on two pages is one header")
    } catch { check(false, "paged label list (\(error))") }

    // Bounded: an endless nextLink stops at the cap instead of looping.
    GraphStub.log = []
    GraphStub.handler = { req in
        req.url!.path == listPath ? (200, #"{"value":[\#(pub)],"@odata.nextLink":"\#(listURL)?$skiptoken=again"}"#) : (404, "{}")
    }
    let capped = try? await calSvc.sensitivityLabels()
    check(capped?.count == 1 && GraphStub.log.count == 20, "endless nextLink capped at 20 pages (\(GraphStub.log.count) requests)")

    // A failing page fails the list (no partial policy).
    GraphStub.handler = { req in
        (req.url!.query ?? "").contains("skiptoken=p2") ? (500, #"{"error":{"code":"x"}}"#)
            : (200, #"{"value":[\#(pub)],"@odata.nextLink":"\#(listURL)?$skiptoken=p2"}"#)
    }
    let partial = try? await calSvc.sensitivityLabels()
    check(partial == nil, "a failing page throws instead of returning a partial list")

    // 4. Response order: every permutation gives the same tree, order and floor ranks.
    let all = [pub, gen, cAll, cSpec, high]
    func tree(_ order: [String]) -> LabelTree? {
        (try? GraphLabelMapper.decode(Data(#"{"value":[\#(order.joined(separator: ","))]}"#.utf8))).map(LabelTree.init)
    }
    let reference = tree(all)
    var rng = SystemRandomNumberGenerator()
    var perms: [[String]] = [all.reversed(), [cSpec, high, pub, cAll, gen], [cAll, cSpec, gen, pub, high]]
    for _ in 0..<12 { perms.append(all.shuffled(using: &rng)) }
    let refOrder = reference?.flattened.map(\.id) ?? []
    let refRanks = refOrder.map { reference?.floorRank($0) }
    var stable = true
    for p in perms {
        guard let t = tree(p) else { stable = false; break }
        if t.flattened.map(\.id) != refOrder || refOrder.map({ t.floorRank($0) }) != refRanks
            || !t.meetsFloor("c0000000-0000-4000-8000-000000000003", floor: "c0000000-0000-4000-8000-000000000004")
            || t.meetsFloor("c0000000-0000-4000-8000-000000000002", floor: "c0000000-0000-4000-8000-000000000003") {
            stable = false; print("    order-dependent for input order: \(p.map { $0.prefix(48) })")
        }
    }
    check(!refOrder.isEmpty && stable, "shuffled Graph responses: same order, floor ranks and sibling/downgrade rules")
    // A nested parent without its own `sensitivity` no longer takes the first-listed child's rank.
    let a = lbl("c0000000-0000-4000-8000-000000000003", "All employees", 3, parent: pid)
    let b = lbl("c0000000-0000-4000-8000-000000000004", "Specific people", 4, parent: pid)
    let r1 = tree([a, b])?.floorRank(pid), r2 = tree([b, a])?.floorRank(pid)
    check(r1 == 3 && r2 == 3, "unranked synthesised parent: lowest child rank whatever the order (\(String(describing: r1)), \(String(describing: r2)))")

    // 2. Mail: removing the label from a reopened labelled draft clears the property (Graph has no delete).
    let guid = FixtureCalendarService.labels[3].id
    check(MIPMetadata.read(MIPMetadata.clearedValue, scope: .none) == .none
          && MIPMetadata.read(MIPMetadata.clearedValue, scope: .tenant("t")) == .none, "the cleared value reads as unlabelled in every scope")
    MailStub.log = []
    let reject = RejectClear()
    MailStub.handler = { req, body in
        switch (req.httpMethod ?? "GET", req.url!.path) {
        case ("PATCH", "/v1.0/me/messages/d9"):
            let s = String(data: body ?? Data(), encoding: .utf8) ?? ""
            if s.contains("singleValueExtendedProperties"), reject.take() {
                return (400, [:], #"{"error":{"code":"ErrorInvalidProperty","message":"singleValueExtendedProperties value is invalid"}}"#)
            }
            return (200, [:], gmsg("d9", folder: "drafts"))
        case ("POST", "/v1.0/me/messages"): return (201, [:], gmsg("n1", folder: "drafts"))
        case ("PATCH", "/v1.0/me/messages/n1"): return (200, [:], gmsg("n1", folder: "drafts"))
        default: return (404, [:], #"{"error":{"code":"unexpected"}}"#)
        }
    }
    let mcfg = URLSessionConfiguration.ephemeral
    mcfg.protocolClasses = [MailStub.self]
    let mailSvc = GraphMailService(token: { "t" }, session: URLSession(configuration: mcfg), labelScope: .none)
    func props(_ c: MailStub.Captured) -> [[String: Any]]? {
        ((c.body.flatMap { try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any])?["singleValueExtendedProperties"] as? [[String: Any]]
    }
    do {
        let store = try mailStore()
        let sync = MailSync(service: mailSvc, store: store, compliance: mailEngine(), onChange: { _ in })
        let s = DraftSession(draftId: "d9", loading: true)
        s.adoptServerLabel(guid)
        var d = MailDraft(kind: .new, to: [EmailAddress(name: "B", address: "b@contoso.example")], subject: "Plan",
                          bodyHTML: "<p>x</p>", labelId: guid)
        s.markLoaded(d)
        d.labelId = nil
        try await s.save(d, sync: sync)                    // PATCH with the clear
        try await s.save(d, sync: sync)                    // unchanged: nothing
        d.subject = "Plan v2"
        try await s.save(d, sync: sync)                    // PATCH, clear again (stable, idempotent)
        let log = MailStub.captured().filter { $0.method != "GET" }
        let p0 = log.first.flatMap(props)
        check(log.count == 2 && log.allSatisfy { $0.method == "PATCH" && $0.path == "/v1.0/me/messages/d9" },
              "reopened draft: removing the label → one PATCH per change, no create (\(log.map { "\($0.method) \($0.path)" }))")
        check(p0?.count == 1 && p0?.first?["id"] as? String == MIPMetadata.extendedPropertyId
              && p0?.first?["value"] as? String == MIPMetadata.clearedValue, "the PATCH overwrites msip_labels with the cleared value")
        check(log.count == 2 && props(log[1])?.first?["value"] as? String == "", "a later save still clears (stable)")

        // Reopened labelled draft saved untouched: no request at all.
        MailStub.log = []
        let u = DraftSession(draftId: "d9", loading: true)
        let ud = MailDraft(kind: .new, to: [EmailAddress(name: "B", address: "b@contoso.example")], subject: "U",
                           bodyHTML: "<p>u</p>", labelId: guid)
        u.adoptServerLabel(guid); u.markLoaded(ud)
        try await u.save(ud, sync: sync)
        check(MailStub.captured().isEmpty, "reopened labelled draft saved untouched writes nothing")

        // A new, never-labelled draft: no property on create or update.
        MailStub.log = []
        let n = DraftSession()
        var nd = MailDraft(kind: .new, to: [EmailAddress(name: "B", address: "b@contoso.example")], subject: "N", bodyHTML: "<p>n</p>")
        try await n.save(nd, sync: sync)
        nd.subject = "N2"
        try await n.save(nd, sync: sync)
        let nl = MailStub.captured().filter { $0.method != "GET" }
        check(nl.count == 2 && nl.allSatisfy { props($0) == nil }, "never-labelled draft writes no label property")

        // A refused clear is retried without it and does NOT switch the stamp off for the session.
        MailStub.log = []
        reject.arm()
        d.subject = "Plan v3"
        try await s.save(d, sync: sync)
        let rl = MailStub.captured().filter { $0.method == "PATCH" }
        check(rl.count == 2 && props(rl[0]) != nil && props(rl[1]) == nil && !LabelStampGuard.isRejected,
              "rejected clear: one retry without the property, stamp stays enabled (\(rl.count) PATCHes)")
    } catch { check(false, "mail label clear (\(error))") }
    LabelStampGuard.resetForSession()

    // 3. Event editor rules.
    check(MeetingLabelRules.access(isNew: false, isOrganizer: true, isProtected: false, baselineKnown: false) == .readOnly,
          "organiser's meeting with a label unknown to the policy: read-only (can't rank a change)")
    check(MeetingLabelRules.access(isNew: true, isOrganizer: false, isProtected: false) == .pick
          && MeetingLabelRules.access(isNew: false, isOrganizer: true, isProtected: false) == .pickFromBaseline
          && MeetingLabelRules.access(isNew: false, isOrganizer: false, isProtected: false) == .readOnly
          && MeetingLabelRules.access(isNew: false, isOrganizer: true, isProtected: true) == .readOnly,
          "meeting label access: new → pick, organiser → pick from current, attendee / encrypted → read-only")
    let ft = LabelTree(FixtureCalendarService.labels)
    let ranked = ft.appliable.sorted { (ft.floorRank($0.id) ?? 0) < (ft.floorRank($1.id) ?? 0) }
    let low = ranked.first { !$0.hasProtection }!.id
    let hi = ranked.last { !$0.hasProtection && (ft.floorRank($0.id) ?? 0) > (ft.floorRank(low) ?? 0) }!.id
    let enc = ft.appliable.first { $0.hasProtection }?.id
    let strict = LabelPolicySettings(mandatory: true, justificationRequired: true, source: .mipPolicy)
    // Mail send gate for a reopened draft whose label was removed (baseline = the saved label): unchanged rules.
    let justify = LabelPolicySettings(justificationRequired: true, source: .mipPolicy)
    check(LabelGate.sendBlock(labelId: nil, baseline: hi, justification: nil, settings: strict, tree: ft) == .labelRequired
          && LabelGate.sendBlock(labelId: nil, baseline: hi, justification: "x", settings: justify, tree: ft) == nil
          && LabelGate.sendBlock(labelId: nil, baseline: hi, justification: nil, settings: justify, tree: ft) == .justificationNeeded,
          "removed label on a reopened draft: mandatory blocks, justification required")
    check(MeetingLabelRules.editBlock(labelId: nil, baseline: nil, justification: nil, settings: strict, tree: ft) == nil,
          "unlabelled meeting under a mandatory policy can still be edited (label unchanged)")
    check(enc.map { MeetingLabelRules.editBlock(labelId: $0, baseline: $0, justification: nil, settings: strict, tree: ft) == nil } ?? true,
          "meeting already carrying an encrypting label can still be moved (label unchanged)")
    check(MeetingLabelRules.editBlock(labelId: low, baseline: hi, justification: nil, settings: strict, tree: ft) == .justificationNeeded
          && MeetingLabelRules.editBlock(labelId: low, baseline: hi, justification: "Previous label was incorrect", settings: strict, tree: ft) == nil,
          "organiser downgrade needs the composer's justification")
    check(MeetingLabelRules.editBlock(labelId: nil, baseline: hi, justification: "x", settings: strict, tree: ft) == .labelRequired,
          "removing a meeting's label under a mandatory policy is blocked")
    check(enc.map { MeetingLabelRules.editBlock(labelId: $0, baseline: low, justification: nil, settings: strict, tree: ft) == .encrypts(labelName: ft.label($0)!.name) } ?? true,
          "changing a meeting to an encrypting label is blocked")
    check(MeetingLabelRules.editBlock(labelId: nil, baseline: hi, justification: nil, settings: .graphFallback, tree: ft) == nil,
          "Graph fallback: no mandatory / justification (nothing invented)")
    check(MeetingLabelRules.write(labelId: hi, baseline: hi, header: "h", stampEnabled: true) == nil
          && MeetingLabelRules.write(labelId: nil, baseline: hi, header: nil, stampEnabled: true) == .clear
          && MeetingLabelRules.write(labelId: hi, baseline: low, header: "h", stampEnabled: true) == .set("h")
          && MeetingLabelRules.write(labelId: hi, baseline: low, header: nil, stampEnabled: true) == nil
          && MeetingLabelRules.write(labelId: nil, baseline: hi, header: nil, stampEnabled: false) == nil,
          "meeting label write: unchanged / clear / set / no stamp / kill switch")

    let ev = CalendarEvent(id: "e1", calendarId: "prim", subject: "S", start: .now, end: .now.addingTimeInterval(1800), labelId: hi)
    var ed = EventDraft(ev)
    check(ed.labelId == hi && ed.graphJSON(changedFrom: EventDraft(ev))["singleValueExtendedProperties"] == nil,
          "existing meeting: the draft carries its label, an untouched edit writes none")
    ed.labelId = nil; ed.labelWrite = .clear
    let cj = ed.graphJSON(changedFrom: EventDraft(ev))["singleValueExtendedProperties"] as? [[String: Any]]
    check(cj?.first?["value"] as? String == MIPMetadata.clearedValue && ed.applied(to: ev).labelId == nil,
          "organiser removed the label → PATCH clears msip_labels, local copy unlabelled")
    var master = ev; master.labelId = nil   // series master fetched without its label
    var sd = EventDraft(ev); sd.subject = "S2"
    check(sd.graphJSON(changedFrom: EventDraft(master))["singleValueExtendedProperties"] == nil,
          "series edit with an unchanged label writes no label (master read without one)")

    // Calendar PATCH: a refused clear is retried without the property and doesn't disable the stamp.
    let patchOnce = Once()
    GraphStub.handler = { req in
        if req.httpMethod == "PATCH" {
            if patchOnce.first("p") { return (400, #"{"error":{"code":"ErrorInvalidProperty","message":"extended property rejected"}}"#) }
            return (200, graphEvent("e1", "2026-11-18T09:00:00.0000000", "2026-11-18T10:00:00.0000000"))
        }
        return (404, "{}")
    }
    GraphStub.log = []
    let cal = CalendarInfo(id: "prim", name: "Calendar", ownerName: "You", ownerAddress: "you@x", mailboxPath: "/me",
                           access: .own, canEdit: true, hexColor: nil, isDefault: true)
    let body = try? JSONSerialization.data(withJSONObject: ed.graphJSON(changedFrom: EventDraft(ev)))
    let updated = try? await calSvc.update(calendar: cal, eventId: "e1", patch: body ?? Data(), ifMatch: nil)
    check(updated != nil && GraphStub.log.filter { $0.hasPrefix("PATCH") }.count == 2 && !LabelStampGuard.isRejected,
          "meeting PATCH: rejected clear retried without it, stamp stays enabled")
    LabelStampGuard.resetForSession()
    GraphStub.handler = nil; MailStub.handler = nil
}

/// Refuses the next request carrying the label property once armed.
final class RejectClear: @unchecked Sendable {
    private let lock = NSLock(); private var armed = false
    func arm() { lock.withLock { armed = true } }
    func take() -> Bool { lock.withLock { defer { armed = false }; return armed } }
}
