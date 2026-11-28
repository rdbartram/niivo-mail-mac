import Foundation
import CryptoKit
import CalendarCore
import MailCore
import TrustCore

// PLATFORM02-HOOK: text cap, diagnostics log, notification sounds, onboarding steps, promise due times, promises →
// To Do, high-contrast palette. Synthetic data only; nothing printed carries a phrase, subject or address.

@MainActor
func runPlatform02Tests() async {
    await runTextCapTests()
    runDiagnosticsLogTests()
    runNotificationSoundTests()
    runOnboardingPlatformTests()
    runPromiseDueTimeTests()
    await runPromiseTodoSyncTests()
    runContrastPaletteTests()
}

// MARK: - 1. Text cap

final class CountingAttachmentSource: AttachmentTextSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _lists = 0
    var lists: Int { lock.withLock { _lists } }
    func attachmentLists(ids: [String], mailbox: String) async throws -> AttachmentListBatch {
        lock.withLock { _lists += 1 }
        return AttachmentListBatch(lists: Dictionary(uniqueKeysWithValues: ids.map { ($0, []) }))
    }
    func attachmentBytes(messageId: String, attachmentId: String, mailbox: String) async throws -> Data { Data() }
}

@MainActor
func runTextCapTests() async {
    section("Platform 0.2 · prefetched text cap: eviction, floor, convergence")
    let eng = CachedLabelPolicyEngine(); eng.update(labels: [], synced: true)
    let now = Date()
    let store = try! MailStore(url: nil, key: SymmetricKey(size: .bits256),
                               persistPolicy: { m, mb in MailContentPolicy.policy(for: m, mailbox: mb, engine: eng) })
    try? store.upsert(folder: MailFolder(id: "inbox", displayName: "Inbox", wellKnown: .inbox, mailbox: "me"))
    func msg(_ id: String, _ h: Double) -> MailMessage {
        MailMessage(id: id, folderId: "inbox", conversationId: "c-\(id)", subject: "Subject \(id)", from: nil,
                    received: now.addingTimeInterval(-h * 3600), preview: "preview \(id)")
    }
    try? store.upsert(messages: (0..<30).map { msg("q\($0)", Double($0) + 1) })
    let gate = BodyPrefetchGate(allowOfflineBodies: true, allowOfflineBodiesForLabelled: false)
    let cap = 1_200
    let src = StubBodySource()
    let f = BodyPrefetcher(store: store, source: src, textCapBytes: cap, sleep: { _ in })

    let r1 = await f.pass(mailboxes: ["me"], gate: gate, windowDays: 365)
    let kept1 = (try? store.bodyTextCount()) ?? 0
    let bytes1 = (try? store.prefetchedTextBytes()) ?? .max
    check(r1.evicted > 0 && bytes1 <= cap, "over the cap → oldest evicted, total ≤ cap (\(bytes1) B, \(kept1) kept, \(r1.evicted) evicted)")
    check(src.calls.count == 1, "evicted / older queued mail isn't fetched in the same pass (\(src.calls.map(\.count)))")
    check((try? store.bodyText(messageId: "q0")) != nil && (try? store.bodyText(messageId: "q29")) == nil,
          "the newest text is kept, the oldest isn't")
    check(store.textCapFloor(capBytes: cap) != nil, "a floor is persisted")

    src.reset()
    let r2 = await f.pass(mailboxes: ["me"], gate: gate, windowDays: 365)
    check(src.calls.isEmpty && r2.stored == 0 && r2.evicted == 0, "converged: the next pass fetches nothing")
    check((try? store.bodyTextCandidates(mailbox: "me", since: .distantPast, before: nil, limit: 200, capBytes: cap))?.isEmpty == true,
          "candidate query honours the floor")

    // New mail: fetched, the oldest kept row makes room, then quiet again.
    try? store.upsert(messages: (0..<4).map { msg("new\($0)", 0.1 + Double($0) * 0.01) })
    src.reset()
    let r3 = await f.pass(mailboxes: ["me"], gate: gate, windowDays: 365)
    check(r3.stored == 4 && ((try? store.prefetchedTextBytes()) ?? .max) <= cap, "newer mail is fetched and still fits (\(r3.stored) stored)")
    src.reset()
    _ = await f.pass(mailboxes: ["me"], gate: gate, windowDays: 365)
    check(src.calls.isEmpty, "and the pass after that is quiet")

    // Attachment pass: examined rows count too, and it converges (no messages here carry attachments).
    let att = CountingAttachmentSource()
    let af = AttachmentTextPrefetcher(store: store, source: att, textCapBytes: cap, sleep: { _ in })
    let agate = AttachmentTextGate(body: gate, device: AttachmentDeviceRules(allowDownload: true, allowCopyOut: true, allowPrint: true, approvedOpenIn: []))
    _ = await af.pass(mailboxes: ["me"], gate: agate, windowDays: 365)
    let a2 = await af.pass(mailboxes: ["me"], gate: agate, windowDays: 365)
    check(a2.examined == 0 && att.lists == 0 && ((try? store.prefetchedTextBytes()) ?? .max) <= cap,
          "attachment pass converges under the same cap (examined \(a2.examined), lists \(att.lists), \((try? store.prefetchedTextBytes()) ?? -1) B)")
    let attRows = (try? store.attachmentTextCount().rows) ?? -1
    check(attRows <= ((try? store.bodyTextCount()) ?? 0), "no attachment row outlives its body row")

    // Floor invalidation: a bigger cap, or the table emptied by resetHeaders.
    check(store.textCapFloor(capBytes: cap * 10) == nil, "raising the cap drops the floor")
    _ = try? store.enforceTextCap(capBytes: cap + 1)
    _ = try? store.enforceTextCap(capBytes: cap)
    try? store.resetHeaders()
    try? store.upsert(messages: (0..<30).map { msg("q\($0)", Double($0) + 1) })
    check(store.textCapFloor(capBytes: cap) == nil, "after resetHeaders the floor no longer holds")
    src.reset()
    let r5 = await f.pass(mailboxes: ["me"], gate: gate, windowDays: 365)
    check(r5.stored > 0, "so the window refills (\(r5.stored) stored)")
    check(MailStore.textCacheCapBytes >= 100 * 1024 * 1024, "default cap is large (existing prefetch behaviour unchanged)")
}

