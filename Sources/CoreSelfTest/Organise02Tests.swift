import Foundation
import CryptoKit
import CalendarCore
import MailCore

// ORG02: search folders, Run rules now, pin to top, Screener, Feed / Paper Trail, bundles, private notes.

@MainActor
func runOrganise02Tests() async {
    org02ListIdTests()
    org02RuleReplayTests()
    org02ClassifierTests()
    org02ScreenerTests()
    org02ArrangeTests()
    org02SearchFolderQueryTests()
    await org02SearchFolderServiceTests()
    await org02SearchFolderVisibilityTests()
    org02StoreTests()
    await org02ListHeaderTests()
}

private let o2T0 = Date(timeIntervalSince1970: 1_790_000_000)
private let me = EmailAddress(name: "You", address: "you@contoso.example")
private let anna = EmailAddress(name: "Anna", address: "anna@contoso.example")
private let shop = EmailAddress(name: "Shop", address: "orders@shop.example")
private let news = EmailAddress(name: "Weekly", address: "newsletter@news.example")

private func m(_ id: String, _ folder: String = "inbox", from: EmailAddress? = anna, to: [EmailAddress] = [me], cc: [EmailAddress] = [],
               subject: String = "Hello", minutes: Int = 0, read: Bool = false, cats: [String] = [], conv: String? = nil,
               attach: Bool = false, label: String? = nil) -> MailMessage {
    MailMessage(id: id, folderId: folder, conversationId: conv ?? "c-" + id, subject: subject, from: from, toRecipients: to,
                ccRecipients: cc, received: o2T0.addingTimeInterval(Double(minutes * 60)), preview: "p", isRead: read,
                categories: cats, hasAttachments: attach, labelId: label)
}

@MainActor private func org02ListIdTests() {
    for l in [Org02List.screener(mailbox: "me"), .feed(mailbox: "me"), .paperTrail(mailbox: "x@contoso.example"),
              .searchFolder(id: "AAMk:with=colon", mailbox: "me")] {
        let id = VirtualFolder.list(.org02(l)).id
        guard case .list(.org02(let back))? = VirtualFolder(id: id) else { check(false, "ORG02 list id round-trips (\(l))"); continue }
        check(back == l, "ORG02 list id round-trips (\(l))")
    }
    check(FilterList(id: FilterList.prefix + "o2:me:bogus") == nil, "unknown ORG02 list kind is refused")
}

