import Foundation
import CryptoKit
import AccountSessions
import CalendarCore
import MailCore
import TrustCore

// MULTI-ACCOUNT-PLAN step 5: From across accounts + the cross-account forward gate. T6 (gate reason codes), T7 (From
// choices + default From), the From switch plan (label removed when invalid in the new tenant), the draft move between
// two accounts' real MailSync engines (saved in the new account, deleted in the old one), send through the chosen
// account's engine only, the cross-account wire shape, and l10n of the gate codes (no English in MailCore). Drives the
// MailCore code the app's composer calls (ComposeAccounts.swift); app wiring is compile-enforced + source checks.

/// Fixture mail service that records every draft save / send / action it receives.
final class RecordingMailService: MailService, @unchecked Sendable {
    let inner: FixtureMailService
    let calls = Flags()
    private let lock = NSLock()
    private var _saved: [MailDraft] = []
    var failSaves = false
    init(seed: UInt64) { inner = FixtureMailService(seed: seed) }
    var saved: [MailDraft] { lock.withLock { _saved } }
    func me() async throws -> EmailAddress { try await inner.me() }
    func folders(mailbox: String) async throws -> [MailFolder] { try await inner.folders(mailbox: mailbox) }
    func delta(folder: MailFolder, deltaLink: String?, top: Int, since: Date?) async throws -> MailDelta {
        try await inner.delta(folder: folder, deltaLink: deltaLink, top: top, since: since)
    }
    func page(folder: MailFolder, before: MailCursor?, top: Int) async throws -> [MailMessage] { try await inner.page(folder: folder, before: before, top: top) }
    func message(id: String, mailbox: String) async throws -> MailMessage { try await inner.message(id: id, mailbox: mailbox) }
    func apply(_ action: MailAction, messageId: String, mailbox: String) async throws -> MailMessage? {
        calls.hit("apply"); if case .delete = action { calls.hit("delete:\(messageId)") }
        return try await inner.apply(action, messageId: messageId, mailbox: mailbox)
    }
    func saveDraft(_ draft: MailDraft, mailbox: String) async throws -> MailMessage {
        calls.hit("saveDraft")
        if failSaves { throw MailServiceError.offline }
        lock.withLock { _saved.append(draft) }
        return try await inner.saveDraft(draft, mailbox: mailbox)
    }
    func send(draftId: String, mailbox: String, sendAt: Date?) async throws {
        calls.hit("send"); calls.hit("send:\(draftId)")
        try await inner.send(draftId: draftId, mailbox: mailbox, sendAt: sendAt)
    }
    func search(_ query: String, mailbox: String, top: Int) async throws -> [MailMessage] { try await inner.search(query, mailbox: mailbox, top: top) }
    func rules(mailbox: String) async throws -> [MailRule] { try await inner.rules(mailbox: mailbox) }
    func saveRule(_ rule: MailRule, mailbox: String) async throws -> MailRule { try await inner.saveRule(rule, mailbox: mailbox) }
    func deleteRule(id: String, mailbox: String) async throws { try await inner.deleteRule(id: id, mailbox: mailbox) }
    func automaticReplies(mailbox: String) async throws -> AutomaticReplies { try await inner.automaticReplies(mailbox: mailbox) }
    func setAutomaticReplies(_ replies: AutomaticReplies, mailbox: String) async throws -> AutomaticReplies {
        try await inner.setAutomaticReplies(replies, mailbox: mailbox)
    }
    func regionalSettings(mailbox: String) async throws -> MailboxRegionalSettings { try await inner.regionalSettings(mailbox: mailbox) }
    func createFolder(displayName: String, parentId: String?, mailbox: String) async throws -> MailFolder { try await inner.createFolder(displayName: displayName, parentId: parentId, mailbox: mailbox) }
    func renameFolder(id: String, displayName: String, mailbox: String) async throws -> MailFolder { try await inner.renameFolder(id: id, displayName: displayName, mailbox: mailbox) }
    func moveFolder(id: String, toParentId: String?, mailbox: String) async throws -> MailFolder { try await inner.moveFolder(id: id, toParentId: toParentId, mailbox: mailbox) }
    func deleteFolder(id: String, mailbox: String) async throws { try await inner.deleteFolder(id: id, mailbox: mailbox) }
    func markAllRead(folderId: String, mailbox: String) async throws -> Int { try await inner.markAllRead(folderId: folderId, mailbox: mailbox) }
    func addAttachment(_ attachment: OutgoingAttachment, toDraft draftId: String, mailbox: String) async throws -> AttachmentInfo {
        try await inner.addAttachment(attachment, toDraft: draftId, mailbox: mailbox)
    }
    func emptyFolder(folderId: String, mailbox: String) async throws -> Int { try await inner.emptyFolder(folderId: folderId, mailbox: mailbox) }
}