// MARK: - 2. Diagnostics log

@MainActor
func runDiagnosticsLogTests() {
    section("Platform 0.2 · diagnostics log: content-free, 0600, rotation, MetricKit whitelist, breadcrumb")
    let dir = FileManager.default.temporaryDirectory.appending(path: "cc-diag-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = DiagnosticsLog(dir: dir, maxBytes: 2048, keep: 3)
    let planted = ["Quarterly budget review for Anna", "anna@kunde.example", "/home/example/Library/Mail/x.emlx"]
    log.record("test", ["subject": planted[0], "address": planted[1], "path": planted[2], "build": "1.2.3"])
    var text = log.text()
    let lower = text.lowercased()
    check(!planted.contains { text.contains($0) } && !["budget", "anna", "kunde", "quarterly", "example"].contains { lower.contains($0) }
          && text.contains("redacted") && text.contains("1.2.3"), "subject / address / path never written (not even word by word); identifiers kept")
    for i in 0..<200 { log.record("tick", ["n": "\(i)"]) }
    let files = log.files
    let sizes = files.map { ((try? FileManager.default.attributesOfItem(atPath: $0.path)[.size]) as? Int) ?? .max }
    check(files.count <= 3 && sizes.allSatisfy { $0 <= 2048 }, "rotation keeps ≤ 3 files of ≤ maxBytes (\(sizes))")
    let modes = files.map { ((try? FileManager.default.attributesOfItem(atPath: $0.path)[.posixPermissions]) as? Int) ?? 0 }
    let dmode = ((try? FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions]) as? Int) ?? 0
    check(modes.allSatisfy { $0 == 0o600 } && dmode == 0o700, "files 0600 (also after rotation), directory 0700")

    // MetricKit JSON: only whitelisted fields survive.
    let payload: [String: Any] = [
        "timeStampBegin": "2026-11-27 10:00:00",
        "crashDiagnostics": [[
            "version": "1.0.0",
            "diagnosticMetaData": ["appVersion": "0.2", "appBuildVersion": "42", "osVersion": "macOS 15.2 (24C101)",
                                   "signal": 11, "exceptionType": 1, "exceptionCode": 0,
                                   "terminationReason": "Namespace SIGNAL " + planted[1],
                                   "objectiveCexceptionReason": ["composedMessage": planted[0]],
                                   "subject": planted[0], "virtualMemoryRegionInfo": planted[2]] as [String: Any],
            "callStackTree": ["callStackPerThread": true, "callStacks": [[
                "threadAttributed": true,
                "callStackRootFrames": [["binaryName": "niivo mail", "offsetIntoBinaryTextSegment": 1234,
                                         "subFrames": [["binaryName": planted[2], "offsetIntoBinaryTextSegment": 99]]] as [String: Any]],
            ] as [String: Any]]] as [String: Any],
        ] as [String: Any]],
        "hangDiagnostics": [["diagnosticMetaData": ["hangDuration": "3.5 sec", "note": planted[0]]]],
    ]
    let data = try! JSONSerialization.data(withJSONObject: payload)
    let d = DiagnosticsDigest.diagnostics(fromJSON: data)
    let crash = d.first { $0.kind == "crash" }?.fields ?? [:]
    let allowed = DiagnosticsDigest.metaKeys.union(["frames"])
    check(d.count == 2 && Set(crash.keys).isSubset(of: allowed) && crash["signal"] == "11" && crash["appBuildVersion"] == "42",
          "crash + hang digested; only whitelisted keys (\(crash.keys.sorted()))")
    check(crash["frames"] == "niivo_mail+1234,redacted+99", "top frames as binary+offset; a path-like binary name is redacted")
    let serial = d.map { "\($0.fields)" }.joined()
    check(!planted.contains { serial.contains($0) } && !serial.contains("kunde"), "no planted content survives the digest")
    let metrics = DiagnosticsDigest.metrics(fromJSON: try! JSONSerialization.data(withJSONObject:
        ["memoryMetrics": ["peakMemoryUsage": "312 MB", "comment": planted[1]], "meta": ["osVersion": "macOS 15.2", "path": planted[2]]]))
    check(metrics == ["peakMemoryUsage": "312_MB", "osVersion": "macOS_15.2"], "metric payload: whitelisted leaves only (\(metrics))")

    // Breadcrumb: async-signal-safe formatter, parser, next-launch fold.
    let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 96); defer { buf.deallocate() }
    let n = CrashBreadcrumb.format(signal: 11, time: 1_764_000_000, into: buf, capacity: 96)
    let line = String(decoding: UnsafeBufferPointer(start: buf, count: n), as: UTF8.self)
    check(line == "crash signal=11 t=1764000000\n", "signal breadcrumb line preformatted without allocation")
    let tiny = CrashBreadcrumb.format(signal: 6, time: 123, into: buf, capacity: 8)
    check(tiny <= 8, "formatter never writes past its buffer")
    check(CrashBreadcrumb.parse("exception name=NSRangeException t=5")?.fields["name"] == "NSRangeException"
          && CrashBreadcrumb.parse("exception name=" + planted[1] + " t=5")?.fields["name"] == "redacted"
          && CrashBreadcrumb.parse("random text") == nil, "breadcrumb parse: names only, junk dropped")
    try? (line + "garbage line\n").write(to: log.breadcrumbURL, atomically: true, encoding: .utf8)
    let folded = log.collectBreadcrumb()
    text = log.text()
    check(folded == 1 && text.contains("\"kind\":\"crash.signal\"") && text.contains("\"signal\":\"11\"")
          && ((try? Data(contentsOf: log.breadcrumbURL))?.isEmpty ?? false), "next launch folds the breadcrumb into the log and empties it")
}