@MainActor private func org02RuleReplayTests() {
    let meSet: Set<String> = [me.address]
    let toFolder = MailRule(id: "r1", displayName: "Shop to Orders", sequence: 1,
                            conditions: RuleConditions(fromAddresses: [shop]),
                            actions: RuleActions(moveToFolder: "orders", markAsRead: true, assignCategories: ["Receipts"]))
    let body = MailRule(id: "r2", displayName: "Body rule", sequence: 2, conditions: RuleConditions(bodyContains: ["x"]),
                        actions: RuleActions(delete: true))
    let fwd = MailRule(id: "r3", displayName: "Forward", sequence: 3, conditions: RuleConditions(subjectContains: ["hello"]),
                       actions: RuleActions(forwardTo: [anna]))
    let cat = MailRule(id: "r4", displayName: "Tag hello", sequence: 4, conditions: RuleConditions(subjectContains: ["HELLO"]),
                       actions: RuleActions(assignCategories: ["Greetings"]), exceptions: RuleConditions(hasAttachments: true))
    let off = MailRule(id: "r5", displayName: "Off", sequence: 5, isEnabled: false, actions: RuleActions(delete: true))
    let msgs = [m("a", from: shop, cats: ["Existing"]), m("b"), m("c", attach: true), m("d", from: shop, label: "secret")]
    let p = RuleReplay.plan(rules: [cat, fwd, body, toFolder, off].shuffled(), messages: msgs, me: meSet,
                            withheld: { $0.labelId != nil }, deletedFolderId: "deleted")
    check(p.withheld == 1 && p.examined == 3, "withheld (redacted) messages are counted, not evaluated")
    check(p.outcomes.first { $0.name == "Body rule" }?.skipped == .unsupportedCondition("body contains"), "body-contains rule skipped with reason")
    check(p.outcomes.first { $0.name == "Forward" }?.skipped == .unsupportedAction("forward"), "forward rule skipped with reason, never partially applied")
    check(p.outcomes.first { $0.name == "Off" }?.skipped == .disabled, "disabled rule skipped")
    let aCat = p.stateSteps.first { $0.messageId == "a" && { if case .categorize = $0.action { true } else { false } }($0) }
    check(aCat?.action == .categorize(["Existing", "Receipts", "Greetings"]), "categories merge with existing ones (rule order), never replace")
    check(p.stateSteps.contains(BulkStep(messageId: "a", action: .markRead(true))), "mark read planned")
    check(p.moveSteps == [BulkStep(messageId: "a", action: .move(toFolderId: "orders"))], "one move, last, only for the matching message")
    check(p.stateSteps.contains(BulkStep(messageId: "b", action: .categorize(["Greetings"]))), "subject contains is case-insensitive")
    check(!p.stateSteps.contains { $0.messageId == "c" }, "exception (has attachments) keeps the rule off that message")
    check(!p.stateSteps.contains { $0.messageId == "d" } && !p.moveSteps.contains { $0.messageId == "d" }, "labelled/private message untouched")
    check(p.outcomes.first { $0.name == "Shop to Orders" }?.matched == 1, "dry-run count per rule")
    // A skipped rule that stops processing cuts every later rule.
    var stopper = body; stopper.actions.stopProcessingRules = true; stopper.sequence = 1
    var later = toFolder; later.sequence = 2
    let q = RuleReplay.plan(rules: [stopper, later], messages: msgs, me: meSet, withheld: { _ in false }, deletedFolderId: nil)
    check(q.isEmpty && q.outcomes.last?.skipped == .afterUnsupportedStop("Body rule"), "rules after a skipped stop-rule are not run")
    // Stop processing on a matching rule; already-in-target and Deleted Items no-ops.
    var first = cat; first.sequence = 1; first.exceptions = nil; first.actions.stopProcessingRules = true
    var del = MailRule(displayName: "Delete all", sequence: 2, actions: RuleActions(delete: true))
    let r = RuleReplay.plan(rules: [first, del], messages: [m("e"), m("f", "deleted", subject: "other")], me: meSet,
                            withheld: { _ in false }, deletedFolderId: "deleted")
    check(!r.moveSteps.contains { $0.messageId == "e" }, "stop processing rules honoured")
    check(!r.moveSteps.contains { $0.messageId == "f" }, "delete is a no-op in Deleted Items")
    del.conditions = RuleConditions(sentOnlyToMe: true)
    check(RuleReplay.matches(del.conditions, m("g"), me: meSet) && !RuleReplay.matches(del.conditions, m("h", cc: [anna]), me: meSet),
          "sent only to me = To is me, no Cc")
    check(RuleReplay.matches(RuleConditions(sentToAddresses: [anna]), m("i", to: [me], cc: [anna]), me: meSet), "sent to matches Cc too")
}

@MainActor private func org02ClassifierTests() {
    check(MailKindClassifier.classify(m("r", from: shop, subject: "Your order #123 has shipped")) == .paperTrail, "receipt → Paper Trail")
    check(MailKindClassifier.classify(m("n", from: news, subject: "This week in tech")) == .feed, "newsletter sender → Feed")
    check(MailKindClassifier.classify(m("p", subject: "Lunch tomorrow?")) == nil, "a person's mail is neither")
    let h = [MessageHeader(name: "List-Id", value: "<team.lists.example>")]
    check(MailKindClassifier.classify(m("l", subject: "Minutes"), headers: h) == .feed, "List-Id header → Feed when headers are known")
    check(MailKindClassifier.classify(m("b", subject: "Re: plan"), headers: [MessageHeader(name: "Precedence", value: "bulk")]) == .feed,
          "Precedence: bulk → Feed")
}

@MainActor private func org02ScreenerTests() {
    let known: Set<String> = ["anna@contoso.example"]
    check(Screener.verdict(sender: "Anna@Contoso.example", known: known, decisions: [:]) == .known, "someone you wrote to isn't screened")
    check(Screener.verdict(sender: "new@x.example", known: known, decisions: [:]) == .firstTime, "first-time sender screened")
    check(Screener.verdict(sender: "new@x.example", known: known, decisions: ["new@x.example": .allow]) == .allowed, "Allow lets them in")
    check(Screener.screened(.blocked) && !Screener.screened(.allowed), "Block keeps them out of the inbox listing")
    check(Screener.verdict(sender: nil, known: known, decisions: [:]) == .known, "no sender → never hidden")
}

