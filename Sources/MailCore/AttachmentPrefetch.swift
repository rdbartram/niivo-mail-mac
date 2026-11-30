import Foundation
import CalendarCore

// MARK: - Background attachment text (ATTACH-TEXT)
//
// Runs after the body prefetch (BodyPrefetch.swift), over messages whose plain-text body is already stored (so the
// label / private flag were checked against the server). For each one with attachments: list them (20 per `$batch`),
// download the supported, non-inline files under `AttachmentTextExtractor.maxFileBytes` one at a time, extract text in
// memory, store the joined text. Every examined message gets a row (empty when nothing was extractable), so the
// queue converges. Gate = the body prefetch gate AND the attachment preview right (`AttachmentRights.check(.preview…)`,
// which covers device download policy and the label's EXTRACT right).

public struct AttachmentTextGate: Sendable, Equatable {
    public var body: BodyPrefetchGate
    public var device: AttachmentDeviceRules
    public init(body: BodyPrefetchGate, device: AttachmentDeviceRules) { self.body = body; self.device = device }

    public func allows(_ m: MailMessage, policy p: ContentPolicy) -> Bool {
        body.allows(m, policy: p) && AttachmentRights.check(.preview, policy: p, device: device) == nil
    }
}

public struct AttachmentListBatch: Sendable, Equatable {
    public var lists: [String: [AttachmentInfo]] = [:]
    public var throttled: [String] = []
    public var retryAfter: TimeInterval?
    public var gone: [String] = []
    /// EXTRAS02: messages whose listing also held non-file attachments (dropped above): list not persisted.
    public var partial: Set<String> = []
    public init(lists: [String: [AttachmentInfo]] = [:], throttled: [String] = [], retryAfter: TimeInterval? = nil, gone: [String] = []) {
        self.lists = lists; self.throttled = throttled; self.retryAfter = retryAfter; self.gone = gone
    }
}

/// Backend for the attachment pass. Only `GraphMailService` conforms in the app; tests bring a fake.
public protocol AttachmentTextSource: Sendable {
    /// File-attachment metadata of up to `BodyPrefetcher.batchSize` messages of one mailbox.
    func attachmentLists(ids: [String], mailbox: String) async throws -> AttachmentListBatch
    func attachmentBytes(messageId: String, attachmentId: String, mailbox: String) async throws -> Data
}

public final class AttachmentTextPrefetcher: @unchecked Sendable {
    /// Files fetched per message (largest-first would favour bombs; the order Graph lists them in is kept).
    public static let maxFilesPerMessage = 4
    /// Downloads per pass (keeps one pass short; the loop comes back).
    public static let maxDownloadsPerPass = 60

    public struct Pass: Sendable, Equatable {
        public var examined = 0, withText = 0, downloads = 0, refusedFiles = 0, skipped = 0
        public var stoppedEarly = false
    }

    let store: MailStore
    let source: AttachmentTextSource
    /// PLATFORM02-HOOK: store-wide budget for body + attachment text (MailStore+TextCap.swift).
    let textCapBytes: Int
    let sleep: @Sendable (TimeInterval) async -> Void
    private let lock = NSLock()
    private var refused: Set<String> = []

    public init(store: MailStore, source: AttachmentTextSource, textCapBytes: Int = MailStore.textCacheCapBytes,
                sleep: @escaping @Sendable (TimeInterval) async -> Void = { try? await Task.sleep(for: .milliseconds(Int($0 * 1000))) }) {
        self.store = store; self.source = source; self.textCapBytes = textCapBytes; self.sleep = sleep
    }

