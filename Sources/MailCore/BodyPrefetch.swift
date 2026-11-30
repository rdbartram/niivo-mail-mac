import Foundation
import CalendarCore

// MARK: - Background body prefetch (PREFETCH-HOOK)
//
// Fetches the plain-text body of every cached message inside the window that has none stored yet, newest first,
// 20 per Graph `$batch`, one batch at a time, so on-device search / embeddings / Related can read more than the
// 255-char preview. Queue state is just "has a `body_text` row" (MailStore+BodyText.swift): nothing else is persisted,
// so a pass can stop anywhere (lock, sign-out, throttling, offline) and the next one resumes.

/// Who may have a body prefetched. Same rule as the existing sent-mail readers (signature import / voice learning,
/// AIVoiceLearnViews.swift): `allowOfflineBodies`, then `!isPrivate && !isDraft && allowOfflineDetails &&
/// !redactDetails && !bodyIsProtected`. Plus `allowOfflineBodiesForLabelled` for any labelled item (fail closed:
/// every non-empty label id counts as labelled — there is no "public label" notion in the label engine).
public struct BodyPrefetchGate: Sendable, Equatable {
    public var allowOfflineBodies: Bool
    public var allowOfflineBodiesForLabelled: Bool
    public init(allowOfflineBodies: Bool, allowOfflineBodiesForLabelled: Bool) {
        self.allowOfflineBodies = allowOfflineBodies; self.allowOfflineBodiesForLabelled = allowOfflineBodiesForLabelled
    }
    public static let off = BodyPrefetchGate(allowOfflineBodies: false, allowOfflineBodiesForLabelled: false)

    public func allows(_ m: MailMessage, policy p: ContentPolicy) -> Bool {
        guard allowOfflineBodies else { return false }
        guard !m.isPrivate, !m.isDraft, p.allowOfflineDetails, !p.redactDetails, !p.bodyIsProtected else { return false }
        if let l = m.labelId, !l.isEmpty, !allowOfflineBodiesForLabelled { return false }
        return true
    }
}

/// One fetched body as Graph returned it, with the label + private flag read from the same response (delta only
/// carries the label, so the cached header can be wrong about "private").
public struct FetchedBodyText: Sendable, Equatable {
    public var text: String
    /// False when Graph ignored `Prefer: outlook.body-content-type="text"` (then nothing is stored).
    public var isText: Bool
    public var labelId: String?
    public var isPrivate: Bool
    public init(text: String, isText: Bool, labelId: String?, isPrivate: Bool) {
        self.text = text; self.isText = isText; self.labelId = labelId; self.isPrivate = isPrivate
    }
}

public struct BodyTextBatch: Sendable, Equatable {
    public var bodies: [String: FetchedBodyText] = [:]
    /// Ids Graph throttled inside the batch (left queued).
    public var throttled: [String] = []
    /// Longest `Retry-After` among throttled sub-requests.
    public var retryAfter: TimeInterval?
    /// 404 / 403: never asked again this session.
    public var gone: [String] = []
    public init(bodies: [String: FetchedBodyText] = [:], throttled: [String] = [], retryAfter: TimeInterval? = nil, gone: [String] = []) {
        self.bodies = bodies; self.throttled = throttled; self.retryAfter = retryAfter; self.gone = gone
    }
}

/// Backend for the prefetcher. Only `GraphMailService` conforms (fixtures never prefetch).
public protocol BodyTextSource: Sendable {
    /// Up to `BodyPrefetcher.batchSize` ids of one mailbox.
    func bodyTexts(ids: [String], mailbox: String) async throws -> BodyTextBatch
}

public final class BodyPrefetcher: @unchecked Sendable {
    public static let batchSize = 20
    /// Pause between batches (one batch in flight at a time).
    public static let pause: TimeInterval = 2
    /// Background fetching yields to the reader: no batch starts within this many seconds of a mail being opened
    /// (Graph allows ~4 concurrent requests per mailbox; a $batch of 20 would queue or throttle the reader's fetch).
    public static let readerQuiet: TimeInterval = 8

    public struct Pass: Sendable, Equatable {
        public var stored = 0, batches = 0, skipped = 0
        public var waited: [TimeInterval] = []
        public var stoppedEarly = false
        /// PLATFORM02-HOOK: rows evicted by the store-wide text cap during this pass.
        public var evicted = 0
    }