@MainActor private func org02ArrangeTests() {
    let rows = [m("1", minutes: 9), m("2", from: news, minutes: 8), m("3", from: news, minutes: 7), m("4", minutes: 6), m("5", from: shop, minutes: 5)]
    let pinned: Set<String> = ["5"]
    func run(_ by: BundleKey, expanded: Set<String> = [], redacted: Set<String> = []) -> [(row: MailMessage, pinned: Bool, bundle: Org02Bundle?)] {
        Org02Arrange.arrange(rows, message: { $0 }, isPinned: { pinned.contains($0.id) }, redacted: { redacted.contains($0.id) },
                             key: { Org02Arrange.bundleKey($0, by: by) }, expanded: expanded, title: { $0.from?.display ?? "" })
    }
    let off = run(.off)
    check(off.map(\.row.id) == ["5", "1", "2", "3", "4"] && off[0].pinned, "pinned row goes to the top")
    let col = run(.sender)
    check(col.map(\.row.id) == ["5", "1", "2"], "collapsed bundles show the newest row only (anna 1+4, news 2+3)")
    check(col[1].bundle?.count == 2 && col[1].bundle?.isHead == true && col[2].bundle?.count == 2, "bundle counts")
    let open = run(.sender, expanded: ["s:" + news.address])
    check(open.map(\.row.id) == ["5", "1", "2", "3"] && open[3].bundle?.isHead == false, "expanded bundle lists its members")
    let red = run(.sender, redacted: ["1", "4"])
    check(red.map(\.row.id) == ["5", "1", "2", "4"], "redacted rows never bundle (sender withheld)")
    check(Org02Arrange.bundleKey(m("x", from: news), by: .list) == "d:news.example", "list bundling falls back to the domain without List-Id")
}

@MainActor private func org02SearchFolderQueryTests() {
    let c = SearchFolderCriteria(subjectContains: "Bob's report", fromAddress: "a@b.example", unreadOnly: true, hasAttachments: true)
    let q = c.filterQuery ?? ""
    check(q == "contains(subject, 'Bob''s report') and from/emailAddress/address eq 'a@b.example' and isRead eq false and hasAttachments eq true",
          "OData filter escapes quotes and ANDs criteria")
    check(SearchFolderCriteriaParser.parse(q) == c, "filter parses back into the editor")
    check(SearchFolderCriteriaParser.parse("receivedDateTime ge 2026-01-01") == nil, "unknown filter → advanced (text)")
    check(SearchFolderCriteria().filterQuery == nil, "no criteria → no filter (refused)")
    let spec = SearchFolderSpec(displayName: "Digests", sourceFolderIds: ["inbox"], filterQuery: q)
    check(spec.json["@odata.type"] as? String == "microsoft.graph.mailSearchFolder" && (spec.json["sourceFolderIds"] as? [String]) == ["inbox"],
          "mailSearchFolder body")
}

@MainActor private func org02SearchFolderServiceTests() async {
    let svc = FixtureSearchFolders(base: FixtureMailService())
    do {
        let saved = try await svc.saveSearchFolder(SearchFolderSpec(displayName: "  Unread  ", sourceFolderIds: ["inbox"],
                                                                    filterQuery: SearchFolderCriteria(unreadOnly: true).filterQuery!))
        check(saved.id != nil && saved.displayName == "Unread", "create (name trimmed)")
        let list = try await svc.searchFolders(mailbox: "me")
        check(list.map(\.id) == [saved.id], "list")
        let msgs = try await svc.searchFolderMessages(id: saved.id!, mailbox: "me", top: 50)
        check(!msgs.isEmpty && msgs.allSatisfy { !$0.isRead } && msgs.allSatisfy { $0.folderId != saved.id }, "messages via the folder path, real folder ids")
        var edit = saved; edit.displayName = "Renamed"
        _ = try await svc.saveSearchFolder(edit)
        check(try await svc.searchFolders(mailbox: "me").first?.displayName == "Renamed", "edit")
        try await svc.deleteSearchFolder(id: saved.id!, mailbox: "me")
        check(try await svc.searchFolders(mailbox: "me").isEmpty, "delete")
        do { _ = try await svc.saveSearchFolder(SearchFolderSpec(displayName: "   ", sourceFolderIds: [], filterQuery: "x")); check(false, "empty name refused") }
        catch { check(error as? MailFolderError == .invalidName, "empty name refused") }
    } catch { check(false, "fixture search folders: \(error)") }
}