private func m5(_ id: String, label: String? = nil, to: [EmailAddress] = [], att: [AttachmentInfo] = [],
                origin: LabelOrigin? = nil) -> MailMessage {
    var m = MailMessage(id: id, folderId: "inbox", conversationId: "c-\(id)", subject: "Quarterly <plan> & co",
                        from: EmailAddress(name: "Sender", address: "s@contoso.example"), toRecipients: to,
                        received: Date(timeIntervalSince1970: 1_800_000_000), attachments: att, labelId: label)
    m.hasAttachments = !att.isEmpty
    if let origin { m.labelOrigin = origin }
    return m
}

@MainActor func runAccounts05Tests() async {
    let tA = "aaaaaaaa-0000-4000-8000-00000000000a", tB = "bbbbbbbb-0000-4000-8000-00000000000b"
    let idA = "0a0a0a0a-1111-4000-8000-000000000001.\(tA)", idB = "0b0b0b0b-2222-4000-8000-000000000002.\(tB)"
    let idA2 = "0c0c0c0c-3333-4000-8000-000000000003.\(tA)"
    let a = Account(id: idA, tenantId: tA, username: "ryan@a.example", displayName: "Contoso")
    let a2 = Account(id: idA2, tenantId: tA, username: "team@a.example", displayName: "Contoso Team")
    let b = Account(id: idB, tenantId: tB, username: "ryan@b.example", displayName: "Fabrikam")
    let conf = SensitivityLabel(id: "11110000-0000-4000-8000-000000000001", name: "Confidential", priority: 2)
    let enc = SensitivityLabel(id: "11110000-0000-4000-8000-000000000002", name: "Highly Confidential", priority: 3, hasProtection: true)
    let treeA = LabelTree([conf, enc])
    let open = ForwardPolicy(allowCopyOut: true, allowAttachmentsDownload: true)
    func ev(_ m: MailMessage, to: Account = b, synced: Bool = true, encrypted: Bool = false, attachments: Bool = true,
            src: ForwardPolicy? = ForwardPolicy(allowCopyOut: true, allowAttachmentsDownload: true),
            snd: ForwardPolicy? = ForwardPolicy(allowCopyOut: true, allowAttachmentsDownload: true)) -> CrossAccountForward.Verdict {
        CrossAccountForward.evaluate(original: m, sourceAccount: a, sourceTree: treeA, treeSynced: synced, sending: to,
                                     encrypted: encrypted, carriesAttachments: attachments, sourcePolicy: src, sendingPolicy: snd)
    }

    // MARK: T6
    section("Accounts 0.3 step 5 T6: forward gate reason codes")
    check(ev(m5("x", label: enc.id), to: a2) == .allow, "T6: same tenant, other account → allow (label floor as usual)")
    check(ev(m5("x", label: enc.id), to: a) == .allow, "T6: same account → allow")
    check(ev(m5("x")) == .allow, "T6: cross-tenant, unlabelled → allow")
    check(ev(m5("x", label: conf.id)) == .confirm(ForwardGateReason(.labelledLeavesTenant, ["Confidential", "Contoso", "Fabrikam"])),
          "T6: unprotected label → confirm(labelledLeavesTenant, label, source, sending)")
    check(ev(m5("x", label: enc.id)) == .block(ForwardGateReason(.protectedLabel, ["Highly Confidential", "Fabrikam"])),
          "T6: protected label → block(protectedLabel)")
    check(ev(m5("x", label: "deadbeef-0000-4000-8000-000000000000")) == .block(ForwardGateReason(.labelUnresolved, ["Contoso"])),
          "T6: unknown label id → block(labelUnresolved)")
    check(ev(m5("x", label: conf.id), synced: false) == .block(ForwardGateReason(.labelUnresolved, ["Contoso"])),
          "T6: source labels not synced → block (fail closed), even for a known id")
    let rpmsg = AttachmentInfo(id: "r", name: "message.rpmsg", contentType: "application/x-microsoft-rpmsg-message", size: 1)
    check(ev(m5("x", att: [rpmsg])) == .block(ForwardGateReason(.encrypted, ["Contoso", "Fabrikam"])), "T6: rpmsg → block(encrypted)")
    check(ev(m5("x", origin: .foreignProtected)) == .block(ForwardGateReason(.encrypted, ["Contoso", "Fabrikam"])),
          "T6: foreignProtected → block(encrypted)")
    check(ev(m5("x"), encrypted: true).isBlock, "T6: protected-content signal → block")
    check(ev(m5("x", label: conf.id, origin: .tenantUnknown)).reason?.code == .labelUnresolved, "T6: tenantUnknown provenance → block")
    // Policies only tighten.
    check(ev(m5("x"), src: nil) == .block(ForwardGateReason(.policyUnavailable, ["Contoso"])), "T6: source policy not loaded → block")
    check(ev(m5("x"), snd: nil) == .block(ForwardGateReason(.policyUnavailable, ["Fabrikam"])), "T6: sending policy not loaded → block")
    check(ev(m5("x"), src: ForwardPolicy(allowCopyOut: false, allowAttachmentsDownload: true)).reason?.code == .sourceCopyOutBlocked,
          "T6: source policy forbids copy-out → block")
    let file = AttachmentInfo(id: "f", name: "plan.xlsx", contentType: "application/vnd.ms-excel", size: 10)
    let noFiles = ForwardPolicy(allowCopyOut: true, allowAttachmentsDownload: false)
    check(ev(m5("x", att: [file]), src: noFiles).reason?.code == .attachmentsBlocked, "T6: forward attachments, source forbids them → block")
    check(ev(m5("x", att: [file]), attachments: false, src: noFiles) == .allow, "T6: a reply (attachments not carried) isn't blocked by it")
    check(ev(m5("x", label: conf.id, att: [file])).reason?.code == .labelledLeavesTenant, "T6: attachments follow the message's verdict")
    check(ev(m5("x", label: enc.id), src: open, snd: open).isBlock, "T6: an open policy never loosens a label block")
    // Draft-level gate: an allowed cross-tenant message still needs one acknowledgement; same tenant needs none.
    let g = CrossAccountForward.gate(ev(m5("x")), source: a, sending: b)
    check(g.crossTenant && g.confirmation == ForwardGateReason(.leavesTenant, ["Contoso", "Fabrikam"]) && g.block == nil,
          "T6: allowed cross-tenant → confirm sheet (leavesTenant)")
    check(CrossAccountForward.gate(ev(m5("x"), to: a2), source: a, sending: a2).confirmation == nil, "T6: same tenant → no sheet")
    let gb = CrossAccountForward.gate(ev(m5("x", label: enc.id)), source: a, sending: b)
    check(gb.block?.code == .protectedLabel && gb.confirmation == nil, "T6: block → banner, no sheet")
    let r1 = ForwardGateReason(.leavesTenant, ["Contoso", "Fabrikam"])
    check(CrossAccountForward.acceptanceKey(source: idA, sending: idB, reason: r1) != CrossAccountForward.acceptanceKey(source: idA, sending: idA2, reason: r1)
          && CrossAccountForward.acceptanceKey(source: idA, sending: idB, reason: r1) != CrossAccountForward.acceptanceKey(source: idA, sending: idB, reason: ForwardGateReason(.labelledLeavesTenant, ["Confidential", "Contoso", "Fabrikam"])),
          "T6: one acceptance per (source, sending, verdict)")
    // The one decision From change, the move and Send all take.
    check(CrossAccountForward.step(nil) { _ in false } == .proceed, "step: nothing to gate → proceed")
    check(CrossAccountForward.step(gb) { _ in true } == .blocked(ForwardGateReason(.protectedLabel, ["Highly Confidential", "Fabrikam"])),
          "step: a block can't be accepted away")
    check(CrossAccountForward.step(g) { _ in false } == .confirm(r1) && CrossAccountForward.step(g) { $0 == r1 } == .proceed,
          "step: unaccepted → confirm sheet; accepted → proceed")

    // MARK: T7
    section("Accounts 0.3 step 5 T7: From choices across accounts + default From")
    let shared = SendIdentity(address: "support@b.example", name: "Support", mailbox: "support@b.example", mode: .sendAs)
    let alias = SendIdentity(address: "ryan.alias@b.example", name: "Ryan")
    let sameInBoth = SendIdentity(address: "same@x.example", name: "Same")
    let groups = FromChoices.build([
        .init(account: a, me: EmailAddress(name: "Ryan", address: "ryan@a.example"), identities: [sameInBoth]),
        .init(account: b, me: EmailAddress(name: "Ryan", address: "ryan@b.example"),
              identities: [shared, SendIdentity(address: "ryan@b.example", name: "Ryan"), alias, alias, sameInBoth]),
        .init(account: a2, me: nil, identities: []),
    ])
    check(groups.map(\.accountId) == [idA, idB], "T7: one group per account in the given order; one knowing nothing has none")
    check(groups.allSatisfy { g in g.choices.allSatisfy { $0.accountId == g.accountId } }, "T7: every choice stays in its own account")
    check(groups[1].choices.map(\.identity.address) == ["ryan@b.example", "ryan.alias@b.example", "same@x.example", "support@b.example"],
          "T7: own / aliases first, send-as after, duplicates dropped")
    check(groups[0].choices.map(\.identity.address) == ["same@x.example"], "T7: a configured self-send identity replaces the signed-in fallback")
    let inA = groups[0].choices.first { $0.identity == sameInBoth }!, inB = groups[1].choices.first { $0.identity == sameInBoth }!
    check(inA != inB && inA.id != inB.id, "T7: the same identity in two accounts is two choices (keyed by account)")
    let fb = FromChoices.build([.init(account: b, me: EmailAddress(name: "R", address: "ryan@b.example"), identities: [shared])])
    check(fb[0].choices.first?.identity.address == "ryan@b.example" && fb[0].choices.count == 2, "T7: no self-send configured → the signed-in user first")
    // Default From. A is focused; the row is B's (All Inboxes).
    let toAlias = m5("b1", to: [EmailAddress(name: "Ryan", address: "ryan.alias@b.example")])
    for k in [MailDraft.Kind.reply, .replyAll, .forward] {
        let d = FromDefault.pick(kind: k, sourceAccount: idB, message: toAlias, mailbox: "me", newMailAccount: idA, groups: groups)
        check(d?.accountId == idB && d?.identity.address == "ryan.alias@b.example", "T7: \(k) of B's row (A focused) → B's addressed alias")
    }
    let plainB = m5("b2", to: [EmailAddress(name: "X", address: "x@b.example")])
    check(FromDefault.pick(kind: .reply, sourceAccount: idB, message: plainB, mailbox: "me", newMailAccount: idA, groups: groups)?.identity.address == "ryan@b.example",
          "T7: reply not addressed to an alias → B's primary identity")
    check(FromDefault.pick(kind: .reply, sourceAccount: idB, message: plainB, mailbox: "support@b.example", newMailAccount: idA, groups: groups)?.identity == shared,
          "T7: reply in B's shared mailbox → its send-as identity")
    check(FromDefault.pick(kind: .reply, sourceAccount: idA, message: plainB, mailbox: "me", newMailAccount: idA, groups: groups)?.accountId == idA,
          "T7: focused reply → the focused account (never another account's identity)")
    check(FromDefault.pick(kind: .new, sourceAccount: nil, message: nil, mailbox: "me", newMailAccount: idA, groups: groups)?.accountId == idA,
          "T7: new mail, focused → the focused account")
    check(FromDefault.pick(kind: .new, sourceAccount: nil, message: nil, mailbox: "me", newMailAccount: idB, groups: groups)?.identity.address == "ryan@b.example",
          "T7: new mail in All Inboxes → the default account's primary identity")
    check(FromDefault.pick(kind: .new, sourceAccount: nil, message: nil, mailbox: "support@b.example", newMailAccount: idB, groups: groups)?.identity == shared,
          "T7: new mail from a shared mailbox → its identity")
    check(FromDefault.pick(kind: .reply, sourceAccount: "unknown", message: plainB, mailbox: "me", newMailAccount: idA, groups: groups) == nil,
          "T7: an account without choices gets no From (never another account's)")

    // MARK: From switch plan
    section("Accounts 0.3 step 5: changing From — label, floor, wire shape")
    let treeB = LabelTree([SensitivityLabel(id: "22220000-0000-4000-8000-000000000001", name: "B General", priority: 0)])
    let p1 = FromSwitchPlan.plan(draftAccount: a, target: b, sourceAccount: a, labelId: conf.id, targetTree: treeB, targetSynced: true)
    check(p1.moveDraft && p1.crossAccount && p1.crossTenant && p1.label == .remove(requireNew: true) && !p1.keepsFloor,
          "switch A → B: draft moves, label removed and a new one required, floor dropped")
    let p2 = FromSwitchPlan.plan(draftAccount: a, target: a2, sourceAccount: a, labelId: conf.id, targetTree: treeA, targetSynced: true)
    check(p2.moveDraft && p2.crossAccount && !p2.crossTenant && p2.label == .keep && p2.keepsFloor, "switch A → A2 (same tenant): label + floor kept")
    let p3 = FromSwitchPlan.plan(draftAccount: a, target: b, sourceAccount: a, labelId: conf.id, targetTree: LabelTree([]), targetSynced: true)
    check(p3.label == .remove(requireNew: false), "target tenant publishes no labels: removed, none required")
    let p4 = FromSwitchPlan.plan(draftAccount: a, target: b, sourceAccount: a, labelId: conf.id, targetTree: LabelTree([]), targetSynced: false)
    check(p4.label == .remove(requireNew: true), "target labels not synced: removed and required (fail closed)")
    let lbl = "11111111-2222-4333-8444-555555555555"   // same GUID in both tenants, different labels (T4)
    let p5 = FromSwitchPlan.plan(draftAccount: a, target: b, sourceAccount: nil, labelId: lbl,
                                 targetTree: LabelTree([SensitivityLabel(id: lbl, name: "B Secret", priority: 3)]), targetSynced: true)
    check(p5.label == .remove(requireNew: true) && !p5.crossAccount, "the same label id in the other tenant is another label: removed (new mail)")
    let back = FromSwitchPlan.plan(draftAccount: b, target: a, sourceAccount: a, labelId: nil, targetTree: treeA, targetSynced: true)
    check(back.moveDraft && !back.crossAccount && back.keepsFloor && back.label == .none, "back to the original's account: createReply shape + floor again")
    var reply = MailDraft(kind: .forward, replyTo: "msg-1", subject: "Fw: x", bodyHTML: "<p>hi</p>")
    reply.omitHistory = true
    let w = CrossAccountDraft.wire(reply, crossAccount: true)
    check(w.kind == .new && w.replyTo == nil && w.omitHistory == nil && w.subject == "Fw: x", "cross-account wire: a new message, never createForward of A's id")
    check(CrossAccountDraft.wire(reply, crossAccount: false) == reply, "same-account wire unchanged")
    let q = CrossAccountDraft.quote(original: m5("q", to: [EmailAddress(name: "Bo", address: "bo@a.example")]),
                                    bodyHTML: "<html><body><p>Original body</p></body></html>", isHTML: true, sent: "1.12.2026",
                                    labels: .init(from: "Von:", sent: "Gesendet:", to: "An:", cc: "Cc:", subject: "Betreff:"))
    let doc = q.wrap("<p>mine</p>")
    check(doc.contains("<p>mine</p>") && doc.contains("<p>Original body</p>") && doc.contains("Von:") && doc.contains("Quarterly &lt;plan&gt; &amp; co")
          && doc.range(of: "<p>mine</p>")!.lowerBound < doc.range(of: "Original body")!.lowerBound && q.hasHistory,
          "quote: user's part on top, header labels from the app, original escaped below")
    let qp = CrossAccountDraft.quote(original: m5("q"), bodyHTML: "a <b> c", isHTML: false, sent: "", labels: .init(from: "", sent: "", to: "", cc: "", subject: ""))
    check(qp.suffix.contains("a &lt;b&gt; c"), "quote: plain text body escaped")

    // MARK: Draft move + send through the chosen account's engine
    section("Accounts 0.3 step 5: draft moves between accounts; send through the chosen account only")
    func engine(_ svc: RecordingMailService) throws -> (MailSync, MailStore) {
        let st = try MailStore(url: nil, key: SymmetricKey(size: .bits256))
        return (MailSync(service: svc, store: st, compliance: CachedLabelPolicyEngine(), mailboxes: ["me"], settings: MailSettings(), pageSize: 50) { _ in }, st)
    }
    do {
        let svcA = RecordingMailService(seed: 0xA), svcB = RecordingMailService(seed: 0xB)
        let (syncA, stA) = try engine(svcA), (syncB, stB) = try engine(svcB)
        await syncA.syncNow(); await syncB.syncNow()
        // A reply in A (createReply of A's message), saved in A.
        let ia = (try? stA.folder(wellKnown: .inbox, mailbox: "me")).flatMap { $0 }.flatMap { try? stA.messages(folderId: $0.id, limit: 5).first }
        guard let orig = ia else { check(false, "A has an inbox message"); return }
        let session = DraftSession()
        var d = MailDraft(kind: .reply, replyTo: orig.id, to: [EmailAddress(name: "X", address: "x@contoso.example")], subject: "Re: x", bodyHTML: "<p>draft</p>")
        _ = try await session.save(d, sync: syncA)
        let oldId = session.draftId
        check(oldId != nil && svcA.calls.count("saveDraft") == 1 && svcB.calls.count("saveDraft") == 0, "draft saved in A only")
        // From → B (cross-account): wire shape new message; saved in B, deleted from A.
        d = CrossAccountDraft.wire(d, crossAccount: true)
        let moved = try await DraftMove.move(d, from: session, oldSync: syncA, to: syncB)
        check(moved.draftId != nil, "move: a new draft in B")
        check(svcB.calls.count("saveDraft") == 1 && svcB.saved.last?.existingId == nil && svcB.saved.last?.replyTo == nil,
              "move: B's service got one fresh save (no A id reaches B)")
        check(svcA.calls.count("saveDraft") == 1, "move: nothing new saved in A")
        let inADrafts = (try? stA.message(id: oldId!, includeBody: false))??.folderId
        let delA = (try? stA.folder(wellKnown: .deleteditems, mailbox: "me"))??.id
        check(session.draftId == nil && inADrafts == delA, "move: the old draft is deleted from A (through A's engine)")
        check((try? stB.message(id: moved.draftId!, includeBody: false)) != nil, "move: the draft lives in B's store")
        // Save failure in the new account: nothing deleted in the old one.
        let svcC = RecordingMailService(seed: 0xC); svcC.failSaves = true
        let (syncC, _) = try engine(svcC)
        let deletesB = svcB.calls.count("apply")
        do { _ = try await DraftMove.move(d, from: moved, oldSync: syncB, to: syncC); check(false, "move to a failing account throws") }
        catch { check(error as? DraftMove.MoveError == .newAccountSaveFailed, "move: a failed save in the new account throws") }
        check(moved.draftId != nil && svcB.calls.count("apply") == deletesB, "move failed: the old draft stays (nothing deleted)")
        // Attachments come along: a moved draft carrying files (copied from the original / the old server copy).
        var withFiles = d
        withFiles.attachments = [OutgoingAttachment(name: "plan.xlsx", contentType: "application/vnd.ms-excel", data: Data(repeating: 7, count: 64))]
        let s2 = DraftSession()
        _ = try await s2.save(withFiles, sync: syncA)
        let movedFiles = try await DraftMove.move(withFiles, from: s2, oldSync: syncA, to: syncB)
        let inB = (try? stB.message(id: movedFiles.draftId ?? "", includeBody: false)) ?? nil
        check(svcB.saved.last?.attachments.map(\.name) == ["plan.xlsx"] && inB?.attachments.map(\.name) == ["plan.xlsx"],
              "move: the draft's attachments arrive in B")
        // Never saved: nothing to move or delete.
        let fresh = try await DraftMove.move(d, from: DraftSession(), oldSync: syncA, to: syncB)
        check(fresh.draftId == nil && svcB.calls.count("saveDraft") == 2, "move of an unsaved draft: nothing written anywhere")
        // Send through B (the chosen account): B's service sends, A's doesn't.
        let (sid, mb) = try await moved.prepareSend(d, sync: syncB)
        _ = await syncB.queueSend(draftId: sid, mailbox: mb, sendAt: nil, undoSeconds: 0)
        await syncB.waitForPendingSends()
        check(svcB.calls.count("send:\(sid)") == 1 && svcA.calls.count("send") == 0, "send: through the chosen account's engine only")
        // The cross-account hazard: createReply of A's id in B fails (or would hit another message with that id).
        let bad = MailDraft(kind: .reply, replyTo: orig.id, subject: "Re", bodyHTML: "x")
        var refused = false
        do { _ = try await syncB.saveDraft(bad) } catch { refused = true }
        check(refused || (try? stB.message(id: orig.id, includeBody: false)) != nil, "createReply of A's id is not valid in B (why the wire shape exists)")
    } catch { check(false, "draft move threw \(error)") }

    // MARK: l10n + sources
    section("Accounts 0.3 step 5: gate codes localised in the app, no English in MailCore")
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    let core = ["MailCore/CrossAccount.swift", "MailCore/CrossAccountCompose.swift"].compactMap {
        try? String(contentsOf: root.appendingPathComponent($0), encoding: .utf8)
    }
    let sentence = try! NSRegularExpression(pattern: "\"[A-Za-z][^\"\\n]*\\s[a-z]+\\s[a-z][^\"\\n]*\"")
    let hits = core.flatMap { src in sentence.matches(in: src, range: NSRange(src.startIndex..., in: src)).map { (src as NSString).substring(with: $0.range) } }
        .filter { !$0.contains("<") && !$0.contains("\\(") }
    check(core.count == 2 && hits.isEmpty, "MailCore gate / From files carry no English sentences (\(hits.prefix(3)))")
    let app = (try? String(contentsOf: root.appendingPathComponent("CompliantCalendar/ComposeAccounts.swift"), encoding: .utf8)) ?? ""
    let textFn = app.components(separatedBy: "enum ForwardGateText").dropFirst().first?.components(separatedBy: "// MARK: - The composer").first ?? ""
    check(ForwardGateCode.allCases.allSatisfy { textFn.contains("case .\($0.rawValue):") }, "every gate code has localised text in the app")
    let keys: [String] = {
        let re = try! NSRegularExpression(pattern: "L\\(\"((?:[^\"\\\\]|\\\\.)*)\"")
        return re.matches(in: app, range: NSRange(app.startIndex..., in: app)).map { (app as NSString).substring(with: $0.range(at: 1)) }
    }()
    let catURL = root.appendingPathComponent("CompliantCalendar/Resources/Localizable.xcstrings")
    let cat = (try? JSONSerialization.jsonObject(with: Data(contentsOf: catURL)) as? [String: Any])?["strings"] as? [String: Any] ?? [:]
    var missing: [String] = [], sharp: [String] = []
    for k in Set(keys) {
        guard let loc = (cat[k] as? [String: Any])?["localizations"] as? [String: Any] else { missing.append(k); continue }
        for lang in ["de", "fr", "it"] {
            guard let v = ((loc[lang] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String, !v.isEmpty else { missing.append("\(lang): \(k)"); continue }
            if lang == "de" && v.contains("ß") { sharp.append(k) }
        }
    }
    check(keys.count >= 20 && missing.isEmpty, "step 5 strings translated DE / FR / IT (\(keys.count) keys; missing \(missing.prefix(3)))")
    check(sharp.isEmpty, "Swiss German: no ß in step 5 strings")
    // App wiring (compile-enforced plus source checks: CoreSelfTest can't link the app).
    let mm = (try? String(contentsOf: root.appendingPathComponent("CompliantCalendar/MailModel.swift"), encoding: .utf8)) ?? ""
    check(mm.contains("guard let sync = route(of: c)?.sync, !c.isEmpty") && mm.contains("guard let route = route(of: c) else")
          && mm.contains("let sync = route.sync") && mm.contains("pendingSendSyncs[token] ?? sync"),
          "app: save, send and undo go through the draft's own account route")
    check(mm.contains("CrossAccountDraft.wire(d, crossAccount: crossAccount)") && mm.contains("crossAccountSendBlock(c, at: at)"),
          "app: wire shape in draft(), gate re-checked at send")
    let ai = (try? String(contentsOf: root.appendingPathComponent("CompliantCalendar/AllInboxes.swift"), encoding: .utf8)) ?? ""
    check(ai.contains("mail.reply(kind, to: k.messageId, inAccount: k.accountId)") && !ai.contains("case .reply, .replyAll, .forward, .snooze"),
          "app: All Inboxes reply / forward open in the row's account (no toast)")
    let ca = app, mc = (try? String(contentsOf: root.appendingPathComponent("CompliantCalendar/MailComposer.swift"), encoding: .utf8)) ?? ""
    let gt = (try? String(contentsOf: root.appendingPathComponent("CompliantCalendar/Extras02GhostText.swift"), encoding: .utf8)) ?? ""
    let cx = (try? String(contentsOf: root.appendingPathComponent("CompliantCalendar/ComposerAssist.swift"), encoding: .utf8)) ?? ""
    check(mc.contains("if mail.composer === c && mail.isFocusedDraft(c)") && mc.contains("if mail.isFocusedDraft(c) { CloudAttachmentRow")
          && gt.contains("mail.isFocusedDraft(c) else { return }") && cx.contains("app.mail.isFocusedDraft(composer), let svc = hub.service")
          && mm.contains("guard let self, let c, self.isFocusedDraft(c) else { return }") && mm.contains("if composer === c, focusedDraft, ai.interceptSend"),
          "app: AI, ghost text, OneDrive and MailTips only for drafts of the focused account (A5)")
    check(ca.contains("if c.session.loading { c.error") && ca.contains("c.editor.serverAttachments.isEmpty") && ca.contains("CrossAccountForward.step("),
          "app: the move waits for a loading draft, carries server attachments, decides through CrossAccountForward.step")
    let pv = (try? String(contentsOf: root.appendingPathComponent("CompliantCalendar/PurviewLabelPolicy.swift"), encoding: .utf8)) ?? ""
    check(pv.contains("if let own = c.stampTenant"), "app: msip_labels SiteId from the draft account's session")
}
