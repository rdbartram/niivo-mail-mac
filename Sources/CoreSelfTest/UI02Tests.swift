import Foundation
import CalendarCore
import MailCore

// UI02: customisable mail toolbar (layout + persistence) and list attachment thumbnails (gate, picker, LRU, the
// two-at-a-time limiter, scroll pace). Synthetic data only.

@MainActor
func runUI02Tests() async {
    ui02ToolbarTests()
    ui02ThumbnailGateTests()
    ui02LRUAndPaceTests()
    await ui02LimiterTests()
}

@MainActor
private func ui02ToolbarTests() {
    section("UI02: customisable toolbar")
    let suite = "ui02-selftest-\(UUID().uuidString)"
    guard let d = UserDefaults(suiteName: suite) else { check(false, "UserDefaults suite"); return }
    defer { d.removePersistentDomain(forName: suite) }

    let def = MailToolbarLayout.load(d)
    check(def.actions == [.reply, .archive, .delete, .flag, .snooze] && def.isDefault, "untouched install: today's five, today's order")
    check(Set(def.available).isDisjoint(with: def.actions) && def.available.count + def.actions.count == MailToolbarAction.allCases.count,
          "available = every action not shown")
    check(MailToolbarAction.allCases.count == 13, "catalogue: reply, reply all, forward, archive, delete, move, flag, read, categorise, snooze, print, rules, AI")

    var l = def
    l.add(.print); l.add(.ai, at: 0); l.add(.print)
    check(l.actions.first == .ai && l.actions.last == .print && l.actions.filter { $0 == .print }.count == 1, "add: at index / append, no duplicates")
    l.remove(.delete)
    check(!l.actions.contains(.delete) && l.available.contains(.delete), "remove → back in Available")
    l.move(.ai, by: 1)
    check(l.actions[1] == .ai, "move one step right")
    l.move(.ai, by: -5)
    check(l.actions[0] == .ai, "move clamps at the start")
    let before = l.actions
    l.move(fromOffsets: IndexSet(integer: 0), toOffset: before.count)
    check(l.actions.last == .ai && l.actions.count == before.count, "onMove to the end")
    l.move(fromOffsets: IndexSet(integer: l.actions.count - 1), toOffset: 0)
    check(l.actions == before, "onMove back to the start")

    l.save(d)
    check(d.stringArray(forKey: MailToolbarLayout.key) == l.actions.map(\.rawValue), "saved as raw action names (no content)")
    check(MailToolbarLayout.load(d) == l, "round-trip")
    d.set(["print", "bogus", "print", "reply"], forKey: MailToolbarLayout.key)
    check(MailToolbarLayout.load(d).actions == [.print, .reply], "unknown and duplicate names dropped on load")
    d.set([String](), forKey: MailToolbarLayout.key)
    check(MailToolbarLayout.load(d).actions.isEmpty, "an empty toolbar is a valid choice")
    var r = MailToolbarLayout.load(d); r.reset(); r.save(d)
    check(r.isDefault && d.object(forKey: MailToolbarLayout.key) == nil, "reset to default clears the stored key")
}

@MainActor
private func ui02ThumbnailGateTests() {
    section("UI02: list thumbnail gate (fail closed)")
    let eng = mailEngine()
    let labels = FixtureCalendarService.labels
    func msg(_ label: String? = nil, priv: Bool = false, att: Bool = true) -> MailMessage {
        MailMessage(id: "m1", folderId: "f", conversationId: "c", subject: "s", from: nil, received: Date(),
                    hasAttachments: att, labelId: label, isPrivate: priv)
    }
    func pol(_ m: MailMessage, mailbox: String = "me") -> ContentPolicy { MailContentPolicy.policy(for: m, mailbox: mailbox, engine: eng) }
    let managed = AttachmentDeviceRules(allowDownload: true, allowCopyOut: true, allowPrint: true, approvedOpenIn: [])
    let byod = AttachmentDeviceRules(allowDownload: false, allowCopyOut: true, allowPrint: true, approvedOpenIn: [])
    let open = msg()
    let gate = { (m: MailMessage, p: ContentPolicy, d: AttachmentDeviceRules) in ListThumbnailGate.allows(m, policy: p, device: d, enabled: true) }

    check(gate(open, pol(open), managed), "unlabelled + managed: allowed")
    check(!ListThumbnailGate.allows(open, policy: pol(open), device: managed, enabled: false), "toggle off (the default): never")
    check(!gate(msg(att: false), pol(msg(att: false)), managed), "no attachments: nothing to fetch")
    check(!gate(open, pol(open), byod), "BYOD (device download off): never")
    var noExtract = pol(open); noExtract.rights.subtract([.extract])
    check(!gate(open, noExtract, managed), "no EXTRACT right: never")
    var labNoExtract = pol(msg(labels[0].id)); labNoExtract.rights.subtract([.extract])
    check(!gate(msg(labels[0].id), labNoExtract, managed), "labelled without EXTRACT: never")
    let enc = msg(labels[3].id)
    check(pol(enc).bodyIsProtected && !gate(enc, pol(enc), managed), "encrypted / protected label: never")
    let unk = msg(FixtureCalendarService.orphanLabelId)
    check(!gate(unk, pol(unk), managed), "unknown label: never")
    let priv = msg(priv: true)
    check(!gate(priv, pol(priv), managed), "private (own mailbox too): never")
    var redacted = pol(open); redacted.redactDetails = true
    check(!gate(open, redacted, managed), "redacted: never")
    check(ListThumbnailGate.allows(open, policy: pol(open), ownPolicy: pol(open), device: managed, enabled: true)
          && !ListThumbnailGate.allows(open, policy: pol(open), ownPolicy: pol(enc), device: managed, enabled: true),
          "conversation row: the newest message's own policy must allow it too")

    let files = [
        AttachmentInfo(id: "a1", name: "photo.jpg", contentType: "image/jpeg", size: 200_000),
        AttachmentInfo(id: "a2", name: "logo.png", contentType: "image/png", size: 3_000, isInline: true),
        AttachmentInfo(id: "a3", name: "report.pdf", contentType: "application/pdf", size: 400_000),
        AttachmentInfo(id: "a4", name: "sheet.xlsx", contentType: "application/octet-stream", size: 10_000),
        AttachmentInfo(id: "a5", name: "vector.svg", contentType: "image/svg+xml", size: 2_000),
        AttachmentInfo(id: "a6", name: "huge.png", contentType: "image/png", size: ListThumbnailGate.maxBytes + 1),
        AttachmentInfo(id: "a7", name: "scan.heic", contentType: "image/heic", size: 900_000),
        AttachmentInfo(id: "a8", name: "more.gif", contentType: "image/gif", size: 9_000),
        AttachmentInfo(id: "a9", name: "deck.pdf", contentType: "application/pdf", size: 9_000),
    ]
    let pick = ListThumbnailGate.pick(files)
    check(pick.shown.map(\.id) == ["a1", "a3", "a7"] && pick.more == 2,
          "picker: images + PDFs only (no inline, Office, SVG, oversized), first 3 + \"+2\" (\(pick.shown.map(\.id)) +\(pick.more))")
    check(ListThumbnailGate.pick(Array(files.prefix(2))).more == 0, "fewer than 3: no +N")
    check(!ListThumbnailGate.acceptsFetched(0) && ListThumbnailGate.acceptsFetched(1000) && !ListThumbnailGate.acceptsFetched(ListThumbnailGate.maxBytes + 1),
          "real byte count re-checked after the fetch")
}

