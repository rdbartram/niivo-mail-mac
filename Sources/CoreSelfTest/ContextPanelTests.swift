import Foundation
import CryptoKit
import CalendarCore
import MailCore

// CONTEXT PANEL (0.3, docs/CONTEXT-PANEL-PLAN.md §6): the pure rule, the builder (gated strings only), layout hosts,
// prefs / export, states, and the "related() never story()" contract. Synthetic fixtures; nothing printed from them.

@MainActor
func runContextPanelTests() async {
    section("Context panel: row rule, no-leak snapshot, people / promises / files, layout, prefs (0.3)")
    let L = FixtureCalendarService.labels
    let eng = mailEngine()
    let me = "owner@niivo-test.example"
    let base = Date().addingTimeInterval(-5 * 86_400)

    func mk(_ id: String, conv: String? = nil, subject: String, from: String, fromName: String = "", to: [String] = [me],
            cc: [String] = [], day: Double = 0, label: String? = nil, isPrivate: Bool = false, att: [(String, Int, Bool)] = []) -> MailMessage {
        MailMessage(id: id, folderId: "inbox", conversationId: conv ?? "conv-" + id, subject: subject,
                    from: EmailAddress(name: fromName, address: from), toRecipients: to.map { EmailAddress(name: "", address: $0) },
                    ccRecipients: cc.map { EmailAddress(name: "", address: $0) }, received: base.addingTimeInterval(day * 86_400),
                    preview: "PREVIEWTOKEN " + id, hasAttachments: !att.isEmpty,
                    attachments: att.enumerated().map { AttachmentInfo(id: "a\($0.offset)", name: $0.element.0, contentType: "application/pdf", size: $0.element.1, isInline: $0.element.2) },
                    labelId: label, isPrivate: isPrivate)
    }
    func item(_ m: MailMessage, mailbox: String = "me") -> ContextItem {
        ContextItem(message: m, mailbox: mailbox, policy: MailContentPolicy.policy(for: m, mailbox: mailbox, engine: eng))
    }
    func item(_ m: MailMessage, policy: ContentPolicy) -> ContextItem { ContextItem(message: m, mailbox: "me", policy: policy) }

    // 1. Rule matrix (strictest first).
    do {
        var redacted = ContentPolicy.open; redacted.redactDetails = true
        var unknown = ContentPolicy.open; unknown.labelState = .unknown(id: "x")
        var enc = ContentPolicy.open; enc.bodyIsProtected = true; enc.rights = [.view]
        var encExtract = ContentPolicy.open; encExtract.bodyIsProtected = true; encExtract.rights = [.view, .extract]
        var wm = ContentPolicy.open; wm.watermark = "WM"
        var cap = ContentPolicy.open; cap.preventScreenCapture = true
        var encWm = enc; encWm.watermark = "WM"
        var redactedPrivate = redacted; redactedPrivate.preventScreenCapture = true
        let known = eng.policy(labelId: L[2].id, isPrivate: false, access: .own)
        let R = ContextPanelRules.display
        check(R(redacted, false) == .hidden && R(redactedPrivate, true) == .hidden, "rule: redactDetails → hidden (even private / capture-protected)")
        check(R(.open, true) == .metadata(.privateMessage), "rule: own private → metadata (private)")
        check(R(unknown, false) == .metadata(.unknownLabel), "rule: unknown label → metadata")
        check(R(enc, false) == .metadata(.encrypted) && R(enc, false).showsSender, "rule: encrypted, no EXTRACT → sender + protected subject")
        check(R(encExtract, false) == .metadata(.encrypted), "rule: encrypted with EXTRACT → still metadata (body protected)")
        check(R(wm, false) == .metadata(.captureProtected) && R(cap, false) == .metadata(.captureProtected),
              "rule: watermark or preventScreenCapture → metadata (decided 2026-11-30)")
        check(R(encWm, false) == .metadata(.captureProtected) && !R(encWm, false).showsSender,
              "rule: encrypted + watermark → the stricter no-sender row")
        check(R(known, false) == .full && R(.open, false) == .full, "rule: known unencrypted label / unlabelled → full")
        check(!R(.open, true).showsSender && !R(unknown, false).showsSender && !R(cap, false).showsSender, "rule: only encrypted metadata keeps the sender")
        let hc = eng.policy(labelId: L[3].id, isPrivate: false, access: .own)
        check(R(hc, false) == .metadata(.captureProtected) || R(hc, false) == .metadata(.encrypted), "rule: fixture Highly Confidential → metadata")
        check(R(eng.policy(labelId: "deadbeef-0000", isPrivate: false, access: .own), false) == .metadata(.unknownLabel), "rule: engine unknown label → metadata")
    }

    // Fixtures across every class, each with unique tokens.
    let seed = mk("seed", subject: "Aurora rollout SEEDSUBJ", from: "anna@fabrikam.example", fromName: "Anna Muster",
                  to: [me, "ben@contoso.example"], cc: ["cara@niivo-test.example"], att: [("Aurora_plan.pdf", 100, false), ("logo.png", 5, true)])
    var redactedP = ContentPolicy.open; redactedP.redactDetails = true
    var encP = ContentPolicy.open; encP.bodyIsProtected = true; encP.rights = [.view]
    var wmP = ContentPolicy.open; wmP.watermark = "WM"; wmP.preventScreenCapture = true
    let rFull = mk("r-full", subject: "Aurora budget FULLSUBJ", from: "dan@contoso.example", fromName: "Dan FULLSENDER", day: 1,
                   att: [("Budget.xlsx", 200, false), ("Aurora_plan.pdf", 100, false)])
    let rLabel = mk("r-label", subject: "Aurora contract LABELSUBJ", from: "eve@contoso.example", fromName: "Eve LABELSENDER", day: 1.1,
                    label: L[2].id, att: [("Contract.docx", 300, false)])
    let rPriv = mk("r-priv", subject: "PRIVSUBJ", from: "fay@contoso.example", fromName: "Fay PRIVSENDER", day: 1.2, isPrivate: true,
                   att: [("PRIVFILE.pdf", 1, false)])
    let rUnknown = mk("r-unk", subject: "UNKSUBJ", from: "gus@contoso.example", fromName: "Gus UNKSENDER", day: 1.3, label: "0000dead-beef",
                      att: [("UNKFILE.pdf", 1, false)])
    let rEnc = mk("r-enc", subject: "ENCSUBJ", from: "hal@contoso.example", fromName: "Hal ENCSENDER", day: 1.4, att: [("ENCFILE.pdf", 1, false)])
    let rWm = mk("r-wm", subject: "WMSUBJ", from: "ivy@contoso.example", fromName: "Ivy WMSENDER", day: 1.5, att: [("WMFILE.pdf", 1, false)])
    let rHidden = mk("r-hid", subject: "HIDSUBJ", from: "jo@hidden-corp.example", fromName: "Jo HIDSENDER", day: 1.6, att: [("HIDFILE.pdf", 1, false)])
    let related = [item(rFull), item(rLabel), item(rPriv), item(rUnknown), item(rEnc, policy: encP), item(rWm, policy: wmP), item(rHidden, policy: redactedP)]
    let snap = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: item(seed), related: related, relatedSize: 8,
                                                           ownAddresses: [me], internalDomains: ["niivo-test.example"], now: base))

    // 2. No leak: tokens by class.
    do {
        let s = String(describing: snap)
        check(s.contains("FULLSUBJ") && s.contains("FULLSENDER") && s.contains("LABELSUBJ"), "no-leak: full rows keep sender + subject (control)")
        check(!s.contains("PREVIEWTOKEN"), "no-leak: never a snippet / preview")
        check(!["PRIVSUBJ", "PRIVSENDER", "PRIVFILE"].contains(where: s.contains), "no-leak: private → date only")
        check(!["UNKSUBJ", "UNKSENDER", "UNKFILE"].contains(where: s.contains), "no-leak: unknown label → date only")
        check(s.contains("ENCSENDER") && !s.contains("ENCSUBJ") && !s.contains("ENCFILE"), "no-leak: encrypted → sender, no subject / files")
        check(!["WMSUBJ", "WMSENDER", "WMFILE"].contains(where: s.contains), "no-leak: watermark / capture → date only")
        check(!["HIDSUBJ", "HIDSENDER", "HIDFILE", "r-hid", "hidden-corp"].contains(where: s.contains), "no-leak: redactDetails → nothing at all")
        check(snap.related.count == 6 && snap.related.allSatisfy { $0.messageId != "r-hid" }
              && snap.relatedTotal == 6 && snap.hiddenCount == 1, "related: every non-hidden row held for Show all, hidden not counted (total \(snap.relatedTotal), hidden \(snap.hiddenCount))")
    }

    // 3. Locked seed.
    do {
        let locked = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: item(seed, policy: redactedP), related: related, now: base))
        check(locked.state == .locked && locked.isEmpty && locked.policy == .open && !String(describing: locked).contains("SEEDSUBJ"),
              "locked seed: whole panel locked, nothing computed")
    }

    // 4. Protected / unknown seed: Related empty with a note; people still work; no files.
    do {
        for (name, sm) in [("encrypted", item(seed, policy: encP)), ("unknown", item(mk("seed", subject: "S", from: "anna@fabrikam.example", label: "0000dead-beef")))] {
            let p = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: sm, related: related, ownAddresses: [me], now: base))
            check(p.state == .ready && p.related.isEmpty && p.relatedNote == .seedProtected && p.files.isEmpty, "\(name) seed: Related empty + note, no files")
        }
        let enc = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: item(seed, policy: encP), ownAddresses: [me], now: base))
        check(enc.people.contains { $0.address == "anna@fabrikam.example" }, "protected seed: people still listed")
    }

    // 5. Panel policy: merge of shown rows (seed included); hidden contributes nothing.
    do {
        check(snap.policy.preventScreenCapture, "panel policy carries preventScreenCapture of a shown member")
        let onlyHidden = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: item(seed), related: [item(rHidden, policy: redactedP)], now: base))
        check(onlyHidden.policy == .open && onlyHidden.related.isEmpty, "a hidden member contributes nothing to the policy")
        let protSeed = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: item(seed, policy: wmP), now: base))
        check(protSeed.policy.preventScreenCapture, "panel policy includes the seed (its people sit outside the reader's shield)")
    }

    // 6. related(), never story(): p1 is in story(t1) but not in related(t1).
    do {
        let s = try MailStore(url: nil, key: SymmetricKey(size: .bits256))
        s.setPersistPolicy { m, mb in MailContentPolicy.policy(for: m, mailbox: mb, engine: eng) }
        try s.replace(folders: [MailFolder(id: "inbox", displayName: "Inbox", wellKnown: .inbox)], mailbox: "me")
        try s.enableCommGraph(owners: [me], internalDomains: ["niivo-test.example"])
        let gate = AIGatePolicy(engine: eng, cloudAccess: .followLabels, onDeviceAccess: .followLabels)
        s.enableSemanticIndex(embedder: StubEmbedder(), windowDays: 90, policy: { m, mb in gate.exposure(m, mailbox: mb, tier: .onDevice) == .content })
        try s.enableStories(gate: { m, mb in gate.exposure(m, mailbox: mb, tier: .onDevice) == .content },
                            tagger: StubStoryTagger(known: ["siena", "hotel duomo", "firenze"]))
        let hotel = "booking@hotel-duomo-siena.example"
        func tm(_ id: String, _ subj: String, _ from: String, _ prev: String, _ day: Double, label: String? = nil) -> MailMessage {
            var m = mk(id, subject: subj, from: from, day: day, label: label); m.preview = prev; return m
        }
        try s.upsert(messages: [
            tm("t1", "Booking confirmation Hotel Duomo Siena", hotel, "Your stay in Siena from 14 May 2027 to 17 May 2027 is confirmed.", 0),
            tm("t2", "Your arrival in Siena: parking and check-in", "reception@hotel-duomo-siena.example", "Parking near Hotel Duomo for your arrival on 14 May 2027.", 0.3),
            tm("t5", "Invoice Hotel Duomo Siena", hotel, "Invoice for your stay in Siena, 14 May 2027 to 17 May 2027.", 1.0),
            tm("p1", "Siena deposit", "billing@hotel-duomo-siena.example", "deposit details", 0.4, label: L[3].id),
        ])
        while try s.semantic!.catchUp() > 0 {}
        while try s.stories!.catchUp() > 0 {}
        let story = Set(s.stories?.story(messageId: "t1")?.members.map(\.id) ?? [])
        let rel = s.stories?.related(messageId: "t1", limit: 8)
        let relIds = Set(rel?.members.map(\.id) ?? [])
        check(story.contains("p1") && !relIds.contains("p1") && relIds.contains("t2"), "fixture: p1 in story(t1), not in related(t1) (\(relIds.sorted()))")
        let items = (rel?.members ?? []).filter { $0.id != "t1" }.map { ContextItem(message: $0.message, mailbox: $0.mailbox, policy: MailContentPolicy.policy(for: $0.message, mailbox: $0.mailbox, engine: eng)) }
        let seedT1 = (rel?.members ?? []).first { $0.id == "t1" }.map { item($0.message) }
        let ps = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: seedT1, related: items, relatedSize: rel?.size ?? 0, now: base))
        check(!ps.related.contains { $0.messageId == "p1" } && !ps.related.isEmpty, "panel built from related() never shows the metadata-only story member")
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("CompliantCalendar")
        let needle = ".story(" + "messageId:"
        for f in ["ContextPanelViews.swift", "StoryViews.swift"] {
            let src = (try? String(contentsOf: root.appendingPathComponent(f), encoding: .utf8)) ?? needle
            check(!src.contains(needle), "\(f) never calls story(messageId:)")
        }
    } catch { check(false, "related() fixture store: \(error)") }

    // 7. People: only when a non-hidden message names them; own addresses never listed.
    do {
        check(snap.people.map(\.address) == ["anna@fabrikam.example", "ben@contoso.example", "cara@niivo-test.example"],
              "reader people: sender + To/Cc, own address left out (\(snap.people.map(\.address)))")
        check(!snap.people.contains { $0.address.contains("hidden-corp") }, "a person only in hidden mail isn't listed")
        check(snap.people.first { $0.address == "cara@niivo-test.example" }?.isInternal == true
              && snap.people.first { $0.address == "anna@fabrikam.example" }?.company == "fabrikam.example", "internal / company")
        let visible: (MailMessage) -> Bool = { m in
            let p = m.id == "r-hid" ? redactedP : MailContentPolicy.policy(for: m, mailbox: "me", engine: eng)
            return !ContextPanelRules.display(p, isPrivate: m.isPrivate).isHidden
        }
        let jo = EmailAddress(name: "Jo", address: "jo@hidden-corp.example")
        let h = PeopleHistory.compute(address: jo.address, received: [rHidden], sent: [], internalDomains: [], now: base, visible: visible)
        let dan = EmailAddress(name: "Dan", address: "dan@contoso.example")
        let hd = PeopleHistory.compute(address: dan.address, received: [rFull], sent: [], internalDomains: [], now: base, visible: visible)
        let c = ContextPanelBuilder.build(ContextPanelInput(mode: .composerNew, seed: nil, recipients: [jo, dan],
                                                            people: [.init(address: jo, history: h), .init(address: dan, history: hd)], now: base))
        check(c.people.map(\.address) == ["dan@contoso.example"] && h.receivedCount == 0 && h.restricted == 1,
              "composer: recipient known only from hidden mail isn't listed; visible one is")
    }

    // 8. Promises.
    do {
        func pr(_ id: String, conv: String, src: String, cp: String? = nil, text: String, due: Double?) -> Promise {
            Promise(id: id, kind: .promised, conversationId: conv, sourceMessageId: src, mailbox: "me", text: text,
                    counterpartName: cp.map { _ in "CP" + id }, counterpartAddress: cp,
                    due: due.map { base.addingTimeInterval($0 * 86_400) }, createdAt: base)
        }
        let ps = [pr("pA", conv: "conv-seed", src: "seed", text: "Send the plan PTEXTA", due: -2),
                  pr("pB", conv: "conv-other", src: "r-full", cp: "ben@contoso.example", text: "Call Ben PTEXTB", due: 3),
                  pr("pC", conv: "conv-x", src: "r-enc", cp: "anna@fabrikam.example", text: "PTEXTC secret", due: 1),
                  pr("pD", conv: "conv-y", src: "r-hid", cp: "anna@fabrikam.example", text: "PTEXTD hidden", due: 1),
                  pr("pE", conv: "conv-z", src: "nowhere", cp: "zed@else.example", text: "PTEXTE unrelated", due: 1)]
        let srcs = ["seed": item(seed), "r-full": item(rFull), "r-enc": item(rEnc, policy: encP), "r-hid": item(rHidden, policy: redactedP)]
        let p = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: item(seed), promises: ps, promiseSources: srcs,
                                                           ownAddresses: [me], now: base))
        let ids = p.promises.map(\.id)
        check(ids.first == "pA" && ids.contains("pB") && ids.contains("pC") && !ids.contains("pD") && !ids.contains("pE"),
              "promises: conversation's first, cross-thread for panel people, hidden + unrelated excluded (\(ids))")
        check(p.promises.first { $0.id == "pC" }?.text == nil && p.promises.first { $0.id == "pC" }?.counterpart == nil
              && p.promises.first { $0.id == "pB" }?.text == "Call Ben PTEXTB", "promise text nil for a metadata source, kept for full")
        check(p.promises.first { $0.id == "pA" }?.overdue == true && !String(describing: p).contains("PTEXTD") && !String(describing: p).contains("PTEXTC"),
              "overdue flagged; hidden / metadata texts never in the snapshot")
        check(p.policy.bodyIsProtected, "promise source policy merged into the panel policy")
    }

    // 9. Files.
    do {
        check(snap.files.map(\.name) == ["Aurora_plan.pdf", "Budget.xlsx", "Contract.docx"],
              "files: full rows only, no inline, de-duplicated by name + size (\(snap.files.map(\.name)))")
        let many = (0..<9).map { i in mk("f\(i)", subject: "Aurora \(i)", from: "x\(i)@contoso.example", day: Double(i), att: [("F\(i).pdf", i, false)]) }
        let f = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: item(seed), related: many.map { item($0) }, now: base))
        check(f.files.count <= ContextPanelBuilder.maxFiles, "files: ≤ 6")
    }

    // 10. Composer modes.
    do {
        let reply = ContextPanelBuilder.build(ContextPanelInput(mode: .composerReply, seed: item(seed),
                                                               recipients: [EmailAddress(name: "Anna", address: "anna@fabrikam.example")],
                                                               related: related, ownAddresses: [me], now: base))
        check(reply.related.count == 6 && reply.people.map(\.address) == ["anna@fabrikam.example"], "composer reply: related(original), people = tokens")
        let recent = (0..<5).map { i in item(mk("n\(i)", subject: "Recent \(i)", from: "dan@contoso.example", day: Double(i))) }
        let new = ContextPanelBuilder.build(ContextPanelInput(mode: .composerNew, seed: nil, related: recent, now: base))
        check(new.related.count == 5 && new.relatedTotal == 5 && new.state == .ready && new.policy == .open, "composer new: recent conversations (3 shown, Show all 5), no seed")
    }

    // 11. Layout hosts + collapse.
    do {
        let shownHosts = ContextPanelHost.allCases.filter { ContextPanelLayout.shows(host: $0, enabled: true, pane: .right, width: 1_200) }
        check(Set(shownHosts) == [.pane, .classicDetail, .composerInline, .composerSheet], "hosts: pane / classic / inline composer / wide sheet only (\(shownHosts))")
        check(!ContextPanelLayout.shows(host: .pane, enabled: false, pane: .right) && !ContextPanelLayout.shows(host: .pane, enabled: true, pane: .off)
              && !ContextPanelLayout.shows(host: .composerSheet, enabled: true, pane: .right, width: 700), "off by pref, pane off, narrow sheet")
        check(ContextPanelLayout.collapsed(totalWidth: 780, panelWidth: 280) && !ContextPanelLayout.collapsed(totalWidth: 800, panelWidth: 280)
              && ContextPanelLayout.clampWidth(1_000) == 380 && ContextPanelLayout.clampWidth(10) == 240, "520 pt reader collapse, width 240–380")
    }

    // 12. Prefs + export.
    do {
        let d = UserDefaults(suiteName: "context-panel-test-\(UUID().uuidString)")!
        check(MailViewPreferences.load(d).contextPanel == true, "context panel on by default")
        var p = MailViewPreferences(); p.contextPanel = false; p.save(d)
        check(MailViewPreferences.load(d).contextPanel == false && d.object(forKey: "mail.contextPanel") != nil, "mail.contextPanel round-trips")
        let e = SettingsExport.make(view: p, notifications: nil, ai: AIAssistSettings())
        let back = try SettingsExport.decode(try e.encoded())
        var v = MailViewPreferences(); back.apply(view: &v)
        check(back.view?.contextPanel == false && v.contextPanel == false, "export carries contextPanel")
        let old = #"{"format":"niivo-mail-settings","version":1,"view":{"cleanList":true}}"#
        let o = try SettingsExport.decode(Data(old.utf8))
        var w = MailViewPreferences(); w.contextPanel = false; o.apply(view: &w)
        check(o.view?.contextPanel == nil && w.contextPanel == false && w.cleanList, "export without the field leaves the Mac's setting alone")
    } catch { check(false, "prefs / export: \(error)") }

    // 13. States.
    do {
        let notIndexed = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: item(seed), relatedNote: .notIndexed, now: base))
        let off = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: item(seed), relatedNote: .storiesOff, ownAddresses: [me], now: base))
        check(notIndexed.relatedNote == .notIndexed && off.relatedNote == .storiesOff && !off.people.isEmpty && !off.files.isEmpty,
              "states: not indexed / stories off keep people + files")
        let withRows = ContextPanelBuilder.build(ContextPanelInput(mode: .reader, seed: item(seed), related: [item(rFull)], relatedNote: .storiesOff, now: base))
        check(withRows.relatedNote == nil, "note only when Related is empty")
        check(snap.logLine(ms: 3) == "[Context] related=6 people=3 promises=0 files=3 hidden=1 ms=3", "log line: counts only")
    }

    // 15. Refresh (plan §4): a StoryHub generation tick / label sync re-gates the rows already shown, without the
    // expensive load; the merged panel policy (→ MailModel.screenPolicy) follows the downgrade.
    do {
        @MainActor final class Counter { var n = 0 }
        @MainActor final class Box { var m: [String: MailMessage] = [:] }
        let e2 = CachedLabelPolicyEngine(labels: L, synced: true)   // own engine: this test re-syncs labels
        let box = Box()
        let general = mk("g-mem", subject: "Aurora notes GENSUBJ", from: "dan@contoso.example", fromName: "Dan", day: 2, label: L[1].id,
                         att: [("Notes.pdf", 10, false)])
        let pSrc = mk("p-src", conv: "conv-p", subject: "PSRCSUBJ", from: "dan@contoso.example", day: 2.1, label: L[1].id)
        for m in [seed, general, pSrc] { box.m[m.id] = m }
        let promise = Promise(id: "pR", kind: .promised, conversationId: "conv-seed", sourceMessageId: "p-src", mailbox: "me",
                              text: "Send notes PRTEXT", counterpartName: nil, counterpartAddress: nil, due: nil, createdAt: base)
        let loads = ContextPanelLoads()
        let calls = Counter()
        let parts = ContextPanelLoaded(recipients: [], people: [], promises: [promise],
                                       promiseSources: ["p-src": ContextSource(message: pSrc, mailbox: "me")])
        // The injected loader stands in for PeopleHistory / promises / attachments; it suspends, so a second refresh
        // (a generation tick restarting `.task(id:)`) arrives while it runs.
        let slowLoad: @Sendable @MainActor () async -> ContextPanelLoaded? = {
            calls.n += 1
            try? await Task.sleep(for: .milliseconds(30))
            return parts
        }
        func refresh() async -> ContextPanelSnapshot? {
            let key = ContextPanelKeys.load(mode: .reader, id: seed.id, recipients: [], openPromises: 1)
            guard let p = await loads.parts(key, load: slowLoad) else { return nil }
            let rel = [box.m["g-mem"]!].map { ContextSource(message: $0, mailbox: "me") }
            return ContextPanelBuilder.build(p.input(mode: .reader, seed: ContextSource(message: seed, mailbox: "me"), related: rel,
                                                     relatedSize: 2, relatedNote: nil, fresh: { box.m[$0] },
                                                     policy: { MailContentPolicy.policy(for: $0, mailbox: $1, engine: e2) }, now: base))
        }
        let first = Task { @MainActor in await refresh() }
        let s1b = await refresh()   // same seed, while the other refresh's load is still running
        let s1 = await first.value
        check(calls.n == 1 && loads.started == 1, "refresh: a tick during the load joins it (one expensive load)")
        let row1 = s1?.related.first { $0.messageId == "g-mem" }
        check(row1?.display == .full && s1?.policy.watermark == nil && s1?.policy.preventScreenCapture == false
              && s1?.promises.first?.text == "Send notes PRTEXT" && s1b?.related.count == 1,
              "refresh: General member full, panel policy open")
        // A shown member and the promise source are relabelled Highly Confidential (sync); the seed is unchanged.
        box.m["g-mem"]?.labelId = L[3].id; box.m["p-src"]?.labelId = L[3].id
        let s2 = await refresh()
        let row2 = s2?.related.first { $0.messageId == "g-mem" }
        check(calls.n == 1 && loads.started == 1, "refresh: a generation tick alone never re-runs the expensive load")
        check(row2?.display == .metadata(.captureProtected) && row2?.subject == nil && row2?.sender == nil,
              "refresh: relabelled member downgrades full → metadata without a new load")
        // ContentPolicy.merged carries preventScreenCapture, not the watermark text (CalendarCore), so the panel policy
        // shows the downgrade as capture protection.
        check(s2?.policy.preventScreenCapture == true && s1?.policy.preventScreenCapture == false,
              "refresh: panel policy picks up preventScreenCapture from the downgraded member")
        check(s2?.promises.first?.text == nil && !(s2?.files.contains { $0.name == "Notes.pdf" } ?? true),
              "refresh: promise text and file names go with the downgrade")
        // Label policy sync: same message label, the label itself gains a watermark.
        box.m["g-mem"]?.labelId = L[1].id; box.m["p-src"]?.labelId = L[1].id
        let back = await refresh()
        check(back?.related.first?.display == .full && back?.policy.preventScreenCapture == false, "refresh: back to General → full, capture off")
        var synced = L; synced[1].watermarkText = "GENERAL WM"
        let gBefore = ContextPanelKeys.gate(generation: 1, relatedLoadedAt: 1, seedLabel: nil, labels: L, policySynced: true)
        let gAfter = ContextPanelKeys.gate(generation: 1, relatedLoadedAt: 1, seedLabel: nil, labels: synced, policySynced: true)
        check(gBefore != gAfter, "refresh: a label gaining a watermark changes the gate key (same label count)")
        e2.update(labels: synced, synced: true)
        let s3 = await refresh()
        check(s3?.related.first?.display == .metadata(.captureProtected) && s3?.related.first?.subject == nil && calls.n == 1,
              "refresh: label policy sync re-gates the shown row, no new load")
        // Lock: nothing kept; the next refresh loads again.
        loads.reset()
        _ = await refresh()
        check(calls.n == 2 && loads.started == 2, "refresh: reset() drops the cached load")
        let k1 = ContextPanelKeys.load(mode: .reader, id: "x", recipients: [], openPromises: 0)
        check(k1.hasPrefix("reader|x|"), "refresh: load key keeps the reader|id| prefix (isShowingRelated)")
    }

    // 14. l10n: new keys are in the catalog with DE / FR / IT (the full check is L10n02Tests).
    do {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("CompliantCalendar/Resources/Localizable.xcstrings")
        let root = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any]
        let strings = root?["strings"] as? [String: Any] ?? [:]
        let keys = ["Context panel", "Show Context Panel", "Hide Context Panel", "Related threads", "Open asks & promises",
                    "Show all %lld", "Worked out on this Mac. Nothing is sent to AI.", "Context shows in the main window only."]
        let missing = keys.filter { k in
            let locs = (strings[k] as? [String: Any])?["localizations"] as? [String: Any] ?? [:]
            return !["de", "fr", "it"].allSatisfy { locs[$0] != nil }
        }
        check(missing.isEmpty, "context panel keys translated DE / FR / IT \(missing)")
        let plural = ((strings["Show all %lld"] as? [String: Any])?["localizations"] as? [String: Any])?["en"] as? [String: Any]
        check(plural?["variations"] != nil, "\"Show all %lld\" has plural forms")
    }
}