    let store: MailStore
    /// PLATFORM02-HOOK: store-wide budget for body + attachment text (MailStore+TextCap.swift).
    let textCapBytes: Int
    let source: BodyTextSource
    let sleep: @Sendable (TimeInterval) async -> Void
    private let lock = NSLock()
    /// Ids refused after fetch (private / labelled per the response, gone, not text): memory only, per session.
    private var refused: Set<String> = []

    public init(store: MailStore, source: BodyTextSource, textCapBytes: Int = MailStore.textCacheCapBytes,
                sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .milliseconds(Int($0 * 1000))) }) {
        self.store = store; self.source = source; self.textCapBytes = textCapBytes; self.sleep = sleep
    }

    /// One pass over `mailboxes`. Stops on cancellation, a thrown error (offline / throttled / forbidden) or a
    /// mailbox the sync reports throttled. `gate` is read by the caller from the current trust policy each pass.
    @discardableResult
    public func pass(mailboxes: [String], gate: BodyPrefetchGate, windowDays: Int, throttledUntil: [String: Date] = [:],
                     maxBatches: Int = .max, now: Date = Date()) async -> Pass {
        var r = Pass()
        guard gate.allowOfflineBodies else { return r }
        let since = now.addingTimeInterval(-Double(max(windowDays, 0)) * 86_400)
        for mb in mailboxes {
            var cursor: (received: Int64, rid: Int64)?
            var queue: [MailMessage] = []
            while true {
                if Task.isCancelled || r.batches >= maxBatches { r.stoppedEarly = true; return r }
                if let t = throttledUntil[mb], t > now { break }
                while queue.count < Self.batchSize {
                    guard let page = try? store.bodyTextCandidates(mailbox: mb, since: since, before: cursor, limit: 200,
                                                                   capBytes: textCapBytes),
                          let last = page.last else { break }
                    cursor = (last.received, last.rid)
                    let known = lock.withLock { refused }
                    for c in page {
                        if !known.contains(c.message.id), gate.allows(c.message, policy: store.cachePolicy(for: c.message)) {
                            queue.append(c.message)
                        } else { r.skipped += 1 }
                    }
                }
                if queue.isEmpty { break }
                var waits = 0
                while !ForegroundMailActivity.isQuiet(for: Self.readerQuiet), waits < 300, !Task.isCancelled { waits += 1; await sleep(1) }
                let chunk = Array(queue.prefix(Self.batchSize)); queue.removeFirst(chunk.count)
                let res: BodyTextBatch
                do { res = try await source.bodyTexts(ids: chunk.map(\.id), mailbox: mb) }
                catch { r.stoppedEarly = true; return r }
                r.batches += 1
                if Task.isCancelled { r.stoppedEarly = true; return r }   // locked / signed out meanwhile: write nothing
                for h in chunk {
                    guard let f = res.bodies[h.id] else { continue }
                    // Re-gate on the response: its label / private flag are authoritative.
                    var m = h; m.labelId = f.labelId; m.isPrivate = f.isPrivate
                    if m.isPrivate != h.isPrivate || m.labelId != h.labelId {
                        try? store.upsert(message: m)   // correct the header (delta can't see "private")
                    }
                    if f.isText, gate.allows(m, policy: store.cachePolicy(for: m)),
                       (try? store.putBodyText(messageId: h.id, text: f.text)) == true {
                        r.stored += 1
                    } else { lock.withLock { _ = refused.insert(h.id) }; r.skipped += 1 }
                }
                if !res.gone.isEmpty { lock.withLock { refused.formUnion(res.gone) } }
                // PLATFORM02-HOOK: keep under the text cap; queued mail at/below the new floor is dropped (not fetched).
                if let cap = try? store.enforceTextCap(capBytes: textCapBytes), cap.evicted > 0 {
                    r.evicted += cap.evicted
                    if let f = cap.floor { queue.removeAll { Int64($0.received.timeIntervalSince1970) <= f } }
                }
                if let w = res.retryAfter, !res.throttled.isEmpty {
                    r.waited.append(w); await sleep(w)   // throttled ids stay queued for the next pass
                } else { await sleep(Self.pause) }
            }
        }
        return r
    }
}

/// When the user last opened mail that needed the network (reader body fetch). Background fetchers wait for quiet.
public enum ForegroundMailActivity {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last = Date.distantPast
    public static func touch() { lock.withLock { last = Date() } }
    public static func isQuiet(for seconds: TimeInterval) -> Bool { lock.withLock { Date().timeIntervalSince(last) >= seconds } }
}
