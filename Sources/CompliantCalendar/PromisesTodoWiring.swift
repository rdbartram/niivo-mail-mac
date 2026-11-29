import SwiftUI
import MailCore
import CalendarCore

// PLATFORM02-HOOK: Promises → Microsoft To Do (MailCore/PromiseTodoSync.swift). Off by default, per account
// (UserDefaults, settings not content). Turning it on is an explicit click: it may ask for To Do consent once
// (Auth.todoScopes, incremental, through TasksHub's grant). Background passes use the silent token only (TasksHub's
// service) and run off the main actor, at most one at a time and at most once a minute. Logs are counts only.

@MainActor @Observable
final class PromisesTodoBridge {
    static let shared = PromisesTodoBridge()

    private(set) var revision = 0
    var status: String?
    var busy = false
    /// The detached pass itself, so cancel() reaches `Task.isCancelled` inside PromiseTodoSync.
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var lastRun = Date.distantPast
    @ObservationIgnored private var lastGen = -1
    @ObservationIgnored private var syncer: (store: ObjectIdentifier, sync: PromiseTodoSync)?

    private static var key: String { "promises.todo.enabled." + OnboardingStore.accountSuffix(Auth.activeAccountId ?? "local") }

    var enabled: Bool {
        _ = revision
        return !ThemePreview.isRunning && UserDefaults.standard.bool(forKey: Self.key)
    }

    private func syncer(mail: MailModel) -> PromiseTodoSync? {
        guard let store = mail.store, let service = TasksHub.shared.service else { return nil }
        if let s = syncer, s.store == ObjectIdentifier(store) { return s.sync }
        let engine = mail.compliance
        let s = PromiseTodoSync(store: store, service: service, source: { p in
            guard let m = (try? store.message(id: p.sourceMessageId, includeBody: false)) ?? nil else { return nil }
            return (m, MailContentPolicy.policy(for: m, mailbox: p.mailbox, engine: engine))
        })
        syncer = (ObjectIdentifier(store), s)
        return s
    }

    /// From PromisesModel.tick (after publish). Never while content is hidden (lock / wipe / sign-in needed).
    func maybeSync(_ ledger: PromiseLedger, mail: MailModel?) {
        guard enabled, task == nil, let mail, mail.started, !(mail.ai.app?.trust.hidesContent ?? true) else { return }
        let gen = ledger.generation
        guard gen != lastGen || Date().timeIntervalSince(lastRun) > 600, Date().timeIntervalSince(lastRun) > 60,
              let s = syncer(mail: mail) else { return }
        lastRun = Date(); lastGen = gen
        run(s, ledger)
    }

    private func run(_ s: PromiseTodoSync, _ ledger: PromiseLedger) {
        busy = true
        task = Task.detached(priority: .utility) { [weak self] in
            let r = await s.sync(ledger)
            FileHandle.standardError.write(Data("[PromisesTodo] created=\(r.created) completed=\(r.completed) reopened=\(r.reopened) deleted=\(r.deleted) redacted=\(r.redacted) gone=\(r.gone) failed=\(r.failed)\n".utf8))
            let cancelled = Task.isCancelled
            await MainActor.run { [weak self] in
                guard let self, !cancelled else { return }
                self.task = nil; self.busy = false
                self.status = r.failed > 0 ? L("To Do couldn't be reached; niivo tries again later.") : L("Up to date with To Do.")
            }
        }
    }

    /// Lock / wipe / sign-out / settings change (PromisesModel.reset) and the off toggle: stop an in-flight pass.
    func cancel() {
        task?.cancel(); task = nil; busy = false
    }

    /// Settings toggle (explicit click).
    func setEnabled(_ on: Bool, mail: MailModel) {
        guard !ThemePreview.isRunning else { return }
        UserDefaults.standard.set(on, forKey: Self.key); revision += 1
        if !on {
            // The mapping (ids only, cleared with the store) is kept: turning it on again must not duplicate tasks.
            cancel()
            status = L("Off. Tasks already in To Do stay there.")
            return
        }
        status = L("Connecting to Microsoft To Do…")
        Task { @MainActor in
            let hub = TasksHub.shared
            if hub.service == nil { self.status = L("To Do isn't available for this account."); return }
            await hub.load()
            if hub.needsConsent { await hub.grantAndLoad() }
            if hub.needsConsent {
                UserDefaults.standard.set(false, forKey: Self.key); self.revision += 1   // don't retry silently every minute
                self.status = L("Microsoft To Do access wasn't granted."); return
            }
            guard self.enabled else { return }   // turned off while connecting
            guard let ledger = mail.store?.promises, let s = self.syncer(mail: mail) else { self.status = L("Promises aren't ready yet."); return }
            self.lastRun = Date(); self.lastGen = ledger.generation
            self.run(s, ledger)
        }
    }
}

/// Mail Settings → Promises in Microsoft To Do.
struct PromisesTodoSettingsSection: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        let b = PromisesTodoBridge.shared
        Section(L("Promises in Microsoft To Do")) {
            Toggle(L("Add open promises to my To Do Tasks list"), isOn: Binding(get: { b.enabled }, set: { b.setEnabled($0, mail: app.mail) }))
            if let s = b.status { Text(s).font(.caption).foregroundStyle(.secondary) }
            Text(L("Off by default. Only confirmed promises are added. A task shows the message's subject where your labels allow it, otherwise \u{201C}Task from confidential message\u{201D}; the promise text from the mail is never copied. Done promises complete their task; dismissed ones remove it."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
