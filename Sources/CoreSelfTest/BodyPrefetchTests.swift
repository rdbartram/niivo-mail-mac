import Foundation
import CryptoKit
import CalendarCore
import MailCore

/// Stub prefetch backend: records each batch, can throttle ids once, and can report an id as private.
final class StubBodySource: BodyTextSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var throttleOnce: Set<String> = []
    var privateIds: Set<String> = []
    var big: Set<String> = []
    var calls: [[String]] { lock.withLock { _calls } }
    func reset() { lock.withLock { _calls = [] } }
    func bodyTexts(ids: [String], mailbox: String) async throws -> BodyTextBatch {
        lock.withLock {
            _calls.append(ids)
            var out = BodyTextBatch()
            for id in ids {
                if throttleOnce.remove(id) != nil { out.throttled.append(id); out.retryAfter = 7; continue }
                let text = big.contains(id) ? String(repeating: "ä", count: 40_000) : "full text of \(id) about the quarterly budget"
                out.bodies[id] = FetchedBodyText(text: text, isText: true, labelId: nil, isPrivate: privateIds.contains(id))
            }
            return out
        }
    }
}

@MainActor
func runBodyPrefetchTests() async {
    section("Body prefetch: gates, batching, Retry-After, resume, embedding re-queue")
    let general = SensitivityLabel(id: "a1f0c4e2-0000-4000-8000-0000000000b1", name: "General", priority: 1)
    let enc = SensitivityLabel(id: "a1f0c4e2-0000-4000-8000-0000000000b2", name: "Confidential", priority: 3, hasProtection: true)
    let eng = CachedLabelPolicyEngine(); eng.update(labels: [general, enc], synced: true)
    let now = Date()
    func mk() throws -> MailStore {
        let s = try MailStore(url: nil, key: SymmetricKey(size: .bits256),
                              persistPolicy: { m, mb in MailContentPolicy.policy(for: m, mailbox: mb, engine: eng) })
        try s.upsert(folder: MailFolder(id: "inbox", displayName: "Inbox", wellKnown: .inbox, mailbox: "me"))
        func msg(_ id: String, _ h: Double, label: String? = nil, priv: Bool = false, draft: Bool = false) -> MailMessage {
            MailMessage(id: id, folderId: "inbox", conversationId: "c-\(id)", subject: "Subject \(id)", from: nil,
                        received: now.addingTimeInterval(-h * 3600), preview: "preview \(id)", isDraft: draft,
                        labelId: label, isPrivate: priv)
        }
        var ms = (0..<45).map { msg("p\($0)", Double($0) + 1) }
        ms += [msg("priv", 0.5, priv: true), msg("lab", 0.6, label: general.id), msg("enc", 0.7, label: enc.id),
               msg("draft", 0.8, draft: true), msg("dp", 0.9), msg("old", 400 * 24)]
        try s.upsert(messages: ms)
        return s
    }
    let byod = BodyPrefetchGate(allowOfflineBodies: true, allowOfflineBodiesForLabelled: false)
    let managed = BodyPrefetchGate(allowOfflineBodies: true, allowOfflineBodiesForLabelled: true)
    do {
        let store = try mk()
        let sem = store.enableSemanticIndex(embedder: nil, windowDays: 90, policy: nil)
        _ = try sem.catchUp(maxItems: 1_000)
        let vecsBefore = sem.vectorRowCount
        check(sem.pendingCount == 0, "semantic queue drained before prefetch")
        let src = StubBodySource(); src.throttleOnce = ["p0"]; src.privateIds = ["dp"]; src.big = ["p2"]
        let waits = WaitLog()
        let f = BodyPrefetcher(store: store, source: src, sleep: { waits.add($0) })

        let off = await f.pass(mailboxes: ["me"], gate: .off, windowDays: 365)
        check(src.calls.isEmpty && off.stored == 0, "allowOfflineBodies off → nothing fetched")
        let noBodies = await f.pass(mailboxes: ["me"], gate: BodyPrefetchGate(allowOfflineBodies: false, allowOfflineBodiesForLabelled: true), windowDays: 365)
        check(src.calls.isEmpty && noBodies.stored == 0, "labelled flag alone doesn't open the gate")

        let r1 = await f.pass(mailboxes: ["me"], gate: byod, windowDays: 365)
        let fetched = Set(src.calls.flatMap { $0 })
        check(src.calls.map(\.count) == [20, 20, 6], "batches of 20, one at a time (\(src.calls.map(\.count)))")
        check(src.calls.first?.first == "dp" && src.calls.first?.dropFirst().first == "p0", "newest first (\(src.calls.first?.prefix(3) ?? []))")
        check(fetched.isDisjoint(with: ["priv", "lab", "enc", "draft", "old"]),
              "private, labelled-on-BYOD, protected, drafts and out-of-window mail never fetched")
        check(r1.stored == 44, "44 stored (p0 throttled, dp private per the response) (\(r1.stored))")
        check(try store.bodyText(messageId: "dp") == nil && (try store.message(id: "dp", includeBody: false))?.isPrivate == true,
              "private flag from the response: text discarded, header corrected")
        check(r1.waited.contains(7) && waits.values.contains(7), "Retry-After from the batch honoured (\(r1.waited))")
        check((try store.bodyText(messageId: "p2"))?.utf8.count ?? .max <= MailStore.bodyTextMaxBytes, "stored text capped at 32 KB")
        check(try store.message(id: "p1")?.body == nil && (try store.bodyText(messageId: "p1"))?.contains("quarterly") == true,
              "reader body untouched; text lives in its own table")
        check(sem.pendingCount == 45, "each new body re-queues its row for embedding (44 bodies + the corrected private header) (\(sem.pendingCount))")
        check(sem.vectorRowCount == vecsBefore, "re-queue keeps the current vector (no gap in semantic search)")
        if let m = try store.message(id: "p1", includeBody: false) {
            check(sem.indexText(of: m).contains("quarterly"), "indexText exposes the prefetched body to the embedder")
        }

        src.reset()
        let r2 = await f.pass(mailboxes: ["me"], gate: byod, windowDays: 365)
        check(src.calls == [["p0"]] && r2.stored == 1, "resume: only the throttled message is asked again (\(src.calls))")
        src.reset()
        _ = await f.pass(mailboxes: ["me"], gate: byod, windowDays: 365)
        check(src.calls.isEmpty, "nothing left to fetch once every eligible message has text")
        _ = await f.pass(mailboxes: ["me"], gate: managed, windowDays: 365)
        check(src.calls == [["lab"]], "managed (labelled allowed): unencrypted labelled fetched, encrypted still not (\(src.calls))")
        src.reset()
        _ = await f.pass(mailboxes: ["me"], gate: managed, windowDays: 365, throttledUntil: ["me": now.addingTimeInterval(60)])
        check(src.calls.isEmpty, "mailbox throttled by sync → pass skips it")

        // Keyword index: a word only in the prefetched body is searchable right after it lands; gone when the label tightens.
        check(((try? store.search("zwischenablagefehler ")) ?? []).isEmpty, "keyword: body-only word not found before its text lands")
        check(try store.putBodyText(messageId: "p5", text: "Hallo, der Zwischenablagefehler tritt seit Montag auf."),
              "keyword: body text stored")
        check(((try? store.search("zwischenablagefehler ")) ?? []).map(\.id) == ["p5"], "keyword: prefetched body terms are indexed (BM25)")
        if var m = try store.message(id: "p5", includeBody: false) { m.labelId = enc.id; try store.upsert(message: m) }
        check(((try? store.search("zwischenablagefehler ")) ?? []).isEmpty, "keyword: protected label → body terms leave the index")

        // Label tightened / wipe paths.
        if var m = try store.message(id: "p4", includeBody: false) { m.labelId = enc.id; try store.upsert(message: m) }
        check(try store.bodyText(messageId: "p4") == nil, "label now protected → stored text dropped")
        check(!(try store.putBodyText(messageId: "p4", text: "x")), "putBodyText refuses a protected header")
        check(!(try store.putBodyText(messageId: "nope", text: "x")), "putBodyText refuses without a header (late batch after wipe)")
        try store.deleteMessages(ids: ["p3"])
        check(try store.bodyText(messageId: "p3") == nil, "deleteMessages drops the text")
        let before = try store.bodyTextCount()
        _ = try store.prune(mailbox: "me", before: now.addingTimeInterval(-20 * 3600))
        check(try store.bodyTextCount() < before, "prune (window shrink) drops texts with their headers")
        try store.resetHeaders()
        check(try store.bodyTextCount() == 0, "resetHeaders empties the text table")
    } catch { check(false, "body prefetch threw \(error)") }
    do {
        let store = try mk()
        _ = await BodyPrefetcher(store: store, source: StubBodySource(), sleep: { _ in }).pass(mailboxes: ["me"], gate: byod, windowDays: 365)
        check(try store.bodyTextCount() > 0, "texts stored before wipe")
        try store.wipe()
        check(try store.bodyTextCount() == 0, "wipe (sign-out) empties the text table")
    } catch { check(false, "body prefetch wipe threw \(error)") }

    // Graph $batch shape and parsing through the real service.
    let cfg = URLSessionConfiguration.ephemeral
    cfg.protocolClasses = [GraphStub.self]
    let seen = SeenBody()
    GraphStub.handler = { req in
        var data = req.httpBody ?? Data()
        if data.isEmpty, let st = req.httpBodyStream {
            st.open(); defer { st.close() }
            var buf = [UInt8](repeating: 0, count: 65_536)
            while st.hasBytesAvailable { let n = st.read(&buf, maxLength: buf.count); if n <= 0 { break }; data.append(buf, count: n) }
        }
        seen.set(String(data: data, encoding: .utf8) ?? "")
        return (200, """
        {"responses":[
          {"id":"0","status":200,"body":{"id":"m0","uniqueBody":{"contentType":"text","content":"plain zero"},
            "singleValueExtendedProperties":[{"id":"Integer 0x36","value":"2"}]}},
          {"id":"1","status":429,"headers":{"Retry-After":"5"},"body":{"error":{"code":"TooManyRequests"}}},
          {"id":"2","status":404,"body":{"error":{"code":"ErrorItemNotFound"}}},
          {"id":"3","status":200,"body":{"id":"m3","uniqueBody":{"contentType":"html","content":"<p>x</p>"}}}
        ]}
        """)
    }
    let svc = GraphMailService(token: { "t" }, session: URLSession(configuration: cfg), labelScope: .none)
    do {
        let b = try await svc.bodyTexts(ids: ["m0", "m1", "m2", "m3"], mailbox: "shared@contoso.example")
        let reqs = ((try? JSONSerialization.jsonObject(with: Data(seen.value.utf8))) as? [String: Any])?["requests"] as? [[String: Any]] ?? []
        let r0 = reqs.first ?? [:]
        check(reqs.count == 4 && (r0["url"] as? String)?.hasPrefix("/users/shared@contoso.example/messages/m0?") == true
              && (r0["headers"] as? [String: String])?["Prefer"] == #"outlook.body-content-type="text""#,
              "sub-requests carry the text Prefer header and the shared-mailbox path (\(r0["url"] ?? "-"))")
        check(b.bodies["m0"]?.text == "plain zero" && b.bodies["m0"]?.isPrivate == true, "200: text + private flag from the response")
        check(b.throttled == ["m1"] && b.retryAfter == 5, "per-item 429 + Retry-After header surfaced (\(b.retryAfter ?? -1))")
        check(b.gone == ["m2"], "404 → gone")
        check(b.bodies["m3"]?.isText == false, "HTML returned despite Prefer → flagged, not stored")
    } catch { check(false, "graph bodyTexts threw \(error)") }
    GraphStub.handler = nil
}

final class WaitLog: @unchecked Sendable {
    private let lock = NSLock(); private var all: [TimeInterval] = []
    func add(_ t: TimeInterval) { lock.withLock { all.append(t) } }
    var values: [TimeInterval] { lock.withLock { all } }
}

final class SeenBody: @unchecked Sendable {
    private let lock = NSLock(); private var v = ""
    func set(_ s: String) { lock.withLock { v = s } }
    var value: String { lock.withLock { v } }
}
