import Foundation
import CalendarCore
import MailCore

/// READER02: multi-select .eml export plan, PDF gate, .eml parsing (untrusted input), forward as an item attachment
/// (gate + Graph shape + .eml fallback), read receipts (request on send, decision per branch, receipt text).
/// All data synthetic.
@MainActor
func runReader02Tests() async {
    section("Reader 0.2: export, open .eml, attach a message, read receipts")
    let open = ContentPolicy.open
    var labelled = open; labelled.labelState = .labeled(FixtureCalendarService.labels[3])
    var noExport = labelled; noExport.rights = [.view, .extract, .print, .forward]
    var prot = open; prot.bodyIsProtected = true
    var unknown = open; unknown.labelState = .unknown(id: "nope")
    var priv = open; priv.redactDetails = true
    var noPrint = open; noPrint.rights = [.view, .extract, .export]
    var noForward = open; noForward.rights = [.view, .extract, .export, .print, .reply, .replyAll]

    // 1. Export
    let items = [
        EMLExport.Item(id: "a", mailbox: "me", subject: "Quarterly plan", policy: open),
        EMLExport.Item(id: "b", mailbox: "me", subject: "Quarterly plan", policy: open),
        EMLExport.Item(id: "c", mailbox: "me", subject: "Secret", policy: prot),
        EMLExport.Item(id: "d", mailbox: "me", subject: "", policy: open),
        EMLExport.Item(id: "e", mailbox: "me", subject: "x", policy: noExport),
        EMLExport.Item(id: "f", mailbox: "shared@contoso.example", subject: "Private one", policy: priv),
        EMLExport.Item(id: "g", mailbox: "me", subject: "u", policy: unknown),
    ]
    let plan = EMLExport.plan(items, deviceCopyOut: true, existing: ["Quarterly plan.eml"])
    check(plan.accepted.map(\.item.id) == ["a", "b", "d"] && plan.refused == 4, "export: per-message gate, refused counted (\(plan.refused))")
    check(plan.accepted.map(\.fileName) == ["Quarterly plan 2.eml", "Quarterly plan 3.eml", "message.eml"],
          "export: unique names, never the existing file (\(plan.accepted.map(\.fileName)))")
    check(!plan.accepted.contains { $0.fileName.contains("Secret") || $0.fileName.contains("Private") }, "refused subjects never become file names")
    let blocked = EMLExport.plan(items, deviceCopyOut: false, existing: [])
    check(blocked.accepted.isEmpty && blocked.refused == items.count, "export: device copy-out off refuses every message")
    check(EMLExport.fileName(subject: "../../etc/passwd") == "passwd.eml" && EMLExport.fileName(subject: "a:b") == "ab.eml",
          "export file names are made safe")
    check(EMLExport.summary(saved: 3, refused: 2, failed: 1).contains("2 not allowed"), "export summary counts refusals")
    check(ReaderGates.exportPDF(open, devicePrint: true, deviceCopyOut: true) == nil, "PDF: allowed when print + copy-out allow")
    check(ReaderGates.exportPDF(noPrint, devicePrint: true, deviceCopyOut: true) != nil
          && ReaderGates.exportPDF(open, devicePrint: false, deviceCopyOut: true) != nil
          && ReaderGates.exportPDF(open, devicePrint: true, deviceCopyOut: false) != nil
          && ReaderGates.exportPDF(prot, devicePrint: true, deviceCopyOut: true) != nil
          && ReaderGates.exportPDF(priv, devicePrint: true, deviceCopyOut: true) != nil, "PDF: PRINT, device print, copy-out, encrypted, private all gate")

    // 2. .eml parsing
    let eml = """
    From: =?utf-8?B?SsO8cmdlbiBNw7xsbGVy?= <sender@contoso.example>
    To: Recipient <to@contoso.example>
    Subject: =?iso-8859-1?Q?Gr=FC=DFe?= =?utf-8?Q?_aus_Z=C3=BCrich?=
    Date: Tue, 3 Nov 2026 09:15:00 +0100
    MIME-Version: 1.0
    Content-Type: multipart/mixed; boundary="mix"

    --mix
    Content-Type: multipart/alternative; boundary="alt"

    --alt
    Content-Type: text/plain; charset=utf-8

    Plain body
    --alt
    Content-Type: text/html; charset=utf-8
    Content-Transfer-Encoding: quoted-printable

    <p>HTML body <img src=3D"https://tracker.example/p.gif"><script>alert(1)</script></p>
    --alt--
    --mix
    Content-Type: text/html; name="page.html"
    Content-Disposition: attachment; filename="page.html"

    <p>ATTACHED PAGE</p>
    --mix
    Content-Type: application/pdf; name="report.pdf"
    Content-Disposition: attachment; filename="../report.pdf"
    Content-Transfer-Encoding: base64

    JVBERi0xLjQK
    --mix
    Content-Type: message/rfc822

    Subject: Inner
    Content-Type: text/html

    <p>INNER BODY</p>
    --mix--
    """.replacingOccurrences(of: "\n", with: "\r\n")
    do {
        let d = try EMLReader.parse(Data(eml.utf8), scope: .none)
        check(d.from == "Jürgen Müller <sender@contoso.example>", "eml: RFC 2047 base64 From (\(d.from))")
        check(d.subject == "Grüße aus Zürich", "eml: RFC 2047 Q words, mixed charsets, joined (\(d.subject))")
        check(d.html?.contains("HTML body") == true && d.html?.contains("ATTACHED PAGE") == false && d.html?.contains("INNER BODY") == false,
              "eml: body from multipart/alternative, never an attached .html or nested message")
        check(d.attachments.map(\.name) == ["page.html", "report.pdf", "Inner.eml"], "eml: attachments listed with safe names (\(d.attachments.map(\.name)))")
        check(d.attachments[1].data == Data("%PDF-1.4\n".utf8), "eml: base64 attachment decoded")
        check(d.attachments[2].isNestedMessage && d.attachments[2].data.isEmpty, "eml: nested message listed, not saveable")
        check(!d.date.isEmpty && !d.isEncrypted && d.label.labelId == nil, "eml: date shown, not encrypted, unlabelled")
        let safe = HTMLSanitizer.sanitize(d.html ?? "", allowRemote: false).html
        check(!safe.lowercased().contains("<script") && !safe.contains("tracker.example/p.gif\""), "eml: reader sanitiser drops script + remote image")
        let p = EMLReader.policy(d, engine: CachedLabelPolicyEngine(labels: FixtureCalendarService.labels, synced: true))
        check(EMLReader.mayShowBody(p), "eml: unlabelled file shows its body")
        check(AttachmentRights.check(.save, policy: p, device: AttachmentDeviceRules(allowDownload: true, allowCopyOut: false, allowPrint: true, approvedOpenIn: [])) != nil,
              "eml: attachment save gated by device copy-out")
    } catch { check(false, "eml parse threw \(error)") }

    let label = FixtureCalendarService.labels[3].id
    let tagged = "msip_labels: MSIP_Label_\(label)_Enabled=true\r\nSubject: s\r\nContent-Type: text/plain\r\n\r\nbody"
    let foreign = "msip_labels: MSIP_Label_11111111-2222-3333-4444-555555555555_Enabled=true; MSIP_Label_11111111-2222-3333-4444-555555555555_SiteId=99999999-0000-0000-0000-000000000000\r\nSubject: s\r\n\r\nbody"
    let smime = "Subject: s\r\nContent-Type: application/pkcs7-mime; smime-type=enveloped-data\r\nContent-Transfer-Encoding: base64\r\n\r\nAAAA"
    let rpmsg = "Subject: s\r\nContent-Type: multipart/mixed; boundary=b\r\n\r\n--b\r\nContent-Type: text/plain\r\n\r\nThis message is protected\r\n--b\r\nContent-Type: application/x-microsoft-rpmsg-message\r\nContent-Disposition: attachment; filename=message.rpmsg\r\n\r\nxx\r\n--b--"
    do {
        let eng = CachedLabelPolicyEngine(labels: FixtureCalendarService.labels, synced: true)
        let t = try EMLReader.parse(Data(tagged.utf8), scope: .none)
        check(t.label.labelId == label.lowercased() || t.label.labelId == label, "eml: msip_labels read")
        if case .labeled = EMLReader.policy(t, engine: eng).labelState {} else { check(false, "eml: own label goes through the engine") }
        check(!EMLReader.mayShowBody(EMLReader.policy(t, engine: nil)), "eml: labelled file without a label engine fails closed")
        let f = try EMLReader.parse(Data(foreign.utf8), scope: .none)
        check(!EMLReader.mayShowBody(EMLReader.policy(f, engine: eng)), "eml: another tenant's label → body not shown (\(String(describing: f.label.origin)))")
        let s = try EMLReader.parse(Data(smime.utf8), scope: .none)
        check(s.isEncrypted && s.html == nil && s.text == nil && !EMLReader.mayShowBody(EMLReader.policy(s, engine: eng)), "eml: S/MIME envelope → headers only")
        let r = try EMLReader.parse(Data(rpmsg.utf8), scope: .none)
        check(r.isEncrypted && !EMLReader.mayShowBody(EMLReader.policy(r, engine: eng)), "eml: rpmsg payload → protected")
    } catch { check(false, "eml label/encryption cases threw \(error)") }
    check((try? EMLReader.parse(Data(), scope: .none)) == nil, "eml: empty file refused")
    check((try? EMLReader.parse(Data(repeating: 0x41, count: EMLReader.maxBytes + 1), scope: .none)) == nil, "eml: over the size cap refused")
    check((try? EMLReader.parse(Data("no headers here at all".utf8), scope: .none)) == nil, "eml: not a message → refused")
    var deep = "Content-Type: text/plain\r\n\r\nx"
    for i in 0..<(SMIME.maxDepth + 3) { deep = "Content-Type: multipart/mixed; boundary=d\(i)\r\n\r\n--d\(i)\r\n\(deep)\r\n--d\(i)--" }
    check((try? EMLReader.parse(Data(("Subject: s\r\n" + deep).utf8), scope: .none)) == nil, "eml: nesting cap")
    check(EMLReader.decodeHeader("=?bogus?X?abc?= plain") == "=?bogus?X?abc?= plain", "eml: unknown encoding kept as text")

    // 3. Forward as attachment
    let src = MailMessage(id: "m-src-0001", folderId: "inbox", conversationId: "c", subject: "Budget",
                          from: EmailAddress(name: "A", address: "a@contoso.example"),
                          toRecipients: [EmailAddress(name: "B", address: "b@contoso.example")], received: Date(),
                          body: "<p>hi</p>", bodyIsHTML: true)
    check(ForwardAsAttachment.refusal(src, policy: open) == nil, "attach item: unlabelled message with FORWARD allowed")
    var lab = src; lab.labelId = label
    var pv = src; pv.isPrivate = true
    var dr = src; dr.isDraft = true
    check(ForwardAsAttachment.refusal(src, policy: noForward) != nil && ForwardAsAttachment.refusal(src, policy: prot) != nil
          && ForwardAsAttachment.refusal(src, policy: unknown) != nil && ForwardAsAttachment.refusal(src, policy: priv) != nil
          && ForwardAsAttachment.refusal(src, policy: labelled) != nil && ForwardAsAttachment.refusal(lab, policy: open) != nil
          && ForwardAsAttachment.refusal(pv, policy: open) != nil && ForwardAsAttachment.refusal(dr, policy: open) != nil,
          "attach item: no FORWARD / encrypted / unknown / private / labelled / draft all refused")
    let chip = ForwardAsAttachment.outgoing(src, mailbox: "me")
    let j = ForwardAsAttachment.attachmentJSON(chip) ?? [:]
    let item = j["item"] as? [String: Any] ?? [:]
    check(j["@odata.type"] as? String == "#microsoft.graph.itemAttachment" && j["name"] as? String == "Budget"
          && item["@odata.type"] as? String == "#microsoft.graph.message" && item["subject"] as? String == "Budget"
          && (item["body"] as? [String: Any])?["contentType"] as? String == "HTML", "attach item: itemAttachment JSON shape")
    check(AttachmentUpload.embeddable([chip]).isEmpty, "attach item: never embedded in the create POST")
    check(ForwardAsAttachment.dragIds("AAMkAD0001\nAAMkAD0002") == ["AAMkAD0001", "AAMkAD0002"] && ForwardAsAttachment.dragIds("hello world").isEmpty
          && ForwardAsAttachment.dragIds("https://example.com/x").isEmpty, "row drag payload parsed, ordinary text isn't")

    // Graph: item POST, then the .eml fallback on a 400; read receipt flag in the draft.
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [MailStub.self]
    let svc = GraphMailService(token: { "t" }, session: URLSession(configuration: cfg), labelScope: .none)
    let refuse = Once()
    MailStub.handler = { req, _ in
        let path = req.url!.path, m = req.httpMethod ?? "GET"
        if m == "POST", path.hasSuffix("/d2/attachments"), refuse.first("item") { return (400, [:], #"{"error":{"code":"ErrorInvalidRequest"}}"#) }
        if m == "POST", path.hasSuffix("/attachments") { return (201, [:], #"{"id":"att1","name":"Budget","size":10}"#) }
        if m == "GET", path.hasSuffix("/$value") { return (200, [:], "Subject: Budget\r\n\r\nbody") }
        if path == "/v1.0/me/messages" { return (201, [:], #"{"id":"d9","subject":"s","isDraft":true}"#) }
        return (404, [:], "{}")
    }
    MailStub.log = []
    do {
        _ = try await svc.addAttachment(chip, toDraft: "d1", mailbox: "me")
        let posted = MailStub.captured().last
        let body = posted?.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        check(posted?.path == "/v1.0/me/messages/d1/attachments" && body["@odata.type"] as? String == "#microsoft.graph.itemAttachment",
              "Graph: item posted as #microsoft.graph.itemAttachment")
        MailStub.log = []
        _ = try await svc.addAttachment(chip, toDraft: "d2", mailbox: "me")
        let log = MailStub.captured()
        let last = log.last?.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        check(log.map(\.method) == ["POST", "GET", "POST"] && log[1].path == "/v1.0/me/messages/m-src-0001/$value"
              && last["@odata.type"] as? String == "#microsoft.graph.fileAttachment" && last["name"] as? String == "Budget.eml"
              && last["contentType"] as? String == "message/rfc822", "Graph: 400 on the item → original's MIME attached as .eml")
        MailStub.log = []
        var d = MailDraft(kind: .new, to: [EmailAddress(name: "", address: "x@contoso.example")], subject: "s", bodyHTML: "b")
        d.isReadReceiptRequested = true
        _ = try await svc.saveDraft(d, mailbox: "me")
        let created = MailStub.captured().first?.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        check(created["isReadReceiptRequested"] as? Bool == true, "Graph: isReadReceiptRequested sent on the draft")
        MailStub.log = []
        _ = try await svc.saveDraft(MailDraft(kind: .new, subject: "s", bodyHTML: "b"), mailbox: "me")
        let plain = MailStub.captured().first?.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        check(plain["isReadReceiptRequested"] == nil, "Graph: no receipt field unless asked")
    } catch { check(false, "Graph item / receipt stub threw \(error)") }

    // DraftSession applies the toggle (and turns it off once).
    let session = DraftSession()
    session.requestReadReceipt = true
    check(session.applied(MailDraft()).isReadReceiptRequested == true, "DraftSession: toggle on → flag on the draft")
    session.requestReadReceipt = false
    check(session.applied(MailDraft()).isReadReceiptRequested == nil, "DraftSession: never on → field left out")

    // 4. Read receipts (incoming)
    let me: Set<String> = ["me@contoso.example"]
    let base = src, openP = open
    func decide(_ m: MailMessage? = nil, _ mode: ReadReceiptMode = .ask, policy: ContentPolicy? = nil, requested: Bool = true,
                mailbox: String = "me", sent: Bool = false, handled: Bool = false) -> ReadReceiptAction {
        ReadReceipts.decide(requested: requested, mode: mode, message: m ?? base, mailbox: mailbox, policy: policy ?? openP,
                            ownAddresses: me, inSentOrDrafts: sent, handled: handled)
    }
    var mine = src; mine.from = EmailAddress(name: "Me", address: "ME@contoso.example")
    check(decide() == .ask && decide(src, .always) == .send && decide(src, .never) == .none, "receipt: ask / always / never")
    check(decide(requested: false) == .none && decide(handled: true) == .none && decide(sent: true) == .none
          && decide(dr) == .none && decide(mine) == .none && decide(mailbox: "shared@contoso.example") == .none,
          "receipt: not requested / handled / sent+drafts / draft / own mail / shared mailbox → nothing")
    check(decide(src, .always, policy: labelled) == .ask && decide(lab, .always) == .ask && decide(pv, .always) == .ask
          && decide(src, .always, policy: prot) == .ask && decide(src, .always, policy: unknown) == .ask,
          "receipt: labelled / private / protected / unknown never auto-sent (asks)")
    check(decide(src, .never, policy: labelled) == .none, "receipt: Never stays never for labelled mail")
    let r1 = ReadReceipts.draft(for: src, policy: open, readAt: Date(), me: "me@contoso.example")
    check(r1?.subject == "Read: Budget" && r1?.to.first?.address == "a@contoso.example" && r1?.bodyHTML.contains("Budget") == true,
          "receipt: plain mail names the subject, goes to the sender")
    let r2 = ReadReceipts.draft(for: lab, policy: labelled, readAt: Date(), me: "me@contoso.example")
    check(r2?.subject == "Read receipt" && r2?.bodyHTML.contains("Budget") == false && r2?.bodyHTML.contains("me@") == false,
          "receipt: labelled mail's subject and recipients never leave in the (unlabelled) receipt")
    check(ReadReceipts.requestedByHeaders([MessageHeader(name: "disposition-notification-to", value: "a@contoso.example")])
          && !ReadReceipts.requestedByHeaders([MessageHeader(name: "Subject", value: "x")]), "receipt: Disposition-Notification-To header")
    check(ReaderInfo(invite: nil, headers: [MessageHeader(name: "Disposition-Notification-To", value: "a@x.example")]).readReceiptRequested,
          "receipt: ReaderInfo picks the header up")
    // Mandatory labelling on the receipt.
    let gen = SensitivityLabel(id: "11111111-1111-1111-1111-111111111111", name: "General", priority: 1)
    let encL = SensitivityLabel(id: "33333333-3333-3333-3333-333333333333", name: "Secret", priority: 5, hasProtection: true)
    let lt = LabelTree([gen, encL])
    let withDefault = LabelPolicySettings(defaultLabelId: gen.id, mandatory: true, tenantId: "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee", source: .mipPolicy)
    let noDefault = LabelPolicySettings(mandatory: true, source: .mipPolicy)
    let encDefault = LabelPolicySettings(defaultLabelId: encL.id, mandatory: true, source: .mipPolicy)
    let dWith = ReadReceipts.label(settings: withDefault, tree: lt)
    check(dWith == .apply(labelId: gen.id), "receipt label: mandatory + default → the default is applied (\(dWith))")
    let stamped = ReadReceipts.labelled(ReadReceipts.draft(for: src, policy: open, readAt: Date(), me: nil), decision: dWith,
                                        header: { "MSIP_Label_\($0)_Enabled=true" })
    check(stamped?.labelId == gen.id && stamped?.labelHeader == "MSIP_Label_\(gen.id)_Enabled=true", "receipt label: labelId + msip_labels stamp on the receipt draft")
    let dNone = ReadReceipts.label(settings: noDefault, tree: lt)
    check(dNone == .blocked(ReadReceipts.labelRequiredMessage)
          && ReadReceipts.labelRequiredMessage == "Can't send a read receipt: your organisation requires a label",
          "receipt label: mandatory without a default → not sent, with the message")
    check(ReadReceipts.labelled(ReadReceipts.draft(for: src, policy: open, readAt: Date(), me: nil), decision: dNone, header: { _ in nil }) == nil,
          "receipt label: blocked → no draft")
    if case .blocked = ReadReceipts.label(settings: encDefault, tree: lt) {} else { check(false, "receipt label: an encrypting default blocks") }
    check(ReadReceipts.label(settings: .graphFallback, tree: lt) == .none
          && ReadReceipts.labelled(MailDraft(subject: "x"), decision: .none, header: { _ in "h" })?.labelId == nil,
          "receipt label: no policy → unlabelled, nothing stamped")

    // Reopened draft restores the toggle without writing on open.
    let reopened = DraftSession(draftId: "d-existing", loading: true)
    reopened.adoptServerReadReceipt(true)
    reopened.markLoaded(MailDraft(subject: "s"))
    check(reopened.requestReadReceipt && reopened.applied(MailDraft(subject: "s")) == reopened.lastSaved,
          "reopened draft: server flag restores the toggle, unchanged draft = no save")
    reopened.requestReadReceipt = false
    check(reopened.applied(MailDraft(subject: "s")).isReadReceiptRequested == false, "reopened draft: switching it off sends false once")
    let late = DraftSession(draftId: "d2", loading: true)
    late.markLoaded(MailDraft(subject: "s"))
    late.adoptServerReadReceipt(true)
    check(late.applied(MailDraft(subject: "s")) == late.lastSaved, "reopened draft: flag arriving after the body = still no save")
    MailStub.handler = { req, _ in
        req.url!.path == "/v1.0/me/messages/dr1" && (req.url!.query ?? "").contains("isReadReceiptRequested")
            ? (200, [:], #"{"id":"dr1","isReadReceiptRequested":true}"#) : (404, [:], "{}")
    }
    check((try? await svc.readReceiptRequested(messageId: "dr1", mailbox: "me")) == true, "Graph: draft's isReadReceiptRequested read back")

    var ledger = ReadReceiptLedger()
    for i in 0..<(ReadReceiptLedger.keep + 5) { ledger.add("id\(i)") }
    ledger.add("id\(ReadReceiptLedger.keep + 4)")
    check(ledger.ids.count == ReadReceiptLedger.keep && !ledger.contains("id0") && ledger.contains("id\(ReadReceiptLedger.keep + 4)"),
          "receipt ledger: once per message, capped")
    let enc = try? JSONEncoder().encode(ledger)
    check(enc.flatMap { try? JSONDecoder().decode(ReadReceiptLedger.self, from: $0) } == ledger, "receipt ledger round-trips (sealed kv)")
}
