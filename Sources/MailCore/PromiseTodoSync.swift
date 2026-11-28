import Foundation
import CalendarCore

// PLATFORM02-HOOK: optional (off by default) push of open promises to Microsoft To Do (GraphTodoService).
// * Idempotent: promise id → task id is a sealed kv entry of the store (`promises.todo.v1`, cleared with the store on
//   wipe / sign-out; kept when the feature is turned off so turning it on again doesn't duplicate), written straight
//   after every create. Cancellation (lock / wipe / off) stops before the next request and never writes after it. One sync in flight per instance; an overlapping call is
//   refused, so the non-idempotent POST can't run twice for one promise.
// * Title: the promise phrase only where the source message's CURRENT policy lets details leave the message
//   (offline details, not redacted, not protected, no label) and the phrase was allowed on disk; otherwise the
//   subject under `TodoFromMail.title` rules (or "Task from confidential message"). Never a body, preview, sender or
//   counterpart. The link carries the Outlook web link and the message id (as TodoFromMail.draft).
// * done → task completed; reopened → not started; dismissed → task deleted (niivo created it). A promise that left
//   the ledger (gate tightened, out of the window) keeps its task, but its title is replaced with the generic one
//   once (fail closed). 404 (deleted in To Do) → never touched or re-created again.
// * Default list only (`TodoService` has no create-list call). Tokens: the caller's service (silent token in the
//   background; consent is asked only from the Settings click). Counts only in diagnostics.

public struct PromiseTodoMapping: Codable, Sendable, Hashable {
    public struct Entry: Codable, Sendable, Hashable {
        public var taskId: String
        public var completed: Bool = false
        /// Deleted in To Do (404) or deleted by niivo (dismissed): never touched again.
        public var gone: Bool = false
        /// The title was replaced with the generic one (source no longer readable).
        public var redacted: Bool = false
    }
    public var listId: String?
    public var entries: [String: Entry] = [:]
    public init() {}
}

public final class PromiseTodoSync: @unchecked Sendable {
    public static let kvKey = "promises.todo.v1"
    public static let genericTitle = "Promise from a protected message"

    public struct Result: Sendable, Equatable {
        public var created = 0, completed = 0, reopened = 0, deleted = 0, redacted = 0, gone = 0, failed = 0
        public var busy = false
    }

    /// Source message + its current policy (nil when the header is gone).
    public typealias SourceLookup = @Sendable (Promise) -> (message: MailMessage, policy: ContentPolicy)?

    let store: MailStore
    let service: TodoService
    let source: SourceLookup
    private let lock = NSLock()
    private var running = false

    public init(store: MailStore, service: TodoService, source: @escaping SourceLookup) {
        self.store = store; self.service = service; self.source = source
    }

    public func mapping() -> PromiseTodoMapping { store.sealed(PromiseTodoMapping.self, for: Self.kvKey) ?? PromiseTodoMapping() }
    func save(_ m: PromiseTodoMapping) { try? store.setSealed(m, for: Self.kvKey) }

    /// Label-aware title (see header).
    public static func title(for p: Promise, message: MailMessage?, policy: ContentPolicy?) -> String {
        guard let m = message, let pol = policy else { return genericTitle }
        let labelled = !(m.labelId ?? "").isEmpty
        if p.persistText, let t = p.text, !t.isEmpty, pol.allowOfflineDetails, !pol.redactDetails, !pol.bodyIsProtected,
           !labelled, !m.isPrivate {
            return String(t.prefix(120))
        }
        return TodoFromMail.title(subject: m.subject, policy: pol)
    }

    @discardableResult
    public func sync(_ ledger: PromiseLedger) async -> Result {
        var r = Result()
        let claimed = lock.withLock { () -> Bool in if running { return false }; running = true; return true }
        guard claimed else { r.busy = true; return r }
        defer { lock.withLock { running = false } }

        var map = mapping()
        if map.listId == nil {
            guard let lists = try? await service.lists(),
                  let l = lists.first(where: { $0.kind == .defaultList }) ?? lists.first else { r.failed += 1; return r }
            if Task.isCancelled { return r }
            map.listId = l.id; save(map)
        }
        guard let listId = map.listId else { return r }
        let all = ledger.all()
        let byId = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

        func isGone(_ e: Error) -> Bool {
            if case MailServiceError.notFound = e { return true }
            if case MailServiceError.http(404, _) = e { return true }
            return false
        }

        // 1. New open promises → tasks (mapping saved after each create).
        for p in all where p.state == .open && map.entries[p.id] == nil {
            if Task.isCancelled { return r }
            let src = source(p)
            let t = Self.title(for: p, message: src?.message, policy: src?.policy)
            let link = TodoLinkedResource(webUrl: src?.message.webLink, applicationName: TodoFromMail.applicationName,
                                          displayName: t, externalId: p.sourceMessageId)
            do {
                let made = try await service.create(listId: listId, TodoDraft(title: t, due: p.due, linked: [link]))
                // Cancelled meanwhile (lock / wipe / off): write nothing into the store (may duplicate this one task).
                if Task.isCancelled { return r }
                map.entries[p.id] = .init(taskId: made.id); save(map); r.created += 1
            } catch { r.failed += 1; return r }   // offline / consent / throttled: next pass
        }

        // 2. State changes of mapped promises.
        for (id, var e) in map.entries where !e.gone {
            if Task.isCancelled { return r }
            do {
                if let p = byId[id] {
                    switch p.state {
                    case .done where !e.completed:
                        _ = try await service.update(listId: listId, taskId: e.taskId, TodoPatch(status: .completed))
                        e.completed = true; r.completed += 1
                    case .open where e.completed:
                        _ = try await service.update(listId: listId, taskId: e.taskId, TodoPatch(status: .notStarted))
                        e.completed = false; r.reopened += 1
                    case .dismissed:
                        try await service.delete(listId: listId, taskId: e.taskId)
                        e.gone = true; r.deleted += 1
                    default: continue
                    }
                } else if !e.redacted {
                    _ = try await service.update(listId: listId, taskId: e.taskId, TodoPatch(title: Self.genericTitle))
                    e.redacted = true; r.redacted += 1
                } else { continue }
            } catch {
                if isGone(error) { e.gone = true; r.gone += 1 } else { r.failed += 1; return r }
            }
            if Task.isCancelled { return r }
            map.entries[id] = e; save(map)
        }
        return r
    }

    /// Turning the feature off forgets the mapping (tasks already in To Do stay there).
    public func forget() { try? store.setValue(nil, for: Self.kvKey) }
}