@MainActor private func org02StoreTests() {
    do {
        let s = try MailStore(url: nil, key: SymmetricKey(size: .bits256))
        try s.upsert(folder: MailFolder(id: "inbox", displayName: "Inbox", wellKnown: .inbox, mailbox: "me"))
        try s.upsert(folder: MailFolder(id: "deleted", displayName: "Deleted Items", wellKnown: .deleteditems, mailbox: "me"))
        try s.upsert(folder: MailFolder(id: "arch", displayName: "Archive", wellKnown: .archive, mailbox: "me"))
        try s.upsert(messages: [m("n1"), m("n2", minutes: -100_000), m("n3"), m("n4")])
        check(try s.setNote(messageId: "n1", text: "  call back about the quote  "), "note saved")
        check(!(try s.setNote(messageId: "ghost", text: "x")), "note refused without a header")
        check(s.note(messageId: "n1")?.text == "call back about the quote", "note trimmed + read back")
        let raw = s.debugNotePayloads().first ?? Data()
        check(!raw.isEmpty && raw.range(of: Data("quote".utf8)) == nil, "note payload is sealed")
        check(s.noteMatches("QUOTE call") == ["n1"] && s.noteMatches("nothing").isEmpty, "note search (only when the app asks)")
        check(try s.setPinned(messageId: "n1", true) && s.pins()["n1"]?.conversationId == "c-n1", "pin stored")
        check(s.pinnedMessages(folderId: "inbox").map(\.id) == ["n1"], "pinned headers of the folder")
        // Server move re-keys the message: note + pin carried; into Deleted Items: note kept, pin dropped.
        var moved = m("n1-new", "arch", conv: "c-n1"); moved.id = "n1-new"
        try s.replace(messageId: "n1", with: moved)
        check(s.note(messageId: "n1-new")?.text == "call back about the quote" && s.pins()["n1-new"] != nil && s.note(messageId: "n1") == nil,
              "re-key carries note + pin")
        try s.replace(messageId: "n1-new", with: m("n1-del", "deleted", conv: "c-n1"))
        check(s.note(messageId: "n1-del") != nil && s.pins()["n1-del"] == nil, "moved to Deleted Items: pin removed")
        // Delete / prune / reset / wipe.
        _ = try s.setNote(messageId: "n3", text: "x"); _ = try s.setPinned(messageId: "n3", true)
        try s.deleteMessages(ids: ["n3"])
        check(s.note(messageId: "n3") == nil && s.pins()["n3"] == nil, "delete removes note + pin")
        _ = try s.setNote(messageId: "n2", text: "old"); _ = try s.setPinned(messageId: "n2", true)
        _ = try s.prune(mailbox: "me", before: o2T0.addingTimeInterval(-3600))
        check(s.note(messageId: "n2") == nil && s.pins()["n2"] == nil, "prune removes note + pin")
        _ = try s.setNote(messageId: "n4", text: "y")
        try s.resetHeaders()
        check(s.noteCount() == 0, "resetHeaders removes notes")
        try s.upsert(messages: [m("n5")]); _ = try s.setNote(messageId: "n5", text: "z"); _ = try s.setPinned(messageId: "n5", true)
        // Screener decisions live in sender_override (padded like the triage rows) and survive Reset learning.
        s.setScreenerDecision("New@X.example", .block, account: "acct")
        check(s.screenerDecision("new@x.example", account: "acct") == .block, "screener decision stored (case-insensitive)")
        check(s.screenerDecision("new@x.example", account: "other") == nil, "per account namespace")
        check(Set(s.debugTriagePayloadSizes()).count == 1, "screener row padded to the triage bucket")
        let eng = s.enableInboxTriage(.init(account: "acct", owners: [me.address], exposure: { _, _ in .metadata }))
        eng.setSenderOverride("new@x.example", .bulk)
        check(s.screenerDecision("new@x.example", account: "acct") == .block, "triage sender override keeps the screener decision")
        eng.resetLearning()
        check(s.screenerDecision("new@x.example", account: "acct") == .block && eng.senderPrior("new@x.example").explicit == nil,
              "Reset learning keeps Allow/Block, drops the learned prior")
        try s.wipe()
        check(s.noteCount() == 0 && s.pins().isEmpty && s.screenerDecision("new@x.example", account: "acct") == nil, "wipe removes notes, pins, decisions")
    } catch { check(false, "ORG02 store: \(error)") }
}