// MARK: - 3. Notification sounds

@MainActor
func runNotificationSoundTests() {
    section("Platform 0.2 · notification sounds: per folder, VIP, generic contexts, settings decode")
    var s = MailNotificationSettings(enabled: true)
    check(s.sound == .standard && s.vipSound == nil && s.folderSounds.isEmpty, "defaults: system default sound")
    s.sound = .pop; s.vipSound = .hero; s.folderSounds = ["f-inbox": .glass, "f-quiet": MailNotificationSound.none]
    let cur = s
    func snd(_ f: String?, vip: Bool, _ c: MailNotificationSounds.Context = .single) -> MailNotificationSound {
        MailNotificationSounds.sound(settings: cur, folderId: f, fromVIP: vip, context: c)
    }
    check(snd("f-inbox", vip: true) == .hero && snd("f-inbox", vip: false) == .glass && snd("f-other", vip: false) == .pop,
          "VIP sound, then the folder's, then the default")
    check(snd("f-quiet", vip: false) == MailNotificationSound.none && MailNotificationSound.none.systemName == nil,
          "a folder can be silent (no sound on the notification)")
    check(snd("f-other", vip: true, .locked) == .pop && snd("f-other", vip: true, .restricted) == .pop
          && snd("f-inbox", vip: true, .restricted) == .glass, "locked / restricted: never the VIP sound, the folder's choice still applies")
    check(snd("f-quiet", vip: true, .locked) == MailNotificationSound.none && snd("f-quiet", vip: false, .restricted) == MailNotificationSound.none,
          "a silenced folder stays silent for locked / labelled mail too")
    check(MailNotificationSounds.summarySound(settings: cur, folderIds: ["f-quiet", "f-quiet"]) == MailNotificationSound.none
          && MailNotificationSounds.summarySound(settings: cur, folderIds: ["f-quiet", "f-inbox"]) == .pop,
          "summary: silent only when every item's folder is silenced, else the default")
    let enc = try! JSONEncoder().encode(s)
    check((try? JSONDecoder().decode(MailNotificationSettings.self, from: enc)) == s, "sound settings round-trip")
    let old = Data(#"{"enabled":true,"mailboxes":["me"]}"#.utf8)
    let o = try? JSONDecoder().decode(MailNotificationSettings.self, from: old)
    check(o?.sound == .standard && o?.folderSounds.isEmpty == true && o?.enabled == true, "settings stored before sounds still decode")
    let future = Data(#"{"enabled":true,"sound":"Klaxon","folderSounds":{"a":"Klaxon","b":"Ping"}}"#.utf8)
    let fu = try? JSONDecoder().decode(MailNotificationSettings.self, from: future)
    check(fu?.sound == .standard && fu?.folderSounds == ["b": .ping], "unknown sound names fall back instead of failing")
}

// MARK: - 4. Onboarding steps

@MainActor
func runOnboardingPlatformTests() {
    section("Platform 0.2 · onboarding: mailboxes, offline window, notifications steps")
    check(OnboardingStep.allCases == [.welcome, .mailboxes, .offline, .notifications, .ai, .localModels, .voice, .signatures, .done],
          "step order: the new steps follow Welcome")
    let legacy = Data(#"{"completed":["welcome","ai"],"skipped":["localModels"]}"#.utf8)
    let p = (try? JSONDecoder().decode(OnboardingProgress.self, from: legacy)) ?? OnboardingProgress()
    check(p.completed.contains(.ai) && OnboardingFlow(progress: p).step == .mailboxes,
          "progress saved before the new steps decodes and resumes at the first new one")
    let suite = "cc-onb-\(UUID().uuidString)"
    let ud = UserDefaults(suiteName: suite)!
    defer { ud.removePersistentDomain(forName: suite) }
    var finished = OnboardingFlow(progress: p); finished.finish()
    OnboardingStore.save(finished.progress, account: "acct-x", defaults: ud)
    check(!OnboardingStore.shouldAutoShow(account: "acct-x", defaults: ud), "a finished setup doesn't reopen because steps were added")
    var again = OnboardingFlow(progress: finished.progress, restart: true)
    var seen: [OnboardingStep] = [again.step]
    while again.step != .done { again.skip(); seen.append(again.step) }
    check(seen.contains(.mailboxes) && seen.contains(.offline) && seen.contains(.notifications) && again.progress.isFinished,
          "Run setup again walks the new steps and keeps the account finished")

    check(OfflineWindowOnboarding.options(maxDays: 90) == [.days(30), .days(90)], "offline window: presets capped by policy")
    check(OfflineWindowOnboarding.clamp(.years(2), maxDays: 90) == .days(90) && OfflineWindowOnboarding.clamp(.everything, maxDays: 365) == .days(365)
          && OfflineWindowOnboarding.clamp(.days(30), maxDays: 90) == .days(30), "a choice above the cap is clamped")
    check(OfflineWindowOnboarding.bodiesNote(allowOfflineBodies: false, allowOfflineBodiesForLabelled: true).contains("off this Mac"),
          "bodies note follows allowOfflineBodies")
    check(NotificationOnboarding.status(.denied, enabledInNiivo: true).action == .openSystemSettings
          && NotificationOnboarding.status(.notDetermined, enabledInNiivo: true).action == .ask
          && NotificationOnboarding.status(.notDetermined, enabledInNiivo: false).action == .none
          && NotificationOnboarding.status(.unavailable, enabledInNiivo: true).action == .none
          && NotificationOnboarding.status(.authorized, enabledInNiivo: true).text.contains("Focus"), "notification permission → step action")
    check(MailboxOnboarding.extra(["me", "team@x.example"]) == ["team@x.example"] && MailboxOnboarding.summary(["me"]).contains("Only"),
          "mailboxes step lists the extra mailboxes")
}

// MARK: - 5. Promise due times + working days

@MainActor
func runPromiseDueTimeTests() {
    section("Platform 0.2 · promise due times (DE/EN/FR/IT) and working-day due dates")
    var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
    let iso = ISO8601DateFormatter()
    let sent = iso.date(from: "2026-11-18T12:00:00Z")!   // Wednesday noon
    let fri = iso.date(from: "2026-11-20T12:00:00Z")!
    func at(_ s: String) -> Date { iso.date(from: s + ":00Z")! }
    func day(_ s: String) -> Date { iso.date(from: s + "T00:00:00Z")! }
    func R(_ s: String, _ from: Date? = nil, _ h: PromiseHolidayCalendar = NoPromiseHolidays()) -> PromiseDue? {
        PromiseDueTimes.resolve(s, sentAt: from ?? sent, calendar: utc, holidays: h)
    }
    let times: [(String, String)] = [
        ("I'll send it by 3pm.", "2026-11-18T15:00"), ("I'll send it tomorrow by 3:30 pm.", "2026-11-19T15:30"),
        ("I'll send it before 16:45.", "2026-11-18T16:45"),
        ("Ich schicke dir das bis 15 Uhr.", "2026-11-18T15:00"), ("Ich schicke es dir morgen bis 15.30 Uhr.", "2026-11-19T15:30"),
        ("Je vous envoie le devis avant 15h.", "2026-11-18T15:00"), ("Je vous l'envoie demain d'ici 15h30.", "2026-11-19T15:30"),
        ("Ti mando il contratto entro le 15.", "2026-11-18T15:00"), ("Te lo mando venerdì entro le ore 16:30.", "2026-11-20T16:30"),
    ]
    for (s, want) in times {
        let r = R(s)
        check(r?.at == at(want) && r?.day == utc.startOfDay(for: at(want)), "time of day → \(want) (\(r?.at.map { iso.string(from: $0) } ?? "nil"))")
    }
    check(R("I'll send it by 9am.")?.at == at("2026-11-19T09:00") && R("I'll send it by noon.")?.at == at("2026-11-19T12:00"),
          "a time already past at sending means the next day")
    check(R("bis 15.11.")?.at == nil && R("bis 15.11.")?.day == PromiseDates.resolve("bis 15.11.", sentAt: sent, calendar: utc),
          "'bis 15.11.' stays a date")
    check(R("entro 15 giorni")?.at == nil && R("entro 15 giorni")?.day == day("2026-12-03")
          && R("dans 15 jours")?.at == nil && R("dans 15 jours")?.day == day("2026-12-03"), "'entro / dans 15 …' stay day counts")
    check(R("I'll send it by 3") == nil && R("ich melde mich um 3") == nil, "a bare number is never a time")

    let wd: [String] = ["I'll reply in 3 working days.", "Ich melde mich innerhalb von 3 Arbeitstagen.",
                        "Je reviens vers vous dans 3 jours ouvrables.", "Ti rispondo entro 3 giorni lavorativi."]
    for s in wd { check(R(s)?.day == day("2026-11-23") && R(s)?.at == nil, "3 working days from Wednesday → Monday") }
    check(R("next business day", fri)?.day == day("2026-11-23") && R("nächster Werktag", fri)?.day == day("2026-11-23")
          && R("le prochain jour ouvrable", fri)?.day == day("2026-11-23") && R("il prossimo giorno lavorativo", fri)?.day == day("2026-11-23"),
          "next working day from Friday skips the weekend (EN/DE/FR/IT)")
    check(R("in 3 working days", nil, FixedPromiseHolidays([(2026, 11, 19)]))?.day == day("2026-11-24"), "holiday hook skips a holiday")
    check(R("in 2 business days by 3pm")?.at == at("2026-11-20T15:00"), "working days + time combine")

    let c = PromiseExtractor.extract("Hi Anna, I'll send you the offer by 3pm.", isHTML: false, kind: .promised, sentAt: sent, calendar: utc)
    check(c.first?.dueAt == at("2026-11-18T15:00") && c.first?.due == day("2026-11-18"), "extractor carries the time; due stays the start of the day")
    let a = PromiseExtractor.extract("Könnten Sie mir die Offerte bis 15 Uhr schicken?", isHTML: false, kind: .asked, sentAt: sent, calendar: utc)
    check(a.first?.kind == .asked && a.first?.dueAt == at("2026-11-18T15:00"), "a request with only a time counts as having a deadline")
    var p = Promise(id: "x", kind: .promised, conversationId: "c", sourceMessageId: "m", mailbox: "me", text: "t",
                    due: day("2026-11-18"), createdAt: sent, dueAt: at("2026-11-18T15:00"))
    check(!p.isOverdue(now: at("2026-11-18T14:59"), calendar: utc) && p.isOverdue(now: at("2026-11-18T15:00"), calendar: utc),
          "with a time, overdue from that time")
    check(PromiseDisplay.dueShort(p, now: at("2026-11-18T13:00"), calendar: utc) == "by 15:00", "display: 'by 15:00' today")
    check(PromiseDisplay.dueShort(p, now: at("2026-11-18T15:01"), calendar: utc) == "overdue", "display: 'overdue' right after a timed deadline")
    p.dueAt = nil
    check(!p.isOverdue(now: at("2026-11-18T23:00"), calendar: utc), "without a time, the whole day")
    let legacy = try? JSONDecoder().decode(Promise.self, from: JSONEncoder().encode(p))
    check(legacy?.dueAt == nil && legacy?.due == p.due, "stored promises without dueAt still decode")
}

// MARK: - 6. Promises → To Do

final class StubTodo: TodoService, @unchecked Sendable {
    private let lock = NSLock()
    private var _created: [TodoDraft] = []
    private var _updates: [(String, TodoPatch)] = []
    private var _deleted: [String] = []
    private var _missing: Set<String> = []
    var created: [TodoDraft] { lock.withLock { _created } }
    var updates: [(String, TodoPatch)] { lock.withLock { _updates } }
    var deleted: [String] { lock.withLock { _deleted } }
    func markMissing(_ id: String) { lock.withLock { _ = _missing.insert(id) } }
    func lists() async throws -> [TodoList] {
        [TodoList(id: "l-home", displayName: "Home", kind: .none), TodoList(id: "l-tasks", displayName: "Tasks", kind: .defaultList)]
    }
    func tasks(listId: String) async throws -> [TodoTask] { [] }
    func create(listId: String, _ d: TodoDraft) async throws -> TodoTask {
        try? await Task.sleep(for: .milliseconds(20))
        return lock.withLock { _created.append(d); return TodoTask(id: "task-\(_created.count)", listId: listId, title: d.title) }
    }
    func update(listId: String, taskId: String, _ p: TodoPatch) async throws -> TodoTask {
        try lock.withLock {
            if _missing.contains(taskId) { throw MailServiceError.notFound }
            _updates.append((taskId, p)); return TodoTask(id: taskId, listId: listId, title: p.title ?? "")
        }
    }
    func delete(listId: String, taskId: String) async throws { lock.withLock { _deleted.append(taskId) } }
}

@MainActor
func runPromiseTodoSyncTests() async {
    section("Platform 0.2 · promises → Microsoft To Do: idempotent, single-flight, completes, 404, label-aware titles")
    var utc = Calendar(identifier: .gregorian); utc.timeZone = TimeZone(identifier: "UTC")!
    let sent = ISO8601DateFormatter().date(from: "2026-11-18T12:00:00Z")!
    let L = FixtureCalendarService.labels
    let eng = CachedLabelPolicyEngine(labels: L, synced: true)
    let gate = AIGatePolicy(engine: eng, cloudAccess: .followLabels, onDeviceAccess: .followLabels)
    let store = try! MailStore(url: nil, key: SymmetricKey(size: .bits256), persistPolicy: { m, mb in MailContentPolicy.policy(for: m, mailbox: mb, engine: eng) })
    try? store.replace(folders: [MailFolder(id: "inbox", displayName: "inbox", wellKnown: .inbox), MailFolder(id: "sent", displayName: "sent", wellKnown: .sentitems)], mailbox: "me")
    let me = EmailAddress(name: "Owner", address: "owner@niivo-test.example")
    let peer = EmailAddress(name: "Peer", address: "peer@kunde.example")
    let flag = PromiseGateFlag()
    let utcCal = utc
    let ledger = store.enablePromises(.init(account: "acct-T", owners: [me.address],
        exposure: { m, mb in flag.tight ? .metadata : gate.exposure(m, mailbox: mb, tier: .onDevice) },
        persistText: { m, mb in MailContentPolicy.policy(for: m, mailbox: mb, engine: eng).allowOfflineDetails }, calendar: utcCal))
    func mine(_ cid: String, _ i: Int, _ text: String, hours: Double = 0, attach: Bool = false) -> MailMessage {
        MailMessage(id: "\(cid)-\(i)", folderId: "sent", conversationId: cid, subject: "Projekt \(cid)", from: me, toRecipients: [peer],
                    received: sent.addingTimeInterval(hours * 3_600), preview: text, hasAttachments: attach)
    }
    try? store.upsert(messages: [mine("t1", 0, "I'll send you the revised offer by Friday."),
                                 mine("t2", 0, "Ich schicke dir bis Freitag die Unterlagen."),
                                 mine("t3", 0, "Je vous enverrai le devis vendredi."),
                                 mine("t4", 0, "Ti mando entro lunedì il contratto."),
                                 mine("t5", 0, "Let me check the figures.")])
    ledger.refresh(now: sent.addingTimeInterval(3_600))
    check(ledger.open(now: sent).count == 5 && ledger.promises(conversationId: "t5").first?.certain == false,
          "five open promises, one uncertain (\(ledger.open(now: sent).count))")
    let todo = StubTodo()
    let sync = PromiseTodoSync(store: store, service: todo, source: { p in
        guard let m = (try? store.message(id: p.sourceMessageId, includeBody: false)) ?? nil else { return nil }
        return (m, MailContentPolicy.policy(for: m, mailbox: p.mailbox, engine: eng))
    })
    async let a = sync.sync(ledger)
    async let b = sync.sync(ledger)
    let (ra, rb) = await (a, b)
    check(todo.created.count == 4 && (ra.busy != rb.busy), "two overlapping syncs → one runs, four tasks created once (\(todo.created.count))")
    check(sync.mapping().listId == "l-tasks" && sync.mapping().entries.count == 4, "default Tasks list; task ids stored per promise")
    check(ledger.promises(conversationId: "t5").first.map { sync.mapping().entries[$0.id] == nil } == true,
          "an uncertain promise isn't pushed to To Do")
    _ = await sync.sync(ledger)
    check(todo.created.count == 4, "second pass creates nothing (idempotent)")
    let titles = todo.created.map(\.title).joined(separator: "|")
    check(Set(todo.created.map(\.title)) == ["Projekt t1", "Projekt t2", "Projekt t3", "Projekt t4"],
          "task titles are the subjects (subject rule), never the promise phrase")
    check(!titles.contains("kunde") && !titles.contains("Peer") && todo.created.allSatisfy { $0.linked.first?.externalId?.hasPrefix("t") == true },
          "no counterpart in a task; the link carries the message id")

    let map = sync.mapping()
    func task(_ cid: String) -> String? { ledger.promises(conversationId: cid).first.flatMap { map.entries[$0.id]?.taskId } }
    let t1Task = task("t1"), t2Task = task("t2"), t3Task = task("t3"), t4Task = task("t4")
    // Auto-complete: a later send with an attachment closes t1 → its task completes.
    try? store.upsert(messages: [mine("t1", 1, "Here it is.", hours: 2, attach: true)])
    ledger.refresh(now: sent.addingTimeInterval(3 * 3_600))
    _ = await sync.sync(ledger)
    check(t1Task != nil && todo.updates.contains { $0.0 == t1Task && $0.1.status == .completed }, "auto-completed promise → task completed")
    // Dismissed → task deleted.
    if let t2 = ledger.promises(conversationId: "t2").first { ledger.dismiss(t2.id) }
    _ = await sync.sync(ledger)
    check(t2Task != nil && todo.deleted == [t2Task!], "dismissed promise → its task deleted")
    // 404: deleted in To Do → never touched or re-created.
    let t3 = ledger.promises(conversationId: "t3").first
    if let t3Task { todo.markMissing(t3Task) }
    if let t3 { ledger.markDone(t3.id) }
    _ = await sync.sync(ledger)
    if let t3 { ledger.reopen(t3.id) }
    let before = (todo.created.count, todo.updates.count)
    _ = await sync.sync(ledger)
    check(t3.flatMap { sync.mapping().entries[$0.id]?.gone } == true && todo.created.count == before.0 && todo.updates.count == before.1,
          "404 → marked gone, not re-created or retried")
    // Gate tightens: the open row leaves the ledger → its task title becomes generic, once.
    flag.tight = true; ledger.policyChanged(); ledger.refresh(now: sent.addingTimeInterval(4 * 3_600))
    _ = await sync.sync(ledger)
    check(t4Task != nil && todo.updates.contains { $0.0 == t4Task && $0.1.title == PromiseTodoSync.genericTitle },
          "source no longer readable → title replaced with the generic one")
    let n = todo.updates.count
    _ = await sync.sync(ledger)
    check(todo.updates.count == n, "…only once")

    // Title rules.
    let p = Promise(id: "z", kind: .promised, conversationId: "z", sourceMessageId: "z-0", mailbox: "me", text: "Send the offer",
                    due: nil, createdAt: sent)
    let plain = mine("z", 0, "x")
    var labelled = plain; labelled.labelId = L[1].id
    var priv = plain; priv.isPrivate = true
    func pol(_ m: MailMessage) -> ContentPolicy { MailContentPolicy.policy(for: m, mailbox: "me", engine: eng) }
    for m in [plain, labelled, priv] {
        check(PromiseTodoSync.title(for: p, message: m, policy: pol(m)) == TodoFromMail.title(subject: m.subject, policy: pol(m))
              && PromiseTodoSync.title(for: p, message: m, policy: pol(m)) != "Send the offer",
              "title = TodoFromMail subject rule, never the phrase (\(m.labelId == nil ? (m.isPrivate ? "private" : "unlabelled") : "labelled"))")
    }
    check(PromiseTodoSync.title(for: p, message: nil, policy: nil) == PromiseTodoSync.genericTitle, "source gone → generic")
    // Off → on (a new syncer on the same store, as the app does): nothing is duplicated.
    let createdBefore = todo.created.count
    flag.tight = false; ledger.policyChanged(); ledger.refresh(now: sent.addingTimeInterval(5 * 3_600))
    let again = PromiseTodoSync(store: store, service: todo, source: { _ in nil })
    _ = await again.sync(ledger)
    check(todo.created.count == createdBefore, "off/on cycle creates no duplicate tasks (\(todo.created.count - createdBefore) new)")
    // Cancelled pass: nothing requested, nothing written.
    let fresh = try! MailStore(url: nil, key: SymmetricKey(size: .bits256))
    let cancelledSync = PromiseTodoSync(store: fresh, service: todo, source: { _ in nil })
    let t = Task.detached { await cancelledSync.sync(ledger) }
    t.cancel()
    _ = await t.value
    check(cancelledSync.mapping().entries.isEmpty, "a cancelled pass writes no mapping")
    sync.forget()
    check(sync.mapping().entries.isEmpty, "forget() clears the mapping")
}

// MARK: - 7. High contrast palette

@MainActor
func runContrastPaletteTests() {
    section("Platform 0.2 · Increase Contrast palette: text, separators, accent")
    check(abs(NiivoPalette.contrast(0x000000, 0xFFFFFF) - 21) < 0.01, "WCAG ratio: black on white = 21:1")
    for t in NiivoPalette.targets {
        for dark in [false, true] {
            let hc = NiivoPalette.worstContrast(t.token, dark: dark, highContrast: true)
            let normal = NiivoPalette.worstContrast(t.token, dark: dark, highContrast: false)
            check(hc >= t.min && hc >= normal,
                  "\(t.name) \(dark ? "dark" : "light"): \(String(format: "%.2f", hc)):1 ≥ \(t.min) and ≥ normal \(String(format: "%.2f", normal))")
        }
    }
}