@MainActor
private func ui02LRUAndPaceTests() {
    section("UI02: thumbnail LRU + scroll pace")
    var c = LRUCache<String, Int>(capacity: 3)
    c.set("a", 1); c.set("b", 2); c.set("c", 3)
    _ = c.get("a")          // a is now most recent
    c.set("d", 4)           // evicts b
    check(c.peek("b") == nil && c.peek("a") == 1 && c.count == 3, "evicts the least recently used")
    c.set("c", 30)
    check(c.keys.last == "c" && c.peek("c") == 30 && c.count == 3, "update refreshes recency, no growth")
    c.remove("a"); check(c.peek("a") == nil && c.count == 2, "remove")
    c.removeAll(); check(c.count == 0 && c.keys.isEmpty, "removeAll (lock / wipe / sign-out)")
    var big = LRUCache<Int, Int>(capacity: 200)
    for i in 0..<500 { big.set(i, i) }
    check(big.count == 200 && big.peek(299) == nil && big.peek(300) == 300, "capacity 200 holds")

    var pace = ScrollPace(window: 0.6, fastRows: 12)
    let t0 = Date()
    for i in 0..<5 { pace.rowAppeared(at: t0.addingTimeInterval(Double(i) * 0.1)) }
    check(!pace.isFast(at: t0.addingTimeInterval(0.5)), "a few rows appearing: not fast")
    for i in 0..<15 { pace.rowAppeared(at: t0.addingTimeInterval(1 + Double(i) * 0.02)) }
    check(pace.isFast(at: t0.addingTimeInterval(1.3)), "a burst of rows: fast (fetching pauses)")
    check(!pace.isFast(at: t0.addingTimeInterval(2.5)), "calms down once the burst is older than the window")
}

@MainActor
private func ui02LimiterTests() async {
    section("UI02: at most two thumbnail fetches at once")
    let lim = AsyncLimiter(limit: 2)
    final class Gauge: @unchecked Sendable {
        let lock = NSLock(); var now = 0; var peak = 0
        func enter() { lock.withLock { now += 1; peak = max(peak, now) } }
        func leave() { lock.withLock { now -= 1 } }
    }
    let g = Gauge()
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<10 {
            group.addTask {
                guard await lim.acquire() else { return }
                g.enter()
                try? await Task.sleep(for: .milliseconds(15))
                g.leave()
                await lim.release()
            }
        }
    }
    let peak = await lim.peak, active = await lim.activeCount
    check(g.peak <= 2 && peak <= 2 && active == 0, "10 fetches: never more than 2 at once (peak \(g.peak)), all slots returned")

    // A waiter cancelled in the queue gives up its turn without leaking a slot.
    _ = await lim.acquire(); _ = await lim.acquire()
    let waiter = Task { await lim.acquire() }
    try? await Task.sleep(for: .milliseconds(30))
    waiter.cancel()
    let got = await waiter.value
    try? await Task.sleep(for: .milliseconds(30))
    let waiting = await lim.waitingCount
    await lim.release(); await lim.release()
    let after = await lim.activeCount
    let third = await lim.acquire()
    await lim.release()
    check(!got && waiting == 0 && after == 0 && third, "cancelled waiter: no slot taken, queue empty, limiter still usable")
}
