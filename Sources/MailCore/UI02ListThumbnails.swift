import Foundation
import CalendarCore

// UI02: attachment thumbnails in message-list rows (View ▸ Attachment Previews in List, default off because it
// downloads attachments). UI-free decisions so CoreSelfTest covers them; the app (CompliantCalendar/UI02ListThumbnails
// .swift) renders, owns the in-memory cache and the lifecycle (cleared on lock, wipe, sign-out, toggle off).
//  * Gate (`ListThumbnailGate`): fail closed. Never for private, redacted, unknown-label, encrypted/protected mail, or
//    when `AttachmentRights.check(.preview…)` refuses (device download switch, label without EXTRACT). Thread rows must
//    pass with the conversation's strictest policy AND the newest message's own policy. Re-checked after every await.
//  * Picker: image / PDF file attachments only (no inline parts, nothing over `maxBytes`), up to 3, plus "+N".
//  * Pacing: at most 2 fetches at once (`AsyncLimiter`), none while the reader is fetching (`ForegroundMailActivity`)
//    or while the list scrolls fast (`ScrollPace`). Thumbnails live in an LRU (`LRUCache`, 200) and never touch disk.

public enum ListThumbnailGate {
    /// Declared and real size cap for a list thumbnail fetch.
    public static let maxBytes = 10 * 1024 * 1024
    /// How long after the reader last needed the network before list thumbnails fetch again.
    public static let readerQuiet: TimeInterval = 3

    /// May this row's attachments be listed and fetched for a thumbnail? `ownPolicy` = the newest message's own policy
    /// on a conversation row (nil for a single message).
    public static func allows(_ m: MailMessage, policy p: ContentPolicy, ownPolicy: ContentPolicy? = nil,
                              device d: AttachmentDeviceRules, enabled: Bool) -> Bool {
        guard enabled, m.hasAttachments || !m.attachments.isEmpty else { return false }
        guard !m.isPrivate, !m.isDraft else { return false }
        for q in [p] + (ownPolicy.map { [$0] } ?? []) {
            if q.redactDetails || q.bodyIsProtected { return false }
            if case .unknown = q.labelState { return false }
            if AttachmentRights.check(.preview, policy: q, device: d) != nil { return false }
        }
        return true
    }

    public static func isThumbnailable(_ a: AttachmentInfo) -> Bool {
        guard !a.isInline, a.size <= maxBytes else { return false }
        let k = AttachmentPreviewKind.kind(name: a.name, contentType: a.contentType)
        return k == .image || k == .pdf
    }

    /// Up to `limit` image / PDF attachments in the order listed, and how many more there are.
    public static func pick(_ attachments: [AttachmentInfo], limit: Int = 3) -> (shown: [AttachmentInfo], more: Int) {
        let all = attachments.filter(isThumbnailable)
        return (Array(all.prefix(limit)), max(0, all.count - limit))
    }

    /// Real bytes after the fetch (declared sizes can lie).
    public static func acceptsFetched(_ count: Int) -> Bool { count > 0 && count <= maxBytes }
}

// MARK: - LRU

/// Small least-recently-used map. Not thread-safe: use from one actor.
public struct LRUCache<Key: Hashable, Value> {
    public let capacity: Int
    private var values: [Key: Value] = [:]
    private var order: [Key] = []   // oldest first

    public init(capacity: Int) { self.capacity = max(1, capacity) }

    public var count: Int { values.count }
    public var keys: [Key] { order }

    /// Lookup and mark as recently used.
    public mutating func get(_ k: Key) -> Value? {
        guard let v = values[k] else { return nil }
        touch(k)
        return v
    }

    /// Lookup without changing the order.
    public func peek(_ k: Key) -> Value? { values[k] }

    public mutating func set(_ k: Key, _ v: Value) {
        if values.updateValue(v, forKey: k) != nil { touch(k) } else { order.append(k) }
        while order.count > capacity { values[order.removeFirst()] = nil }
    }

    public mutating func remove(_ k: Key) {
        guard values.removeValue(forKey: k) != nil else { return }
        order.removeAll { $0 == k }
    }

    public mutating func removeAll() { values = [:]; order = [] }

    private mutating func touch(_ k: Key) {
        if let i = order.firstIndex(of: k) { order.remove(at: i) }
        order.append(k)
    }
}

// MARK: - Concurrency limit

/// At most `limit` holders at once; waiters are served in order. A waiter cancelled while queued gives up its turn
/// without taking a slot (`acquire` returns false); callers `release()` only after a true `acquire`.
public actor AsyncLimiter {
    public let limit: Int
    private var active = 0
    private var waiters: [(id: UUID, c: CheckedContinuation<Bool, Never>)] = []
    public private(set) var peak = 0

    public init(limit: Int) { self.limit = max(1, limit) }

    public var activeCount: Int { active }
    public var waitingCount: Int { waiters.count }

    public func acquire() async -> Bool {
        if Task.isCancelled { return false }
        if active < limit { active += 1; peak = max(peak, active); return true }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                if Task.isCancelled { c.resume(returning: false) } else { waiters.append((id, c)) }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    public func release() {
        if !waiters.isEmpty {
            let w = waiters.removeFirst()   // the slot passes straight to the next waiter
            w.c.resume(returning: true)
        } else {
            active = max(0, active - 1)
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let i = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: i).c.resume(returning: false)
    }
}

// MARK: - Scroll pace

/// "Scrolling fast": many rows appeared in a short window. Rows report `onAppear`; fetching waits until it calms down.
public struct ScrollPace: Sendable {
    public var window: TimeInterval
    public var fastRows: Int
    private var stamps: [Date] = []

    public init(window: TimeInterval = 0.6, fastRows: Int = 12) { self.window = window; self.fastRows = fastRows }

    public mutating func rowAppeared(at t: Date = Date()) {
        stamps.append(t)
        let cut = t.addingTimeInterval(-window)
        if let i = stamps.firstIndex(where: { $0 >= cut }), i > 0 { stamps.removeFirst(i) }
        if stamps.count > fastRows * 4 { stamps.removeFirst(stamps.count - fastRows * 4) }
    }

    public func isFast(at t: Date = Date()) -> Bool {
        let cut = t.addingTimeInterval(-window)
        return stamps.lazy.filter { $0 >= cut && $0 <= t }.count >= fastRows
    }
}