// MARK: - List headers (Feed / Paper Trail / Bundles by List-Id)

private final class StubListHeaders: ListHeaderSource, @unchecked Sendable {
    let lock = NSLock()
    var calls: [[String]] = []
    var answer: ([String]) -> ListHeaderBatch
    init(_ answer: @escaping ([String]) -> ListHeaderBatch) { self.answer = answer }
    func listHeaders(ids: [String], mailbox: String) async throws -> ListHeaderBatch {
        lock.withLock { calls.append(ids) }
        return answer(ids)
    }
}

@MainActor private func org02ListHeaderTests() async {
    // Pure parts.
    let all = [MessageHeader(name: "Received", value: "from secret.example"), MessageHeader(name: "List-Id", value: " Team news <News.Lists.example> "),
               MessageHeader(name: "Subject", value: "hi"), MessageHeader(name: "auto-submitted", value: "auto-generated"),
               MessageHeader(name: "List-Unsubscribe", value: "<https://u.example/x>"), MessageHeader(name: "Precedence", value: "bulk")]
    let kept = ListHeaders.keep(all)
    check(Set(kept.map { $0.name.lowercased() }) == ["list-id", "auto-submitted", "list-unsubscribe", "precedence"], "only the four list headers are kept")
    check(ListHeaders.listId(kept) == "news.lists.example", "List-Id: the angle-bracket id, lower-cased")
    check(ListHeaders.listId([MessageHeader(name: "List-Id", value: "plain.example")]) == "plain.example", "List-Id without brackets")
    check(MailKindClassifier.classify(m("ag", subject: "Build 42 finished"), headers: [MessageHeader(name: "Auto-Submitted", value: "auto-generated")]) == .paperTrail,
          "Auto-Submitted: auto-generated → Paper Trail")
    check(MailKindClassifier.classify(m("an", subject: "Lunch?"), headers: [MessageHeader(name: "Auto-Submitted", value: "no")]) == nil, "Auto-Submitted: no → not machine mail")
    let lists = ["x": "news.lists.example"]
    check(Org02Arrange.bundleKey(m("x", from: news), by: .list, listIds: lists) == "l:news.lists.example", "By List uses List-Id when fetched")
    let rows = [m("x", from: news, minutes: 3), m("y", from: anna, minutes: 2), m("z", from: shop, minutes: 1)]
    let listMap = ["x": "team.example", "z": "team.example"]
    let arr = Org02Arrange.arrange(rows, message: { $0 }, isPinned: { _ in false }, redacted: { _ in false },
                                   key: { Org02Arrange.bundleKey($0, by: .list, listIds: listMap) }, expanded: [], title: { $0.subject })
    check(arr.map(\.row.id) == ["x", "y"] && arr[0].bundle?.count == 2, "two senders on one List-Id bundle together")
    // Graph batch parsing (fields cut in memory, private flag from the response, throttling, gone).
    let body = #"{"responses":[{"id":"0","status":200,"body":{"internetMessageHeaders":[{"name":"Received","value":"r"},{"name":"List-Id","value":"<a.example>"}],"singleValueExtendedProperties":[{"id":"Integer 0x36","value":"2"}]}},{"id":"1","status":429,"headers":{"Retry-After":"7"}},{"id":"2","status":404}]}"#
    do {
        let b = try GraphMailService.debugParseListHeaderBatch(Data(body.utf8), ids: ["p0", "p1", "p2"])
        check(b.items["p0"]?.headers == [MessageHeader(name: "List-Id", value: "<a.example>")] && b.items["p0"]?.isPrivate == true,
              "batch: only list headers kept; private flag read from the response")
        check(b.throttled == ["p1"] && b.retryAfter == 7 && b.gone == ["p2"], "batch: 429 Retry-After honoured, 404 gone")
    } catch { check(false, "list-header batch parse: \(error)") }
    // Prefetcher + store.
    do {
        let s = try MailStore(url: nil, key: SymmetricKey(size: .bits256))
        try s.upsert(folder: MailFolder(id: "inbox", displayName: "Inbox", wellKnown: .inbox, mailbox: "me"))
        try s.upsert(folder: MailFolder(id: "deleted", displayName: "Deleted Items", wellKnown: .deleteditems, mailbox: "me"))
        let now = Date()
        func recent(_ id: String, minutes: Int, label: String? = nil) -> MailMessage {
            var x = m(id, from: news, label: label); x.received = now.addingTimeInterval(Double(-minutes * 60)); return x
        }
        var priv = recent("h-priv", minutes: 5); priv.isPrivate = true
        var old = recent("h-old", minutes: 0); old.received = now.addingTimeInterval(-60 * 86_400)
        let ids = (0..<25).map { "h\($0)" }
        try s.upsert(messages: ids.enumerated().map { recent($1, minutes: $0 + 10) } + [priv, old, recent("h-unk", minutes: 6, label: "unknown-label-guid")])
        let stub = StubListHeaders { ids in
            var b = ListHeaderBatch()
            for id in ids {
                if id == "h3" { b.throttled.append(id); b.retryAfter = 5; continue }
                b.items[id] = FetchedListHeaders(headers: [MessageHeader(name: "List-Id", value: "<n.example>"), MessageHeader(name: "Received", value: "x")],
                                                 labelId: nil, isPrivate: id == "h4")
            }
            return b
        }
        let waits = SleepLog()
        let f = ListHeaderPrefetcher(store: s, source: stub, sleep: { w in waits.add(w) })
        let r = await f.pass(now: now)
        let asked = Set(stub.calls.flatMap { $0 })
        check(stub.calls.allSatisfy { $0.count <= ListHeaderPrefetcher.batchSize } && stub.calls.count == 2, "20 per batch, one batch at a time")
        check(!asked.contains("h-priv") && !asked.contains("h-unk") && !asked.contains("h-old"), "private, unknown-label and old mail are never fetched")
        check(r.waited == [5] && waits.all.contains(5), "Retry-After from a throttled sub-request is waited out")
        check(s.listHeaders(messageId: "h0") == [MessageHeader(name: "List-Id", value: "<n.example>")], "stored: only the list headers")
        check(s.listHeaders(messageId: "h3") == nil, "throttled id stays queued")
        check(s.listHeaders(messageId: "h4") == nil && (try? s.message(id: "h4", includeBody: false))??.isPrivate == true,
              "private per the response: nothing stored, header corrected")
        let raw = s.debugListHeaderPayloads().first ?? Data()
        check(!raw.isEmpty && raw.range(of: Data("n.example".utf8)) == nil, "list-header payload sealed")
        check(!s.putListHeaders(messageId: "h-priv", [MessageHeader(name: "List-Id", value: "<z>")]), "store refuses private mail")
        stub.lock.withLock { stub.calls = [] }
        _ = await f.pass(now: now)
        check(!stub.calls.flatMap { $0 }.contains("h0"), "examined messages aren't fetched again")
        // Paused while the reader is fetching.
        ForegroundMailActivity.touch()
        let busy = StubListHeaders { _ in ListHeaderBatch() }
        try s.upsert(messages: [recent("h-new", minutes: 1)])
        let w2 = SleepLog()
        _ = await ListHeaderPrefetcher(store: s, source: busy, sleep: { w in w2.add(w) }).pass(now: now)
        check(w2.all.prefix(3) == [1, 1, 1], "background fetch waits for the reader to go quiet")
        // Lifecycle: label tightened, re-key, delete, prune, reset, wipe.
        var tight = recent("h1", minutes: 11); tight.isPrivate = true
        try s.upsert(messages: [tight])
        check(s.listHeaders(messageId: "h1") == nil, "becomes private → list headers dropped")
        var moved = recent("h2-new", minutes: 12); moved.conversationId = "c-h2"
        try s.replace(messageId: "h2", with: moved)
        check(s.listHeaders(messageId: "h2-new") != nil && s.listHeaders(messageId: "h2") == nil, "re-key carries list headers")
        try s.deleteMessages(ids: ["h5"])
        check(s.listHeaders(messageId: "h5") == nil, "delete removes list headers")
        var oldH = recent("h-prune", minutes: 0); oldH.received = now.addingTimeInterval(-10 * 86_400)
        try s.upsert(messages: [oldH]); _ = s.putListHeaders(messageId: "h-prune", [])
        _ = try s.prune(mailbox: "me", before: now.addingTimeInterval(-5 * 86_400))
        check(s.listHeaders(messageId: "h-prune") == nil, "prune removes list headers")
        try s.resetHeaders()
        check(s.listHeaderCount() == 0, "resetHeaders removes list headers")
        try s.upsert(messages: [recent("h-w", minutes: 1)]); _ = s.putListHeaders(messageId: "h-w", [])
        try s.wipe()
        check(s.listHeaderCount() == 0, "wipe removes list headers")
    } catch { check(false, "list headers store: \(error)") }
}