    @discardableResult
    public func pass(mailboxes: [String], gate: AttachmentTextGate, windowDays: Int, throttledUntil: [String: Date] = [:],
                     now: Date = Date()) async -> Pass {
        var r = Pass()
        guard gate.body.allowOfflineBodies, gate.device.allowDownload else { return r }
        let since = now.addingTimeInterval(-Double(max(windowDays, 0)) * 86_400)
        for mb in mailboxes {
            var cursor: (received: Int64, rid: Int64)?
            while true {
                if Task.isCancelled || r.downloads >= Self.maxDownloadsPerPass { r.stoppedEarly = true; return r }
                if let t = throttledUntil[mb], t > now { break }
                var queue: [MailMessage] = []
                while queue.count < BodyPrefetcher.batchSize {
                    guard let page = try? store.attachmentTextCandidates(mailbox: mb, since: since, before: cursor, limit: 200,
                                                                         capBytes: textCapBytes),
                          let last = page.last else { break }
                    cursor = (last.received, last.rid)
                    let known = lock.withLock { refused }
                    for c in page {
                        let m = c.message
                        if known.contains(m.id) { r.skipped += 1; continue }
                        guard gate.allows(m, policy: store.cachePolicy(for: m)) else {
                            lock.withLock { _ = refused.insert(m.id) }; r.skipped += 1; continue
                        }
                        if !m.hasAttachments {   // nothing to fetch: mark examined locally
                            if (try? store.putAttachmentText(messageId: m.id, text: "")) == true { r.examined += 1 }
                            continue
                        }
                        // Names already known (opened in the reader) and none supported: no listing needed.
                        if !m.attachments.isEmpty, !m.attachments.contains(where: AttachmentTextExtractor.isCandidate) {
                            if (try? store.putAttachmentText(messageId: m.id, text: "")) == true { r.examined += 1 }
                            continue
                        }
                        queue.append(m)
                    }
                }
                // PLATFORM02-HOOK: rows marked examined locally count against the text cap too.
                _ = try? store.enforceTextCap(capBytes: textCapBytes)
                if queue.isEmpty { break }
                let chunk = Array(queue.prefix(BodyPrefetcher.batchSize))
                await waitForQuiet()
                let lists: AttachmentListBatch
                do { lists = try await source.attachmentLists(ids: chunk.map(\.id), mailbox: mb) }
                catch { r.stoppedEarly = true; return r }
                if Task.isCancelled { r.stoppedEarly = true; return r }
                if !lists.gone.isEmpty { lock.withLock { refused.formUnion(lists.gone) } }
                for m in chunk {
                    guard let list = lists.lists[m.id] else { continue }   // throttled / failed: next pass
                    if let l = AttachmentListPersist.shouldPersist(messageId: m.id, batch: lists), gate.allows(m, policy: store.cachePolicy(for: m)) { _ = try? store.putAttachmentList(messageId: m.id, list: l) }   // EXTRAS02: paperclip for unopened mail
                    var texts: [String] = []
                    var failed = false
                    for a in list.filter(AttachmentTextExtractor.isCandidate).prefix(Self.maxFilesPerMessage) {
                        if Task.isCancelled { r.stoppedEarly = true; return r }
                        await waitForQuiet()
                        guard let data = try? await source.attachmentBytes(messageId: m.id, attachmentId: a.id, mailbox: mb) else { failed = true; break }
                        r.downloads += 1
                        if Task.isCancelled { r.stoppedEarly = true; return r }   // locked meanwhile: write nothing
                        switch AttachmentTextExtractor.extract(data, name: a.name, contentType: a.contentType) {
                        case .text(let t) where !t.isEmpty: texts.append(AttachmentFiles.safeName(a.name) + "\n" + t)
                        case .refused: r.refusedFiles += 1
                        default: break
                        }
                        await sleep(0.5)
                    }
                    if failed { continue }   // offline / throttled mid-message: whole message again next pass
                    // Re-check the gate at write time (policy may have tightened during the downloads).
                    guard gate.allows(m, policy: store.cachePolicy(for: m)) else { continue }
                    let joined = texts.joined(separator: "\n\n")
                    if (try? store.putAttachmentText(messageId: m.id, text: joined)) == true {
                        r.examined += 1; if !joined.isEmpty { r.withText += 1 }
                    }
                }
                _ = try? store.enforceTextCap(capBytes: textCapBytes)   // PLATFORM02-HOOK: evicted rows leave the queue via the floor
                if let w = lists.retryAfter, !lists.throttled.isEmpty { await sleep(w) } else { await sleep(BodyPrefetcher.pause) }
            }
        }
        return r
    }

    private func waitForQuiet() async {
        var waits = 0
        while !ForegroundMailActivity.isQuiet(for: BodyPrefetcher.readerQuiet), waits < 300, !Task.isCancelled { waits += 1; await sleep(1) }
    }
}