private final class SleepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var v: [TimeInterval] = []
    func add(_ w: TimeInterval) { lock.withLock { v.append(w) } }
    var all: [TimeInterval] { lock.withLock { v } }
}

/// Sidebar search folders: Exchange / OWA system search folders (SearchFoldersView children) aren't listed, as in
/// Outlook. Pure rule + the real Graph decode (`@odata.type`, `isHidden`) against canned JSON.
@MainActor private func org02SearchFolderVisibilityTests() async {
    section("Search folders: system / hidden ones stay out of the sidebar")
    let sf = "#microsoft.graph.mailSearchFolder"
    let V = SearchFolderVisibility.isUserFolder
    check(V("Unread Mail", nil, sf) && V("Von Anna", false, nil) && V("Rechnungen 2026", false, "microsoft.graph.mailSearchFolder"),
          "user folders (with / without the type annotation) are listed")
    check(V("All mail from Anna", nil, sf) && V("Allitems for project", nil, sf) && V("{draft} notes", nil, sf),
          "names merely starting like a system name stay visible")
    check(!V("Unread Mail", true, sf), "isHidden → not listed")
    check(!V("Inbox", nil, "#microsoft.graph.mailFolder"), "not a mailSearchFolder → not listed")
    check(!V(nil, nil, sf) && !V("   ", nil, sf), "no name → not listed (no blank rows)")
    check(!V("Bad\u{0001}name", nil, sf) && !V("x\u{FFFD}y", nil, sf), "control / replacement characters → not listed")
    check(!V("{06967759-274D-40B2-A3EB-D7F9E73727D7}", nil, sf), "brace GUID → not listed")
    check(!V("OwaFV15.1AllFocusedAAMkADk5ZTQ0NjE2LTgxNmEtNGU0Yy05", nil, sf) && !V("AllItems", nil, sf) && !V("to-do search", nil, sf),
          "Exchange / OWA system names → not listed")

    GraphStub.handler = { _ in
        (200, #"""
        {"value":[
         {"@odata.type":"#microsoft.graph.mailSearchFolder","id":"sf1","displayName":"Von Anna","filterQuery":"isRead eq false","sourceFolderIds":["inbox"]},
         {"@odata.type":"#microsoft.graph.mailSearchFolder","id":"sf2","displayName":"OwaFV15.1AllFocusedAAMkADk5ZTQ0NjE2"},
         {"@odata.type":"#microsoft.graph.mailSearchFolder","id":"sf3","displayName":"{06967759-274D-40B2-A3EB-D7F9E73727D7}"},
         {"@odata.type":"#microsoft.graph.mailSearchFolder","id":"sf4","displayName":"Versteckt","isHidden":true},
         {"@odata.type":"#microsoft.graph.mailFolder","id":"f5","displayName":"Kein Suchordner"},
         {"@odata.type":"#microsoft.graph.mailSearchFolder","id":"sf6","displayName":""},
         {"@odata.type":"#microsoft.graph.mailSearchFolder","id":"sf7","displayName":"Unread Mail"}
        ]}
        """#)
    }
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [GraphStub.self]
    let svc = GraphMailService(token: { "t" }, session: URLSession(configuration: cfg), labelScope: .none)
    do {
        let list = try await svc.searchFolders(mailbox: "me")
        check(list.compactMap(\.id) == ["sf1", "sf7"] && list.map(\.displayName) == ["Von Anna", "Unread Mail"],
              "Graph list: only the user's search folders, by displayName")
    } catch { check(false, "Graph search folder list: \(error)") }
    GraphStub.handler = nil
}
